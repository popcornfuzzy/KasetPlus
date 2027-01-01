import AVFoundation
import Foundation
import Testing
@testable import Kaset

@Suite("Vocal separation")
struct VocalSeparationTests {
    // MARK: - Live capture

    @Test("Live resampler turns 48 kHz chunks into 44.1 kHz without gaps at the edges")
    func liveResampler() {
        var resampler = VocalLiveResampler(inputRate: 48_000, outputRate: 44_100)
        var left = [Float]()
        var right = [Float]()
        let chunk = 512
        var remaining = 48_000
        while remaining > 0 {
            let count = min(chunk, remaining)
            let inputLeft = [Float](repeating: 0.5, count: count)
            let inputRight = [Float](repeating: -0.25, count: count)
            let output = resampler.process(left: inputLeft, right: inputRight)
            left += output.left
            right += output.right
            remaining -= count
        }
        // The band-limited resampler holds back half a kernel of input samples (about 29
        // output frames here) so the last taps have input to work with.
        let expected = 44_100 - VocalLiveResampler.halfTaps * 44_100 / 48_000
        #expect(abs(left.count - expected) <= 2)
        #expect(right.count == left.count)
        #expect(left.allSatisfy { abs($0 - 0.5) < 0.001 })
        #expect(right.allSatisfy { abs($0 + 0.25) < 0.001 })
    }

    @Test("Live resampler keeps mid-range tones and filters out content above the output Nyquist")
    func liveResamplerBandLimit() {
        func resample(_ input: [Float]) -> [Float] {
            var resampler = VocalLiveResampler(inputRate: 48_000, outputRate: 44_100)
            var output = [Float]()
            var offset = 0
            while offset < input.count {
                let count = min(512, input.count - offset)
                let chunk = Array(input[offset ..< offset + count])
                output += resampler.process(left: chunk, right: chunk).left
                offset += count
            }
            return output
        }
        func amplitude(of signal: [Float], at frequency: Double, sampleRate: Double) -> Double {
            let start = 500
            let end = signal.count - 500
            var real = 0.0
            var imaginary = 0.0
            for i in start ..< end {
                let phase = 2 * Double.pi * frequency * Double(i) / sampleRate
                real += Double(signal[i]) * cos(phase)
                imaginary += Double(signal[i]) * sin(phase)
            }
            return 2 * (real * real + imaginary * imaginary).squareRoot() / Double(end - start)
        }

        let frames = 48_000
        func tone(_ frequency: Double) -> [Float] {
            (0 ..< frames).map { i in
                Float(0.5 * sin(2 * .pi * frequency * Double(i) / 48_000))
            }
        }

        // A 1 kHz tone passes at its original level.
        let passband = resample(tone(1_000))
        #expect(abs(amplitude(of: passband, at: 1_000, sampleRate: 44_100) - 0.5) < 0.01)

        // 23.5 kHz is under the 24 kHz input Nyquist frequency but above the 22.05 kHz output
        // one: linear interpolation folds it back to 20.6 kHz; the band-limited filter removes it.
        let stopband = resample(tone(23_500))
        let alias = amplitude(of: stopband, at: 20_600, sampleRate: 44_100)
        #expect(alias < 0.02)
    }

    @Test("Live resampler is a straight copy when the tap already runs at 44.1 kHz")
    func liveResamplerPassthrough() {
        var resampler = VocalLiveResampler(inputRate: 44_100, outputRate: 44_100)
        let output = resampler.process(left: [1, 2, 3], right: [4, 5, 6])
        #expect(output.left == [1, 2, 3])
        #expect(output.right == [4, 5, 6])
    }

    @Test("Live PCM buffer appends chunks and copies a range with zero fill past the end")
    func livePCMBuffer() {
        let buffer = VocalLivePCMBuffer()
        buffer.append(left: [1, 2, 3], right: [10, 20, 30])
        buffer.append(left: [4, 5], right: [40, 50])
        #expect(buffer.count == 5)
        let whole = buffer.copy(range: 1 ..< 5)
        #expect(whole[0] == [2, 3, 4, 5])
        #expect(whole[1] == [20, 30, 40, 50])
        let padded = buffer.copy(range: 4 ..< 7)
        #expect(padded[0] == [5, 0, 0])
        #expect(padded[1] == [50, 0, 0])
    }

    @Test("Live fill gives up on a silent tap, a stalled tap and a page that never fills in time")
    func liveFillFailure() {
        func failure(
            elapsed: Double = 1,
            captured: Double = 0,
            signal: Bool = true,
            stalled: Double = 0,
            playing: Bool = true
        ) -> VocalSeparationService.LiveFillFailure? {
            VocalSeparationService.liveFillFailure(
                elapsedSeconds: elapsed,
                capturedSeconds: captured,
                hasSignal: signal,
                stalledSeconds: stalled,
                isPlaying: playing
            )
        }
        // A healthy fill is still waiting for its first segment.
        #expect(failure() == nil)
        #expect(failure(elapsed: 5, captured: 5) == nil)
        // The tap delivers only digital silence: the page's sound never reached it.
        #expect(failure(captured: 3.5, signal: false) == .silentCapture)
        // The tap stopped delivering audio while the page played.
        #expect(failure(stalled: 3) == .stalledCapture)
        // A paused page captures nothing and is not a broken tap until the deadline.
        #expect(failure(captured: 10, signal: false, stalled: 10, playing: false) == nil)
        // No usable stems before the deadline.
        #expect(failure(elapsed: 30.5, captured: 30) == .timedOut)
        #expect(failure(elapsed: 31, playing: false) == .timedOut)
    }

    @Test("Live seek detection ignores a repeated page position")
    func liveSeekDetection() {
        // A fresh report near the extrapolated clock is not a seek.
        #expect(!VocalSeparationService.isLiveSeek(rawMs: 70_100, previousRawMs: 70_000, expectedSeconds: 70.0))
        // A fresh report far from the clock is a seek.
        #expect(VocalSeparationService.isLiveSeek(rawMs: 20_000, previousRawMs: 70_000, expectedSeconds: 70.0))
        // The same position repeated is not new: a stopped poll must not look like a seek.
        #expect(!VocalSeparationService.isLiveSeek(rawMs: 70_000, previousRawMs: 70_000, expectedSeconds: 90.0))
        #expect(!VocalSeparationService.isLiveSeek(rawMs: 70_000, previousRawMs: nil, expectedSeconds: 90.0))
    }

    @Test("Live PCM buffer tells silence from sound")
    func livePCMBufferAudible() {
        let buffer = VocalLivePCMBuffer()
        buffer.append(left: [0, 0], right: [0, 0])
        #expect(!buffer.hasAudibleSamples)
        buffer.append(left: [0, 0.01], right: [0, 0])
        #expect(buffer.hasAudibleSamples)
    }

    @Test("Live hold offset freezes the clock at the stop position until the delay is reached")
    func liveHoldOffset() {
        let delay = Int(VocalSeparationService.liveDelaySeconds * 1000)
        #expect(VocalSeparationService.liveHoldOffsetMs(rawMs: 10_000, originMs: 10_000, delayMs: delay) == 0)
        #expect(VocalSeparationService.liveHoldOffsetMs(rawMs: 16_000, originMs: 10_000, delayMs: delay) == 6_000)
        #expect(VocalSeparationService.liveHoldOffsetMs(rawMs: 22_000, originMs: 10_000, delayMs: delay) == 12_000)
        #expect(VocalSeparationService.liveHoldOffsetMs(rawMs: 30_000, originMs: 10_000, delayMs: delay) == 12_000)
        #expect(VocalSeparationService.liveHoldOffsetMs(rawMs: 4_000, originMs: 10_000, delayMs: delay) == 0)
    }

    // MARK: - Balance

    @Test("Balance keeps one stem at full level on each side of the original mix")
    func balanceGains() {
        let musicOnly = VocalBalanceGains.gains(for: 0)
        #expect(musicOnly.vocals == 0)
        #expect(musicOnly.music == 1)

        let original = VocalBalanceGains.gains(for: 0.5)
        #expect(original.vocals == 1)
        #expect(original.music == 1)

        let vocalsOnly = VocalBalanceGains.gains(for: 1)
        #expect(vocalsOnly.vocals == 1)
        #expect(vocalsOnly.music == 0)

        let quarter = VocalBalanceGains.gains(for: 0.25)
        #expect(abs(quarter.vocals - 0.5) < 0.001)
        #expect(quarter.music == 1)

        let threeQuarters = VocalBalanceGains.gains(for: 0.75)
        #expect(threeQuarters.vocals == 1)
        #expect(abs(threeQuarters.music - 0.5) < 0.001)

        #expect(VocalBalanceGains.gains(for: -1).vocals == 0)
        #expect(VocalBalanceGains.gains(for: 2).music == 0)
    }

    @Test("Playback clock extrapolates between reports and holds while paused")
    func playbackClockSmoothsReports() {
        let start = ContinuousClock.now
        var clock = VocalPlaybackClock()

        #expect(clock.update(timeMs: 1000, isPlaying: true, at: start) == 1.0)
        #expect(abs(clock.position(at: start + .milliseconds(100)) - 1.1) < 0.001)
        #expect(abs(clock.position(at: start + .milliseconds(250)) - 1.25) < 0.001)
        // A new report anchors at the moment it arrives.
        let second = start + .milliseconds(300)
        #expect(abs(clock.update(timeMs: 1300, isPlaying: true, at: second) - 1.3) < 0.001)

        // Paused, the clock holds the reported position.
        #expect(clock.update(timeMs: 2000, isPlaying: false, at: second) == 2.0)
        #expect(clock.position(at: second + .seconds(3)) == 2.0)
        // A seek while paused moves at once.
        #expect(clock.update(timeMs: 5000, isPlaying: false, at: second + .seconds(3)) == 5.0)
        #expect(clock.position(at: second + .seconds(4)) == 5.0)
        // Resuming continues from the reported position, not from the pause time.
        let resumed = second + .seconds(10)
        #expect(clock.update(timeMs: 5000, isPlaying: true, at: resumed) == 5.0)
        #expect(abs(clock.position(at: resumed + .milliseconds(500)) - 5.5) < 0.001)
        // A stopped poll (WebKit timers pause while the window is not in front) does not stop the
        // clock: the song runs in real time, so the clock keeps going.
        #expect(abs(clock.position(at: resumed + .seconds(60)) - 65.0) < 0.001)

        // A new report after a gap moves the clock to where the player really is.
        #expect(abs(clock.update(timeMs: 1000, isPlaying: true, at: resumed + .seconds(60)) - 1.0) < 0.001)
    }

    @Test("Stem stream renders appended ranges with the balance gains and holds while paused")
    func stemStreamRender() {
        let stream = VocalStemStream(totalSamples: 6)
        stream.append(
            range: 0 ..< 3,
            vocals: [[1, 2, 3], [4, 5, 6]],
            instrumental: [[10, 20, 30], [40, 50, 60]]
        )
        #expect(stream.availableSamples == 3)

        stream.setGains(vocals: 1, music: 1)
        stream.setPosition(sample: 0)
        stream.setPlaying(true)
        var left = [Float](repeating: -1, count: 5)
        var right = [Float](repeating: -1, count: 5)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                stream.render(left: l.baseAddress!, right: r.baseAddress!, frames: 5)
            }
        }
        #expect(left == [11, 22, 33, 0, 0])
        #expect(right == [44, 55, 66, 0, 0])
        #expect(stream.currentSample == 3)

        stream.setPlaying(false)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                stream.render(left: l.baseAddress!, right: r.baseAddress!, frames: 5)
            }
        }
        #expect(left == [0, 0, 0, 0, 0])
        #expect(stream.currentSample == 3)

        // More of the track arrives; rendering continues where it stopped with the new gains.
        stream.append(range: 3 ..< 6, vocals: [[7, 8, 9], [8, 9, 10]], instrumental: [[70, 80, 90], [80, 90, 100]])
        #expect(stream.availableSamples == 6)
        stream.setGains(vocals: 0, music: 1)
        stream.setPosition(sample: 4)
        stream.setPlaying(true)
        var tailLeft = [Float](repeating: 0, count: 1)
        var tailRight = [Float](repeating: 0, count: 1)
        tailLeft.withUnsafeMutableBufferPointer { l in
            tailRight.withUnsafeMutableBufferPointer { r in
                stream.render(left: l.baseAddress!, right: r.baseAddress!, frames: 1)
            }
        }
        #expect(tailLeft == [80])
        #expect(tailRight == [90])
        #expect(stream.currentSample == 5)
    }

    @Test("Source node render block runs off the main actor")
    func renderBlockOffMainThread() async throws {
        final class Box: @unchecked Sendable {
            let block: AVAudioSourceNodeRenderBlock
            let buffer: AVAudioPCMBuffer

            init(block: @escaping AVAudioSourceNodeRenderBlock, buffer: AVAudioPCMBuffer) {
                self.block = block
                self.buffer = buffer
            }
        }
        let stream = VocalStemStream(totalSamples: 4)
        stream.append(
            range: 0 ..< 4,
            vocals: [[1, 2, 3, 4], [1, 2, 3, 4]],
            instrumental: [[10, 20, 30, 40], [10, 20, 30, 40]]
        )
        stream.setPosition(sample: 0)
        stream.setPlaying(true)
        let block = VocalSeparationPlayback.makeRenderBlock(for: stream)
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(HTDemucsDSP.sampleRate),
            channels: 2,
            interleaved: false
        ))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let box = Box(block: block, buffer: buffer)
        // Core Audio calls the block on its own real-time thread, never the main actor.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var isSilence = ObjCBool(false)
                var timestamp = AudioTimeStamp()
                let status = box.block(&isSilence, &timestamp, 4, box.buffer.mutableAudioBufferList)
                #expect(status == noErr)
                continuation.resume()
            }
        }
        let channels = try #require(buffer.floatChannelData)
        #expect(channels[0][0] == 11)
        #expect(channels[1][3] == 44)
        #expect(stream.currentSample == 4)
    }

    @Test("Stem stream snapshot copies only the finished prefix")
    func stemStreamSnapshot() throws {
        let stream = VocalStemStream(totalSamples: 8)
        #expect(stream.snapshot(count: 4) == nil)
        stream.append(
            range: 0 ..< 3,
            vocals: [[1, 2, 3], [4, 5, 6]],
            instrumental: [[10, 20, 30], [40, 50, 60]]
        )
        let full = try #require(stream.snapshot(count: 5))
        #expect(full.vocals[0] == [1, 2, 3])
        #expect(full.vocals[1] == [4, 5, 6])
        #expect(full.instrumental[0] == [10, 20, 30])
        #expect(full.instrumental[1] == [40, 50, 60])
        let shorter = try #require(stream.snapshot(count: 2))
        #expect(shorter.vocals[0] == [1, 2])
        #expect(shorter.instrumental[1] == [40, 50])
    }

    @Test("Stem stream built from cached stems is available from the start")
    func stemStreamPreloaded() {
        let stream = VocalStemStream(stems: [[1, 2], [3, 4]], instrumental: [[10, 20], [30, 40]])
        #expect(stream.totalSamples == 2)
        #expect(stream.availableSamples == 2)
        stream.setPosition(sample: 0)
        stream.setPlaying(true)
        var left = [Float](repeating: 0, count: 2)
        var right = [Float](repeating: 0, count: 2)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                stream.render(left: l.baseAddress!, right: r.baseAddress!, frames: 2)
            }
        }
        #expect(left == [11, 22])
        #expect(right == [33, 44])
        #expect(stream.currentSample == 2)
    }

    // MARK: - Model store

    @Test("Model files are pinned to one revision and the weights to a checksum")
    func modelFileSpec() throws {
        let files = VocalSeparationModelStore.files
        #expect(files.count == 3)
        for file in files {
            let remote = try #require(VocalSeparationModelStore.remoteURL(for: file))
            #expect(remote.absoluteString.contains(VocalSeparationModelStore.revision))
            #expect(remote.absoluteString.hasSuffix("/\(VocalSeparationModelStore.packageDirectoryName)/\(file.path)"))
        }
        #expect(files.contains { $0.sha256 != nil })
        #expect(VocalSeparationModelStore.totalBytes > 195 * 1_048_576)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-model-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VocalSeparationModelStore(directory: directory)
        #expect(!store.isInstalled())
    }

    @Test("Model store keeps one folder per model version and deletes older ones")
    func outdatedModelsAreRemoved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-models-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileManager = FileManager.default
        let store = VocalSeparationModelStore(directory: directory)

        // The model lives in a folder named after its spec, so a changed model is never mistaken for
        // an installed one.
        #expect(store.packageURL.path.contains(VocalSeparationModelStore.versionName))
        #expect(VocalSeparationModelStore.versionName.hasPrefix(VocalSeparationModelStore.revision))

        #expect(!store.isInstalled())
        for file in VocalSeparationModelStore.files {
            let url = store.packageURL.appendingPathComponent(file.path)
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        #expect(store.isInstalled())

        // Another model version's folder is deleted; the current model stays.
        let oldModel = directory.appendingPathComponent("old-revision/model.bin")
        try fileManager.createDirectory(at: oldModel.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: oldModel)
        store.removeOutdated()
        #expect(!fileManager.fileExists(atPath: oldModel.deletingLastPathComponent().path))
        #expect(store.isInstalled())

        // An unversioned install whose weights do not match the pinned checksum is stale and goes
        // too, so the new model downloads again.
        try fileManager.removeItem(at: store.versionDirectory)
        let legacyPackage = directory.appendingPathComponent(VocalSeparationModelStore.packageDirectoryName)
        let legacyWeights = legacyPackage
            .appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        try fileManager.createDirectory(at: legacyWeights.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not the pinned weights".utf8).write(to: legacyWeights)
        store.removeOutdated()
        #expect(!fileManager.fileExists(atPath: legacyPackage.path))
        #expect(!store.isInstalled())
    }

    @Test("Model download deletes a damaged file on disk and keeps a good one")
    func damagedModelFileIsRemoved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-file-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = VocalSeparationModelStore(directory: directory)

        // A file with a pinned checksum is kept only when its content matches.
        let good = directory.appendingPathComponent("weights.bin")
        try Data("weights".utf8).write(to: good)
        let spec = VocalSeparationModelFile(
            path: "weights.bin",
            byteCount: 7,
            sha256: try VocalSeparationModelStore.sha256(of: good)
        )
        #expect(store.keepExistingFile(spec, at: good))
        #expect(fileManager.fileExists(atPath: good.path))

        // A damaged file is deleted, so the download fetches it again.
        try Data("damaged".utf8).write(to: good)
        #expect(!store.keepExistingFile(spec, at: good))
        #expect(!fileManager.fileExists(atPath: good.path))

        // A missing file is not kept.
        #expect(!store.keepExistingFile(spec, at: good))

        // A file without a pinned checksum is kept as it is.
        let manifest = directory.appendingPathComponent("Manifest.json")
        try Data("{}".utf8).write(to: manifest)
        let unpinned = VocalSeparationModelFile(path: "Manifest.json", byteCount: 2, sha256: nil)
        #expect(store.keepExistingFile(unpinned, at: manifest))
    }

    @Test("Paused download progress counts the bytes kept as resume data, and only finished files without them")
    func pausedDownloadProgress() {
        let total = Double(VocalSeparationModelStore.totalBytes)
        let completed: Int64 = 539_000
        let written: Int64 = 10_000_000
        let fileBytes: Int64 = 209_160_960
        let withData = VocalSeparationModelStore.pausedProgress(
            completedBytes: completed,
            writtenBytes: written,
            fileByteCount: fileBytes,
            resumeData: Data([1, 2, 3])
        )
        #expect(abs(withData - (Double(completed) + Double(written)) / total) < 0.0001)
        let withoutData = VocalSeparationModelStore.pausedProgress(
            completedBytes: completed,
            writtenBytes: written,
            fileByteCount: fileBytes,
            resumeData: nil
        )
        #expect(abs(withoutData - Double(completed) / total) < 0.0001)
        #expect(withData > withoutData)
    }

    @Test("Download control sends Pause to the running download and stops after it is cleared")
    func downloadControlPause() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() {
                self.lock.lock()
                self.count += 1
                self.lock.unlock()
            }

            var value: Int {
                self.lock.lock()
                defer { self.lock.unlock() }
                return self.count
            }
        }
        let control = VocalSeparationDownloadControl()
        let counter = Counter()
        control.pause()
        #expect(counter.value == 0)
        control.setPauseHandler { counter.increment() }
        control.pause()
        #expect(counter.value == 1)
        control.setPauseHandler(nil)
        control.pause()
        #expect(counter.value == 1)
    }

    // MARK: - Audio source

    @Test("Player response parser picks the highest-bitrate plain audio/mp4 format")
    func audioFormatParser() {
        let response: [String: Any] = [
            "streamingData": [
                "adaptiveFormats": [
                    ["itag": 251, "mimeType": "audio/webm; codecs=\"opus\"", "bitrate": 136_000, "url": "https://example.test/251"],
                    ["itag": 139, "mimeType": "audio/mp4; codecs=\"mp4a.40.5\"", "bitrate": 50_000, "url": "https://example.test/139"],
                    ["itag": 140, "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "bitrate": 130_000, "url": "https://example.test/140"],
                    ["itag": 250, "mimeType": "audio/webm; codecs=\"opus\"", "bitrate": 65_000, "url": "https://example.test/250"],
                    ["itag": 137, "mimeType": "video/mp4; codecs=\"avc1\"", "bitrate": 2_000_000, "url": "https://example.test/137"],
                    ["itag": 141, "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"", "bitrate": 999_999, "signatureCipher": "s=mock"],
                ],
            ],
        ]
        let format = VocalSeparationAudioSource.bestAudioFormat(in: response)
        #expect(format?.itag == 140)
        #expect(format?.url.absoluteString == "https://example.test/140")
        #expect(VocalSeparationAudioSource.bestAudioFormat(in: [:]) == nil)
        #expect(VocalSeparationAudioSource.bestAudioFormat(in: ["streamingData": ["adaptiveFormats": []]]) == nil)
    }

    // MARK: - Segmentation

    @Test("Segments overlap by a quarter and cover the track")
    func segmentOffsets() {
        let segment = HTDemucsDSP.segmentSamples
        let stride = segment * 3 / 4
        #expect(HTDemucsDSP.segmentOffsets(totalSamples: segment * 2) == [0, stride, stride * 2])
        #expect(HTDemucsDSP.segmentOffsets(totalSamples: 0).isEmpty)
        #expect(HTDemucsDSP.segmentOffsets(totalSamples: 100) == [0])
    }

    @Test("Segment padding centres a short segment on its audio")
    func segmentPadding() {
        let short = (0 ..< 1000).map { Float($0) }
        let segment = HTDemucsDSP.segment(of: [short, short], at: 0)
        #expect(segment[0].count == HTDemucsDSP.segmentSamples)
        let start = (HTDemucsDSP.segmentSamples - 1000) / 2
        #expect(segment[0][start] == 0)
        #expect(segment[0][start + 1] == 1)
        #expect(segment[0][start + 999] == 999)
        #expect(segment[0][start - 1] == 0)
        #expect(segment[0][start + 1000] == 0)
    }

    @Test("Segment weights are a triangle that peaks at the centre")
    func segmentWeights() {
        let weights = HTDemucsDSP.segmentWeights
        let half = HTDemucsDSP.segmentSamples / 2
        #expect(weights.count == HTDemucsDSP.segmentSamples)
        #expect(weights[half - 1] == 1)
        #expect(weights[half] == 1)
        #expect(weights[0] > 0)
        #expect(weights[0] < 0.001)
        #expect(weights[HTDemucsDSP.segmentSamples - 1] > 0)
    }

    // MARK: - STFT

    @Test("Spectrogram and inverse spectrogram reproduce a segment")
    func stftRoundTrip() {
        let segment = HTDemucsDSP.segmentSamples
        var signal = [Float](repeating: 0, count: segment)
        for i in 0 ..< segment {
            let t = Double(i) / Double(HTDemucsDSP.sampleRate)
            signal[i] = Float(0.4 * sin(2 * .pi * 440 * t) + 0.2 * sin(2 * .pi * 1760 * t))
        }
        let (real, imaginary) = HTDemucsDSP.spectrogram(signal)
        #expect(real.count == HTDemucsDSP.bins * HTDemucsDSP.frames)
        #expect(imaginary.count == real.count)

        let reconstructed = HTDemucsDSP.inverseSpectrogram(real: real[...], imaginary: imaginary[...])
        #expect(reconstructed.count == segment)

        // The outermost samples sit under the padded edges of the STFT; the body must come back.
        var maxError: Float = 0
        for i in 8192 ..< (segment - 8192) {
            maxError = max(maxError, abs(reconstructed[i] - signal[i]))
        }
        #expect(maxError < 1e-3)
    }

    @Test("Spectrogram puts a tone in the bin of its frequency")
    func spectrogramBin() {
        let segment = HTDemucsDSP.segmentSamples
        let frequency = 4410.0
        let signal = (0 ..< segment).map { i in
            Float(sin(2 * .pi * frequency * Double(i) / Double(HTDemucsDSP.sampleRate)))
        }
        let (real, imaginary) = HTDemucsDSP.spectrogram(signal)
        let frames = HTDemucsDSP.frames
        // Middle frame, away from the padded edges.
        let frame = frames / 2
        let expectedBin = Int(((frequency / Double(HTDemucsDSP.sampleRate)) * Double(HTDemucsDSP.nFFT)).rounded())
        var loudest = 0
        var loudestPower: Float = 0
        for bin in 1 ..< HTDemucsDSP.bins {
            let index = bin * frames + frame
            let power = real[index] * real[index] + imaginary[index] * imaginary[index]
            if power > loudestPower {
                loudestPower = power
                loudest = bin
            }
        }
        #expect(loudest == expectedBin)
    }

    // MARK: - Stem cache

    @Test("Live stem cache writer saves a complete capture once and skips partial or mid-song ones")
    func liveStemCacheWriter() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-live-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = VocalSeparationStemCache(directory: directory)
        let segment = HTDemucsDSP.segmentSamples
        let length = segment * 2
        let vocals: [[Float]] = [[Float](repeating: 0.25, count: length), [Float](repeating: 0.25, count: length)]
        let instrumental: [[Float]] = [[Float](repeating: -0.25, count: length), [Float](repeating: -0.25, count: length)]
        let stream = VocalStemStream(totalSamples: length)
        stream.append(range: 0 ..< length, vocals: vocals, instrumental: instrumental)
        let duration = Double(length) / Double(HTDemucsDSP.sampleRate)
        let writer = VocalLiveStemCacheWriter()

        // A capture that began mid-song has no stems for the earlier part.
        #expect(writer.saveIfPossible(
            stream: stream,
            originSeconds: 3,
            trackDurationSeconds: duration,
            videoId: "mid-song",
            cache: cache
        ) == nil)
        #expect(cache.stems(for: "mid-song") == nil)

        // A capture that covered only part of the track is not cached.
        #expect(writer.saveIfPossible(
            stream: stream,
            originSeconds: 0,
            trackDurationSeconds: duration * 2,
            videoId: "partial",
            cache: cache
        ) == nil)
        #expect(cache.stems(for: "partial") == nil)

        // A complete capture from the start of the track is written once.
        let task = try #require(writer.saveIfPossible(
            stream: stream,
            originSeconds: 0,
            trackDurationSeconds: duration,
            videoId: "song",
            cache: cache
        ))
        await task.value
        let saved = try #require(cache.stems(for: "song"))
        let readVocals = try VocalSeparationStemCache.readStereo(from: saved.vocalsURL)
        let readInstrumental = try VocalSeparationStemCache.readStereo(from: saved.instrumentalURL)
        #expect(readVocals[0].count == length)
        #expect(readInstrumental[1].count == length)
        #expect(abs(readVocals[0][0] - 0.25) < 0.001)
        #expect(abs(readInstrumental[1][0] + 0.25) < 0.001)

        // The same capture does not save again.
        #expect(writer.saveIfPossible(
            stream: stream,
            originSeconds: 0,
            trackDurationSeconds: duration,
            videoId: "song",
            cache: cache
        ) == nil)
    }

    @Test("Stem cache is keyed by the model version and drops other versions")
    func stemCacheModelVersion() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-version-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldCache = VocalSeparationStemCache(directory: directory, modelVersion: "old-model")
        let newCache = VocalSeparationStemCache(directory: directory, modelVersion: "new-model")
        let vocals: [[Float]] = [[1, 2], [3, 4]]
        let instrumental: [[Float]] = [[5, 6], [7, 8]]

        // Stems of another model version are not found by this version.
        _ = try oldCache.save(vocals: vocals, instrumental: instrumental, videoId: "song")
        #expect(oldCache.stems(for: "song") != nil)
        #expect(newCache.stems(for: "song") == nil)
        #expect(newCache.folder(for: "song").path.contains("new-model"))

        // The unversioned layout had stems directly under Stems/<videoId>.
        let legacy = directory.appendingPathComponent("song")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)

        // Outdated stem folders (another version and the unversioned layout) are deleted; the
        // current version's stems stay.
        _ = try newCache.save(vocals: vocals, instrumental: instrumental, videoId: "song")
        newCache.removeOutdated()
        #expect(oldCache.stems(for: "song") == nil)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(newCache.stems(for: "song") != nil)
    }

    @Test("Stem cache writes lossless CAF stems and finds them again")
    func stemCacheRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = VocalSeparationStemCache(directory: directory)

        let frames = 44_100
        func channel(frequency: Double, amplitude: Double) -> [Float] {
            (0 ..< frames).map { index in
                let phase = 2 * Double.pi * frequency * Double(index) / 44_100
                let value = sin(phase) * amplitude
                return Float(value)
            }
        }
        let vocals = (0 ..< 2).map { _ in channel(frequency: 440, amplitude: 0.25) }
        let instrumental = (0 ..< 2).map { _ in channel(frequency: 880, amplitude: 0.2) }

        let videoId = "../Song ID"
        #expect(cache.stems(for: videoId) == nil)
        let saved = try cache.save(vocals: vocals, instrumental: instrumental, videoId: videoId)
        let found = try #require(cache.stems(for: videoId))
        #expect(found.vocalsURL.path == saved.vocalsURL.path)
        #expect(found.instrumentalURL.path == saved.instrumentalURL.path)

        let vocalsFile = try AVAudioFile(
            forReading: found.vocalsURL,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let instrumentalFile = try AVAudioFile(
            forReading: found.instrumentalURL,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        #expect(vocalsFile.length == AVAudioFramePosition(frames))
        #expect(instrumentalFile.length == AVAudioFramePosition(frames))
        #expect(vocalsFile.processingFormat.sampleRate == 44_100)
        #expect(vocalsFile.processingFormat.channelCount == 2)

        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: vocalsFile.processingFormat,
            frameCapacity: AVAudioFrameCount(frames)
        ))
        try vocalsFile.read(into: buffer)
        let left = try #require(buffer.floatChannelData?[0])
        var maxError: Float = 0
        for i in 0 ..< frames {
            maxError = max(maxError, abs(left[i] - vocals[0][i]))
        }
        #expect(maxError < 1e-3)

        let readVocals = try VocalSeparationStemCache.readStereo(from: found.vocalsURL)
        let readInstrumental = try VocalSeparationStemCache.readStereo(from: found.instrumentalURL)
        #expect(readVocals[0].count == frames)
        #expect(readInstrumental[1].count == frames)
        var readError: Float = 0
        for i in 0 ..< frames {
            readError = max(readError, abs(readVocals[0][i] - vocals[0][i]))
            readError = max(readError, abs(readInstrumental[1][i] - instrumental[1][i]))
        }
        #expect(readError < 1e-3)
    }

    // MARK: - Audio decoder

    @Test("Decoder converts an m4a stream to 44.1 kHz stereo")
    func audioDecoderResamples() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-decode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("source.m4a")
        try Self.writeTestM4A(to: sourceURL)

        let channels = try await VocalSeparationAudioDecoder.decodeStereo(from: sourceURL)
        #expect(channels.count == 2)
        let decodedFrames = channels[0].count
        #expect(abs(decodedFrames - 44_100) <= 2048)
        #expect(channels[1].count == decodedFrames)
        let peak = channels[0].map(abs).max() ?? 0
        #expect(peak > 0.1)
    }

    /// Writes a 1 s stereo tone as 48 kHz AAC. Scoped so the file is finalized before it is read.
    private static func writeTestM4A(to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 2,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = file.processingFormat
        let frames = 48_000
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            throw VocalSeparationError.audioFailed("Could not allocate a test buffer.")
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let left = buffer.floatChannelData?[0], let right = buffer.floatChannelData?[1] else {
            throw VocalSeparationError.audioFailed("Could not write the test buffer.")
        }
        for i in 0 ..< frames {
            let value = Float(sin(2 * .pi * 440 * Double(i) / 48_000)) * 0.3
            left[i] = value
            right[i] = value
        }
        try file.write(from: buffer)
    }
}
