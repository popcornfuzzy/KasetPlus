import Foundation

// MARK: - LyricsPollHandoff

/// Who owns the shared WebView lyrics poll while the lyrics UI changes presenter.
///
/// The high-frequency lyric poll is a single flag inside the shared WebView, but two views consume it:
/// the lyrics panel and the fullscreen now-playing lyrics. When one of them goes away it must
/// *hand the poll over* instead of stopping it, or the surviving view's karaoke highlight freezes until
/// the next track change — the poll is what reports playback time, so a stop with lyrics still on screen
/// freezes every sheet at once (`PlayerService.currentTimeMs` comes from it).
///
/// Both rules are evaluated while the presentation transition is in flight, which is why they take the
/// flag values directly: `showLyrics` and `showFullscreenNowPlaying` already hold their post-transition
/// values by the time a disappearing view runs its teardown.
enum LyricsPollHandoff {
    /// What a page that has just loaded must do with the lyric poll.
    enum PageLoadAction: Equatable {
        /// No surface had the poll running; the new page must not start one.
        case none
        /// Start the poll now. The page is at the start of a track, which is where a new sheet begins,
        /// so its own position is the one to follow.
        case startNow
        /// Hand the page the request but let its restored position start the poll.
        ///
        /// A variant switch is a page load of the other upload of the same song: the page begins at
        /// zero and is put back where the track was a moment later. A poll started at the load would
        /// report that zero first, and the karaoke clock treats a sample this far from its position as
        /// a seek — so the sheet showing the same song would snap to its first line and back.
        case startWithRestoredPosition
    }

    /// What a page that has just loaded must do about a poll a surface had running.
    ///
    /// - Parameters:
    ///   - isPollRequested: whether a lyric surface had the poll running before the load.
    ///   - isWaitingForRestoredPosition: whether this page load is a variant switch, whose own
    ///     position restore begins playback where the other upload had got to.
    static func pageLoadAction(
        isPollRequested: Bool,
        isWaitingForRestoredPosition: Bool
    ) -> PageLoadAction {
        guard isPollRequested else { return .none }
        return isWaitingForRestoredPosition ? .startWithRestoredPosition : .startNow
    }

    /// Whether a lyrics sheet must leave the poll running when it disappears.
    ///
    /// A sheet disappears for two reasons: the reader closed it, or the fullscreen view took over the
    /// lyrics. Only the second one still needs the poll.
    static func shouldKeepPollingAfterSidebarDisappears(
        isFullscreenPresented: Bool,
        hasSyncedLyrics: Bool
    ) -> Bool {
        isFullscreenPresented && hasSyncedLyrics
    }

    /// Whether the fullscreen view must stop the poll once it is dismissed.
    ///
    /// Exiting fullscreen through the lyrics shortcut can open a lyrics panel in the same update, so that
    /// panel can already be the new consumer by the time this view is torn down.
    static func shouldStopPollingAfterFullscreenDismiss(
        isLyricsSheetVisible: Bool,
        hasSyncedLyrics: Bool
    ) -> Bool {
        !(isLyricsSheetVisible && hasSyncedLyrics)
    }

    /// Whether the reader has lyrics on screen, from any of the app's lyric surfaces.
    ///
    /// The reader's right sidebar is a **column**, and a column that was open stays open behind the
    /// fullscreen player. So on the way out of the player it is the sidebar's own page that has to be asked,
    /// not just the classic panel's flag: asking only the flag stopped the poll while the lyrics it feeds
    /// were still on screen, which froze the sidebar's karaoke the moment the player was closed.
    ///
    /// **Every** sidebar page that follows playback counts. Its `lyrics` page is the full sheet; its
    /// `overview` is the column itself, which carries the three-line lyric preview under the artwork. Asking
    /// only for the full sheet stopped the poll on every exit from the player taken with the column on its
    /// overview — which is the page the column opens on — so the preview froze on the line it had reached and
    /// stayed there: nothing re-starts the poll while the column is never re-created. Its `transcript` page
    /// follows an episode the same way, on the same clock. Its `queue` page follows nothing, and neither does
    /// a column that is not open at all (`nil`).
    static func isLyricsSheetVisible(
        isClassicPanelVisible: Bool,
        nowPlayingSidebarPage: NowPlayingSidebarPage?
    ) -> Bool {
        if isClassicPanelVisible { return true }
        switch nowPlayingSidebarPage {
        case .lyrics, .transcript, .overview: return true
        case .queue, .comments, nil: return false
        }
    }

    /// Whether the loaded lyrics are synced *and* belong to the track on screen.
    ///
    /// Lyrics for another track (the panel still shows the previous song while a new one loads) cannot
    /// be highlighted by the poll, so they must not keep it alive.
    static func hasSyncedLyrics(
        lyrics: LyricResult,
        lyricsVideoId: String?,
        trackVideoId: String?
    ) -> Bool {
        guard let trackVideoId, let lyricsVideoId, trackVideoId == lyricsVideoId else { return false }
        if case .synced = lyrics { return true }
        return false
    }
}

extension SyncedLyricsService {
    /// Whether the lyrics currently loaded are synced and belong to `videoId` — the only case where the
    /// high-frequency poll has anything to highlight.
    func hasSyncedLyrics(for videoId: String?) -> Bool {
        LyricsPollHandoff.hasSyncedLyrics(
            lyrics: self.currentLyrics,
            lyricsVideoId: self.currentLyricsVideoId,
            trackVideoId: videoId
        )
    }
}
