import Foundation
import Testing
@testable import Kaset

/// A song and its music video are two pages of one queue entry, so switching between them changes the
/// title and the duration the page reports while the entry — and its lyrics — stay the same. Every
/// lyric surface re-runs its search when either changes, which is how a variant switch used to send
/// the whole provider pipeline off again for a song whose lyrics were already on screen. These tests
/// pin the decision a surface makes before it touches its search task.
@Suite(.tags(.model))
@MainActor
struct LyricsLoadDecisionTests {
    /// The queue entry: the id a search and its result are keyed by.
    private static let entry = "song-1"
    /// The words the song page reports.
    private static let songWords = "song-1|making out|2charm|209"
    /// The words the music video's page reports for the same entry — a different title framing and the
    /// video's own, longer duration.
    private static let videoWords = "song-1|2charm – making out (Official Video)|2charm|361"

    @Test("Switching between the song and its video keeps the lyrics on screen")
    func variantSwitchKeepsTheSheet() {
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: Self.entry,
            lastSearchedVideoId: Self.entry,
            signature: Self.videoWords,
            lastSearchedSignature: Self.songWords,
            hasDisplayedLyrics: true,
            isSearching: false,
            forceRefresh: false
        ) == false)

        // And back again: the same rule has to hold in both directions.
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: Self.entry,
            lastSearchedVideoId: Self.entry,
            signature: Self.songWords,
            lastSearchedSignature: Self.videoWords,
            hasDisplayedLyrics: true,
            isSearching: false,
            forceRefresh: false
        ) == false)
    }

    @Test("A different song searches, even with the previous song's lyrics still on screen")
    func nextTrackSearches() {
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: "song-2",
            lastSearchedVideoId: Self.entry,
            signature: "song-2|another song|2charm|180",
            lastSearchedSignature: Self.songWords,
            hasDisplayedLyrics: true,
            isSearching: false,
            forceRefresh: false
        ))
    }

    @Test("The reader's refresh always searches")
    func refreshSearches() {
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: Self.entry,
            lastSearchedVideoId: Self.entry,
            signature: Self.songWords,
            lastSearchedSignature: Self.songWords,
            hasDisplayedLyrics: true,
            isSearching: false,
            forceRefresh: true
        ))
    }

    @Test("Refined metadata retries a search that found nothing")
    func refinedMetadataRetriesAMiss() {
        // The sheet is missing, so the words are worth improving: this is the retry that turns "No
        // Lyrics Available" into the song's lyrics once the WebView reports the real title.
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: Self.entry,
            lastSearchedVideoId: Self.entry,
            signature: Self.videoWords,
            lastSearchedSignature: Self.songWords,
            hasDisplayedLyrics: false,
            isSearching: false,
            forceRefresh: false
        ))

        // Unchanged words are not a new search, however many triggers fire.
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: Self.entry,
            lastSearchedVideoId: Self.entry,
            signature: Self.songWords,
            lastSearchedSignature: Self.songWords,
            hasDisplayedLyrics: false,
            isSearching: false,
            forceRefresh: false
        ) == false)

        // Nothing searched yet for this entry, and no metadata to search with: still nothing to do.
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: Self.entry,
            lastSearchedVideoId: Self.entry,
            signature: nil,
            lastSearchedSignature: nil,
            hasDisplayedLyrics: false,
            isSearching: false,
            forceRefresh: false
        ) == false)
    }

    @Test("A search in flight is never cancelled and restarted for the same song")
    func inFlightSearchIsLeftAlone() {
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: Self.entry,
            lastSearchedVideoId: Self.entry,
            signature: Self.videoWords,
            lastSearchedSignature: Self.songWords,
            hasDisplayedLyrics: false,
            isSearching: true,
            forceRefresh: false
        ) == false)

        // An explicit refresh is the one thing that may replace a running search.
        #expect(LyricsLoadDecision.shouldSearch(
            videoId: Self.entry,
            lastSearchedVideoId: Self.entry,
            signature: Self.songWords,
            lastSearchedSignature: Self.songWords,
            hasDisplayedLyrics: false,
            isSearching: true,
            forceRefresh: true
        ))
    }

    @Test("The signature names the same words the same way")
    func signatureIsTheSearchWords() {
        let a = LyricsSearchSignature.make(
            videoId: "song-1",
            title: "making out",
            artist: "2charm",
            duration: 209.4
        )
        let b = LyricsSearchSignature.make(
            videoId: "song-1",
            title: "making out",
            artist: "2charm",
            duration: 209
        )
        #expect(a == b)
        #expect(LyricsSearchSignature.make(
            videoId: "song-1",
            title: "making out",
            artist: "2charm",
            duration: 361
        ) != a)
    }

    @Test("A page id with no known counterpart is its own entry")
    func unknownPageIsItsOwnEntry() {
        let player = PlayerService()
        #expect(player.lyricsEntryId(for: "not-in-the-queue") == "not-in-the-queue")
    }
}
