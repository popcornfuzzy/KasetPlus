import CoreAudio
import Foundation
import os

// MARK: - VocalLiveResampler

/// Converts the tap's audio (often 48 kHz) to the model's 44.1 kHz one chunk at a time.
///
/// A band-limited windowed-sinc (Blackman) interpolator: plain linear interpolation aliases the
/// high frequencies that fold back when 48 kHz is downsampled to 44.1 kHz. The kernel cutoff
/// sits a little below the lower Nyquist frequency, so the content above it is filtered out
/// before it can fold back. Output trails the input by a fixed half-kernel of input samples
/// (less than a millisecond); the pending input carries over from one tap buffer to the next,
/// so the output has no seams at buffer edges.
struct VocalLiveResampler {
    /// Taps on each side of an output sample: a 65-tap Blackman-windowed sinc.
    static let halfTaps = 32

    private let step: Double
    private let passthrough: Bool
    private let cutoff: Double
    private var position: Double = 0
    private var pendingLeft: [Float] = []
    private var pendingRight: [Float] = []
    private var kernels: [Int: (weights: [Float], sum: Float)] = [:]

    init(inputRate: Double, outputRate: Double) {
        self.passthrough = abs(inputRate - outputRate) < 0.5
        self.step = inputRate / max(1, outputRate)
        let ratio = max(1, outputRate) / max(1, inputRate)
        // Leave a small guard band under the lower Nyquist frequency for the transition.
        self.cutoff = min(1, ratio) * 0.97
    }

    /// Resamples `left` and `right` (the same length) and returns the new output frames.
    mutating func process(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
        let count = min(left.count, right.count)
        guard count > 0 else { return ([], []) }
        if self.passthrough {
            return (Array(left[0 ..< count]), Array(right[0 ..< count]))
        }
        self.pendingLeft.append(contentsOf: left[0 ..< count])
        self.pendingRight.append(contentsOf: right[0 ..< count])
        let total = self.pendingLeft.count
        var outLeft = [Float]()
        var outRight = [Float]()
        outLeft.reserveCapacity(Int(Double(total) / self.step) + 2)
        outRight.reserveCapacity(Int(Double(total) / self.step) + 2)
        let half = Self.halfTaps
        while true {
            let base = Int(self.position.rounded(.down))
            // An output sample needs the whole kernel, including taps past its position.
            guard base + half < total else { break }
            let fraction = self.position - Double(base)
            let (weights, sum) = self.kernel(fraction: fraction)
            var leftValue: Float = 0
            var rightValue: Float = 0
            for (tap, weight) in weights.enumerated() {
                let index = min(max(base + tap - half, 0), total - 1)
                leftValue += weight * self.pendingLeft[index]
                rightValue += weight * self.pendingRight[index]
            }
            if sum > 0 {
                outLeft.append(leftValue / sum)
                outRight.append(rightValue / sum)
            } else {
                outLeft.append(0)
                outRight.append(0)
            }
            self.position += self.step
        }
        // Drop input that no later output sample needs.
        let base = Int(self.position.rounded(.down))
        let drop = min(max(base - half, 0), total)
        if drop > 0 {
            self.pendingLeft.removeFirst(drop)
            self.pendingRight.removeFirst(drop)
            self.position -= Double(drop)
        }
        return (outLeft, outRight)
    }

    /// Weights for an output sample whose fractional input position is `fraction`, one per tap
    /// from `-halfTaps` to `+halfTaps`. Cached per phase: the fractional positions repeat.
    private mutating func kernel(fraction: Double) -> (weights: [Float], sum: Float) {
        let key = Int((fraction * 4096).rounded())
        if let cached = self.kernels[key] { return cached }
        let half = Double(Self.halfTaps)
        var weights = [Float]()
        weights.reserveCapacity(2 * Self.halfTaps + 1)
        var sum = 0.0
        for tap in -Self.halfTaps ... Self.halfTaps {
            let x = fraction - Double(tap)
            let window = abs(x) < half
                ? 0.42 + 0.5 * cos(.pi * x / half) + 0.08 * cos(2 * .pi * x / half)
                : 0
            let argument = self.cutoff * x
            let sinc = abs(argument) < 1e-9 ? 1 : sin(.pi * argument) / (.pi * argument)
            let weight = self.cutoff * sinc * window
            weights.append(Float(weight))
            sum += weight
        }
        let entry = (weights: weights, sum: Float(sum))
        self.kernels[key] = entry
        return entry
    }
}

// MARK: - VocalLiveStemCacheWriter

/// Writes a live capture's finished stems to the track's cache once per capture, so the next
/// play of the track starts without the live fill delay. The work runs off the main actor.
final class VocalLiveStemCacheWriter: @unchecked Sendable {
    private let saved = OSAllocatedUnfairLock(initialState: false)

    /// Schedules one save when the capture began at the start of the track and has separated
    /// (nearly) all of it. Returns `nil` when there is nothing worth saving.
    @discardableResult
    func saveIfPossible(
        stream: VocalStemStream,
        originSeconds: Double,
        trackDurationSeconds: Double,
        videoId: String,
        cache: VocalSeparationStemCache
    ) -> Task<Void, Never>? {
        // A capture that began mid-song has no stems for the earlier part.
        guard originSeconds == 0 else { return nil }
        let rate = Double(HTDemucsDSP.sampleRate)
        let trackSamples = trackDurationSeconds > 0 ? Int((trackDurationSeconds * rate).rounded()) : 0
        let available = stream.availableSamples
        let count = trackSamples > 0 ? min(available, trackSamples) : available
        // A partial separation is not cached: the next play would lose the balance past its
        // end instead of separating the whole song.
        if trackSamples > 0, count < trackSamples - HTDemucsDSP.segmentSamples { return nil }
        guard count >= HTDemucsDSP.segmentSamples else { return nil }
        let claimed = self.saved.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard claimed else { return nil }
        return Task.detached(priority: .utility) {
            guard let snapshot = stream.snapshot(count: count) else { return }
            do {
                try cache.save(
                    vocals: snapshot.vocals,
                    instrumental: snapshot.instrumental,
                    videoId: videoId
                )
                DiagnosticsLogger.vocalSeparation.info("Saved live separated stems to the cache")
            } catch {
                DiagnosticsLogger.vocalSeparation.error(
                    "Saving live separated stems failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
}

// MARK: - VocalLivePCMBuffer

/// The captured 44.1 kHz stereo audio, appended by the tap and read by the separator.
final class VocalLivePCMBuffer: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var left: [Float] = []
        var right: [Float] = []
        var audible = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Frames captured so far.
    var count: Int {
        self.state.withLock { $0.left.count }
    }

    /// Whether any captured sample is not zero.
    ///
    /// A tap without the system audio recording permission still runs but delivers only silence,
    /// so this tells a tap that carries no sound apart from a song that has not started yet.
    var hasAudibleSamples: Bool {
        self.state.withLock { $0.audible }
    }

    func append(left: [Float], right: [Float]) {
        guard !left.isEmpty else { return }
        let audible = left.contains { $0 != 0 } || right.contains { $0 != 0 }
        self.state.withLock { state in
            state.left.append(contentsOf: left)
            state.right.append(contentsOf: right)
            if audible {
                state.audible = true
            }
        }
    }

    /// Copies `range` out as `[left, right]`, zero-filling any part not captured yet.
    func copy(range: Range<Int>) -> [[Float]] {
        self.state.withLock { state in
            let length = range.count
            var left = [Float](repeating: 0, count: length)
            var right = [Float](repeating: 0, count: length)
            let lower = max(0, range.lowerBound)
            let upper = min(state.left.count, range.upperBound)
            guard lower < upper else { return [left, right] }
            let destination = (lower - range.lowerBound) ..< (upper - range.lowerBound)
            left.replaceSubrange(destination, with: state.left[lower ..< upper])
            right.replaceSubrange(destination, with: state.right[lower ..< upper])
            return [left, right]
        }
    }
}

// MARK: - VocalLiveCaptureGain

/// The scale applied to the tap's samples so they match the song's real level.
///
/// Live capture holds the WebView at the tiny inaudible volume from the start, so the tap's
/// samples arrive scaled by that level and are scaled back up by its inverse.
final class VocalLiveCaptureGain: @unchecked Sendable {
    private let value: OSAllocatedUnfairLock<Float>

    init(_ initial: Float) {
        self.value = OSAllocatedUnfairLock(initialState: initial)
    }

    var current: Float {
        self.value.withLock { $0 }
    }

    func set(_ newValue: Float) {
        self.value.withLock { $0 = newValue }
    }
}

// MARK: - VocalLiveCaptureSession

/// One live capture of the WebView's audio, streaming separated stems as it plays.
///
/// The WebKit helper process that renders the page's sound is captured with a Core Audio process
/// tap. The captured stereo audio is resampled to 44.1 kHz and separated in the same overlapping
/// 7.8 s segments as the downloaded-audio path, except the segments can only start once their audio
/// has been played. Finished ranges go straight into the track's `VocalStemStream`.
@MainActor
final class VocalLiveCaptureSession {
    let stream: VocalStemStream
    /// Song position (seconds) of capture frame 0.
    let originSeconds: Double

    private let gain: VocalLiveCaptureGain
    private let buffer: VocalLivePCMBuffer
    private let tap: AudioProcessTap
    private let videoId: String
    private let trackDurationSeconds: Double
    private let stemCache: VocalSeparationStemCache
    private let cacheWriter = VocalLiveStemCacheWriter()
    private var captureTask: Task<Void, Never>?
    private var separatorTask: Task<Void, Never>?
    private let logger = DiagnosticsLogger.vocalSeparation

    init(
        model: HTDemucsModel,
        originSeconds: Double,
        trackDurationSeconds: Double,
        videoId: String,
        totalSamples: Int,
        initialGain: Float,
        stemCache: VocalSeparationStemCache,
        progress: @escaping @Sendable (Double) -> Void
    ) throws {
        let inputs = CastAudioProcesses.current(includesWebKitHelpers: true)
        let webKitProcessIDs = inputs.audioProcesses.filter(\.isWebKitHelper).map(\.pid)
        guard !webKitProcessIDs.isEmpty else {
            throw VocalSeparationError.separationFailed("No WebKit audio process was found.")
        }

        // No muting: a muted tap stops delivering audio on this system, and the WebView's own
        // volume already makes the captured page silent to the listener once balance is on.
        let tap = try AudioProcessTap(processIDs: webKitProcessIDs, muteWhenTapped: false)
        let format = tap.format
        guard format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              Int(format.mChannelsPerFrame) >= 2
        else {
            throw VocalSeparationError.separationFailed("The audio tap format is not supported.")
        }

        let layout = tap.layout
        let stream = VocalStemStream(totalSamples: totalSamples)
        let buffer = VocalLivePCMBuffer()
        let gain = VocalLiveCaptureGain(initialGain)
        let inputRate = format.mSampleRate

        self.tap = tap
        self.stream = stream
        self.buffer = buffer
        self.originSeconds = originSeconds
        self.trackDurationSeconds = trackDurationSeconds
        self.videoId = videoId
        self.stemCache = stemCache
        self.gain = gain

        let audioStream = tap.start()
        self.captureTask = Task.detached(priority: .userInitiated) {
            var resampler = VocalLiveResampler(
                inputRate: inputRate,
                outputRate: Double(HTDemucsDSP.sampleRate)
            )
            for await audioBuffer in audioStream {
                if Task.isCancelled { break }
                let channels = Self.channels(from: audioBuffer, layout: layout)
                guard channels.count >= 2 else { continue }
                let scale = gain.current
                let left = channels[0].map { max(-1, min(1, $0 * scale)) }
                let right = channels[1].map { max(-1, min(1, $0 * scale)) }
                let output = resampler.process(left: left, right: right)
                buffer.append(left: output.left, right: output.right)
            }
        }
        let cacheWriter = self.cacheWriter
        let trackDurationSeconds = self.trackDurationSeconds
        let videoId = self.videoId
        let stemCache = self.stemCache
        self.separatorTask = Task.detached(priority: .userInitiated) {
            await Self.separate(
                model: model,
                buffer: buffer,
                stream: stream,
                progress: progress
            )
            // The whole track was separated: keep the stems for the next play.
            if !Task.isCancelled {
                cacheWriter.saveIfPossible(
                    stream: stream,
                    originSeconds: originSeconds,
                    trackDurationSeconds: trackDurationSeconds,
                    videoId: videoId,
                    cache: stemCache
                )
            }
        }
        self.logger.info(
            "Live vocal capture started at \\(originSeconds, format: .fixed(precision: 2)) s: \\(webKitProcessIDs.count) WebKit process(es), \\(Int(inputRate)) Hz"
        )
    }

    /// Sets the tap scale (1 / WebView element volume) after the WebView volume changes.
    func setGain(_ value: Float) {
        self.gain.set(value)
    }

    /// Frames the tap has captured so far, at the model's sample rate.
    var capturedFrames: Int {
        self.buffer.count
    }

    /// Whether the capture has carried any sound (a tap without audio recording permission
    /// delivers only silence).
    var hasAudibleAudio: Bool {
        self.buffer.hasAudibleSamples
    }

    /// Stops the tap and both tasks, keeping the finished stems when the capture covered the
    /// whole track from its start.
    func stop() {
        self.cacheWriter.saveIfPossible(
            stream: self.stream,
            originSeconds: self.originSeconds,
            trackDurationSeconds: self.trackDurationSeconds,
            videoId: self.videoId,
            cache: self.stemCache
        )
        self.captureTask?.cancel()
        self.captureTask = nil
        self.separatorTask?.cancel()
        self.separatorTask = nil
        self.tap.stop()
    }

    /// Reads stereo float samples out of one captured buffer.
    private nonisolated static func channels(
        from buffer: AudioTapBuffer,
        layout: AudioTapFormatLayout
    ) -> [[Float]] {
        let payload = buffer.payload
        let floats: [Float] = payload.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
        let frames = buffer.frameCount
        guard frames > 0 else { return [] }

        if layout.isInterleaved {
            let stride = max(1, layout.bytesPerFrame / max(1, layout.bytesPerSample))
            guard stride * frames <= floats.count else { return [] }
            var left = [Float](repeating: 0, count: frames)
            var right = [Float](repeating: 0, count: frames)
            for frame in 0 ..< frames {
                left[frame] = floats[frame * stride]
                right[frame] = floats[frame * stride + 1]
            }
            return [left, right]
        }

        let framesPerBuffer = frames * layout.bytesPerSample / MemoryLayout<Float>.size
        guard layout.bufferCount >= 2, framesPerBuffer * 2 <= floats.count else { return [] }
        return [
            Array(floats[0 ..< framesPerBuffer]),
            Array(floats[framesPerBuffer ..< 2 * framesPerBuffer]),
        ]
    }

    /// Separates the captured audio segment by segment, as the segments become available.
    private nonisolated static func separate(
        model: HTDemucsModel,
        buffer: VocalLivePCMBuffer,
        stream: VocalStemStream,
        progress: @escaping @Sendable (Double) -> Void
    ) async {
        let segment = HTDemucsDSP.segmentSamples
        let stride = segment * 3 / 4
        let total = stream.totalSamples
        let allocation = total + segment
        var weightedLeft = [Float](repeating: 0, count: allocation)
        var weightedRight = [Float](repeating: 0, count: allocation)
        var totalWeight = [Float](repeating: 0, count: allocation)
        let logger = DiagnosticsLogger.vocalSeparation
        var offset = 0

        while !Task.isCancelled, offset < total {
            let needed = offset + segment
            // The segment cannot start before the page has played all of it.
            var waitedTicks = 0
            while buffer.count < needed {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(20))
                waitedTicks += 1
                if waitedTicks > 30_000 { return }
            }
            let mix = buffer.copy(range: offset ..< needed)
            let vocals: [[Float]]
            do {
                vocals = try await HTDemucsDSP.vocals(ofSegment: mix, model: model)
            } catch {
                logger.error("Live separation segment failed: \\(error.localizedDescription, privacy: .public)")
                return
            }
            if Task.isCancelled { return }

            let end = min(offset + stride, total)
            let contributionEnd = min(offset + segment, allocation)
            for k in 0 ..< (contributionEnd - offset) {
                let weight = HTDemucsDSP.segmentWeights[k]
                weightedLeft[offset + k] += weight * vocals[0][k]
                weightedRight[offset + k] += weight * vocals[1][k]
                totalWeight[offset + k] += weight
            }

            let count = end - offset
            if count > 0 {
                var vocalLeft = [Float](repeating: 0, count: count)
                var vocalRight = [Float](repeating: 0, count: count)
                var musicLeft = [Float](repeating: 0, count: count)
                var musicRight = [Float](repeating: 0, count: count)
                for k in 0 ..< count {
                    let index = offset + k
                    let weight = totalWeight[index]
                    let vocalL = weight > 0 ? weightedLeft[index] / weight : 0
                    let vocalR = weight > 0 ? weightedRight[index] / weight : 0
                    vocalLeft[k] = vocalL
                    vocalRight[k] = vocalR
                    musicLeft[k] = mix[0][k] - vocalL
                    musicRight[k] = mix[1][k] - vocalR
                }
                stream.append(
                    range: offset ..< end,
                    vocals: [vocalLeft, vocalRight],
                    instrumental: [musicLeft, musicRight]
                )
                progress(Double(end) / Double(max(1, total)))
            }
            offset += stride
        }
    }
}
