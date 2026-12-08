import Foundation

// MARK: - NowPlayingSidebarPage

/// Page the "Now Playing" right sidebar is showing.
///
/// The sidebar is the artwork-first alternative to the classic lyrics/queue panels (see
/// `SettingsManager.nowPlayingSidebarEnabled`). `overview` is the sidebar itself — artwork with
/// animated canvas, a live three-line lyric preview and the next song — and the cards (and the
/// transport's own buttons) expand into the full lyrics, transcript and queue experiences.
enum NowPlayingSidebarPage: String, CaseIterable, Hashable, Sendable {
    /// The sidebar itself: artwork, lyric window, next song.
    case overview
    /// The lyric window opened into the full sheet.
    case lyrics
    /// A podcast episode's transcript. It is the lyrics page's place on an episode: the transport's
    /// lyrics button opens this instead, because an episode has no lyrics to show.
    case transcript
    /// The next-song row opened into the full queue.
    case queue
    /// The comments card opened into the conversation about the playing track.
    ///
    /// Its comments are the YouTube video's, which every track is backed by — a song's art track or
    /// music video, or an episode's video. See ADR-0068.
    case comments

    /// The page's name, as the column's toolbar header shows it, or `nil` for the overview.
    ///
    /// The overview is the top of the column itself — artwork, lyric window, next song — so it has no name
    /// to state and no header to state it in: nothing is above it to go back to.
    var toolbarTitle: String? {
        switch self {
        case .overview: nil
        case .lyrics: String(localized: "Lyrics")
        case .transcript: String(localized: "Transcript")
        case .queue: String(localized: "Up Next")
        case .comments: String(localized: "Comments")
        }
    }
}
