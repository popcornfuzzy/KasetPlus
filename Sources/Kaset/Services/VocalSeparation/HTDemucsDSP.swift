import Accelerate
import Foundation

/// The signal processing that surrounds the HTDemucs Core ML model.
///
/// A Swift port of the host-side code in Meta's Demucs (`facebookresearch/demucs`, MIT):
/// `HTDemucs._spec` and `_ispec` (`demucs/htdemucs.py`) with the STFT of `demucs/spec.py`, and
/// the overlapping-segment mixing of `apply_model` (`demucs/apply.py`, quarter overlap,
/// linear transition). One segment is 7.8 s of 44.1 kHz stereo; the Core ML model is the
/// real-valued core that takes the mix and its spectrogram and returns the time and frequency
/// branches of the four stems.
///
/// The notices are in `THIRD-PARTY-NOTICES.md`; see docs/adr/0081-vocal-separation.md.
enum HTDemucsDSP {
    /// Sample rate the model expects.
    static let sampleRate = 44_100
    /// Samples in one model segment (7.8 s).
    static let segmentSamples = 343_980
    /// STFT size (`HTDemucs.nfft`).
    static let nFFT = 4096
    /// Hop between STFT frames (`HTDemucs.hop_length`).
    static let hop = 1024
    /// Frequency bins the model takes: nFFT / 2, which drops the Nyquist bin.
    static let bins = nFFT / 2
    /// STFT frames in a segment: ceil(segmentSamples / hop).
    static let frames = (segmentSamples + hop - 1) / hop
    /// The `_spec` re-pad on each side: 3/4 of the hop, outside the STFT's own centre pad.
    static let pad = hop / 2 * 3

    /// Periodic Hann window of `nFFT` samples: `torch.hann_window(size, periodic=True)` divides
    /// by the size, not size - 1. The symmetric variant would bias the magnitude branch.
    static let window: [Float] = (0 ..< nFFT).map { index in
        let phase = 2 * Float.pi * Float(index) / Float(nFFT)
        return 0.5 - 0.5 * cos(phase)
    }

    /// Reciprocal of the window squared, summed at every sample of a segment's inverse STFT.
    /// Before slicing, frames start at -`nFFT / 2 - pad`; the slice drops that lead-in.
    private static let inverseEnvelope: [Float] = {
        // The four frames before frame 0 and the frames after the segment still overlap it.
        let frameCount = frames + 4
        var squaredWindowSum = [Float](repeating: 0, count: nFFT + hop * (frameCount - 1))
        for frameIndex in 0 ..< frameCount {
            let offset = frameIndex * hop
            for k in 0 ..< nFFT {
                squaredWindowSum[offset + k] += window[k] * window[k]
            }
        }
        let leadIn = nFFT / 2 + pad
        return squaredWindowSum[leadIn ..< leadIn + segmentSamples].map { 1 / $0 }
    }()

    /// The transition weight of each sample inside a segment: it rises from near zero to 1 at
    /// the half-way point and falls back, so two segments a quarter apart sum to a constant.
    static let segmentWeights: [Float] = {
        let half = segmentSamples / 2
        return (0 ..< segmentSamples).map { index in
            let distance = index < half ? index + 1 : segmentSamples - index
            return Float(distance) / Float(half)
        }
    }()

    // MARK: - Segmentation

    /// Start sample of every segment of a track, overlapping by a quarter.
    static func segmentOffsets(totalSamples: Int) -> [Int] {
        guard totalSamples > 0 else { return [] }
        let stride = segmentSamples * 3 / 4
        return Swift.stride(from: 0, to: totalSamples, by: stride).map { $0 }
    }

    /// The segment at `offset`: `segmentSamples` samples centred on `[offset, offset + count)`,
    /// with zeroes outside the audio (`TensorChunk.padded`).
    static func segment(of channels: [[Float]], at offset: Int) -> [[Float]] {
        let length = channels.first?.count ?? 0
        let count = min(segmentSamples, length - offset)
        let start = offset - (segmentSamples - count) / 2
        let from = max(0, start)
        let to = min(length, start + segmentSamples)
        return channels.map { channel in
            var out = [Float](repeating: 0, count: segmentSamples)
            if from < to {
                out.replaceSubrange((from - start) ..< (to - start), with: channel[from ..< to])
            }
            return out
        }
    }

    // MARK: - Separation

    /// Separates stereo audio at 44.1 kHz into its vocals and instrumental (everything else).
    ///
    /// Segments are finalised as they go: as soon as a segment is done, every sample before the
    /// next segment's start is complete, so `stemsAvailable` receives that range right away and
    /// playback can start before the whole track is separated.
    ///
    /// - Parameters:
    ///   - audio: Two channels (`[left, right]`) of equal length.
    ///   - model: The loaded HTDemucs model.
    ///   - progress: Called on the separation thread with 0...1 after every segment.
    ///   - stemsAvailable: Called on the separation thread with a newly finished sample range and
    ///     its two-channel vocal and instrumental slices (each slice indexed from the range start).
    static func separate(
        audio: [[Float]],
        model: HTDemucsModel,
        progress: @Sendable (Double) -> Void,
        stemsAvailable: (@Sendable (_ range: Range<Int>, _ vocals: [[Float]], _ instrumental: [[Float]]) async -> Void)? = nil
    ) async throws -> (vocals: [[Float]], instrumental: [[Float]]) {
        guard audio.count == 2, let length = audio.first?.count, length > 0,
              audio[1].count == length
        else {
            throw VocalSeparationError.separationFailed("The audio could not be prepared for separation.")
        }

        let offsets = self.segmentOffsets(totalSamples: length)
        var vocals = [[Float]](repeating: [Float](repeating: 0, count: length), count: 2)
        var instrumental = vocals
        var weightedVocals = [[Float]](repeating: [Float](repeating: 0, count: length), count: 2)
        var totalWeight = [Float](repeating: 0, count: length)
        var finalized = 0

        for (index, offset) in offsets.enumerated() {
            try Task.checkCancellation()
            let mix = self.segment(of: audio, at: offset)
            let segmentVocals = try await self.vocals(ofSegment: mix, model: model)
            let count = min(self.segmentSamples, length - offset)
            // The segment is centred on the audio: a short final segment starts with zeroes.
            let trim = (self.segmentSamples - count) / 2
            for channel in 0 ..< 2 {
                for k in 0 ..< count {
                    weightedVocals[channel][offset + k] += self.segmentWeights[k] * segmentVocals[channel][trim + k]
                }
            }
            for k in 0 ..< count {
                totalWeight[offset + k] += self.segmentWeights[k]
            }

            // No later segment starts before the next offset, so `finalized..<nextStart` is done.
            let nextStart = index + 1 < offsets.count ? offsets[index + 1] : length
            let end = min(nextStart, length)
            if end > finalized {
                let range = finalized ..< end
                for channel in 0 ..< 2 {
                    for i in range {
                        let value = weightedVocals[channel][i] / totalWeight[i]
                        vocals[channel][i] = value
                        // The instrumental is the mix less the vocals, as in Demucs, so the two
                        // stems add up to the song itself.
                        instrumental[channel][i] = audio[channel][i] - value
                    }
                }
                if let stemsAvailable {
                    let vocalSlice = (0 ..< 2).map { Array(vocals[$0][range]) }
                    let musicSlice = (0 ..< 2).map { Array(instrumental[$0][range]) }
                    await stemsAvailable(range, vocalSlice, musicSlice)
                }
                finalized = end
            }
            progress(Double(index + 1) / Double(offsets.count))
        }
        return (vocals, instrumental)
    }

    /// Vocals of exactly one stereo segment: `[channel][sample]`.
    static func vocals(ofSegment mix: [[Float]], model: HTDemucsModel) async throws -> [[Float]] {
        let planes = self.bins * self.frames
        var spec = [Float]()
        spec.reserveCapacity(4 * planes)
        // Layout `[L_re, L_im, R_re, R_im]`, each bin-major.
        for channel in mix {
            let (real, imaginary) = self.spectrogram(channel)
            spec += real
            spec += imaginary
        }

        let outputs = try await model.run(mix: mix[0] + mix[1], spec: spec)
        let time = outputs.time
        let freq = outputs.freq
        guard time.count == 8 * self.segmentSamples, freq.count == 16 * planes else {
            throw VocalSeparationError.separationFailed("The model returned an unexpected shape.")
        }

        // The stems are drums, bass, other and vocals; index 3 is vocals.
        let vocalsIndex = 3
        return (0 ..< 2).map { channel in
            let freqBase = (vocalsIndex * 4 + channel * 2) * planes
            let fromFrequencyBranch = self.inverseSpectrogram(
                real: freq[freqBase ..< freqBase + planes],
                imaginary: freq[freqBase + planes ..< freqBase + 2 * planes]
            )
            let timeBase = (vocalsIndex * 2 + channel) * self.segmentSamples
            let fromTimeBranch = time[timeBase ..< timeBase + self.segmentSamples]
            return vDSP.add(fromFrequencyBranch, Array(fromTimeBranch))
        }
    }

    // MARK: - STFT

    /// `HTDemucs._spec` of one segment: 2048 frequency bins (without Nyquist) by 336 frames of
    /// a normalized, reflect-padded STFT, in `[bin * frames + frame]` planes.
    static func spectrogram(_ channel: [Float]) -> (real: [Float], imaginary: [Float]) {
        let n = self.nFFT
        let h = self.hop
        // First the _spec re-pad, then torch.stft's centre pad of nFFT / 2 on both sides.
        let rePadded = self.reflectPad(
            channel,
            left: self.pad,
            right: self.pad + self.frames * h - channel.count
        )
        let padded = self.reflectPad(rePadded, left: n / 2, right: n / 2)

        // swiftlint:disable force_try
        let transform = try! vDSP.DiscreteFourierTransform(
            count: n,
            direction: .forward,
            transformType: .complexComplex,
            ofType: Float.self
        )
        // swiftlint:enable force_try
        let zeroes = [Float](repeating: 0, count: n)
        var frame = zeroes
        var frameReal = zeroes
        var frameImaginary = zeroes
        var real = [Float](repeating: 0, count: self.bins * self.frames)
        var imaginary = real
        let scale = 1 / Float(n).squareRoot()
        for f in 0 ..< self.frames {
            // The centre pad shifts the window lead-in by nFFT / 2, so frame f starts at
            // (f + 2) * hop into the padded signal (2 hop = nFFT / 2 / hop).
            let start = (f + 2) * h
            vDSP.multiply(padded[start ..< start + n], self.window, result: &frame)
            transform.transform(
                inputReal: frame,
                inputImaginary: zeroes,
                outputReal: &frameReal,
                outputImaginary: &frameImaginary
            )
            for bin in 0 ..< self.bins {
                real[bin * self.frames + f] = frameReal[bin] * scale
                imaginary[bin * self.frames + f] = frameImaginary[bin] * scale
            }
        }
        return (real, imaginary)
    }

    /// `HTDemucs._ispec` of one segment: the inverse of ``spectrogram``, `segmentSamples` long.
    static func inverseSpectrogram(real: ArraySlice<Float>, imaginary: ArraySlice<Float>) -> [Float] {
        let n = self.nFFT
        let h = self.hop
        // swiftlint:disable force_try
        let transform = try! vDSP.DiscreteFourierTransform(
            count: n,
            direction: .inverse,
            transformType: .complexComplex,
            ofType: Float.self
        )
        // swiftlint:enable force_try
        let zeroes = [Float](repeating: 0, count: n)
        var inputReal = zeroes
        var inputImaginary = zeroes
        var outputReal = zeroes
        var outputImaginary = zeroes
        // Sample i of the overlap-add belongs nFFT / 2 + pad samples after the start, and the
        // spectrogram's frame f is frame f + 2 of that overlap-add.
        let leadIn = n / 2 + self.pad
        var output = [Float](repeating: 0, count: self.segmentSamples)
        let scale = 1 / Float(n).squareRoot()
        for f in 0 ..< self.frames {
            for bin in 0 ..< self.bins {
                let planeIndex = real.startIndex + bin * self.frames + f
                inputReal[bin] = real[planeIndex]
                inputImaginary[bin] = imaginary[imaginary.startIndex + bin * self.frames + f]
            }
            transform.transform(
                inputReal: inputReal,
                inputImaginary: inputImaginary,
                outputReal: &outputReal,
                outputImaginary: &outputImaginary
            )
            // One-sided inverse of a real signal: twice the real output, with the DC bin counted
            // once instead of twice.
            let frameStart = (f + 2) * h - leadIn
            let firstSample = max(0, -frameStart)
            let endSample = min(n, self.segmentSamples - frameStart)
            guard firstSample < endSample else { continue }
            for k in firstSample ..< endSample {
                let value = (2 * outputReal[k] - inputReal[0]) * scale * self.window[k]
                output[frameStart + k] += value
            }
        }
        return vDSP.multiply(output, self.inverseEnvelope)
    }

    /// Reflect padding of a signal, as `pad1d(..., mode: "reflect")` and torch.stft's centre
    /// padding do it: the first and last samples are not repeated.
    static func reflectPad(_ signal: [Float], left: Int, right: Int) -> [Float] {
        let count = signal.count
        guard count > 1 else {
            return [Float](repeating: signal.first ?? 0, count: count + left + right)
        }
        var out = [Float](repeating: 0, count: count + left + right)
        out.replaceSubrange(left ..< left + count, with: signal)
        for i in 0 ..< left {
            out[left - 1 - i] = signal[min(i + 1, count - 1)]
        }
        for i in 0 ..< right {
            out[left + count + i] = signal[max(0, count - 2 - i)]
        }
        return out
    }
}
