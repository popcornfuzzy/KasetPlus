import Foundation

/// The lyric-search state machine the three surfaces that state lyrics share.
///
/// The classic panel, the Now Playing column and the fullscreen player all re-run the same search from
/// the same triggers — the track changing, the WebView reporting refined metadata, the duration
/// settling, playback starting, the reader pressing refresh — and each kept its own copy of the
/// bookkeeping around it: which queue entry was last searched, with which words, and the wait for the
/// WebView's metadata before searching at all.
///
/// ``LyricsLoadDecision`` and ``LyricsSearchSignature`` were the two pieces already pulled out of those
/// copies. This is the state they consult. It is owned by ``SyncedLyricsService``, so every surface
/// answers "has this entry been searched, and with these words?" the same way — opening fullscreen over
/// a loaded column no longer re-searches the song, and the metadata signature one surface recorded is
/// the one the next surface compares against.
///
/// The search task stays the surface's own: a surface that goes away cancels its search and nobody
/// else's, which is why `searchTask(for:player:forceRefresh:)` returns the task instead of installing
/// one here.
@MainActor
@Observable
final class LyricsSearchCoordinator {
    /// The service the search runs in: this decides *whether* to search, the service runs it.
    private unowned let service: SyncedLyricsService

    /// The queue entry the last search was started for.
    private(set) var lastLoadedIdentity: String?
    /// The words that search ran with (see ``LyricsSearchSignature``).
    private(set) var lastLoadedSignature: String?

    init(service: SyncedLyricsService) {
        self.service = service
    }

    // MARK: - Starting a search

    /// The search this surface should run for `videoId`, or `nil` when it should run none.
    ///
    /// `nil` means one of three things, none of which needs a request: there is no track, the entry
    /// already has its lyrics, or a search for it is still in flight. The decision is made *before* the
    /// caller cancels anything (see `LyricsLoadDecision`): these callers are `onChange`s that fire while
    /// a search is in flight, and cancelling one of those left the track with no search at all.
    func searchTask(
        for videoId: String?,
        player: PlayerService,
        forceRefresh: Bool = false
    ) -> Task<Void, Never>? {
        guard let videoId else { return nil }

        let identity = player.lyricsEntryId(for: videoId)
        guard LyricsLoadDecision.shouldSearch(
            videoId: identity,
            lastSearchedVideoId: self.lastLoadedIdentity,
            signature: self.signature(for: videoId, player: player),
            lastSearchedSignature: self.lastLoadedSignature,
            hasDisplayedLyrics: self.hasDisplayedLyrics(for: identity, player: player),
            isSearching: self.service.isLoading && self.lastLoadedIdentity == identity,
            forceRefresh: forceRefresh
        ) else { return nil }

        return Task { await self.loadWhenReady(for: videoId, player: player, forceRefresh: forceRefresh) }
    }

    /// A retry for a search that already ran for this track, when the metadata it used has since been
    /// refined — the failure mode where a surface searched before the WebView reported the new song and
    /// then stayed on "No Lyrics Available".
    ///
    /// A result already on screen is never re-searched on a metadata tweak.
    func retryTaskIfMetadataImproved(player: PlayerService) -> Task<Void, Never>? {
        guard let videoId = player.currentTrack?.videoId,
              player.hasObservedWebMetadata(for: videoId)
        else { return nil }

        let identity = player.lyricsEntryId(for: videoId)
        guard self.signature(for: videoId, player: player) != self.lastLoadedSignature,
              !self.hasDisplayedLyrics(for: identity, player: player)
        else { return nil }

        return self.searchTask(
            for: videoId,
            player: player,
            forceRefresh: self.lastLoadedIdentity == identity
        )
    }

    /// The reader's own refresh from a surface's control: the same search, forced, without consulting
    /// the decision and without a task of its own — the caller awaits it.
    func refresh(player: PlayerService) async {
        guard let videoId = player.currentTrack?.videoId else { return }
        await self.load(for: videoId, player: player, forceRefresh: true)
    }

    // MARK: - Loading

    /// Waits for the WebView's observed metadata, then searches.
    ///
    /// The observed metadata is the authoritative, normalized title and artist. Searching on the queue
    /// entry or the "Loading..." placeholder makes the providers match the wrong song (or nothing) and
    /// can leave the wrong lyrics on screen.
    func loadWhenReady(for videoId: String, player: PlayerService, forceRefresh: Bool = false) async {
        for _ in 0 ..< 40 {
            guard !Task.isCancelled,
                  player.currentTrack?.videoId == videoId
            else { return }

            if player.hasObservedWebMetadata(for: videoId),
               player.lyricsSearchMetadata(for: videoId) != nil
            {
                await self.load(for: videoId, player: player, forceRefresh: forceRefresh)
                return
            }

            try? await Task.sleep(for: .milliseconds(250))
        }

        // The WebView never reported metadata in time: fall back to the current track's metadata
        // rather than leaving the surface empty forever.
        if player.lyricsSearchMetadata(for: videoId) != nil {
            await self.load(for: videoId, player: player, forceRefresh: forceRefresh)
        }
    }

    @MainActor
    private func load(for videoId: String, player: PlayerService, forceRefresh: Bool = false) async {
        guard let track = player.currentTrack, track.videoId == videoId else { return }
        // Search with the WebView's observed, normalized metadata when it has arrived: a queue entry can
        // carry a title or artist YouTube has since refined, which makes the providers match the wrong
        // song (or nothing) and caches the miss.
        guard let metadata = player.lyricsSearchMetadata(for: videoId) else { return }

        self.lastLoadedIdentity = player.lyricsEntryId(for: videoId)
        self.lastLoadedSignature = self.signature(for: videoId, player: player)

        let info = LyricsSearchInfo(
            title: metadata.title,
            artist: metadata.artist,
            album: track.album?.title,
            duration: player.duration > 0 ? player.duration : track.duration,
            videoId: videoId
        )

        if SettingsManager.shared.syncedLyricsEnabled {
            await self.service.fetchLyrics(for: info, forceRefresh: forceRefresh)
        } else {
            self.service.currentLyrics = .unavailable
            self.service.activeProvider = nil
            self.service.currentLyricsVideoId = videoId
        }
    }

    // MARK: - What the surface already has

    /// Whether a found sheet for the queue entry is on screen — whichever page of it is playing.
    private func hasDisplayedLyrics(for identity: String, player: PlayerService) -> Bool {
        guard let loadedVideoId = self.service.currentLyricsVideoId else { return false }
        return player.lyricsEntryId(for: loadedVideoId) == identity
            && self.service.currentLyrics.isAvailable
    }

    /// Identity of the metadata a search would run with. It changes when the WebView refines the
    /// title/artist or the duration settles, which is exactly when a search that ran against incomplete
    /// metadata should be retried.
    private func signature(for videoId: String, player: PlayerService) -> String? {
        guard let metadata = player.lyricsSearchMetadata(for: videoId) else { return nil }
        let duration = player.duration > 0 ? player.duration : (player.currentTrack?.duration ?? 0)
        return LyricsSearchSignature.make(
            videoId: videoId,
            title: metadata.title,
            artist: metadata.artist,
            duration: duration
        )
    }
}
