import AVFoundation
import Foundation
import os

/// Maps the vocal balance slider to the two stem gains.
///
/// The slider runs from 0 (music only) through 0.5 (the original mix: both stems at full level) to
/// 1 (vocals only). Around the centre one stem fades while the other stays: the sum at 0.5 is
/// exactly the original song, because the instrumental is the song less the vocals stem.
enum VocalBalanceGains {
    /// Slider value that plays the song unchanged.
    static let original = 0.5

    static func gains(for balance: Double) -> (vocals: Float, music: Float) {
        let value = max(0, min(1, balance))
        if value <= 0.5 {
            return (Float(value * 2), 1)
        }
        return (1, Float((1 - value) * 2))
    }
}

/// Turns the WebView's playback time into a smooth position for the stems.
///
/// The hidden WebView reports `currentTime` about ten times a second, so the last report is up to
/// one poll interval behind the song. Extrapolating from the last report removes that jitter;
/// using the raw report made a late update look like drift and re-seeked the stems, which was
/// heard as a skip.
struct VocalPlaybackClock {
    private var reportedMs = 0
    private var reportedAt: ContinuousClock.Instant?
    private var playing = false

    /// Takes the latest report and returns the song position in seconds at `now`.
    mutating func update(timeMs: Int, isPlaying: Bool, at now: ContinuousClock.Instant) -> Double {
        if self.reportedAt == nil || timeMs != self.reportedMs {
            self.reportedMs = timeMs
            self.reportedAt = now
        }
        if isPlaying != self.playing {
            self.playing = isPlaying
            self.reportedAt = now
        }
        return self.position(at: now)
    }

    /// The song position in seconds at `now`.
    func position(at now: ContinuousClock.Instant) -> Double {
        let base = Double(self.reportedMs) / 1000
        guard self.playing, let reportedAt = self.reportedAt else { return base }
        let duration = now - reportedAt
        let elapsed = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) * 1e-18
        // No cap: WebKit can stop the player's timers while the window is not in front, and the
        // song still runs in real time, so the clock must keep going with it.
        return base + max(0, elapsed)
    }
}

/// The two stems of one track, filled in as separation delivers them and read by the audio thread.
///
/// The separation task appends finished sample ranges while the render thread plays from the
/// current position; the service moves the position to the WebView's clock.
final class VocalStemStream: @unchecked Sendable {
    let totalSamples: Int

    private struct State: @unchecked Sendable {
        var vocals: [[Float]]
        var instrumental: [[Float]]
        var available = 0
        var position = 0
        var playing = false
        var vocalGain: Float = 1
        var musicGain: Float = 1
    }

    /// An unfair lock rather than `NSLock`: the audio thread waits on it while the separation task
    /// copies a range in, and an unfair lock hands the audio thread priority while it waits.
    private let state: OSAllocatedUnfairLock<State>

    init(totalSamples: Int) {
        self.totalSamples = max(0, totalSamples)
        self.state = OSAllocatedUnfairLock(initialState: State(
            vocals: [[Float]](repeating: [Float](repeating: 0, count: self.totalSamples), count: 2),
            instrumental: [[Float]](repeating: [Float](repeating: 0, count: self.totalSamples), count: 2)
        ))
    }

    /// Creates a stream whose whole track is already separated (cached stems read from disk).
    init(stems vocals: [[Float]], instrumental: [[Float]]) {
        let length = min(vocals[0].count, vocals[1].count, instrumental[0].count, instrumental[1].count)
        self.totalSamples = max(0, length)
        self.state = OSAllocatedUnfairLock(initialState: State(
            vocals: vocals,
            instrumental: instrumental,
            available: self.totalSamples
        ))
    }

    /// Samples separated so far, always a prefix of the track.
    var availableSamples: Int {
        self.state.withLock { $0.available }
    }

    /// Copies the first `count` samples of both stems (at most the finished prefix), for saving
    /// the stems to the track's cache.
    ///
    /// The copy runs in short chunks under the state lock: the audio thread takes that same lock
    /// for every rendered buffer, so one lock over a whole song's copy would cause a dropout.
    /// Only the finished prefix is read, and finished samples never change again.
    func snapshot(count: Int) -> (vocals: [[Float]], instrumental: [[Float]])? {
        let limit = min(count, self.availableSamples, self.totalSamples)
        guard limit > 0 else { return nil }
        var vocals = [[Float]](repeating: [], count: 2)
        var instrumental = [[Float]](repeating: [], count: 2)
        for channel in 0 ..< 2 {
            vocals[channel].reserveCapacity(limit)
            instrumental[channel].reserveCapacity(limit)
        }
        let chunk = 16_384
        var offset = 0
        while offset < limit {
            let size = min(chunk, limit - offset)
            let range = offset ..< (offset + size)
            let part = self.state.withLock { state -> (vocals: [[Float]], instrumental: [[Float]])? in
                guard range.upperBound <= state.available else { return nil }
                return (
                    vocals: [Array(state.vocals[0][range]), Array(state.vocals[1][range])],
                    instrumental: [
                        Array(state.instrumental[0][range]),
                        Array(state.instrumental[1][range]),
                    ]
                )
            }
            guard let part else { return nil }
            for channel in 0 ..< 2 {
                vocals[channel] += part.vocals[channel]
                instrumental[channel] += part.instrumental[channel]
            }
            offset += size
        }
        return (vocals, instrumental)
    }

    /// Current playback sample.
    var currentSample: Int {
        self.state.withLock { $0.position }
    }

    /// Appends the stems for `range`, where each slice starts at the range's lower bound.
    func append(range: Range<Int>, vocals vocalSlice: [[Float]], instrumental musicSlice: [[Float]]) {
        guard vocalSlice.count == 2, musicSlice.count == 2, range.lowerBound >= 0,
              range.lowerBound < self.totalSamples
        else { return }
        let count = min(
            range.count,
            vocalSlice[0].count,
            vocalSlice[1].count,
            musicSlice[0].count,
            musicSlice[1].count,
            self.totalSamples - range.lowerBound
        )
        guard count > 0 else { return }
        let end = range.lowerBound + count
        let target = range.lowerBound ..< end
        self.state.withLock { state in
            state.vocals[0].replaceSubrange(target, with: vocalSlice[0][0 ..< count])
            state.vocals[1].replaceSubrange(target, with: vocalSlice[1][0 ..< count])
            state.instrumental[0].replaceSubrange(target, with: musicSlice[0][0 ..< count])
            state.instrumental[1].replaceSubrange(target, with: musicSlice[1][0 ..< count])
            state.available = max(state.available, end)
        }
    }

    func setPosition(sample: Int) {
        self.state.withLock { state in
            state.position = max(0, min(sample, self.totalSamples))
        }
    }

    func setPlaying(_ value: Bool) {
        self.state.withLock { $0.playing = value }
    }

    func setGains(vocals: Float, music: Float) {
        self.state.withLock { state in
            state.vocalGain = vocals
            state.musicGain = music
        }
    }

    /// Mixes the next frame block of both stems into the output. Runs on the audio thread: it never
    /// blocks on anything but the short state lock, and writes silence where no stem exists yet.
    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        // The lock's body is @Sendable; pointers are passed through their address value.
        let leftAddress = Int(bitPattern: left)
        let rightAddress = Int(bitPattern: right)
        self.state.withLock { state in
            guard state.playing else { return }
            let limit = min(state.available, self.totalSamples)
            guard state.position < limit else { return }
            let count = min(frames, limit - state.position)
            let vocalGain = state.vocalGain
            let musicGain = state.musicGain
            let start = state.position
            guard let left = UnsafeMutablePointer<Float>(bitPattern: leftAddress),
                  let right = UnsafeMutablePointer<Float>(bitPattern: rightAddress)
            else { return }
            for i in 0 ..< count {
                left[i] = vocalGain * state.vocals[0][start + i] + musicGain * state.instrumental[0][start + i]
                right[i] = vocalGain * state.vocals[1][start + i] + musicGain * state.instrumental[1][start + i]
            }
            state.position = start + count
        }
    }
}

/// Plays a track's two stems as one mix through `AVAudioEngine`.
///
/// While vocal balance is on, the WebView keeps playing at a tiny inaudible volume so its clock
/// stays the authority for position, lyrics, seeking and the queue; this engine only replaces the
/// sound, kept on the WebView's position by ``VocalSeparationService``.
@MainActor
final class VocalSeparationPlayback {
    static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(HTDemucsDSP.sampleRate),
        channels: 2,
        interleaved: false
    )!

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var stream: VocalStemStream?
    private(set) var isPlaying = false
    private(set) var balance: Double = VocalBalanceGains.original

    /// Length of the loaded stems in seconds.
    var duration: Double {
        guard let stream else { return 0 }
        return Double(stream.totalSamples) / Self.format.sampleRate
    }

    /// Where the engine is in the track: the sample position the render thread has reached.
    var currentTime: Double {
        guard let stream else { return 0 }
        return Double(stream.currentSample) / Self.format.sampleRate
    }

    /// Creates the render block outside the main actor: Core Audio calls it on its real-time
    /// thread, and a main-actor isolated block traps on the Swift 6 executor check.
    nonisolated static func makeRenderBlock(for stream: VocalStemStream) -> AVAudioSourceNodeRenderBlock {
        { @Sendable _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            stream.render(left: left, right: right, frames: Int(frameCount))
            return noErr
        }
    }

    /// Connects a track's stem stream for playback.
    func load(stream: VocalStemStream) {
        self.stop()
        self.stream = stream
        let node = AVAudioSourceNode(format: Self.format, renderBlock: Self.makeRenderBlock(for: stream))
        self.engine.attach(node)
        self.engine.connect(node, to: self.engine.mainMixerNode, format: Self.format)
        self.sourceNode = node
        self.applyBalance()
    }

    /// Starts (or restarts) both stems at `seconds` in the track.
    func play(from seconds: Double) throws {
        guard let stream = self.stream else {
            throw VocalSeparationError.separationFailed("No separated stems are loaded.")
        }
        let sample = Int((max(0, min(seconds, self.duration)) * Self.format.sampleRate).rounded())
        stream.setPosition(sample: sample)
        if !self.engine.isRunning {
            do {
                self.engine.prepare()
                try self.engine.start()
            } catch {
                throw VocalSeparationError.separationFailed(error.localizedDescription)
            }
        }
        stream.setPlaying(true)
        self.isPlaying = true
    }

    /// Holds the mix where it is.
    func pause() {
        self.stream?.setPlaying(false)
        self.isPlaying = false
    }

    /// Sets the vocal/music balance: 0 is music only, 0.5 the original mix, 1 vocals only.
    func setBalance(_ value: Double) {
        self.balance = max(0, min(1, value))
        self.applyBalance()
    }

    /// Sets the output level, following the app's own volume.
    func setVolume(_ value: Double) {
        self.engine.mainMixerNode.outputVolume = Float(max(0, min(1, value)))
    }

    /// Stops playback and releases the stems.
    func stop() {
        self.stream?.setPlaying(false)
        if let sourceNode = self.sourceNode {
            self.engine.disconnectNodeOutput(sourceNode)
            self.engine.detach(sourceNode)
            self.sourceNode = nil
        }
        if self.engine.isRunning {
            self.engine.stop()
        }
        self.isPlaying = false
        self.stream = nil
    }

    private func applyBalance() {
        let gains = VocalBalanceGains.gains(for: self.balance)
        self.stream?.setGains(vocals: gains.vocals, music: gains.music)
    }
}
