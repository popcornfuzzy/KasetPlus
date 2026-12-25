import AVFoundation
import Foundation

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

/// The two stems of one track, filled in as separation delivers them and read by the audio thread.
///
/// The separation task appends finished sample ranges while the render thread plays from the
/// current position; the service moves the position to the WebView's clock.
final class VocalStemStream: @unchecked Sendable {
    let totalSamples: Int
    private let lock = NSLock()
    private var vocals: [[Float]]
    private var instrumental: [[Float]]
    private var available = 0
    private var position = 0
    private var playing = false
    private var vocalGain: Float = 1
    private var musicGain: Float = 1

    init(totalSamples: Int) {
        self.totalSamples = max(0, totalSamples)
        self.vocals = [[Float]](repeating: [Float](repeating: 0, count: self.totalSamples), count: 2)
        self.instrumental = [[Float]](repeating: [Float](repeating: 0, count: self.totalSamples), count: 2)
    }

    /// Samples separated so far, always a prefix of the track.
    var availableSamples: Int {
        self.lock.withLock { self.available }
    }

    /// Current playback sample.
    var currentSample: Int {
        self.lock.withLock { self.position }
    }

    /// Appends the stems for `range`, where each slice starts at the range's lower bound.
    func append(range: Range<Int>, vocals vocalSlice: [[Float]], instrumental musicSlice: [[Float]]) {
        self.lock.lock()
        defer { self.lock.unlock() }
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
        self.vocals[0].replaceSubrange(range.lowerBound ..< end, with: vocalSlice[0][0 ..< count])
        self.vocals[1].replaceSubrange(range.lowerBound ..< end, with: vocalSlice[1][0 ..< count])
        self.instrumental[0].replaceSubrange(range.lowerBound ..< end, with: musicSlice[0][0 ..< count])
        self.instrumental[1].replaceSubrange(range.lowerBound ..< end, with: musicSlice[1][0 ..< count])
        self.available = max(self.available, end)
    }

    func setPosition(sample: Int) {
        self.lock.withLock {
            self.position = max(0, min(sample, self.totalSamples))
        }
    }

    func setPlaying(_ value: Bool) {
        self.lock.withLock { self.playing = value }
    }

    func setGains(vocals: Float, music: Float) {
        self.lock.withLock {
            self.vocalGain = vocals
            self.musicGain = music
        }
    }

    /// Mixes the next frame block of both stems into the output. Runs on the audio thread: it never
    /// blocks on anything but the short state lock, and writes silence where no stem exists yet.
    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.playing else { return }
        let limit = min(self.available, self.totalSamples)
        guard self.position < limit else { return }
        let count = min(frames, limit - self.position)
        let vocalGain = self.vocalGain
        let musicGain = self.musicGain
        let start = self.position
        self.vocals[0].withUnsafeBufferPointer { vocal in
            self.instrumental[0].withUnsafeBufferPointer { music in
                for i in 0 ..< count {
                    left[i] = vocalGain * vocal[start + i] + musicGain * music[start + i]
                }
            }
        }
        self.vocals[1].withUnsafeBufferPointer { vocal in
            self.instrumental[1].withUnsafeBufferPointer { music in
                for i in 0 ..< count {
                    right[i] = vocalGain * vocal[start + i] + musicGain * music[start + i]
                }
            }
        }
        self.position = start + count
    }
}

/// Plays a track's two stems as one mix through `AVAudioEngine`.
///
/// While vocal balance is on, the WebView keeps playing (muted) so its clock stays the authority for
/// position, lyrics, seeking and the queue; this engine only replaces the sound, kept on the
/// WebView's position by ``VocalSeparationService``.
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
