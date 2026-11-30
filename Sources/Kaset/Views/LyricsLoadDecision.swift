import Foundation

// MARK: - LyricsLoadDecision

/// Whether a lyric surface has to search for lyrics again.
///
/// The three surfaces that state lyrics — the classic panel, the fullscreen player and the Now Playing
/// column — all re-run the search from the same handful of triggers: the track changing, the WebView
/// reporting refined metadata, the duration settling, playback starting, and the reader's own refresh.
/// Deciding that inline in each of them is how a variant switch came to refetch the whole song.
///
/// A song and its music video are two pages of **one** queue entry (ADR-0028), so switching between
/// them changes the title and the duration the page reports while the queue entry — and therefore the
/// lyrics — stay the same. A search belongs to the entry, not to the page that happens to be playing:
/// the entry's id is what the lyric service keys its result by, and the title, artist and duration are
/// only how that one song is found.
enum LyricsLoadDecision {
    /// Decides from what the surface already knows, before it cancels or restarts anything.
    ///
    /// - Parameters:
    ///   - videoId: the queue entry on screen, the id the search and its result are keyed by.
    ///   - lastSearchedVideoId: the entry the surface last started a search for.
    ///   - signature: the words a search would run with now (see ``LyricsSearchSignature``), or `nil`
    ///     while the metadata is still a placeholder.
    ///   - lastSearchedSignature: the words the last search was started with.
    ///   - hasDisplayedLyrics: whether a found sheet for `videoId` is on screen.
    ///   - isSearching: whether the search this surface started for `videoId` is still in flight.
    ///   - forceRefresh: the reader asked for a new search from the surface's own control.
    static func shouldSearch(
        videoId: String,
        lastSearchedVideoId: String?,
        signature: String?,
        lastSearchedSignature: String?,
        hasDisplayedLyrics: Bool,
        isSearching: Bool,
        forceRefresh: Bool
    ) -> Bool {
        if forceRefresh { return true }
        // A different queue entry is a different song, whatever page of it was playing.
        if videoId != lastSearchedVideoId { return true }
        // Lyrics already found for this entry are this song's lyrics. The page that is playing — the
        // song or its video — cannot change them, so no metadata trigger is worth a second search.
        // Only the reader's own refresh may replace a result already on screen.
        if hasDisplayedLyrics { return false }
        // A search for this song is running: a trigger that arrives meanwhile used to cancel that
        // search and start again, which is how one variant switch cost two rounds of every provider.
        if isSearching { return false }
        // Nothing on screen yet: a refined title or a settled duration is a better search, and a
        // repeated one is not.
        return signature != lastSearchedSignature
    }
}

// MARK: - LyricsSearchSignature

/// The words a lyric search would run with, as one value that can be compared.
///
/// The lyric service matches on a title, an artist and a duration, so a refined title or a settled
/// duration is a different search and a repeated one is not. Keeping it in one place means the three
/// surfaces that search compare the same thing.
enum LyricsSearchSignature {
    static func make(
        videoId: String,
        title: String,
        artist: String,
        duration: TimeInterval
    ) -> String {
        "\(videoId)|\(title)|\(artist)|\(Int(duration.rounded()))"
    }
}

extension PlayerService {
    /// The queue entry a page's video id belongs to, which is what a lyric search is for.
    ///
    /// A song's music video is a second page of its entry (ADR-0028), and a WebView observation can
    /// name either page. Folding it back onto the entry is what makes the switch between the two
    /// pages the same song to the lyric surfaces, rather than a new one whose lyrics must be fetched.
    func lyricsEntryId(for videoId: String) -> String {
        self.canonicalPlaybackVideoId(for: videoId) ?? videoId
    }
}
