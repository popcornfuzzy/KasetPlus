import Foundation
import Testing
@testable import Kaset

/// Tests for the SearchResponseParser.
@Suite(.tags(.parser))
struct SearchResponseParserTests {
    @Test("Parse empty response returns empty results")
    func parseEmptyResponse() {
        let data: [String: Any] = [:]
        let response = SearchResponseParser.parse(data)

        #expect(response.songs.isEmpty)
        #expect(response.albums.isEmpty)
        #expect(response.artists.isEmpty)
        #expect(response.playlists.isEmpty)
    }

    @Test("Parse response with only songs")
    func parseSongResults() {
        let data = self.makeSearchResponseData(songs: 3, albums: 0, artists: 0, playlists: 0)
        let response = SearchResponseParser.parse(data)

        #expect(response.songs.count == 3)
        #expect(response.albums.isEmpty)
        #expect(response.artists.isEmpty)
        #expect(response.playlists.isEmpty)
    }

    @Test("Parse response with only albums")
    func parseAlbumResults() {
        let data = self.makeSearchResponseData(songs: 0, albums: 2, artists: 0, playlists: 0)
        let response = SearchResponseParser.parse(data)

        #expect(response.songs.isEmpty)
        #expect(response.albums.count == 2)
    }

    @Test("Parse response with only artists")
    func parseArtistResults() {
        let data = self.makeSearchResponseData(songs: 0, albums: 0, artists: 2, playlists: 0)
        let response = SearchResponseParser.parse(data)

        #expect(response.songs.isEmpty)
        #expect(response.artists.count == 2)
    }

    @Test("Parse response with only playlists")
    func parsePlaylistResults() {
        let data = self.makeSearchResponseData(songs: 0, albums: 0, artists: 0, playlists: 2)
        let response = SearchResponseParser.parse(data)

        #expect(response.songs.isEmpty)
        #expect(response.playlists.count == 2)
    }

    @Test("Parse response with mixed results")
    func parseMixedResults() {
        let data = self.makeSearchResponseData(songs: 2, albums: 1, artists: 1, playlists: 1)
        let response = SearchResponseParser.parse(data)

        #expect(response.songs.count == 2)
        #expect(response.albums.count == 1)
        #expect(response.artists.count == 1)
        #expect(response.playlists.count == 1)
    }

    @Test("Song has correct video ID")
    func songHasVideoId() {
        let data = self.makeSearchResponseData(songs: 1, albums: 0, artists: 0, playlists: 0)
        let response = SearchResponseParser.parse(data)

        #expect(response.songs.first?.videoId == "video0")
    }

    @Test("Parse library artist result using library artist page type")
    func parseLibraryArtistResult() {
        let data: [String: Any] = [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "musicShelfRenderer": [
                                            "contents": [[
                                                "musicResponsiveListItemRenderer": [
                                                    "navigationEndpoint": [
                                                        "browseEndpoint": [
                                                            "browseId": "MPLAUC1234567890",
                                                            "browseEndpointContextSupportedConfigs": [
                                                                "browseEndpointContextMusicConfig": [
                                                                    "pageType": "MUSIC_PAGE_TYPE_LIBRARY_ARTIST",
                                                                ],
                                                            ],
                                                        ],
                                                    ],
                                                    "flexColumns": [
                                                        [
                                                            "musicResponsiveListItemFlexColumnRenderer": [
                                                                "text": ["runs": [["text": "Library Artist"]]],
                                                            ],
                                                        ],
                                                        [
                                                            "musicResponsiveListItemFlexColumnRenderer": [
                                                                "text": ["runs": [["text": "Artist"]]],
                                                            ],
                                                        ],
                                                    ],
                                                ],
                                            ]],
                                        ],
                                    ]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let response = SearchResponseParser.parse(data)

        #expect(response.artists.count == 1)
        #expect(response.artists.first?.id == "MPLAUC1234567890")
        #expect(response.artists.first?.name == "Library Artist")
        #expect(response.albums.isEmpty)
        #expect(response.playlists.isEmpty)
    }

    @Test("Parse itemSectionRenderer song with watch endpoint")
    func parseItemSectionRendererSongWithWatchEndpoint() {
        let data: [String: Any] = [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "itemSectionRenderer": [
                                            "contents": [[
                                                "musicResponsiveListItemRenderer": [
                                                    "flexColumns": [
                                                        [
                                                            "musicResponsiveListItemFlexColumnRenderer": [
                                                                "text": [
                                                                    "runs": [[
                                                                        "text": "Sad Girls",
                                                                        "navigationEndpoint": [
                                                                            "watchEndpoint": [
                                                                                "videoId": "VM0gR6GPs3k",
                                                                            ],
                                                                        ],
                                                                    ]],
                                                                ],
                                                            ],
                                                        ],
                                                        [
                                                            "musicResponsiveListItemFlexColumnRenderer": [
                                                                "text": [
                                                                    "runs": [[
                                                                        "text": "Song",
                                                                    ], [
                                                                        "text": " • ",
                                                                    ], [
                                                                        "text": "Bebe Rexha",
                                                                        "navigationEndpoint": [
                                                                            "browseEndpoint": [
                                                                                "browseId": "UC123",
                                                                            ],
                                                                        ],
                                                                    ]],
                                                                ],
                                                            ],
                                                        ],
                                                    ],
                                                ],
                                            ]],
                                        ],
                                    ]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let response = SearchResponseParser.parse(data)

        #expect(response.songs.count == 1)
        #expect(response.songs.first?.videoId == "VM0gR6GPs3k")
    }

    @Test("Parse card shelf watch endpoint result")
    func parseCardShelfWatchEndpointResult() {
        let data: [String: Any] = [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "musicCardShelfRenderer": [
                                            "title": [
                                                "runs": [[
                                                    "text": "Sad Girls",
                                                    "navigationEndpoint": [
                                                        "watchEndpoint": [
                                                            "videoId": "P8UqZ5IF-QE",
                                                        ],
                                                    ],
                                                ]],
                                            ],
                                        ],
                                    ]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let response = SearchResponseParser.parse(data)

        #expect(response.songs.count == 1)
        #expect(response.songs.first?.videoId == "P8UqZ5IF-QE")
    }

    @Test("Parse card shelf song's music video type")
    func parseCardShelfMusicVideoType() {
        let data: [String: Any] = [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "musicCardShelfRenderer": [
                                            "title": [
                                                "runs": [[
                                                    "text": "Wonderwall",
                                                    "navigationEndpoint": [
                                                        "watchEndpoint": [
                                                            "videoId": "6hzrDeceEKc",
                                                            "watchEndpointMusicSupportedConfigs": [
                                                                "watchEndpointMusicConfig": [
                                                                    "musicVideoType": "MUSIC_VIDEO_TYPE_OMV",
                                                                ],
                                                            ],
                                                        ],
                                                    ],
                                                ]],
                                            ],
                                        ],
                                    ]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let response = SearchResponseParser.parse(data)

        #expect(response.songs.first?.videoId == "6hzrDeceEKc")
        #expect(response.songs.first?.musicVideoType == .omv)
    }

    @Test("Parse card keeps its subtitle and related rows")
    func parseCardSubtitleAndRelatedRows() {
        let data: [String: Any] = [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "musicCardShelfRenderer": [
                                            "title": [
                                                "runs": [[
                                                    "text": "Oasis",
                                                    "navigationEndpoint": [
                                                        "browseEndpoint": ["browseId": "UC-oasis"],
                                                    ],
                                                ]],
                                            ],
                                            "subtitle": [
                                                "runs": [
                                                    ["text": "Artist"],
                                                    ["text": " • "],
                                                    ["text": "32M monthly audience"],
                                                ],
                                            ],
                                            "contents": self.makeSongItems(count: 1),
                                        ],
                                    ]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let response = SearchResponseParser.parse(data)

        #expect(response.topResult?.item.id == "artist-UC-oasis")
        #expect(response.topResult?.subtitle == "Artist • 32M monthly audience")
        #expect(response.topResult?.relatedItems.map(\.id) == ["song-video0"])
        #expect(response.allItems.first?.id == "artist-UC-oasis")
    }

    @Test("Parse keeps YouTube Music's section order")
    func parseKeepsSectionOrder() {
        let data: [String: Any] = [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [
                                        ["musicShelfRenderer": ["contents": self.makeSongItems(count: 1)]],
                                        ["musicShelfRenderer": ["contents": self.makeArtistItems(count: 1)]],
                                    ],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let response = SearchResponseParser.parse(data)

        #expect(response.allItems.map(\.id) == ["song-video0", "artist-UC0"])
    }

    @Test("Song row without an artist byline takes the artist from its play label")
    func parseSongArtistFromPlayLabel() {
        let data: [String: Any] = [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "musicShelfRenderer": [
                                            "contents": [[
                                                "musicResponsiveListItemRenderer": [
                                                    "playlistItemData": ["videoId": "Xk_vH2uOb2c"],
                                                    "flexColumns": [
                                                        ["musicResponsiveListItemFlexColumnRenderer": [
                                                            "text": ["runs": [["text": "hey boyyy"]]],
                                                        ]],
                                                        ["musicResponsiveListItemFlexColumnRenderer": [
                                                            "text": ["runs": [
                                                                ["text": "Song"],
                                                                ["text": " • "],
                                                                ["text": "4:39"],
                                                            ]],
                                                        ]],
                                                    ],
                                                    "overlay": [
                                                        "musicItemThumbnailOverlayRenderer": [
                                                            "content": [
                                                                "musicPlayButtonRenderer": [
                                                                    "accessibilityPlayData": [
                                                                        "accessibilityData": [
                                                                            "label": "Play hey boyyy - Slayyyter",
                                                                        ],
                                                                    ],
                                                                ],
                                                            ],
                                                        ],
                                                    ],
                                                ],
                                            ]],
                                        ],
                                    ]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let song = SearchResponseParser.parse(data).songs.first

        #expect(song?.artists.map(\.name) == ["Slayyyter"])
    }

    @Test("Card song item names its artist from the card's byline")
    func parseCardSongArtist() {
        let data: [String: Any] = [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "musicCardShelfRenderer": [
                                            "title": [
                                                "runs": [[
                                                    "text": "Wonderwall",
                                                    "navigationEndpoint": [
                                                        "watchEndpoint": ["videoId": "6hzrDeceEKc"],
                                                    ],
                                                ]],
                                            ],
                                            "subtitle": [
                                                "runs": [
                                                    ["text": "Song"],
                                                    ["text": " • "],
                                                    [
                                                        "text": "Oasis",
                                                        "navigationEndpoint": [
                                                            "browseEndpoint": ["browseId": "UC-oasis"],
                                                        ],
                                                    ],
                                                    ["text": " • "],
                                                    ["text": "1.7B plays"],
                                                ],
                                            ],
                                        ],
                                    ]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let card = SearchResponseParser.parse(data).topResult

        #expect(card?.item.subtitle == "Oasis")
    }

    // MARK: - Helpers

    private func makeSearchResponseData(songs: Int, albums: Int, artists: Int, playlists: Int) -> [String: Any] {
        var contents: [[String: Any]] = []

        if songs > 0 {
            contents.append(["musicShelfRenderer": ["contents": self.makeSongItems(count: songs)]])
        }
        if albums > 0 {
            contents.append(["musicShelfRenderer": ["contents": self.makeAlbumItems(count: albums)]])
        }
        if artists > 0 {
            contents.append(["musicShelfRenderer": ["contents": self.makeArtistItems(count: artists)]])
        }
        if playlists > 0 {
            contents.append(["musicShelfRenderer": ["contents": self.makePlaylistItems(count: playlists)]])
        }

        return [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": contents,
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]
    }

    // MARK: - The filtered searches, one chip each

    /// One response carrying every kind a filtered search can return.
    ///
    /// `YTMusicClient.search(query:filter:)` sends one request per chip and parses it with the matching
    /// `parse…Only`; the rows a chip must not show arrive in the same shelf, so each parse has to pick
    /// its own kind out rather than take whatever it is given.
    private func makeFilteredSearchData() -> [String: Any] {
        [
            "contents": [
                "tabbedSearchResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "musicShelfRenderer": [
                                            "contents": self.makeSongItems(count: 1)
                                                + self.makeAlbumItems(count: 1)
                                                + self.makeArtistItems(count: 1)
                                                + self.makePlaylistItems(count: 1)
                                                + [self.makePodcastItem()],
                                        ],
                                    ]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]
    }

    private func makePodcastItem() -> [String: Any] {
        [
            "musicResponsiveListItemRenderer": [
                "navigationEndpoint": [
                    "browseEndpoint": ["browseId": "MPSPP1234567890"],
                ],
                "flexColumns": [
                    ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "A Show"]]]]],
                    ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "An Author"]]]]],
                ],
            ],
        ]
    }

    @Test("The albums chip parses album rows and only album rows")
    func filteredAlbumsOnly() {
        let (albums, _) = SearchResponseParser.parseAlbumsOnly(self.makeFilteredSearchData())

        #expect(albums.count == 1)
    }

    @Test("The artists chip parses artist rows and only artist rows")
    func filteredArtistsOnly() {
        let (artists, _) = SearchResponseParser.parseArtistsOnly(self.makeFilteredSearchData())

        #expect(artists.count == 1)
    }

    @Test("The playlist chips parse playlist rows and only playlist rows")
    func filteredPlaylistsOnly() {
        // Featured and community playlists are one parse: both chips ask for playlists and the
        // response's own rows say which kind each one is.
        let (playlists, _) = SearchResponseParser.parsePlaylistsOnly(self.makeFilteredSearchData())

        #expect(playlists.count == 1)
    }

    @Test("The podcasts chip parses show rows and only show rows")
    func filteredPodcastsOnly() {
        let (podcasts, _) = SearchResponseParser.parsePodcastsOnly(self.makeFilteredSearchData())

        #expect(podcasts.count == 1)
        #expect(podcasts.first?.title == "A Show")
    }

    private func makeSongItems(count: Int) -> [[String: Any]] {
        (0 ..< count).map { i in
            [
                "musicResponsiveListItemRenderer": [
                    "playlistItemData": ["videoId": "video\(i)"],
                    "flexColumns": [
                        ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "Song \(i)"]]]]],
                        ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "Artist"]]]]],
                    ],
                ],
            ]
        }
    }

    private func makeAlbumItems(count: Int) -> [[String: Any]] {
        (0 ..< count).map { i in
            [
                "musicResponsiveListItemRenderer": [
                    "navigationEndpoint": ["browseEndpoint": ["browseId": "MPRE\(i)"]],
                    "flexColumns": [
                        ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "Album \(i)"]]]]],
                    ],
                ],
            ]
        }
    }

    private func makeArtistItems(count: Int) -> [[String: Any]] {
        (0 ..< count).map { i in
            [
                "musicResponsiveListItemRenderer": [
                    "navigationEndpoint": ["browseEndpoint": ["browseId": "UC\(i)"]],
                    "flexColumns": [
                        ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "Artist \(i)"]]]]],
                    ],
                ],
            ]
        }
    }

    private func makePlaylistItems(count: Int) -> [[String: Any]] {
        (0 ..< count).map { i in
            [
                "musicResponsiveListItemRenderer": [
                    "navigationEndpoint": ["browseEndpoint": ["browseId": "VL\(i)"]],
                    "flexColumns": [
                        ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "Playlist \(i)"]]]]],
                    ],
                ],
            ]
        }
    }
}
