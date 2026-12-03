import Foundation
import Testing
@testable import Kaset

/// Tests for the album queue's music-video to song mapping.
struct AlbumSongVariantsTests {
    // MARK: - Params

    @Test("Reads the song video id out of the watch endpoint params")
    func readsSongVideoIdFromParams() {
        #expect(AlbumQueueParser.songVideoId(inParams: Self.params(fields: [52], songVideoId: "dQw4w9WgXcQ")) == "dQw4w9WgXcQ")
    }

    @Test("Skips the params' other fields to find the song")
    func skipsOtherFields() {
        let params = Self.params(leadingVarintField: true, fields: [52], songVideoId: "song-1")
        #expect(AlbumQueueParser.songVideoId(inParams: params) == "song-1")
    }

    @Test("A music video without a song link has no song")
    func noSongField() {
        // The params of a single's music video: field 7 and a nested message, no field 52.
        #expect(AlbumQueueParser.songVideoId(inParams: "OAHyAQIIAQ%3D%3D") == nil)
        #expect(AlbumQueueParser.songVideoId(inParams: nil) == nil)
        #expect(AlbumQueueParser.songVideoId(inParams: "") == nil)
    }

    @Test("Malformed params are not mistaken for a song")
    func malformedParams() {
        #expect(AlbumQueueParser.songVideoId(inParams: "not base64!") == nil)
        #expect(AlbumQueueParser.songVideoId(inParams: Self.params(fields: [52], songVideoId: "")) == nil)
    }

    // MARK: - Album Page

    @Test("Reads the album's audio playlist from its canonical URL")
    func readsAlbumPlaylistId() {
        let data: [String: Any] = [
            "microformat": [
                "microformatDataRenderer": [
                    "urlCanonical": "https://music.youtube.com/playlist?list=OLAK5uy_abc123&feature=share",
                ],
            ],
        ]
        #expect(AlbumQueueParser.albumPlaylistId(inBrowse: data) == "OLAK5uy_abc123")
    }

    @Test("A page with no canonical playlist names no queue")
    func noAlbumPlaylistId() {
        #expect(AlbumQueueParser.albumPlaylistId(inBrowse: [:]) == nil)
        #expect(AlbumQueueParser.albumPlaylistId(inBrowse: [
            "microformat": ["microformatDataRenderer": ["urlCanonical": "https://music.youtube.com/channel/UC123"]],
        ]) == nil)
    }

    // MARK: - Album Queue

    @Test("Reads the song of every music video in an album queue, in order")
    func readsQueueLinks() {
        let queue: [String: Any] = [
            "contents": [
                "singleColumnMusicWatchNextResultsRenderer": [
                    "tabbedRenderer": [
                        "watchNextTabbedResultsRenderer": [
                            "tabs": [
                                [
                                    "tabRenderer": [
                                        "content": [
                                            "musicQueueRenderer": [
                                                "content": [
                                                    "playlistPanelRenderer": [
                                                        "playlistId": "OLAK5uy_abc123",
                                                        "contents": [
                                                            Self.panelItem(videoId: "video-1", songVideoId: "song-1"),
                                                            Self.wrappedPanelItem(
                                                                videoId: "video-2",
                                                                songVideoId: "song-2",
                                                                counterpartVideoId: "song-2"
                                                            ),
                                                            Self.panelItem(videoId: "song-3", songVideoId: nil),
                                                        ],
                                                    ],
                                                ],
                                            ],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]

        let links = AlbumQueueParser.songLinks(in: queue)
        #expect(links.map(\.videoId) == ["video-1", "video-2"])
        #expect(links.map(\.songVideoId) == ["song-1", "song-2"])
    }

    // MARK: - Resolver

    @Test("An album's music videos play as their songs, with the video kept as the counterpart")
    @MainActor
    func resolvesAlbumSongs() async {
        let album = Self.album()
        let videoSong = Self.song(videoId: "video-1", title: "Song", type: .omv, album: album)
        let plainSong = Self.song(videoId: "song-0", title: "Other", type: .atv, album: album)
        let songVariant = Self.song(
            videoId: "song-1",
            title: "Song (Extended)",
            type: .atv,
            album: nil,
            duration: 300,
            artists: [Artist(id: "UCartist", name: "Artist")]
        )

        let resolved = await AlbumSongResolver.songs(
            for: [videoSong, plainSong],
            album: album,
            preferAudioVariants: true
        ) { _ in
            [AlbumSongVariant(videoId: "video-1", song: songVariant)]
        }

        #expect(resolved.count == 2)
        #expect(resolved[0].videoId == "song-1")
        #expect(resolved[0].title == "Song (Extended)")
        #expect(resolved[0].duration == 300)
        #expect(resolved[0].musicVideoType == .atv)
        // The album's artwork and release survive the swap.
        #expect(resolved[0].album?.title == album.title)
        #expect(resolved[0].thumbnailURL == album.thumbnailURL)
        // The upload the album listed is still one toggle away.
        #expect(resolved[0].counterpart?.videoId == "video-1")
        #expect(resolved[1].videoId == "song-0")
        #expect(resolved[1].title == "Other")
    }

    @Test("Rows the queue names no song for are left alone")
    @MainActor
    func leavesUnnamedRows() async {
        let album = Self.album()
        let videoSong = Self.song(videoId: "video-1", title: "Song", type: .omv, album: album)

        let resolved = await AlbumSongResolver.songs(
            for: [videoSong],
            album: album,
            preferAudioVariants: true
        ) { _ in
            []
        }

        #expect(resolved == [videoSong])
    }

    @Test("The setting turns the replacement off")
    @MainActor
    func respectsPreference() async {
        let album = Self.album()
        let videoSong = Self.song(videoId: "video-1", title: "Song", type: .omv, album: album)
        var fetched = false

        let resolved = await AlbumSongResolver.songs(
            for: [videoSong],
            album: album,
            preferAudioVariants: false
        ) { _ in
            fetched = true
            return [AlbumSongVariant(videoId: "video-1", song: Self.song(videoId: "song-1", title: "Song", type: .atv))]
        }

        #expect(resolved == [videoSong])
        #expect(fetched == false)
    }

    @Test("A list that is not an album is not touched")
    @MainActor
    func ignoresPlaylists() async {
        let playlist = Album(id: "PLabc", title: "Playlist", artists: nil, thumbnailURL: nil, year: nil, trackCount: 2)
        let videoSong = Self.song(videoId: "video-1", title: "Song", type: .omv, album: nil)
        var fetched = false

        let resolved = await AlbumSongResolver.songs(
            for: [videoSong],
            album: playlist,
            preferAudioVariants: true
        ) { _ in
            fetched = true
            return []
        }

        #expect(resolved == [videoSong])
        #expect(fetched == false)
    }

    @Test("A failed lookup leaves the rows as they were")
    @MainActor
    func failedLookupKeepsRows() async {
        let album = Self.album()
        let videoSong = Self.song(videoId: "video-1", title: "Song", type: .omv, album: album)

        let resolved = await AlbumSongResolver.songs(
            for: [videoSong],
            album: album,
            preferAudioVariants: true
        ) { _ in
            throw YTMusicError.networkError(underlying: URLError(.timedOut))
        }

        #expect(resolved == [videoSong])
    }

    @Test("An album of songs costs no lookup")
    @MainActor
    func songsNeedNoLookup() async {
        let album = Self.album()
        let songs = [
            Self.song(videoId: "song-0", title: "One", type: .atv, album: album),
            Self.song(videoId: "song-1", title: "Two", type: .atv, album: album),
        ]
        var fetched = false

        let resolved = await AlbumSongResolver.songs(
            for: songs,
            album: album,
            preferAudioVariants: true
        ) { _ in
            fetched = true
            return []
        }

        #expect(resolved == songs)
        #expect(fetched == false)
    }

    // MARK: - Helpers

    private static func album() -> Album {
        Album(
            id: "MPREb_test",
            title: "Test Album",
            artists: [Artist(id: "UCartist", name: "Artist")],
            thumbnailURL: URL(string: "https://example.com/album.jpg"),
            year: "2026",
            trackCount: 2
        )
    }

    private static func song(
        videoId: String,
        title: String,
        type: MusicVideoType?,
        album: Album? = nil,
        duration: TimeInterval? = 200,
        artists: [Artist] = [Artist(id: "UCartist", name: "Artist")]
    ) -> Song {
        Song(
            id: videoId,
            title: title,
            artists: artists,
            album: album,
            duration: duration,
            thumbnailURL: album?.thumbnailURL,
            videoId: videoId,
            musicVideoType: type
        )
    }

    private static func panelItem(videoId: String, songVideoId: String?) -> [String: Any] {
        var watchEndpoint: [String: Any] = [:]
        if let songVideoId {
            watchEndpoint["params"] = Self.params(fields: [52], songVideoId: songVideoId)
        }
        return [
            "playlistPanelVideoRenderer": [
                "videoId": videoId,
                "navigationEndpoint": ["watchEndpoint": watchEndpoint],
            ],
        ]
    }

    private static func wrappedPanelItem(
        videoId: String,
        songVideoId: String,
        counterpartVideoId: String
    ) -> [String: Any] {
        [
            "playlistPanelVideoWrapperRenderer": [
                "primaryRenderer": Self.panelItem(videoId: videoId, songVideoId: songVideoId),
                "counterpart": [
                    [
                        "counterpartRenderer": [
                            "playlistPanelVideoRenderer": ["videoId": counterpartVideoId],
                        ],
                    ],
                ],
            ],
        ]
    }

    /// Builds a watch endpoint params blob holding `songVideoId` in `fields` (52 is the song).
    private static func params(
        leadingVarintField: Bool = false,
        fields: [Int],
        songVideoId: String
    ) -> String {
        var bytes: [UInt8] = []
        if leadingVarintField {
            // Field 1, varint 1 — the kind of field the real params open with.
            bytes += [0x08, 0x01]
        }
        for field in fields {
            bytes += Self.varint(UInt64((field << 3) | 2))
            let id = Array(songVideoId.utf8)
            bytes += Self.varint(UInt64(id.count))
            bytes += id
        }

        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "%3D")
    }

    private static func varint(_ value: UInt64) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            bytes.append(byte)
        } while value != 0
        return bytes
    }
}
