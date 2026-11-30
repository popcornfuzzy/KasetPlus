import CryptoKit
import Foundation

// MARK: - ParsingHelpers

/// Provides common utility methods for parsing YouTube Music API responses.
enum ParsingHelpers {
    private static let artistPageTypes: Set<String> = [
        "MUSIC_PAGE_TYPE_ARTIST",
        "MUSIC_PAGE_TYPE_USER_CHANNEL",
        "MUSIC_PAGE_TYPE_LIBRARY_ARTIST",
    ]

    // MARK: - Stable ID Generation

    /// Generates a stable, deterministic ID from content components.
    /// This avoids SwiftUI identity churn caused by UUID() regeneration on refresh.
    /// - Parameters:
    ///   - title: Primary identifying text (section/item title)
    ///   - components: Additional identifying components (first item ID, index, etc.)
    /// - Returns: A stable hex string ID derived from the content hash
    static func stableId(title: String, components: String...) -> String {
        var combined = title
        for component in components {
            combined += "|" + component
        }
        let data = Data(combined.utf8)
        let hash = SHA256.hash(data: data)
        // Use first 16 bytes (32 hex chars) for a compact but collision-resistant ID
        return hash.prefix(16).compactMap { String(format: "%02x", $0) }.joined()
    }

    /// Keywords used to identify chart sections for special rendering.
    static let chartKeywords = [
        "chart",
        "charts",
        "top 100",
        "top 50",
        "trending",
        "daily top",
        "weekly top",
    ]

    /// Checks if a section title indicates a chart section.
    static func isChartSection(_ title: String) -> Bool {
        let lowercased = title.lowercased()
        return self.chartKeywords.contains { lowercased.contains($0) }
    }

    /// Normalizes a URL string by adding https: prefix to protocol-relative URLs.
    static func normalizeURL(_ urlString: String) -> String {
        if urlString.hasPrefix("//") {
            return "https:" + urlString
        }
        return urlString
    }

    /// Extracts thumbnail URLs from various YouTube Music API data structures.
    static func extractThumbnails(from data: [String: Any]) -> [String] {
        if let thumbnail = data["thumbnail"] as? [String: Any] {
            // Try musicThumbnailRenderer (most common)
            if let musicThumbnailRenderer = thumbnail["musicThumbnailRenderer"] as? [String: Any],
                let thumbData = musicThumbnailRenderer["thumbnail"] as? [String: Any],
                let thumbnails = thumbData["thumbnails"] as? [[String: Any]]
            {
                return thumbnails.compactMap { $0["url"] as? String }.map(self.normalizeURL)
            }

            // Try croppedSquareThumbnailRenderer (used in library playlists)
            if let croppedRenderer = thumbnail["croppedSquareThumbnailRenderer"] as? [String: Any],
                let thumbnails = croppedRenderer["thumbnail"] as? [String: Any],
                let thumbList = thumbnails["thumbnails"] as? [[String: Any]]
            {
                return thumbList.compactMap { $0["url"] as? String }.map(self.normalizeURL)
            }

            // Direct thumbnails array
            if let thumbnails = thumbnail["thumbnails"] as? [[String: Any]] {
                return thumbnails.compactMap { $0["url"] as? String }.map(self.normalizeURL)
            }
        }

        // Try thumbnailRenderer at top level (some playlist formats)
        if let thumbnailRenderer = data["thumbnailRenderer"] as? [String: Any] {
            if let musicThumbnailRenderer = thumbnailRenderer["musicThumbnailRenderer"]
                as? [String: Any],
                let thumbData = musicThumbnailRenderer["thumbnail"] as? [String: Any],
                let thumbnails = thumbData["thumbnails"] as? [[String: Any]]
            {
                return thumbnails.compactMap { $0["url"] as? String }.map(self.normalizeURL)
            }

            if let croppedRenderer = thumbnailRenderer["croppedSquareThumbnailRenderer"]
                as? [String: Any],
                let thumbnails = croppedRenderer["thumbnail"] as? [String: Any],
                let thumbList = thumbnails["thumbnails"] as? [[String: Any]]
            {
                return thumbList.compactMap { $0["url"] as? String }.map(self.normalizeURL)
            }
        }

        // Try foregroundThumbnail (used by some album/artist headers)
        if let foregroundThumbnail = data["foregroundThumbnail"] as? [String: Any] {
            if let musicThumbnailRenderer = foregroundThumbnail["musicThumbnailRenderer"]
                as? [String: Any],
                let thumbData = musicThumbnailRenderer["thumbnail"] as? [String: Any],
                let thumbnails = thumbData["thumbnails"] as? [[String: Any]]
            {
                return thumbnails.compactMap { $0["url"] as? String }.map(self.normalizeURL)
            }
        }

        // Try direct thumbnails array at top level
        if let thumbnails = data["thumbnails"] as? [[String: Any]] {
            return thumbnails.compactMap { $0["url"] as? String }.map(self.normalizeURL)
        }

        return []
    }

    /// Extracts artists from subtitle data.
    ///
    /// A card's subtitle is not a byline alone: it is the card's whole second line — its content type
    /// ("Song", "Album"), the separators, sometimes the duration, the year or the view count. Taking
    /// every run made the card's own word for what it is an artist name, which is where a byline like
    /// "Song, Artist" came from. Runs that carry a browse endpoint are the artists; when none does (an
    /// uploaded track exposes its artist as plain text), the remaining text runs are used instead.
    static func extractArtists(from data: [String: Any]) -> [Artist] {
        guard let subtitleData = data["subtitle"] as? [String: Any],
              let runs = subtitleData["runs"] as? [[String: Any]]
        else {
            return []
        }

        var named: [(text: String, id: String?)] = []
        for (index, run) in runs.enumerated() {
            guard let text = run["text"] as? String,
                  !text.isEmpty,
                  !Self.isArtistSeparator(text),
                  // The card's content type heads the subtitle; an artist can be called "Artist"
                  // too, so only the leading run is read that way.
                  !Self.isMetadataText(text, includingContentType: index == 0)
            else { continue }
            let browseId = ((run["navigationEndpoint"] as? [String: Any])?["browseEndpoint"]
                as? [String: Any])?["browseId"] as? String
            named.append((text, browseId.flatMap { Artist.isNavigableId($0) ? $0 : nil }))
        }

        let navigable = named.compactMap { entry in
            entry.id.map { Artist(id: $0, name: entry.text) }
        }
        if !navigable.isEmpty {
            return navigable
        }

        // Uploaded tracks expose the artist as plain text with no browse endpoint; the remaining runs
        // are still the best byline there is.
        return named.map { entry in
            Artist(id: Self.stableId(title: "artist", components: entry.text), name: entry.text)
        }
    }

    /// Extracts subtitle text from data.
    /// Returns the full subtitle text including song counts (e.g., "Playlist • YouTube Music • 145 songs").
    static func extractSubtitle(from data: [String: Any]) -> String? {
        if let subtitleData = data["subtitle"] as? [String: Any],
            let runs = subtitleData["runs"] as? [[String: Any]]
        {
            let texts = runs.compactMap { $0["text"] as? String }
            let subtitle = texts.joined()
            return subtitle.isEmpty ? nil : subtitle
        }
        return nil
    }

    /// Extracts song count from subtitle data (e.g., "Playlist • 145 songs" → 145).
    static func extractSongCountFromSubtitle(from data: [String: Any]) -> Int? {
        guard let subtitle = extractSubtitle(from: data) else { return nil }
        return Self.extractSongCount(from: subtitle)
    }

    /// Extracts title from runs data.
    static func extractTitle(from data: [String: Any], key: String = "title") -> String? {
        if let titleData = data[key] as? [String: Any],
            let runs = titleData["runs"] as? [[String: Any]],
            let firstRun = runs.first,
            let text = firstRun["text"] as? String
        {
            return text
        }
        return nil
    }

    /// Extracts video ID from various data structures.
    static func extractVideoId(from data: [String: Any]) -> String? {
        // Try playlistItemData
        if let playlistItemData = data["playlistItemData"] as? [String: Any],
            let videoId = playlistItemData["videoId"] as? String
        {
            return videoId
        }

        // Try navigationEndpoint
        if let endpoint = data["navigationEndpoint"] as? [String: Any],
            let watchEndpoint = endpoint["watchEndpoint"] as? [String: Any],
            let videoId = watchEndpoint["videoId"] as? String
        {
            return videoId
        }

        // Try overlay
        if let overlay = data["overlay"] as? [String: Any],
            let playButton = overlay["musicItemThumbnailOverlayRenderer"] as? [String: Any],
            let content = playButton["content"] as? [String: Any],
            let musicPlayButtonRenderer = content["musicPlayButtonRenderer"] as? [String: Any],
            let endpoint = musicPlayButtonRenderer["playNavigationEndpoint"] as? [String: Any],
            let watchEndpoint = endpoint["watchEndpoint"] as? [String: Any],
            let videoId = watchEndpoint["videoId"] as? String
        {
            return videoId
        }

        // Try flexColumns runs (search results often embed watchEndpoint here)
        if let flexColumns = data["flexColumns"] as? [[String: Any]] {
            for column in flexColumns {
                if let renderer = column["musicResponsiveListItemFlexColumnRenderer"]
                    as? [String: Any],
                    let text = renderer["text"] as? [String: Any],
                    let runs = text["runs"] as? [[String: Any]]
                {
                    for run in runs {
                        if let endpoint = run["navigationEndpoint"] as? [String: Any],
                            let watchEndpoint = endpoint["watchEndpoint"] as? [String: Any],
                            let videoId = watchEndpoint["videoId"] as? String
                        {
                            return videoId
                        }
                    }
                }
            }
        }

        return nil
    }

    /// Extracts the music video type from a navigation endpoint's watch configs.
    ///
    /// Search results embed it on the run that links the row or card:
    /// `watchEndpoint.watchEndpointMusicSupportedConfigs.watchEndpointMusicConfig.musicVideoType`.
    /// Used to tell an audio song from a music video when matching variants.
    static func extractMusicVideoType(from navigationEndpoint: [String: Any]?) -> MusicVideoType? {
        guard let watchEndpoint = navigationEndpoint?["watchEndpoint"] as? [String: Any],
              let configs = watchEndpoint["watchEndpointMusicSupportedConfigs"] as? [String: Any],
              let musicConfig = configs["watchEndpointMusicConfig"] as? [String: Any],
              let typeString = musicConfig["musicVideoType"] as? String
        else { return nil }

        return MusicVideoType(rawValue: typeString)
    }

    /// Extracts the music video type from flex-column runs' watch endpoints.
    static func extractMusicVideoTypeFromFlexColumns(_ data: [String: Any]) -> MusicVideoType? {
        guard let flexColumns = data["flexColumns"] as? [[String: Any]] else { return nil }

        for column in flexColumns {
            guard let renderer = column["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
                  let text = renderer["text"] as? [String: Any],
                  let runs = text["runs"] as? [[String: Any]]
            else { continue }

            for run in runs {
                if let type = Self.extractMusicVideoType(from: run["navigationEndpoint"] as? [String: Any]) {
                    return type
                }
            }
        }

        return nil
    }

    /// Extracts a row's music video type from whichever endpoint the row carries.
    ///
    /// A row puts the type in one of three places depending on the surface: its own
    /// `navigationEndpoint` (playlist and artist rows), the overlay play button's
    /// `playNavigationEndpoint` (a card), or a flex column's run (search rows). Reading only one
    /// of them left the other surfaces' entries without a type, so they were never recognised as
    /// music videos and never matched to their song version.
    static func extractMusicVideoType(fromRow data: [String: Any]) -> MusicVideoType? {
        if let type = Self.extractMusicVideoType(from: data["navigationEndpoint"] as? [String: Any]) {
            return type
        }

        for key in ["overlay", "thumbnailOverlay"] {
            guard let overlay = data[key] as? [String: Any],
                  let thumbnailOverlay = overlay["musicItemThumbnailOverlayRenderer"] as? [String: Any],
                  let content = thumbnailOverlay["content"] as? [String: Any],
                  let playButton = content["musicPlayButtonRenderer"] as? [String: Any]
            else { continue }

            if let type = Self.extractMusicVideoType(from: playButton["playNavigationEndpoint"] as? [String: Any]) {
                return type
            }
        }

        return Self.extractMusicVideoTypeFromFlexColumns(data)
    }

    /// Extracts browse ID from navigation endpoint.
    static func extractBrowseId(from data: [String: Any]) -> String? {
        if let endpoint = data["navigationEndpoint"] as? [String: Any],
            let browseEndpoint = endpoint["browseEndpoint"] as? [String: Any],
            let browseId = browseEndpoint["browseId"] as? String
        {
            return browseId
        }
        return nil
    }

    /// Extracts page type from a browse endpoint.
    static func extractPageType(from browseEndpoint: [String: Any]) -> String? {
        if let contextConfigs = browseEndpoint["browseEndpointContextSupportedConfigs"]
            as? [String: Any],
            let musicConfig = contextConfigs["browseEndpointContextMusicConfig"] as? [String: Any],
            let type = musicConfig["pageType"] as? String
        {
            return type
        }
        return nil
    }

    /// Returns whether the page type represents an artist destination.
    static func isArtistPageType(_ pageType: String?) -> Bool {
        guard let pageType else { return false }
        return Self.artistPageTypes.contains(pageType)
    }

    /// Extracts duration from flex columns or fixed columns.
    static func extractDurationFromFlexColumns(_ data: [String: Any]) -> TimeInterval? {
        // Try fixedColumns first (most common for playlist/album tracks)
        if let fixedColumns = data["fixedColumns"] as? [[String: Any]] {
            for column in fixedColumns {
                if let renderer = column["musicResponsiveListItemFixedColumnRenderer"]
                    as? [String: Any],
                    let text = renderer["text"] as? [String: Any],
                    let runs = text["runs"] as? [[String: Any]],
                    let firstRun = runs.first,
                    let durationText = firstRun["text"] as? String
                {
                    return self.parseDuration(durationText)
                }
            }
        }

        // Try flexColumns (artist page top songs often have duration in a combined column)
        if let flexColumns = data["flexColumns"] as? [[String: Any]] {
            for column in flexColumns.reversed() {
                if let renderer = column["musicResponsiveListItemFlexColumnRenderer"]
                    as? [String: Any],
                    let text = renderer["text"] as? [String: Any],
                    let runs = text["runs"] as? [[String: Any]]
                {
                    // Check all runs (duration is often the last run in "Artist • Album • 3:45")
                    // Skip runs with navigationEndpoint to avoid matching album titles like "4:44"
                    for run in runs.reversed() {
                        if let durationText = run["text"] as? String,
                            run["navigationEndpoint"] == nil,
                            let duration = self.parseDuration(durationText)
                        {
                            return duration
                        }
                    }
                }
            }
        }

        // Try overlay play button for duration (used on some artist pages)
        if let overlay = data["overlay"] as? [String: Any],
            let musicItemThumbnailOverlay = overlay["musicItemThumbnailOverlayRenderer"]
                as? [String: Any],
            let content = musicItemThumbnailOverlay["content"] as? [String: Any],
            let musicPlayButton = content["musicPlayButtonRenderer"] as? [String: Any],
            let accessibilityData = musicPlayButton["accessibilityPlayData"] as? [String: Any],
            let accessibilityLabel = accessibilityData["accessibilityData"] as? [String: Any],
            let label = accessibilityLabel["label"] as? String
        {
            // Extract duration from accessibility label like "Play Billie Jean by Michael Jackson, 4 minutes, 55 seconds"
            if let duration = extractDurationFromAccessibilityLabel(label) {
                return duration
            }
        }

        return nil
    }

    /// Extracts duration from accessibility label text.
    /// Handles formats like "4 minutes, 55 seconds" or "4:55"
    private static func extractDurationFromAccessibilityLabel(_ label: String) -> TimeInterval? {
        // Try "X minutes, Y seconds" format
        let minutePattern = #"(\d+)\s*minutes?"#
        let secondPattern = #"(\d+)\s*seconds?"#

        var minutes = 0
        var seconds = 0

        if let minuteRegex = try? NSRegularExpression(
            pattern: minutePattern, options: .caseInsensitive),
            let minuteMatch = minuteRegex.firstMatch(
                in: label, range: NSRange(label.startIndex..., in: label)),
            let minuteRange = Range(minuteMatch.range(at: 1), in: label)
        {
            minutes = Int(label[minuteRange]) ?? 0
        }

        if let secondRegex = try? NSRegularExpression(
            pattern: secondPattern, options: .caseInsensitive),
            let secondMatch = secondRegex.firstMatch(
                in: label, range: NSRange(label.startIndex..., in: label)),
            let secondRange = Range(secondMatch.range(at: 1), in: label)
        {
            seconds = Int(label[secondRange]) ?? 0
        }

        if minutes > 0 || seconds > 0 {
            return TimeInterval(minutes * 60 + seconds)
        }

        return nil
    }

    /// Parses a duration string (e.g., "3:45") into seconds.
    static func parseDuration(_ text: String) -> TimeInterval? {
        let components = text.split(separator: ":").compactMap { Int($0) }
        if components.count == 2 {
            return TimeInterval(components[0] * 60 + components[1])
        } else if components.count == 3 {
            return TimeInterval(components[0] * 3600 + components[1] * 60 + components[2])
        }
        return nil
    }

    /// Extracts subtitle from flex columns.
    /// Returns the full subtitle text including song counts (e.g., "Playlist • YouTube Music • 145 songs").
    static func extractSubtitleFromFlexColumns(_ data: [String: Any]) -> String? {
        if let flexColumns = data["flexColumns"] as? [[String: Any]],
            flexColumns.count > 1,
            let secondColumn = flexColumns[safe: 1],
            let renderer = secondColumn["musicResponsiveListItemFlexColumnRenderer"]
                as? [String: Any],
            let text = renderer["text"] as? [String: Any],
            let runs = text["runs"] as? [[String: Any]]
        {
            let subtitle = runs.compactMap { $0["text"] as? String }.joined()
            return subtitle.isEmpty ? nil : subtitle
        }
        return nil
    }

    /// Extracts song count from flex columns subtitle (e.g., "Playlist • 145 songs" → 145).
    static func extractSongCountFromFlexColumns(_ data: [String: Any]) -> Int? {
        guard let subtitle = extractSubtitleFromFlexColumns(data) else { return nil }
        return Self.extractSongCount(from: subtitle)
    }

    /// Strips song count patterns from a string (e.g., " • 145 songs" or " • 2,429 tracks").
    /// The song count is typically displayed separately in the UI from the actual parsed count.
    static func stripSongCountPattern(from text: String) -> String {
        var result = text.replacingOccurrences(
            of: #" • [\d,]+ (?:songs?|tracks?)"#,
            with: "",
            options: .regularExpression
        )

        // Also strip leading " • " if the result starts with it
        if result.hasPrefix(" • ") {
            result = String(result.dropFirst(3))
        }

        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Extracts song count from subtitle text (e.g., "Playlist • YouTube Music • 145 songs" → 145).
    static func extractSongCount(from text: String) -> Int? {
        // Match patterns like "145 songs", "1 song", or "2,429 tracks"
        guard
            let regex = try? NSRegularExpression(
                pattern: #"([\d,]+)\s+(?:songs?|tracks?)"#,
                options: .caseInsensitive
            ),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let countRange = Range(match.range(at: 1), in: text)
        else {
            return nil
        }
        return Int(text[countRange].replacingOccurrences(of: ",", with: ""))
    }

    /// Extracts title from flex columns.
    static func extractTitleFromFlexColumns(_ data: [String: Any]) -> String? {
        if let flexColumns = data["flexColumns"] as? [[String: Any]],
            let firstColumn = flexColumns.first,
            let renderer = firstColumn["musicResponsiveListItemFlexColumnRenderer"]
                as? [String: Any],
            let text = renderer["text"] as? [String: Any],
            let runs = text["runs"] as? [[String: Any]],
            let firstRun = runs.first,
            let title = firstRun["text"] as? String
        {
            return title
        }
        return nil
    }

    /// Known content type keywords that should not be treated as artist names.
    private static let contentTypeKeywords: Set<String> = [
        "Song", "Video", "Album", "Playlist", "Artist", "Episode", "Podcast",
    ]

    /// Returns true for the separator runs that split byline text (e.g. " • ", " & ").
    static func isArtistSeparator(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "•" || trimmed == "&" || trimmed == "," || trimmed == "·"
    }

    /// Returns true for byline runs that carry metadata rather than an artist name
    /// (content type labels, durations, audience counts, song counts, years, etc.).
    static func isMetadataText(_ text: String, includingContentType: Bool = true) -> Bool {
        if (includingContentType && Self.contentTypeKeywords.contains(text))
            || Self.parseDuration(text) != nil
            || Self.extractSongCount(from: text) != nil
            || Self.isStandaloneYear(text)
        {
            return true
        }

        // A run that counts something — "1.8B views", "19M likes" — is a video's audience, and a song's
        // byline names none of it: the byline is the artist line.
        let lowercased = text.lowercased()
        let counts = [" views", " plays", " likes", " subscribers", "episodes"]
        return counts.contains { lowercased.contains($0) }
    }

    /// Returns true when a byline run is a standalone 4-digit year (e.g. "2026").
    static func isStandaloneYear(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 4,
            trimmed.allSatisfy(\.isNumber),
            let year = Int(trimmed)
        else {
            return false
        }

        return (1900...2100).contains(year)
    }

    /// Extracts artists from flex columns.
    ///
    /// Linked artists (those with a browse endpoint) are preferred. When no linked
    /// artist is found, plain-text runs are used as a fallback so uploaded songs —
    /// whose artist has no browse endpoint — still show an artist name in lists.
    static func extractArtistsFromFlexColumns(_ data: [String: Any]) -> [Artist] {
        var artists: [Artist] = []

        guard let flexColumns = data["flexColumns"] as? [[String: Any]],
            flexColumns.count > 1,
            let secondColumn = flexColumns[safe: 1],
            let renderer = secondColumn["musicResponsiveListItemFlexColumnRenderer"]
                as? [String: Any],
            let text = renderer["text"] as? [String: Any],
            let runs = text["runs"] as? [[String: Any]]
        else {
            return []
        }

        // First pass: collect artists that carry a navigable browse endpoint.
        for run in runs {
            if let artistName = run["text"] as? String,
                artistName != " • ", artistName != " & ", artistName != ", ",
                !artistName.isEmpty,
                // Skip content type keywords (Song, Video, etc.)
                !Self.contentTypeKeywords.contains(artistName)
            {
                // Only include items that have an artist browse endpoint.
                // This filters out metadata like view counts and years while
                // allowing both channel artists ("UC...") and library artists ("MPLAUC...").
                if let endpoint = run["navigationEndpoint"] as? [String: Any],
                    let browseEndpoint = endpoint["browseEndpoint"] as? [String: Any],
                    let browseId = browseEndpoint["browseId"] as? String,
                    Artist.isNavigableId(browseId)
                {
                    artists.append(Artist(id: browseId, name: artistName))
                }
            }
        }

        if !artists.isEmpty {
            return artists
        }

        // Second pass: uploaded songs often expose the artist as plain text with no
        // browse endpoint. Preserve the first plausible name so playlist rows do not
        // render with an empty artist line (the artist only appeared once playback
        // started and full metadata was fetched).
        for run in runs {
            guard run["navigationEndpoint"] == nil,
                let artistName = (run["text"] as? String)?.trimmingCharacters(
                    in: .whitespacesAndNewlines),
                !artistName.isEmpty,
                !Self.isArtistSeparator(artistName),
                !Self.isMetadataText(artistName)
            else { continue }

            return [
                Artist(
                    id: Self.stableId(title: "upload-artist", components: artistName),
                    name: artistName
                )
            ]
        }

        return []
    }

    /// Recovers the artist line from the row's play-button label ("Play {title} - {artist}").
    ///
    /// A song row's byline sometimes carries only its kind and duration, leaving the artist to this
    /// label; without it the row shows a track with nobody's name on it.
    static func extractArtistsFromPlayButtonLabel(_ data: [String: Any], title: String) -> [Artist] {
        guard let overlay = data["overlay"] as? [String: Any],
              let itemOverlay = overlay["musicItemThumbnailOverlayRenderer"] as? [String: Any],
              let content = itemOverlay["content"] as? [String: Any],
              let playButton = content["musicPlayButtonRenderer"] as? [String: Any],
              let playData = playButton["accessibilityPlayData"] as? [String: Any],
              let accessibility = playData["accessibilityData"] as? [String: Any],
              let label = accessibility["label"] as? String,
              label.hasPrefix("Play "),
              let titleRange = label.range(of: title)
        else { return [] }

        var remainder = String(label[titleRange.upperBound...])
            .trimmingCharacters(in: .whitespaces)
        for separator in ["- ", "by "] where remainder.hasPrefix(separator) {
            remainder = String(remainder.dropFirst(separator.count))
                .trimmingCharacters(in: .whitespaces)
        }

        // "…by Michael Jackson, 4 minutes, 55 seconds" ends in the length, not a name.
        if let duration = remainder.range(
            of: #", \d+ (?:minutes?|seconds?).*$"#,
            options: .regularExpression
        ) {
            remainder.removeSubrange(duration)
        }

        return remainder
            .components(separatedBy: " • ")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !Self.isMetadataText($0) && !Self.isArtistSeparator($0) }
            .map { Artist(id: Self.stableId(title: "artist", components: $0), name: $0) }
    }

    /// Extracts the play count from flex columns.
    ///
    /// An artist page's top songs give each track a column of its own for its plays ("1.6M plays"),
    /// between the artist and the album. The text is returned exactly as the API wrote it: the
    /// abbreviation ("1.6M") is the API's, not a number this side can re-format.
    static func extractPlayCountFromFlexColumns(_ data: [String: Any]) -> String? {
        guard let flexColumns = data["flexColumns"] as? [[String: Any]] else {
            return nil
        }

        for column in flexColumns {
            guard let renderer = column["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
                let text = renderer["text"] as? [String: Any],
                let runs = text["runs"] as? [[String: Any]]
            else {
                continue
            }

            let columnText = runs.compactMap { $0["text"] as? String }
                .joined()
                .trimmingCharacters(in: .whitespaces)
            guard columnText.lowercased().hasSuffix(" plays") else { continue }
            return columnText
        }

        return nil
    }

    /// Extracts album from flex columns.
    /// Album info is typically in the second or third flex column with a browseId starting with MPRE or OLAK.
    static func extractAlbumFromFlexColumns(_ data: [String: Any]) -> Album? {
        guard let flexColumns = data["flexColumns"] as? [[String: Any]] else {
            return nil
        }

        // Album is typically in the second or third column
        // Look through columns 1, 2, and 3 (indices 1, 2, 3) for album data
        for columnIndex in 1..<min(4, flexColumns.count) {
            guard let column = flexColumns[safe: columnIndex],
                let renderer = column["musicResponsiveListItemFlexColumnRenderer"]
                    as? [String: Any],
                let text = renderer["text"] as? [String: Any],
                let runs = text["runs"] as? [[String: Any]]
            else {
                continue
            }

            // Look for a run with a navigation endpoint pointing to an album
            for run in runs {
                guard let albumName = run["text"] as? String,
                    !albumName.isEmpty,
                    albumName != " • ", albumName != " & ", albumName != ", ",
                    let endpoint = run["navigationEndpoint"] as? [String: Any],
                    let browseEndpoint = endpoint["browseEndpoint"] as? [String: Any],
                    let browseId = browseEndpoint["browseId"] as? String,
                    browseId.hasPrefix("MPRE") || browseId.hasPrefix("OLAK")
                else {
                    continue
                }

                return Album(
                    id: browseId,
                    title: albumName,
                    artists: nil,
                    thumbnailURL: nil,
                    year: nil,
                    trackCount: nil
                )
            }
        }

        return nil
    }
}
