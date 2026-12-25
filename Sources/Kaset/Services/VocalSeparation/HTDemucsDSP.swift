import Accelerate
import Foundation

/// The signal maths around the HTDemucs Core ML model.
///
/// The model is the real-valued core of Meta's HTDemucs (`facebookresearch/demucs`, MIT): one
/// 7.8 s stereo segment in, its four stems out. What surrounds it is what Demucs itself does:
/// `_spec` (the reflect-padded, normalized STFT the model takes beside the raw waveform), `_ispec`
/// of the frequency branch added to the time branch, and `apply_model`'s overlapping segments with
/// triangular crossfades. The constants and layout match the model card and the browser separation
/// in Better Lyrics Composer (`src/audio/separation/demucs-spec.ts`, `chunker.ts`, `stft.ts`).
///
/// See docs/adr/0081-vocal-separation.md.
enum HTDemucsDSP {
    /// Sample rate the model expects.
    static let sampleRate = 44_100
    /// Samples in one model segment (7.8 s).
    static let segmentSamples = 343_980
    static let nFFT = 4096
    static let hop = 1024
    /// Frequency bins the model takes: nFFT / 2 (the Nyquist bin is dropped).
    static let bins = nFFT / 2
    /// Spectrogram frames per segment: ceil(segment / hop).
    static let frames = (segmentSamples + hop - 1) / hop
    /// Extra `_spec` padding on each side, before the STFT's own centre padding.
    static let pad = hop / 2 * 3

    /// Periodic Hann window (`torch.hann_window(size, periodic: true)`): the divisor is the size,
    /// not size - 1. The symmetric variant distorts the magnitude branch.
    static let window: [Float] = (0..<nFFT).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(nFFT)) }

    /// One over the overlap-added squared window across a segment of `_ispec` output.
    private static let inverseEnvelope: [Float] = {
        var envelope = [Float](repeating: 0, count: nFFT + hop * (frames + 3))
        for frame in 0 ..< (frames + 4) {
            for k in 0 ..< nFFT {
                envelope[frame * hop + k] += window[k] * window[k]
            }
        }
        let start = nFFT / 2 + pad
        return envelope[start ..< start + segmentSamples].map { 1 / $0 }
    }()

    /// Crossfade weight of each sample inside one segment: a triangle that is 1 at the centre and
    /// falls to 0 at both ends, so the quarter-overlap of two segments adds to a constant.
    static let segmentWeights: [Float] = {
        let half = segmentSamples / 2
        return (0 ..< segmentSamples).map { Float($0 < half ? $0 + 1 : segmentSamples - $0) / Float(half) }
    }()

    // MARK: - Segmentation

    /// Start sample of every segment of a track, overlapping by a quarter.
    static func segmentOffsets(totalSamples: Int) -> [Int] {
        guard totalSamples > 0 else { return [] }
        let step = self.segmentSamples * 3 / 4
        return Swift.stride(from: 0, to: totalSamples, by: step).map { $0 }
    }

    /// The segment at `offset`: `segmentSamples` samples centred on `[offset, offset + count)`,
    /// zero outside the audio (Demucs' `TensorChunk.padded`).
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
        var accumulator = [[Float]](repeating: [Float](repeating: 0, count: length), count: 2)
        var weights = [Float](repeating: 0, count: length)
        var vocals = [[Float]](repeating: [Float](repeating: 0, count: length), count: 2)
        var instrumental = vocals
        var finalized = 0

        for (index, offset) in offsets.enumerated() {
            try Task.checkCancellation()
            let segment = self.segment(of: audio, at: offset)
            let stem = try await self.vocals(ofSegment: segment, model: model)
            let count = min(self.segmentSamples, length - offset)
            let trim = (self.segmentSamples - count) / 2
            for channel in 0 ..< 2 {
                for k in 0 ..< count {
                    accumulator[channel][offset + k] += self.segmentWeights[k] * stem[channel][trim + k]
                }
            }
            for k in 0 ..< count {
                weights[offset + k] += self.segmentWeights[k]
            }

            // No later segment starts before the next offset, so `finalized..<nextStart` is done.
            let nextStart = index + 1 < offsets.count ? offsets[index + 1] : length
            let end = min(nextStart, length)
            if end > finalized {
                let range = finalized ..< end
                for channel in 0 ..< 2 {
                    for i in range {
                        let value = accumulator[channel][i] / weights[i]
                        vocals[channel][i] = value
                        // Demucs' instrumental is the mix less the vocals stem, so the sum is the song itself.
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

        // Stem order is drums, bass, other, vocals; vocals is index 3.
        let vocalsIndex = 3
        return (0 ..< 2).map { channel in
            let freqBase = (vocalsIndex * 4 + channel * 2) * planes
            let wave = self.inverseSpectrogram(
                real: freq[freqBase ..< freqBase + planes],
                imaginary: freq[freqBase + planes ..< freqBase + 2 * planes]
            )
            let timeBase = (vocalsIndex * 2 + channel) * self.segmentSamples
            return vDSP.add(wave, Array(time[timeBase ..< timeBase + self.segmentSamples]))
        }
    }

    // MARK: - STFT

    /// `HTDemucs._spec` of one segment: bins 0..<2048 by frames, as `[bin * frames + frame]`
    /// planes, normalized by 1 / sqrt(nFFT).
    static func spectrogram(_ channel: [Float]) -> (real: [Float], imaginary: [Float]) {
        let n = self.nFFT
        let h = self.hop
        let padded = self.reflectPad(
            self.reflectPad(
                channel,
                left: self.pad,
                right: self.pad + self.frames * h - channel.count
            ),
            left: n / 2,
            right: n / 2
        )
        // swiftlint:disable force_try
        let transform = try! vDSP.DiscreteFourierTransform(
            count: n,
            direction: .forward,
            transformType: .complexComplex,
            ofType: Float.self
        )
        // swiftlint:enable force_try
        let zeros = [Float](repeating: 0, count: n)
        var frame = zeros
        var re = zeros
        var im = zeros
        var real = [Float](repeating: 0, count: self.bins * self.frames)
        var imaginary = real
        let scale = 1 / Float(n).squareRoot()
        for f in 0 ..< self.frames {
            let start = (f + 2) * h
            vDSP.multiply(padded[start ..< start + n], self.window, result: &frame)
            transform.transform(inputReal: frame, inputImaginary: zeros, outputReal: &re, outputImaginary: &im)
            for bin in 0 ..< self.bins {
                real[bin * self.frames + f] = re[bin] * scale
                imaginary[bin * self.frames + f] = im[bin] * scale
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
        let zeros = [Float](repeating: 0, count: n)
        var inReal = zeros
        var inImaginary = zeros
        var outReal = zeros
        var outImaginary = zeros
        // Output sample i is sample i + nFFT / 2 + pad of the overlap-add, where spectrogram frame
        // f is frame f + 2.
        let origin = n / 2 + self.pad
        var output = [Float](repeating: 0, count: self.segmentSamples)
        let scale = 1 / Float(n).squareRoot()
        for f in 0 ..< self.frames {
            for bin in 0 ..< self.bins {
                inReal[bin] = real[real.startIndex + bin * self.frames + f]
                inImaginary[bin] = imaginary[imaginary.startIndex + bin * self.frames + f]
            }
            transform.transform(inputReal: inReal, inputImaginary: inImaginary, outputReal: &outReal, outputImaginary: &outImaginary)
            // irfft of a one-sided spectrum: twice the real part of the inverse, less the DC
            // counted twice.
            let frameStart = (f + 2) * h - origin
            let lower = max(0, -frameStart)
            let upper = min(n, self.segmentSamples - frameStart)
            guard lower < upper else { continue }
            for k in lower ..< upper {
                output[frameStart + k] += (2 * outReal[k] - inReal[0]) * scale * self.window[k]
            }
        }
        return vDSP.multiply(output, self.inverseEnvelope)
    }

    /// Mirror padding around a signal, matching `torch.stft`'s reflect mode.
    static func reflectPad(_ signal: [Float], left: Int, right: Int) -> [Float] {
        let count = signal.count
        guard count > 1 else {
            return [Float](repeating: signal.first ?? 0, count: count + left + right)
        }
        var out = [Float](repeating: 0, count: count + left + right)
        out.replaceSubrange(left ..< left + count, with: signal)
        for i in 0 ..< left {
            let src = min(i + 1, count - 1)
            out[left - 1 - i] = signal[src]
        }
        for i in 0 ..< right {
            let src = max(0, count - 2 - i)
            out[left + count + i] = signal[src]
        }
        return out
    }
}
