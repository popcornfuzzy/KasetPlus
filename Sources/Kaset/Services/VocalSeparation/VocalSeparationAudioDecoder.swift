import AVFoundation
import Foundation

/// Downloads a track's audio stream and decodes it to 44.1 kHz stereo PCM.
enum VocalSeparationAudioDecoder {
    /// The user agent of the visionOS client whose stream URLs are fetched.
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    /// Size of one query-range piece of the stream.
    private static let chunkBytes = 1_048_576
    /// Upper bound for one track's stream, so a broken answer cannot run forever.
    private static let maximumBytes = 200 * 1_048_576
    /// How often a refused piece asks for a fresh stream URL before it gives up.
    private static let maximumRefreshes = 4

    /// Fetches the audio at `url` and returns it as `[left, right]` at 44.1 kHz.
    static func fetchPCM(
        url: URL,
        refresh: (@Sendable () async -> URL?)? = nil,
        session: URLSession = .shared
    ) async throws -> [[Float]] {
        let data = try await self.fetchData(url: url, refresh: refresh, session: session)
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-source-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try data.write(to: temporary)
        } catch {
            throw VocalSeparationError.audioFailed(error.localizedDescription)
        }
        return try await self.decodeStereo(from: temporary)
    }

    /// Downloads the stream in 1 MB query-range pieces.
    ///
    /// `googlevideo` refuses a piece with HTTP 403 once its allowance runs out; `refresh` asks for a
    /// fresh stream URL and the piece is tried again. When the stream still refuses, the bytes
    /// received so far are kept, so a track cut short separates as far as it goes.
    static func fetchData(
        url: URL,
        refresh: (@Sendable () async -> URL?)? = nil,
        session: URLSession = .shared
    ) async throws -> Data {
        var current = url
        var data = Data()
        var refreshes = 0
        while data.count < self.maximumBytes {
            try Task.checkCancellation()
            let from = data.count
            let to = from + self.chunkBytes - 1
            guard let request = Self.rangeRequest(url: current, from: from, to: to) else {
                throw VocalSeparationError.audioFailed("The audio URL could not be prepared.")
            }
            let part: Data
            let response: URLResponse
            do {
                (part, response) = try await session.data(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if data.isEmpty {
                    throw VocalSeparationError.audioFailed(error.localizedDescription)
                }
                break
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            if (200 ... 299).contains(statusCode) {
                guard !part.isEmpty else { break }
                data.append(part)
                if part.count < self.chunkBytes { break }
                continue
            }
            if (statusCode == 403 || statusCode == 410), let refresh, refreshes < self.maximumRefreshes {
                refreshes += 1
                try? await Task.sleep(for: .seconds(1))
                guard let fresh = await refresh() else { break }
                current = fresh
                continue
            }
            if data.isEmpty {
                DiagnosticsLogger.vocalSeparation.error("Stream fetch failed: HTTP \(statusCode, privacy: .public)")
                throw VocalSeparationError.audioFailed("HTTP \(statusCode)")
            }
            break
        }
        guard !data.isEmpty else {
            throw VocalSeparationError.audioFailed("The stream carried no audio.")
        }
        return data
    }

    /// A request for bytes `from...to` of the stream, asked for with the `range` query parameter
    /// the stream URLs answer to.
    private static func rangeRequest(url: URL, from: Int, to: Int) -> URLRequest? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let existing = components else { return nil }
        components?.queryItems = (existing.queryItems ?? []) + [
            URLQueryItem(name: "range", value: "\(from)-\(to)"),
        ]
        guard let ranged = components?.url else { return nil }
        var request = URLRequest(url: ranged)
        request.setValue(self.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Decodes an audio file to `[left, right]` float samples at 44.1 kHz, resampling and upmixing
    /// to stereo where needed.
    static func decodeStereo(from fileURL: URL) async throws -> [[Float]] {
        try await Task.detached(priority: .userInitiated) {
            try await self.decodeStereoSync(from: fileURL)
        }.value
    }

    private static func decodeStereoSync(from fileURL: URL) async throws -> [[Float]] {
        let asset = AVURLAsset(url: fileURL)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw VocalSeparationError.audioFailed(error.localizedDescription)
        }
        guard let track = tracks.first else {
            throw VocalSeparationError.audioFailed("The stream has no audio track.")
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw VocalSeparationError.audioFailed(error.localizedDescription)
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: HTDemucsDSP.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw VocalSeparationError.audioFailed("The audio could not be decoded.")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw VocalSeparationError.audioFailed(reader.error?.localizedDescription ?? "Could not read the audio.")
        }

        var left = [Float]()
        var right = [Float]()
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let length = CMBlockBufferGetDataLength(blockBuffer)
            let frameCount = length / (MemoryLayout<Float>.size * 2)
            guard frameCount > 0 else { continue }
            var interleaved = [Float](repeating: 0, count: frameCount * 2)
            let status = interleaved.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: length,
                    destination: base
                )
            }
            guard status == kCMBlockBufferNoErr else { continue }
            left.reserveCapacity(left.count + frameCount)
            right.reserveCapacity(right.count + frameCount)
            for frame in 0 ..< frameCount {
                left.append(interleaved[frame * 2])
                right.append(interleaved[frame * 2 + 1])
            }
        }

        guard reader.status == .completed else {
            throw VocalSeparationError.audioFailed(reader.error?.localizedDescription ?? "The audio could not be decoded.")
        }
        guard !left.isEmpty else {
            throw VocalSeparationError.audioFailed("The stream carried no audio.")
        }
        return [left, right]
    }
}
