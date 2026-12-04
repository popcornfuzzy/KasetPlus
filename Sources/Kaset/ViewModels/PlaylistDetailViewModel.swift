import Foundation
import Observation
import os

/// View model for the PlaylistDetailView.
@MainActor
@Observable
final class PlaylistDetailViewModel {
    /// Current loading state.
    private(set) var loadingState: LoadingState = .idle

    /// The loaded playlist detail.
    private(set) var playlistDetail: PlaylistDetail?

    /// Whether more tracks are available to load.
    private(set) var hasMore: Bool = false

    /// Whether the section that follows the tracks (the recommendations) is still to be loaded.
    private(set) var hasMoreRecommendations: Bool = false

    /// Whether the recommendation section is being fetched. Recommendations are not the playlist's
    /// rows: they get their own section, and their request must never be mixed into track pagination.
    private(set) var isLoadingRecommendations: Bool = false

    private let playlist: Playlist
    /// The API client (exposed for add to library action).
    let client: any YTMusicClientProtocol
    private let logger = DiagnosticsLogger.api

    /// Persisted copy of this page, so a playlist opens on the rows and artwork it held last time
    /// while the fresh copy loads behind it.
    private let cache: PlaylistDetailCache

    /// Whether the first page is on its way, so a second `load()` while a stored copy is already on
    /// screen stays a no-op.
    private var isFetchingFirstPage = false

    /// Video IDs already loaded. Maintained incrementally so appending a page doesn't rebuild a
    /// set over every loaded track.
    private var loadedVideoIds: Set<String> = []

    /// In-flight page load, shared so a scroll-triggered page and a background prefill never
    /// issue two continuation requests against the same token.
    private var inFlightPageLoad: Task<Bool, Never>?

    /// Background task that keeps a page of headroom below the loaded tracks.
    /// nonisolated(unsafe) required for deinit access; Swift 6.2 warning is expected.
    nonisolated(unsafe) private var prefillTask: Task<Void, Never>?

    /// Generation counter so a cancelled prefill can't clear the handle of a newer one.
    private var prefillGeneration = 0

    /// Bumped whenever the list on screen is replaced or abandoned, so a request issued for the
    /// list that is gone cannot write over the one that replaced it. An account switch is the case
    /// this exists for: the previous account's page is still in flight.
    private var loadGeneration = 0

    /// Whether loading a playlist prefetches the following page in the background. Tests turn
    /// this off to keep page accounting deterministic.
    var prefetchesFollowingPage = true

    /// Whether every remaining page is currently being fetched so search can cover the whole
    /// playlist instead of only the rows already loaded.
    private(set) var isLoadingAllTracks = false

    /// Shared in-flight full-scan task, so repeated keystrokes don't restart the scan.
    /// nonisolated(unsafe) required for deinit access; Swift 6.2 warning is expected.
    nonisolated(unsafe) private var loadAllTracksTask: Task<Void, Never>?

    /// Whether a sort-order change is on its way to the server.
    private(set) var isChangingSortOrder = false

    /// Error from the last sort-order change, surfaced next to the controls.
    private(set) var sortOrderError: String?

    /// Search query for filtering the playlist's tracks. Typing it triggers a full scan so the search
    /// covers every song in the playlist, not only the rows already loaded.
    ///
    /// Owned by the model rather than the page because the field itself lives in the window's toolbar
    /// while the list it filters is the page's — two view trees, one piece of state.
    var searchText: String = ""

    /// Whether a manual refresh is in flight. The page's refresh control is a toolbar item and the page
    /// is what draws the list, so this too is read from two view trees (see `PageRefreshButton`).
    private(set) var isRefreshing = false

    /// - Parameters:
    ///   - accountID: The account the page is opened for, when the caller already knows it. Passing it
    ///     lets the stored page be on screen in the very first frame instead of from `.task`.
    ///   - cache: Where pages are stored. A test injects its own directory so it never reads or writes
    ///     the real cache.
    init(
        playlist: Playlist,
        client: any YTMusicClientProtocol,
        accountID: String? = nil,
        cache: PlaylistDetailCache = .shared
    ) {
        self.playlist = playlist
        self.client = client
        self.accountID = accountID
        self.cache = cache

        // Seed before the first frame, not in `load()`: `.task` runs once the page is already on
        // screen, and the loading state shown until then is exactly the spinner a stored page exists
        // to remove.
        if self.restoreStoredCopy() {
            self.seededAccountID = accountID
        }
    }

    deinit {
        self.prefillTask?.cancel()
        self.loadAllTracksTask?.cancel()
    }

    /// Strips song count patterns from author text (e.g., " • 145 songs" or " • 2,429 tracks").
    /// Used to clean fallback author values that may contain redundant song counts.
    private func stripSongCount(from text: String?) -> String? {
        guard var result = text else { return nil }
        result = result.replacingOccurrences(
            of: #" • [\d,]+ (?:songs?|tracks?)"#,
            with: "",
            options: .regularExpression
        )
        if result.hasPrefix(" • ") {
            result = String(result.dropFirst(3))
        }
        result = result.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }

    /// The account whose list this page holds, once one has been loaded.
    private var loadedAccountID: String?

    /// Account whose stored page this page reads and writes. A playlist is the account's own copy, so
    /// the stored page is filed under the account it was fetched for.
    private var accountID: String?

    /// When this page's model was made, so the log can report how long an open took to reach the screen
    /// and to be replaced by the fresh copy. Read by `PlaylistDetailView`.
    let createdAt: ContinuousClock.Instant = .now

    /// Account the page on screen was stored for, so a copy seeded before the account was known is
    /// dropped rather than read as this account's list.
    private var seededAccountID: String?

    /// Whether a list has been requested for this page at all, so the first request is told apart
    /// from a repeat for the same account even while the ID is still `nil`.
    private var hasLoadedForAccount = false

    /// Loads the page for the account that is active now, reloading after an account switch.
    ///
    /// The list is the account's own — the Liked Music page *is* the account's liked songs — so a
    /// page loaded under one channel must not stay on screen after the app switches to another.
    /// The account ID comes from `AccountService`, which is what the window observes; a repeat call
    /// for the account already loaded is a no-op, which is what lets the page key its load on it.
    func loadIfAccountChanged(_ accountID: String?) async {
        if self.hasLoadedForAccount, self.loadedAccountID == accountID { return }

        let isAccountSwitch = self.hasLoadedForAccount
        // A page seeded before its account was known belongs to whichever account was active then, so
        // it is dropped rather than shown as this account's list.
        if !isAccountSwitch,
           self.playlistDetail != nil,
           self.seededAccountID != accountID
        {
            self.discardLoadedContentForAccountSwitch()
        }

        self.loadedAccountID = accountID
        self.hasLoadedForAccount = true
        self.accountID = accountID
        if isAccountSwitch {
            self.discardLoadedContentForAccountSwitch()
        }
        await self.load()
    }

    /// Drops everything the previous account's page held, so the switch shows the new account's list
    /// loading instead of briefly describing the old one.
    private func discardLoadedContentForAccountSwitch() {
        self.prefillGeneration += 1
        self.prefillTask?.cancel()
        self.prefillTask = nil
        self.inFlightPageLoad?.cancel()
        self.inFlightPageLoad = nil
        self.loadAllTracksTask?.cancel()
        self.loadAllTracksTask = nil
        self.isLoadingAllTracks = false

        self.loadGeneration &+= 1
        self.playlistDetail = nil
        self.loadedVideoIds = []
        self.hasMore = false
        self.hasMoreRecommendations = false
        self.isLoadingRecommendations = false
        self.sortOrderError = nil
        self.loadingState = .idle
    }

    /// Loads the playlist details including tracks.
    ///
    /// A playlist this account has opened before opens on the copy stored last time — rows, header and
    /// artwork — and the network's answer replaces it behind the page. Only a playlist with nothing
    /// stored shows the loading state.
    func load() async {
        guard !self.isFetchingFirstPage else { return }

        self.isFetchingFirstPage = true
        let wasRefreshing = self.isRefreshing
        // A page seeded at construction is already on screen; seeding again would only re-read it.
        if self.playlistDetail == nil {
            _ = self.restoreStoredCopy()
            self.seededAccountID = self.accountID
        }
        let showsStoredCopy = self.playlistDetail != nil
        if showsStoredCopy {
            self.isRefreshing = true
        } else {
            self.loadingState = .loading
        }
        defer {
            self.isFetchingFirstPage = false
            self.isRefreshing = wasRefreshing
        }

        let generation = self.loadGeneration
        let playlistTitle = self.playlist.title
        let playlistId = self.playlist.id
        self.logger.info("Loading playlist: \(playlistTitle), ID: \(playlistId)")

        do {
            let result = try await self.fetchPlaylistDetail()
            guard generation == self.loadGeneration else {
                self.logger.debug("Discarding playlist content requested for a list that was replaced")
                return
            }
            self.install(result)

            // Keep a page of headroom below the loaded tracks so a fast scroll never waits on the network.
            self.prefillNextPage()

            if !self.hasMore {
                await self.loadRecommendationsIfNeeded()
            }
        } catch is CancellationError {
            // Task was cancelled (e.g., user navigated away) — reset so it can retry, unless the stored
            // copy is still the page.
            guard generation == self.loadGeneration else { return }
            self.logger.debug("Playlist detail load cancelled")
            self.loadingState = showsStoredCopy ? .loaded : .idle
        } catch {
            guard generation == self.loadGeneration else { return }
            if showsStoredCopy {
                // The stored copy is what there is to read, so a failed refresh leaves it on screen
                // instead of replacing a readable playlist with an error page.
                self.logger.warning("Playlist refresh failed, keeping the stored copy: \(error.localizedDescription)")
            } else {
                self.logger.error("Failed to load playlist: \(error.localizedDescription)")
                self.loadingState = .error(LoadingError(from: error))
            }
        }
    }

    /// Puts a fetched page on screen and stores it for the next open.
    private func install(_ result: (detail: PlaylistDetail, hasMore: Bool, hasRecommendations: Bool)) {
        self.playlistDetail = result.detail
        self.loadedVideoIds = Set(result.detail.tracks.map(\.videoId))
        self.hasMore = result.hasMore
        self.hasMoreRecommendations = result.hasRecommendations && result.detail.recommendations == nil
        self.loadingState = .loaded
        self.cache.save(result.detail, playlistId: self.playlist.id, accountID: self.accountID)

        let loadedTrackCount = result.detail.tracks.count
        let totalTrackCount = result.detail.trackCount ?? loadedTrackCount
        let age = (ContinuousClock.Instant.now - self.createdAt)
            .formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow))
        self.logger.info("Playlist loaded: \(loadedTrackCount) loaded tracks, total: \(totalTrackCount), hasMore: \(self.hasMore), \(age) after the page was made")
    }

    /// Shows the page stored by an earlier session, if there is one for this account.
    ///
    /// Everything the header needs is in the stored page — title, credited artists, count, duration and
    /// the artwork URL — so the header and the list draw on the first frame; the artwork itself comes
    /// from the image cache's disk copy.
    /// - Returns: Whether a stored copy is on screen now.
    @discardableResult
    private func restoreStoredCopy() -> Bool {
        let readStarted = ContinuousClock.Instant.now
        guard let stored = self.cache.load(playlistId: self.playlist.id, accountID: self.accountID) else {
            return false
        }
        let readDuration = ContinuousClock.Instant.now - readStarted

        let detail = self.mergingWithNavigationPlaylist(stored)
        self.playlistDetail = detail
        self.loadedVideoIds = Set(detail.tracks.map(\.videoId))
        // The stored copy carries no continuation token, so paging waits for the fresh page: a
        // continuation request issued against this session before the first page landed would end
        // paging for the whole playlist.
        self.hasMore = false
        // The stored page carries no section token either: the recommendations it did hold stay on
        // screen, and the fresh page decides whether more of them are to be loaded.
        self.hasMoreRecommendations = false
        self.isLoadingRecommendations = false
        self.loadingState = .loaded
        self.logger.info(
            "Showing stored playlist copy: \(detail.tracks.count) tracks, ID: \(detail.normalizedId), read in \(readDuration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow)))"
        )
        return true
    }

    /// Drops the stored page for a playlist that has just been deleted, so it cannot reopen from it.
    func forgetStoredCopy() {
        self.cache.remove(playlistId: self.playlist.id, accountID: self.accountID)
    }

    private func fetchPlaylistDetail() async throws -> (detail: PlaylistDetail, hasMore: Bool, hasRecommendations: Bool) {
        let playlistId = self.playlist.id

        let response = try await client.getPlaylist(id: playlistId)
        var detail = response.detail
        var hasMore = response.hasMore

        // A station has no page of its own — `VL` + an `RDEM…`/`RDAMVM…` ID answers with an empty
        // document — so its tracks are the queue, and the header comes from the card it was opened
        // from. A curated radio (`RDCLAK…`) has a page but paginates badly. A mix (`RDTMAK…`) has a
        // page and keeps it.
        let normalizedId = self.playlist.normalizedId
        let pageIsEmpty = detail.title == "Unknown Playlist" && detail.tracks.isEmpty
        let isRadioPlaylist = normalizedId.hasPrefix("RDCLAK") || (normalizedId.hasPrefix("RD") && pageIsEmpty)
        self.logger.debug("Playlist ID: \(playlistId), isRadioPlaylist: \(isRadioPlaylist)")

        // If it's a radio playlist, always fetch all tracks via queue API
        // The browse API often returns hasMore=false even when there are more tracks
        if isRadioPlaylist {
            self.logger.info("Radio playlist detected, fetching all tracks via queue API")
            do {
                let allTracks = try await client.getPlaylistAllTracks(playlistId: playlistId)
                if allTracks.count > detail.tracks.count {
                    self.logger.info("Queue API returned \(allTracks.count) tracks (vs \(detail.tracks.count) from browse)")
                    // Update the detail with all tracks from queue API
                    let updatedPlaylist = Playlist(
                        id: detail.id,
                        title: detail.title,
                        description: detail.description,
                        thumbnailURL: detail.thumbnailURL,
                        trackCount: allTracks.count,
                        author: detail.author
                    )
                    detail = PlaylistDetail(
                        playlist: updatedPlaylist,
                        tracks: allTracks,
                        duration: detail.duration,
                        artists: detail.artists,
                        sortOrder: detail.sortOrder,
                        availableSortOrders: detail.availableSortOrders,
                        isEditable: detail.isEditable,
                        mixPlaylistId: detail.mixPlaylistId,
                        recommendations: detail.recommendations
                    )
                    hasMore = false
                }
            } catch {
                // If queue API fails, fall back to browse results
                self.logger.warning("Queue API failed, using browse results: \(error.localizedDescription)")
            }
        }

        return (
            detail: self.fillingArtistsFromAlbum(self.mergingWithNavigationPlaylist(detail)),
            hasMore: hasMore,
            hasRecommendations: response.recommendationsToken != nil
        )
    }

    /// Fills what a header could not read — the title and the artwork — from the playlist the navigation
    /// carried, which is also what a stored page can lack when the page it was saved from was sparse.
    ///
    /// The artwork matters most here: a stored copy is drawn before the network answers, so a page with
    /// no thumbnail of its own still has to show the one the rows were opened with.
    private func mergingWithNavigationPlaylist(_ detail: PlaylistDetail) -> PlaylistDetail {
        // The best thumbnail to use, in order:
        // 1. the header's own thumbnail
        // 2. the playlist the navigation carried
        // 3. the first track's thumbnail as a fallback
        let resolvedThumbnailURL = detail.thumbnailURL
            ?? self.playlist.thumbnailURL
            ?? detail.tracks.first?.thumbnailURL

        let needsMerge = detail.title == "Unknown Playlist" && self.playlist.title != "Unknown Playlist"
        let thumbnailMissing = detail.thumbnailURL == nil && resolvedThumbnailURL != nil

        guard needsMerge || thumbnailMissing else { return detail }

        let mergedTrackCount = max(
            detail.tracks.count,
            max(detail.trackCount ?? 0, self.playlist.trackCount ?? 0)
        )

        // Strip song counts from the fallback author since the count is displayed separately.
        let mergedPlaylist = Playlist(
            id: detail.id,
            title: needsMerge ? self.playlist.title : detail.title,
            description: detail.description ?? self.playlist.description,
            thumbnailURL: resolvedThumbnailURL,
            trackCount: mergedTrackCount,
            author: detail.author ?? self.stripSongCount(from: self.playlist.author)
        )

        return PlaylistDetail(
            playlist: mergedPlaylist,
            tracks: detail.tracks,
            duration: detail.duration,
            artists: detail.artists,
            sortOrder: detail.sortOrder,
            availableSortOrders: detail.availableSortOrders,
            isEditable: detail.isEditable,
            mixPlaylistId: detail.mixPlaylistId,
            libraryPlaylistId: detail.libraryPlaylistId,
            recommendations: detail.recommendations
        )
    }

    /// Album pages list their tracks without bylines, so a row would show no artist even though the
    /// album header credits them. Filling those rows keeps the artist visible in the list and gives
    /// playback and the row menu (Go to Artist) the album's artists.
    private func fillingArtistsFromAlbum(_ detail: PlaylistDetail) -> PlaylistDetail {
        guard detail.isAlbum,
              !detail.artists.isEmpty,
              detail.tracks.contains(where: { $0.artists.isEmpty })
        else {
            return detail
        }

        let album = Album(
            id: detail.id,
            title: detail.title,
            artists: detail.artists,
            thumbnailURL: detail.thumbnailURL,
            year: nil,
            trackCount: detail.trackCount
        )

        let tracks = detail.tracks.map { song -> Song in
            guard song.artists.isEmpty else { return song }

            return Song(
                id: song.id,
                title: song.title,
                artists: detail.artists,
                album: song.album ?? album,
                duration: song.duration,
                thumbnailURL: song.thumbnailURL,
                videoId: song.videoId,
                hasVideo: song.hasVideo,
                musicVideoType: song.musicVideoType,
                counterpart: song.counterpart,
                likeStatus: song.likeStatus,
                isInLibrary: song.isInLibrary,
                feedbackTokens: song.feedbackTokens
            )
        }

        let playlist = Playlist(
            id: detail.id,
            title: detail.title,
            description: detail.description,
            thumbnailURL: detail.thumbnailURL,
            trackCount: detail.trackCount,
            author: detail.author
        )

        return PlaylistDetail(
            playlist: playlist,
            tracks: tracks,
            duration: detail.duration,
            artists: detail.artists,
            sortOrder: detail.sortOrder,
            availableSortOrders: detail.availableSortOrders,
            isEditable: detail.isEditable,
            mixPlaylistId: detail.mixPlaylistId,
            recommendations: detail.recommendations
        )
    }

    /// The album's songs in place of the music videos its page lists, for playback.
    ///
    /// The page keeps showing the rows the API gave it; playback is where a music video becomes the
    /// album's song (see ``AlbumSongResolver``), so the list does not change under the reader.
    func songsForPlayback(_ tracks: [Song]) async -> [Song] {
        guard let detail = self.playlistDetail, detail.isAlbum else { return tracks }

        let album = Album(
            id: detail.id,
            title: detail.title,
            artists: detail.artists,
            thumbnailURL: detail.thumbnailURL,
            year: nil,
            trackCount: detail.trackCount
        )
        return await AlbumSongResolver.songs(for: tracks, album: album, client: self.client)
    }

    /// Loads more tracks via continuation.
    ///
    /// Driven by scroll proximity rather than a row callback, so the request starts while there
    /// is still content below the visible window and the spinner stays off-screen.
    func loadMore() async {
        _ = await self.loadNextPage(showIndicator: true)
    }

    /// Keeps one continuation page of headroom below the loaded tracks so a fast scroll never
    /// has to wait on the network. Fire-and-forget by design: the loaded tracks already fill the
    /// window, so there is nothing to await.
    private func prefillNextPage() {
        guard self.prefetchesFollowingPage, self.prefillTask == nil, self.hasMore else { return }

        self.prefillGeneration += 1
        let generation = self.prefillGeneration
        self.prefillTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.loadNextPage(showIndicator: false)
            if self.prefillGeneration == generation {
                self.prefillTask = nil
            }
        }
    }

    /// Loads the next page, coalescing concurrent requests into one continuation call.
    /// - Parameter showIndicator: Whether to surface the loading indicator for this page.
    /// - Returns: Whether a page was appended.
    private func loadNextPage(showIndicator: Bool) async -> Bool {
        // A page is already on the way — wait for it instead of issuing a second request.
        if let inFlightPageLoad {
            return await inFlightPageLoad.value
        }

        guard self.hasMore, self.playlistDetail != nil else { return false }

        if showIndicator {
            self.loadingState = .loadingMore
        }
        self.logger.info("Loading more playlist tracks")

        let page = Task { await self.appendNextPage() }
        self.inFlightPageLoad = page
        let didAppend = await page.value
        self.inFlightPageLoad = nil

        if showIndicator {
            // Keep loaded state so the user can retry a failed page.
            self.loadingState = .loaded
        }

        return didAppend
    }

    /// Fetches one continuation page and appends its unique tracks.
    private func appendNextPage() async -> Bool {
        do {
            guard let response = try await client.getPlaylistContinuation() else {
                self.hasMore = false
                self.logger.info("No playlist continuation available, stopping pagination")
                return false
            }

            // A cancelled page (refresh or navigation) must not mutate the list.
            guard !Task.isCancelled else {
                self.logger.debug("Playlist continuation cancelled")
                return false
            }

            // Dedupe against the incrementally maintained set, which also records the new IDs.
            // This handles radio playlists that return overlapping data.
            let newTracks = response.tracks.filter { self.loadedVideoIds.insert($0.videoId).inserted }

            // If no new unique tracks were added, stop pagination.
            guard !newTracks.isEmpty, let currentDetail = self.playlistDetail else {
                self.hasMore = false
                self.logger.info("No new unique tracks in continuation, stopping pagination")
                return false
            }

            // Append only new tracks to existing playlist
            let allTracks = currentDetail.tracks + newTracks
            let preservedTrackCount = max(allTracks.count, currentDetail.trackCount ?? 0)
            let updatedPlaylist = Playlist(
                id: currentDetail.id,
                title: currentDetail.title,
                description: currentDetail.description,
                thumbnailURL: currentDetail.thumbnailURL,
                trackCount: preservedTrackCount,
                author: currentDetail.author
            )
            let updatedDetail = self.fillingArtistsFromAlbum(PlaylistDetail(
                playlist: updatedPlaylist,
                tracks: allTracks,
                duration: currentDetail.duration,
                artists: currentDetail.artists,
                sortOrder: currentDetail.sortOrder,
                availableSortOrders: currentDetail.availableSortOrders,
                isEditable: currentDetail.isEditable,
                mixPlaylistId: currentDetail.mixPlaylistId,
                recommendations: currentDetail.recommendations
            ))
            self.playlistDetail = updatedDetail
            // Store the deeper page too: a playlist left half-way down is where the reader left it.
            self.cache.save(updatedDetail, playlistId: self.playlist.id, accountID: self.accountID)
            self.hasMore = response.hasMore

            let loadedTrackCount = allTracks.count
            self.logger.info("Loaded \(newTracks.count) new tracks (from \(response.tracks.count)), loaded total: \(loadedTrackCount), reported total: \(preservedTrackCount), hasMore: \(self.hasMore)")

            // The last track page is where the page's next section — its recommendations — begins.
            if !self.hasMore {
                await self.loadRecommendationsIfNeeded()
            }

            return true
        } catch is CancellationError {
            self.logger.debug("Playlist continuation cancelled")
            return false
        } catch {
            self.logger.error("Failed to load more playlist tracks: \(error.localizedDescription)")
            return false
        }
    }

    /// Loads the recommendation section that follows the tracks when the browse page did not inline
    /// it — the page's section-level continuation is what carries it.
    ///
    /// The songs land in `PlaylistDetail.recommendations`, never in `tracks`: they are suggestions
    /// YouTube Music makes for the playlist, not rows the playlist holds.
    private func loadRecommendationsIfNeeded() async {
        guard let detail = self.playlistDetail,
              detail.recommendations == nil,
              self.hasMoreRecommendations,
              !self.isLoadingRecommendations
        else {
            return
        }

        let generation = self.loadGeneration
        self.isLoadingRecommendations = true
        self.hasMoreRecommendations = false
        defer { self.isLoadingRecommendations = false }

        var songs: [Song] = []
        var loadedVideoIds: Set<String> = []
        var title: String?

        do {
            while true {
                guard let response = try await self.client.getPlaylistRecommendationsContinuation() else {
                    break
                }

                // A page requested for a list that is gone must not mutate what replaced it.
                guard generation == self.loadGeneration else { return }

                let newSongs = response.tracks.filter { loadedVideoIds.insert($0.videoId).inserted }
                guard !newSongs.isEmpty else { break }

                title = title ?? response.title
                songs.append(contentsOf: newSongs)
                self.hasMoreRecommendations = response.hasMore

                if !response.hasMore {
                    break
                }
            }
        } catch is CancellationError {
            return
        } catch {
            self.logger.warning("Failed to load playlist recommendations: \(error.localizedDescription)")
            return
        }

        guard generation == self.loadGeneration,
              !songs.isEmpty,
              let current = self.playlistDetail,
              current.recommendations == nil
        else {
            return
        }

        self.playlistDetail = self.detail(current, recommendations: PlaylistRecommendations(
            title: title ?? String(localized: "Recommendations"),
            tracks: songs
        ))
        if let updated = self.playlistDetail {
            self.cache.save(updated, playlistId: self.playlist.id, accountID: self.accountID)
        }
        self.logger.info("Loaded \(songs.count) playlist recommendations")
    }

    /// A copy of the detail with the recommendation section attached, so every other field the page
    /// has loaded survives.
    private func detail(_ detail: PlaylistDetail, recommendations: PlaylistRecommendations) -> PlaylistDetail {
        PlaylistDetail(
            playlist: Playlist(
                id: detail.id,
                title: detail.title,
                description: detail.description,
                thumbnailURL: detail.thumbnailURL,
                trackCount: detail.trackCount,
                author: detail.author
            ),
            tracks: detail.tracks,
            duration: detail.duration,
            artists: detail.artists,
            sortOrder: detail.sortOrder,
            availableSortOrders: detail.availableSortOrders,
            isEditable: detail.isEditable,
            mixPlaylistId: detail.mixPlaylistId,
            libraryPlaylistId: detail.libraryPlaylistId,
            recommendations: recommendations
        )
    }

    /// Refreshes the playlist.
    /// Runs the page's manual refresh: fresh playlist detail, and the library snapshot that decides
    /// whether this playlist is still in it.
    ///
    /// The refresh is a *background* refresh — the current list stays on screen and is swapped when the
    /// new one arrives, so `loadingState` stays `.loaded` throughout — which is why the flag the toolbar's
    /// refresh control reads has to exist at all.
    func performRefresh(library: LibraryViewModel?) async {
        self.isRefreshing = true
        defer { self.isRefreshing = false }
        await self.refresh()
        await library?.refreshFromNetwork()
    }

    func refresh() async {
        // A refresh cannot replace a list that is still arriving: there would be nothing to swap,
        // and discarding the in-flight request would leave the page loading with no response left.
        guard self.loadingState != .loading, self.loadingState != .loadingMore else { return }

        // A refresh replaces the track list, so any in-flight prefill, full scan, or page fetch is stale.
        self.loadGeneration &+= 1
        self.prefillGeneration += 1
        self.prefillTask?.cancel()
        self.prefillTask = nil
        self.inFlightPageLoad?.cancel()
        self.inFlightPageLoad = nil
        self.loadAllTracksTask?.cancel()
        self.loadAllTracksTask = nil
        self.isLoadingAllTracks = false

        // Manual refresh should fetch fresh data instead of reusing browse cache.
        APICache.shared.invalidate(matching: "browse:")

        guard self.playlistDetail != nil, self.loadingState == .loaded else {
            self.playlistDetail = nil
            self.hasMore = false
            await self.load()
            return
        }

        let playlistTitle = self.playlist.title
        let playlistId = self.playlist.id
        self.logger.info("Refreshing playlist in background: \(playlistTitle), ID: \(playlistId)")

        let generation = self.loadGeneration
        do {
            let result = try await self.fetchPlaylistDetail()
            guard generation == self.loadGeneration else { return }
            self.playlistDetail = result.detail
            self.loadedVideoIds = Set(result.detail.tracks.map(\.videoId))
            self.hasMore = result.hasMore
            self.hasMoreRecommendations = result.hasRecommendations && result.detail.recommendations == nil
            self.cache.save(result.detail, playlistId: playlistId, accountID: self.accountID)
            let loadedTrackCount = result.detail.tracks.count
            let totalTrackCount = result.detail.trackCount ?? loadedTrackCount
            self.logger.info("Playlist refreshed: \(loadedTrackCount) loaded tracks, total: \(totalTrackCount), hasMore: \(self.hasMore)")
            self.prefillNextPage()

            if !self.hasMore {
                await self.loadRecommendationsIfNeeded()
            }
        } catch is CancellationError {
            self.logger.debug("Playlist refresh cancelled")
        } catch {
            // Keep showing the existing detail while refresh fails.
            self.logger.warning("Playlist refresh failed, keeping existing detail: \(error.localizedDescription)")
        }
    }

    /// Loads every remaining page of the playlist so a search can cover all tracks rather than only
    /// the rows already on screen. Repeated calls coalesce onto one scan, and the scroll-driven
    /// prefill is suspended so the pages don't interleave.
    func loadAllTracksForSearch() async {
        if let loadAllTracksTask {
            await loadAllTracksTask.value
            return
        }

        guard self.hasMore else { return }

        self.prefillGeneration += 1
        self.prefillTask?.cancel()
        self.prefillTask = nil
        self.isLoadingAllTracks = true

        let task = Task { [weak self] in
            guard let self else { return }
            while self.hasMore, !Task.isCancelled {
                let appended = await self.appendNextPage()
                if !appended { break }
            }
        }
        self.loadAllTracksTask = task
        await task.value
        self.loadAllTracksTask = nil
        self.isLoadingAllTracks = false
    }

    /// Changes the playlist's server-side order and reloads, so the displayed tracks match the
    /// order YouTube Music now stores for the playlist.
    ///
    /// The write is verified against the order the reloaded header reports. YouTube Music answers
    /// `STATUS_SUCCEEDED` even when it keeps a different order, and the list then looks unchanged,
    /// which is indistinguishable from the sort silently doing nothing. The tracks carry no marker
    /// for the order they are in, so the reloaded header is the only place the mismatch can be seen.
    func changeSortOrder(to sortOrder: PlaylistSortOrder) async {
        guard !self.isChangingSortOrder else { return }
        guard self.playlistDetail?.effectiveSortOrder != sortOrder else { return }

        self.isChangingSortOrder = true
        self.sortOrderError = nil
        defer { self.isChangingSortOrder = false }

        do {
            try await self.client.setPlaylistSortOrder(playlistId: self.playlist.id, sortOrder: sortOrder)
            await self.refresh()
            self.reportSortOrderIfNotApplied(sortOrder)
        } catch {
            self.sortOrderError = error.localizedDescription
            self.logger.error("Failed to change playlist sort order: \(error.localizedDescription)")
        }
    }

    /// Compares the requested order with the one the reloaded playlist header reports, and explains
    /// the outcome when they differ. A header that does not report any selected order is left alone:
    /// that is a gap in the response, not evidence that the write was ignored.
    private func reportSortOrderIfNotApplied(_ requested: PlaylistSortOrder) {
        guard let landed = self.playlistDetail?.sortOrder else { return }

        guard landed != requested else {
            self.logger.info("Playlist sort order is now \(requested.rawValue)")
            return
        }

        self.logger.warning(
            "Playlist sort order was not applied: requested \(requested.rawValue), header still reports \(landed.rawValue)"
        )
        self.sortOrderError = String(localized: "YouTube Music kept the previous order for this playlist.")
    }
}
