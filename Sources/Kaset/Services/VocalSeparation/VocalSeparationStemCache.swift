import AVFoundation
import Foundation

/// Keeps a track's separated stems on disk so the song is separated only once.
///
/// Each stem is written as 44.1 kHz stereo Apple Lossless (`.caf`): lossless, so the mix is the song
/// itself, and about half the size of raw float samples. Stems live under
/// `Application Support/Kaset/VocalSeparation/Stems/<modelVersion>/<videoId>/`, keyed by the
/// model version so stems made by another model are never played as this model's output.
struct VocalSeparationStemCache: Sendable {
    /// The two stem files of one track.
    struct Stems: Sendable {
        let vocalsURL: URL
        let instrumentalURL: URL
    }

    let directory: URL
    /// The model version the stems belong to (``VocalSeparationModelStore.versionName`` by default).
    let modelVersion: String

    init(directory: URL? = nil, modelVersion: String = VocalSeparationModelStore.versionName) {
        self.directory = directory
            ?? AppDirectories.applicationSupport.appendingPathComponent(
                "VocalSeparation/Stems",
                isDirectory: true
            )
        self.modelVersion = modelVersion
    }

    /// Folder holding the stems of the current model version.
    var versionDirectory: URL {
        self.directory.appendingPathComponent(self.modelVersion.sanitizedFileName, isDirectory: true)
    }

    /// Folder holding one track's stems.
    func folder(for videoId: String) -> URL {
        self.versionDirectory.appendingPathComponent(videoId.sanitizedFileName, isDirectory: true)
    }

    /// Deletes every stem folder under `Stems` that does not belong to the current model version,
    /// including a cache from the layout before versioned folders, so old stems do not stay on
    /// disk beside the current ones.
    func removeOutdated() {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: self.directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries where entry.lastPathComponent != self.modelVersion.sanitizedFileName {
            try? fileManager.removeItem(at: entry)
        }
    }

    /// The stems of `videoId`, when they have been made.
    func stems(for videoId: String) -> Stems? {
        let folder = self.folder(for: videoId)
        let vocals = folder.appendingPathComponent("vocals.caf")
        let instrumental = folder.appendingPathComponent("instrumental.caf")
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: vocals.path),
              fileManager.fileExists(atPath: instrumental.path)
        else { return nil }
        return Stems(vocalsURL: vocals, instrumentalURL: instrumental)
    }

    /// Writes a track's stems, replacing any earlier pair.
    ///
    /// On any failure no partial pair is left behind: the next visit separates the track again
    /// rather than playing half a song.
    @discardableResult
    func save(vocals: [[Float]], instrumental: [[Float]], videoId: String) throws -> Stems {
        let folder = self.folder(for: videoId)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let vocalsURL = folder.appendingPathComponent("vocals.caf")
        let instrumentalURL = folder.appendingPathComponent("instrumental.caf")
        do {
            try Self.writeStereo(vocals, to: vocalsURL)
            try Self.writeStereo(instrumental, to: instrumentalURL)
        } catch {
            try? fileManager.removeItem(at: vocalsURL)
            try? fileManager.removeItem(at: instrumentalURL)
            throw error
        }
        return Stems(vocalsURL: vocalsURL, instrumentalURL: instrumentalURL)
    }

    /// Reads a stem written by ``writeStereo`` back as two channels of float samples.
    static func readStereo(from url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(
            forReading: url,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let frames = Int(file.length)
        guard frames > 0 else {
            throw VocalSeparationError.separationFailed("The separated stems were empty.")
        }
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        let format = file.processingFormat
        let chunkFrames = 65_536
        var offset = 0
        while offset < frames {
            let count = min(chunkFrames, frames - offset)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(count)
            ) else {
                throw VocalSeparationError.separationFailed("Could not allocate a stem buffer.")
            }
            try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
            let read = Int(buffer.frameLength)
            guard read > 0,
                  let sourceLeft = buffer.floatChannelData?[0],
                  let sourceRight = buffer.floatChannelData?[1]
            else { break }
            for i in 0 ..< read {
                left[offset + i] = sourceLeft[i]
                right[offset + i] = sourceRight[i]
            }
            offset += read
            if read < count { break }
        }
        return [left, right]
    }

    /// Writes two channels of float samples as 44.1 kHz stereo Apple Lossless.
    static func writeStereo(_ channels: [[Float]], to url: URL) throws {
        guard channels.count == 2, let frames = channels.first?.count, frames > 0 else {
            throw VocalSeparationError.separationFailed("The separated stems were empty.")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless,
            AVSampleRateKey: Double(HTDemucsDSP.sampleRate),
            AVNumberOfChannelsKey: 2,
            AVEncoderBitDepthHintKey: 24,
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let format = file.processingFormat
        let chunkFrames = 65_536
        var offset = 0
        while offset < frames {
            let count = min(chunkFrames, frames - offset)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(count)
            ) else {
                throw VocalSeparationError.separationFailed("Could not allocate a stem buffer.")
            }
            buffer.frameLength = AVAudioFrameCount(count)
            guard let left = buffer.floatChannelData?[0], let right = buffer.floatChannelData?[1] else {
                throw VocalSeparationError.separationFailed("Could not write the stem channels.")
            }
            channels[0].withUnsafeBufferPointer { source in
                left.update(from: source.baseAddress! + offset, count: count)
            }
            channels[1].withUnsafeBufferPointer { source in
                right.update(from: source.baseAddress! + offset, count: count)
            }
            try file.write(from: buffer)
            offset += count
        }
    }
}
