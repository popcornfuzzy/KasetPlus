import Foundation

/// Parser for radio content outside the home feed's shelves.
enum RadioParser {
    /// Parses the artists in the account's library into radio cards.
    ///
    /// Each artist row carries its own station behind the menu's "Start mix" entry, as an `RDEM…`
    /// playlist ID. That is the artist's endless mix, which is what the row's radio action plays.
    static func parseArtistRadios(_ data: [String: Any]) -> [HomeSectionItem] {
        var items: [HomeSectionItem] = []
        var seenPlaylistIds: Set<String> = []

        for row in self.responsiveRows(in: data) {
            guard let name = ParsingHelpers.extractTitleFromFlexColumns(row),
                  let radioPlaylistId = self.radioPlaylistId(in: row),
                  seenPlaylistIds.insert(radioPlaylistId).inserted
            else { continue }

            let thumbnailURL = ParsingHelpers.extractThumbnails(from: row)
                .last
                .flatMap { URL(string: $0) }

            items.append(.playlist(Playlist(
                id: radioPlaylistId,
                title: name,
                description: nil,
                thumbnailURL: thumbnailURL,
                trackCount: nil,
                author: nil
            )))
        }

        return items
    }

    /// The `RDEM…` playlist behind a row's "Start mix" menu entry.
    private static func radioPlaylistId(in row: [String: Any]) -> String? {
        guard let menu = row["menu"] as? [String: Any],
              let menuRenderer = menu["menuRenderer"] as? [String: Any],
              let entries = menuRenderer["items"] as? [[String: Any]]
        else {
            return nil
        }

        for entry in entries {
            guard let item = entry["menuNavigationItemRenderer"] as? [String: Any],
                  let endpoint = item["navigationEndpoint"] as? [String: Any],
                  let watchPlaylist = endpoint["watchPlaylistEndpoint"] as? [String: Any],
                  let playlistId = watchPlaylist["playlistId"] as? String,
                  playlistId.hasPrefix("RDEM")
            else {
                continue
            }
            return playlistId
        }

        return nil
    }

    /// Every responsive list row in the response, in document order.
    private static func responsiveRows(in data: [String: Any]) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        self.collectResponsiveRows(from: data, into: &rows)
        return rows
    }

    private static func collectResponsiveRows(from node: Any, into rows: inout [[String: Any]]) {
        if let dictionary = node as? [String: Any] {
            if let row = dictionary["musicResponsiveListItemRenderer"] as? [String: Any] {
                rows.append(row)
            }
            for value in dictionary.values {
                self.collectResponsiveRows(from: value, into: &rows)
            }
        } else if let array = node as? [Any] {
            for value in array {
                self.collectResponsiveRows(from: value, into: &rows)
            }
        }
    }
}
