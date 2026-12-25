import Foundation

/// Picks the audio-only stream of a track out of a `player` response.
///
/// The mobile client identity that `YTMusicClient.requestWithMobileClient` uses answers with plain
/// `url` audio/mp4 formats; the web client's formats carry a `signatureCipher` that would need
/// JavaScript to resolve, so they are ignored here.
enum VocalSeparationAudioSource {
    struct AudioFormat: Equatable, Sendable {
        let itag: Int
        let mimeType: String
        let bitrate: Int
        let url: URL
    }

    /// The highest-bitrate directly playable audio/mp4 format in a `player` response, or `nil` when
    /// the response offers none (an unplayable video, an error, a region block).
    static func bestAudioFormat(in response: [String: Any]) -> AudioFormat? {
        guard let streaming = response["streamingData"] as? [String: Any],
              let formats = streaming["adaptiveFormats"] as? [[String: Any]]
        else { return nil }

        let audio = formats.compactMap { format -> AudioFormat? in
            guard let mimeType = format["mimeType"] as? String,
                  mimeType.hasPrefix("audio/mp4"),
                  let urlString = format["url"] as? String,
                  let url = URL(string: urlString)
            else { return nil }
            return AudioFormat(
                itag: format["itag"] as? Int ?? -1,
                mimeType: mimeType,
                bitrate: format["bitrate"] as? Int ?? 0,
                url: url
            )
        }
        return audio.max { ($0.bitrate, $0.itag) < ($1.bitrate, $1.itag) }
    }
}
