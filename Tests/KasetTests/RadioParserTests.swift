import Foundation
import Testing
@testable import Kaset

/// Tests for RadioParser's artist radio extraction.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct RadioParserTests {
    @Test("Artist rows become radio cards from their Start mix playlist")
    func parsesArtistRadios() {
        let data = Self.libraryArtistsResponse(rows: [
            Self.artistRow(name: "Test Artist One", radioPlaylistId: "RDEMmockArtistRadioOne"),
            Self.artistRow(name: "Test Artist Two", radioPlaylistId: "RDEMmockArtistRadioTwo"),
        ])

        let items = RadioParser.parseArtistRadios(data)

        #expect(items.count == 2)
        let first = items.first
        guard case let .playlist(firstPlaylist) = first else {
            Issue.record("Expected a playlist card for the artist radio")
            return
        }
        #expect(firstPlaylist.title == "Test Artist One")
        #expect(firstPlaylist.id == "RDEMmockArtistRadioOne")
        #expect(firstPlaylist.thumbnailURL?.absoluteString.hasSuffix("mock-thumb-test-artist-one.jpg") == true)
    }

    @Test("A row without an artist radio is skipped")
    func skipsRowsWithoutRadio() {
        let data = Self.libraryArtistsResponse(rows: [
            Self.artistRow(name: "Test Artist One", radioPlaylistId: "RDEMmockArtistRadioOne"),
            Self.artistRow(name: "Test Artist Two", radioPlaylistId: nil),
        ])

        let items = RadioParser.parseArtistRadios(data)

        #expect(items.count == 1)
        guard case let .playlist(playlist) = items.first else {
            Issue.record("Expected a playlist card for the artist radio")
            return
        }
        #expect(playlist.title == "Test Artist One")
    }

    @Test("The same radio playlist is listed once")
    func deduplicatesRadioPlaylists() {
        let data = Self.libraryArtistsResponse(rows: [
            Self.artistRow(name: "Test Artist One", radioPlaylistId: "RDEMmockArtistRadioOne"),
            Self.artistRow(name: "Test Artist One Again", radioPlaylistId: "RDEMmockArtistRadioOne"),
        ])

        let items = RadioParser.parseArtistRadios(data)

        #expect(items.count == 1)
    }

    // MARK: - Fixtures

    private static func libraryArtistsResponse(rows: [[String: Any]]) -> [String: Any] {
        [
            "contents": [
                "singleColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "musicShelfRenderer": [
                                            "title": ["runs": [["text": "Artists"]]],
                                            "contents": rows.map { ["musicResponsiveListItemRenderer": $0] },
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

    private static func artistRow(name: String, radioPlaylistId: String?) -> [String: Any] {
        var row: [String: Any] = [
            "flexColumns": [
                [
                    "musicResponsiveListItemFlexColumnRenderer": [
                        "text": ["runs": [["text": name]]],
                    ],
                ],
                [
                    "musicResponsiveListItemFlexColumnRenderer": [
                        "text": ["runs": [["text": "12 songs"]]],
                    ],
                ],
            ],
            "thumbnail": [
                "musicThumbnailRenderer": [
                    "thumbnail": [
                        "thumbnails": [[
                            "url": "https://example.test/mock-thumb-\(name.lowercased().replacingOccurrences(of: " ", with: "-")).jpg",
                        ]],
                    ],
                ],
            ],
        ]

        var menuItems: [[String: Any]] = [[
            "menuNavigationItemRenderer": [
                "navigationEndpoint": [
                    "watchPlaylistEndpoint": ["playlistId": "RDAOmockShuffle-\(name)"],
                ],
                "text": ["runs": [["text": "Shuffle play"]]],
            ],
        ]]

        if let radioPlaylistId {
            menuItems.append([
                "menuNavigationItemRenderer": [
                    "navigationEndpoint": [
                        "watchPlaylistEndpoint": ["playlistId": radioPlaylistId],
                    ],
                    "text": ["runs": [["text": "Start mix"]]],
                ],
            ])
        }

        row["menu"] = ["menuRenderer": ["items": menuItems]]
        return row
    }
}
