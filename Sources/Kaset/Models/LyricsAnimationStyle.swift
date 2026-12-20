import Foundation

// MARK: - LyricsAnimationStyle

/// How a word-synced lyric line lights up as it is sung.
///
/// Three looks, because they answer different questions. `appleMusic` is the wipe the panel and
/// the player shipped with: a softly feathered gradient, a halo, and one slow crest of emphasis
/// riding the fill edge. `betterLyrics` ports the combined swipe, word wobble and staggered
/// per-letter wave of the Better Lyrics renderer (<https://github.com/better-lyrics/better-lyrics>;
/// its engine lives in <https://github.com/better-lyrics/braccato>), where a word moves as it is
/// sung and a word held for a long time details itself differently from a short one. `braccato`
/// is the look of the Braccato demo itself: its own timing offset, raw word durations, lift-only
/// wobble, long-word-only shrinking glow, `1500 ms` long-word threshold, and staggered line-synced
/// words.
///
/// The two rich styles are Swift ports of Braccato (<https://github.com/better-lyrics/braccato>),
/// Copyright (c) 2025 Better Lyrics, MIT; the notice is in `THIRD-PARTY-NOTICES.md`.
///
/// All are drawn from the same word timings and the same measured layout; only the envelopes,
/// windows and layers differ. See
/// [ADR-0036](../../docs/adr/0036-lyrics-word-animation-styles.md) and
/// [ADR-0037](../../docs/adr/0037-braccato-lyrics-style.md).
enum LyricsAnimationStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Better Lyrics' rich-sync look: a crisp highlight that overshoots each word, a small pop of
    /// the whole word, and a wave through its letters.
    case betterLyrics

    /// Apple Music's look: a soft feathered wipe, a halo, and one crest of emphasis per word.
    case appleMusic

    /// The Braccato demo's look: raw word durations on its own timing offset, a crisp swipe, a
    /// small lift-only wobble with no pop, a staggered letter wave, a shrinking glow only on words
    /// held past 1.5 s, and line-synced words that fade in one after another.
    case braccato

    /// The style a reader gets before choosing one.
    static let standard: LyricsAnimationStyle = .betterLyrics

    var id: String {
        self.rawValue
    }

    var displayName: String {
        switch self {
        case .betterLyrics: String(localized: "Better Lyrics")
        case .appleMusic: String(localized: "Apple Music")
        case .braccato: String(localized: "Braccato")
        }
    }

    /// The word windows and line schedule this style is timed by. Better Lyrics and Apple Music
    /// share the app's standard windows; Braccato carries its own timing offset, raw word durations
    /// and line-change boundaries.
    var karaokeTiming: KaraokeTiming {
        self == .braccato ? .braccato : .standard
    }

    var detail: String {
        switch self {
        case .betterLyrics:
            String(localized: "A crisp highlight that sweeps each word, a small pop, and a wave through its letters that swells on a word held a long time.")
        case .appleMusic:
            String(localized: "A soft sweep with a glow, and one slow rise per word.")
        case .braccato:
            String(localized: "A crisp sweep, a small upward lift on each word, a letter wave, and a glow on a word held past 1.5 s.")
        }
    }
}
