import CoreAudio
import Foundation
import os

// MARK: - VocalLiveResampler

/// Converts the tap's audio (often 48 kHz) to the model's 44.1 kHz one chunk at a time.
///
/// The tap delivers short buffers back to back, so the fractional read position and the last
/// sample carry over from one buffer to the next; the output has no seams at buffer edges.
struct VocalLiveResampler {
    private let step: Double
    private let passthrough: Bool
    private var position: Double = 0
    private var previousLeft: Float = 0
    private var previousRight: Float = 0
    private var hasPrevious = false

    init(inputRate: Double, outputRate: Double) {
        self.passthrough = abs(inputRate - outputRate) < 0.5
        self.step = inputRate / max(1, outputRate)
    }

    /// Resamples `left` and `right` (the same length) and returns the new output frames.
    mutating func process(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
        let count = min(left.count, right.count)
        guard count > 0 else { return ([], []) }
        if self.passthrough {
            return (Array(left[0 ..< count]), Array(right[0 ..< count]))
        }

        var outLeft = [Float]()
        var outRight = [Float]()
        outLeft.reserveCapacity(Int(Double(count) / self.step) + 2)
        outRight.reserveCapacity(Int(Double(count) / self.step) + 2)

        while self.position < Double(count - 1) {
            let index = Int(self.position.rounded(.down))
            let fraction = Float(self.position - Double(index))
            let aLeft: Float
            let aRight: Float
            if index < 0 {
                aLeft = self.hasPrevious ? self.previousLeft : left[0]
                aRight = self.hasPrevious ? self.previousRight : right[0]
            } else {
                aLeft = left[index]
                aRight = right[index]
            }
            let bLeft = left[index + 1]
            let bRight = right[index + 1]
            outLeft.append(aLeft + (bLeft - aLeft) * fraction)
            outRight.append(aRight + (bRight - aRight) * fraction)
            self.position += self.step
        }

        self.position -= Double(count)
        self.previousLeft = left[count - 1]
        self.previousRight = right[count - 1]
        self.hasPrevious = true
        return (outLeft, outRight)
    }
}

// MARK: - VocalLivePCMBuffer

/// The captured 44.1 kHz stereo audio, appended by the tap and read by the separator.
final class VocalLivePCMBuffer: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var left: [Float] = []
        var right: [Float] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Frames captured so far.
    var count: Int {
        self.state.withLock { $0.left.count }
    }

    func append(left: [Float], right: [Float]) {
        guard !left.isEmpty else { return }
        self.state.withLock { state in
            state.left.append(contentsOf: left)
            state.right.append(contentsOf: right)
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
/// While the WebView plays audibly the tap carries the song at the app volume; once vocal
/// balance turns on, the WebView is held at the tiny inaudible volume and the same audio arrives
/// scaled by that level, so the tap's samples are scaled back up.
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
    private let tap: AudioProcessTap
    private var captureTask: Task<Void, Never>?
    private var separatorTask: Task<Void, Never>?
    private let logger = DiagnosticsLogger.vocalSeparation

    init(
        model: HTDemucsModel,
        originSeconds: Double,
        totalSamples: Int,
        initialGain: Float,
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
        self.originSeconds = originSeconds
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
        self.separatorTask = Task.detached(priority: .userInitiated) {
            await Self.separate(
                model: model,
                buffer: buffer,
                stream: stream,
                progress: progress
            )
        }
        self.logger.info(
            "Live vocal capture started at \\(originSeconds, format: .fixed(precision: 2)) s: \\(webKitProcessIDs.count) WebKit process(es), \\(Int(inputRate)) Hz"
        )
    }

    /// Sets the tap scale (1 / WebView element volume) after the WebView volume changes.
    func setGain(_ value: Float) {
        self.gain.set(value)
    }

    /// Stops the tap and both tasks.
    func stop() {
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
