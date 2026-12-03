import Foundation

// MARK: - AlbumSongVariant

/// The song an album queue's music video stands for.
struct AlbumSongVariant: Hashable, Sendable {
    /// The music video the album queue lists.
    let videoId: String
    /// The song the queue names for that place in the album.
    let song: Song
}

// MARK: - AlbumSongLink

/// A music video of an album queue and the song it stands for.
struct AlbumSongLink: Hashable, Sendable {
    let videoId: String
    let songVideoId: String
}

// MARK: - AlbumQueueParser

/// Reads what an album queue reports about its music videos.
///
/// YouTube Music's album queue names, for each music video it holds, the album's song for that place
/// in the entry's watch endpoint `params`: a protobuf blob whose field 52 is the song's video id. That
/// is the API's own mapping, so it is exact where a title search is a guess. The `music/get_queue`
/// endpoint drops the params, so the mapping is read from `next`.
enum AlbumQueueParser {
    /// The album's audio playlist id, from its page's canonical URL (`…playlist?list=OLAK5uy_…`).
    static func albumPlaylistId(inBrowse data: [String: Any]) -> String? {
        guard let microformat = data["microformat"] as? [String: Any],
              let renderer = microformat["microformatDataRenderer"] as? [String: Any],
              let urlString = renderer["urlCanonical"] as? String,
              let marker = urlString.range(of: "list=")
        else {
            return nil
        }

        let id = urlString[marker.upperBound...].prefix { $0 != "&" }
        return id.isEmpty ? nil : String(id)
    }

    /// The song of every album music video in a queue, in queue order, one link per video.
    static func songLinks(in data: [String: Any]) -> [AlbumSongLink] {
        var links: [AlbumSongLink] = []
        Self.collect(in: data, into: &links)

        var seen = Set<String>()
        return links.filter { seen.insert($0.videoId).inserted }
    }

    /// The song's video id in a watch endpoint's `params`, when it names one.
    ///
    /// The params are URL-safe base64 protobuf with the padding URL encoded. Field 52 is a string
    /// holding the song's video id, and only an album's music video carries it: a song has no such
    /// place to point at, and a music video outside an album carries no link either.
    static func songVideoId(inParams params: String?) -> String? {
        guard let params, !params.isEmpty, let data = Self.decodeParams(params) else { return nil }

        let bytes = [UInt8](data)
        var index = 0
        while index < bytes.count {
            guard let (tag, next) = Self.readVarint(bytes, from: index) else { return nil }
            index = next
            let fieldNumber = Int(tag >> 3)

            switch tag & 0x7 {
            case 0:
                guard let (_, after) = Self.readVarint(bytes, from: index) else { return nil }
                index = after
            case 1:
                index += 8
            case 2:
                guard let (length, after) = Self.readVarint(bytes, from: index) else { return nil }
                let end = after + Int(length)
                guard end <= bytes.count else { return nil }
                if fieldNumber == 52 {
                    let videoId = String(decoding: bytes[after..<end], as: UTF8.self)
                    return videoId.isEmpty ? nil : videoId
                }
                index = end
            case 5:
                index += 4
            default:
                // Groups and reserved wire types do not appear in these params.
                return nil
            }
        }

        return nil
    }

    // MARK: - Private

    /// Collects the queue's panel items, keeping the order the entries are listed in.
    private static func collect(in value: Any, into links: inout [AlbumSongLink]) {
        if let item = value as? [String: Any] {
            if let renderers = PlaylistPanelItemParser.renderers(from: item),
               let videoId = renderers.primary["videoId"] as? String,
               let songVideoId = Self.songVideoId(inParams: Self.watchEndpointParams(of: renderers.primary))
            {
                links.append(AlbumSongLink(videoId: videoId, songVideoId: songVideoId))
                return
            }

            for nested in item.values {
                Self.collect(in: nested, into: &links)
            }
        } else if let array = value as? [Any] {
            for element in array {
                Self.collect(in: element, into: &links)
            }
        }
    }

    private static func watchEndpointParams(of renderer: [String: Any]) -> String? {
        let navigationEndpoint = renderer["navigationEndpoint"] as? [String: Any]
        let watchEndpoint = navigationEndpoint?["watchEndpoint"] as? [String: Any]
        return watchEndpoint?["params"] as? String
    }

    private static func decodeParams(_ params: String) -> Data? {
        var text = params
            .replacingOccurrences(of: "%3D", with: "=")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 {
            text += "="
        }
        return Data(base64Encoded: text)
    }

    private static func readVarint(_ bytes: [UInt8], from index: Int) -> (UInt64, Int)? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        var cursor = index

        while cursor < bytes.count {
            let byte = bytes[cursor]
            value |= UInt64(byte & 0x7F) << shift
            cursor += 1
            if byte & 0x80 == 0 {
                return (value, cursor)
            }
            shift += 7
            if shift > 63 {
                return nil
            }
        }

        return nil
    }
}
