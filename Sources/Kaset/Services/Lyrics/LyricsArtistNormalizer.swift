import Foundation

enum LyricsArtistNormalizer {
    static func normalizeForSearch(_ artist: String) -> String {
        var normalized = artist
            .folding(options: [.diacriticInsensitive], locale: .current)
            .lowercased()

        // Remove explicit year suffixes often embedded in artist labels.
        normalized = normalized.replacingOccurrences(
            of: #"\s*\(\d{4}\)\s*"#,
            with: " ",
            options: .regularExpression
        )

        // Normalize conjunctions commonly used for multiple artists across locales.
        normalized = normalized.replacingOccurrences(
            of: #"\b(?:und|et|y)\b"#,
            with: " and ",
            options: [.regularExpression, .caseInsensitive]
        )
        normalized = normalized.replacingOccurrences(of: " & ", with: " and ")

        // Harmonize separators so matching behaves consistently.
        normalized = normalized.replacingOccurrences(
            of: #"\s*[,;/|]+\s*"#,
            with: ", ",
            options: .regularExpression
        )

        normalized = normalized.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        )
        normalized = normalized.replacingOccurrences(
            of: #"\s*,\s*"#,
            with: ", ",
            options: .regularExpression
        )

        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))
        return normalized.trimmingCharacters(in: trimSet)
    }

    static func artistComponents(_ artist: String) -> Set<String> {
        let normalized = Self.normalizeForSearch(artist)
        guard !normalized.isEmpty else { return [] }

        let normalizedWithDelimiters = normalized
            .replacingOccurrences(of: " and ", with: ", ")
            .replacingOccurrences(of: #"\s*,\s*"#, with: ",", options: .regularExpression)

        return Set(
            normalizedWithDelimiters
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    static func normalizeTitleForSearch(_ title: String) -> String {
        var normalized = title
            .folding(options: [.diacriticInsensitive], locale: .current)
            .lowercased()

        // Strip parenthesized and bracketed official video / visualizer labels.
        for pattern in [
            #"\s*[\(\[](?:official\s+)?(?:lyric\s+)?video[\)\]]\s*"#,
            #"\s*[\(\[](?:official\s+)?(?:lyric\s+)?visualizer[\)\]]\s*"#,
        ] {
            normalized = normalized.replacingOccurrences(
                of: pattern,
                with: " ",
                options: [.regularExpression, .caseInsensitive]
            )
        }

        normalized = normalized.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        )

        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The title as the song's identity, with the credits and release tags that follow a name
    /// removed: `Song (feat. X)`, `Song - Remastered 2011`, `Song [Live]` are all `Song`.
    ///
    /// Unlike ``normalizeTitleForSearch(_:)`` this is not a query — it is what a candidate has to
    /// equal to be the same song, so only the decorations that cannot be part of a name go: a
    /// parenthesised group or a dash suffix is dropped when it opens with one of
    /// ``titleDecorationWords``, and anything else (`Song (Pt. 2)`) is kept.
    static func normalizeTitleForMatching(_ title: String) -> String {
        var normalized = Self.normalizeTitleForSearch(title)
            .replacingOccurrences(of: " – ", with: " - ")
            .replacingOccurrences(of: " — ", with: " - ")

        normalized = Self.removingDecoratedGroups(from: normalized)
        normalized = Self.removingDecoratedSuffix(from: normalized)

        normalized = normalized.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        )

        let trimSet = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-–—,;\u{00A0}"))
        return normalized.trimmingCharacters(in: trimSet)
    }

    /// Words a subtitle or a dash suffix can open with without naming another song.
    private static let titleDecorationWords: Set<String> = [
        "feat", "ft", "featuring", "with", "prod", "produced",
        "remaster", "remastered", "remasterd", "version", "edit", "mix", "remix",
        "mono", "stereo", "explicit", "clean", "deluxe", "bonus", "single",
        "album", "soundtrack", "from", "live", "acoustic", "demo", "radio",
        "extended", "original", "official", "audio", "video", "visualizer",
        "lyrics", "instrumental", "sped", "slowed", "nightcore",
    ]

    /// Whether a subtitle or suffix opens with a decoration word.
    private static func isDecoration(_ text: String) -> Bool {
        let firstWord = text.lowercased().split { character in
            character == " " || character == "." || character == "-" || character == ","
        }.first
        guard let firstWord else { return false }
        return Self.titleDecorationWords.contains(String(firstWord))
    }

    /// Drops every `(…)` or `[…]` group that opens with a decoration word.
    private static func removingDecoratedGroups(from text: String) -> String {
        var result = ""
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]
            guard character == "(" || character == "[" else {
                result.append(character)
                index = text.index(after: index)
                continue
            }

            let closing: Character = character == "(" ? ")" : "]"
            guard let end = text[index...].firstIndex(of: closing) else {
                result.append(character)
                index = text.index(after: index)
                continue
            }

            let content = text[text.index(after: index)..<end]
            if !Self.isDecoration(String(content)) {
                result.append(contentsOf: text[index...end])
            }
            index = text.index(after: end)
        }

        return result
    }

    /// Drops trailing `- …` segments that open with a decoration word.
    private static func removingDecoratedSuffix(from text: String) -> String {
        var segments = text.components(separatedBy: " - ")
        while segments.count > 1, Self.isDecoration(segments[segments.count - 1]) {
            segments.removeLast()
        }
        return segments.joined(separator: " - ")
    }
}
