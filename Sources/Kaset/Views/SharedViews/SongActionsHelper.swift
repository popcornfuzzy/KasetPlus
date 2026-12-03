import Foundation
import SwiftUI

// MARK: - SongActionsHelper

/// Helper for common song actions like liking, disliking, adding to library, and queue management.
@MainActor
enum SongActionsHelper {
    static var artistLibraryReconciliationRetryDelays: [Duration] = [.seconds(2), .seconds(3)]

    /// Identifies one reconciliation: the library it refreshes and the artist it is waiting on.
    ///
    /// The library is part of the key because a reconciliation writes into that library's state. Keyed
    /// by artist alone, two libraries reconciling the same artist cancelled each other's work — which
    /// in the app never happens (there is one library) but in a test process, where every suite builds
    /// its own, means one suite silently cancelling another's refresh.
    private struct ArtistReconciliationKey: Hashable {
        let library: ObjectIdentifier
        let artistId: String
    }

    /// The running reconciliation for a key, tagged so its own end cannot remove a newer one.
    private struct ArtistReconciliation {
        let token: UInt64
        let task: Task<Void, Never>
    }

    private static var artistReconciliations: [ArtistReconciliationKey: ArtistReconciliation] = [:]
    private static var nextReconciliationToken: UInt64 = 0

    /// Whether a reconciliation for this library is still running.
    ///
    /// The reconciliations are their own tasks (they wait for backend propagation, refresh the library and
    /// may reapply the optimistic state), so a reader that needs to know the work has settled has to ask
    /// about the work. The suites that drive them do exactly that instead of sleeping a fixed duration and
    /// hoping the machine was fast enough (`ArtistDetailViewModelTests.awaitArtistReconciliation`).
    static func isReconcilingArtistLibrary(for libraryViewModel: LibraryViewModel) -> Bool {
        let library = ObjectIdentifier(libraryViewModel)
        return self.artistReconciliations.keys.contains { $0.library == library }
    }

    private static func artistLibraryAliases(for artist: Artist, channelId: String) -> [String] {
        var ids = Set([channelId, artist.id])
        if let publicChannelId = artist.publicChannelId {
            ids.insert(publicChannelId)
        }
        return Array(ids)
    }

    private static func preferredLibraryArtistId(for artist: Artist, channelId: String) -> String {
        if artist.hasNavigableId {
            return artist.id
        }

        return channelId
    }

    private static func scheduleArtistLibraryReconciliation(
        _ artist: Artist,
        channelId: String,
        expectedInLibrary: Bool,
        libraryViewModel: LibraryViewModel
    ) {
        let normalizedArtistId = Artist.publicChannelId(for: channelId) ?? channelId
        let key = ArtistReconciliationKey(
            library: ObjectIdentifier(libraryViewModel),
            artistId: normalizedArtistId
        )
        self.artistReconciliations[key]?.task.cancel()

        self.nextReconciliationToken &+= 1
        let token = self.nextReconciliationToken
        let task = Task { @MainActor in
            defer { self.finishArtistReconciliation(key: key, token: token) }

            for delay in self.artistLibraryReconciliationRetryDelays {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }

                guard !Task.isCancelled else { return }

                self.invalidateLibraryResponseCaches()
                await libraryViewModel.refresh()
                self.invalidateLibraryResponseCaches()

                let needsReconciliation = libraryViewModel.needsArtistLibraryReconciliation(
                    artistIds: self.artistLibraryAliases(for: artist, channelId: channelId),
                    expectedInLibrary: expectedInLibrary
                )
                let isInLibrary = self.isArtistInLibrary(
                    artist,
                    channelId: channelId,
                    libraryViewModel: libraryViewModel
                )
                if !needsReconciliation, isInLibrary == expectedInLibrary {
                    DiagnosticsLogger.api.debug(
                        "Artist library reconciliation converged with backend state for \(artist.name, privacy: .public)"
                    )
                    return
                }

                DiagnosticsLogger.api.debug(
                    "Artist library reconciliation is still waiting on backend propagation for \(artist.name, privacy: .public)"
                )
                if isInLibrary != expectedInLibrary {
                    DiagnosticsLogger.api.debug(
                        "Artist library reconciliation is reapplying optimistic state for \(artist.name, privacy: .public)"
                    )
                }

                if expectedInLibrary {
                    self.addArtistToLibrary(artist, channelId: channelId, libraryViewModel: libraryViewModel)
                } else {
                    self.removeArtistFromLibrary(artist, channelId: channelId, libraryViewModel: libraryViewModel)
                }
                libraryViewModel.markNeedsReloadOnActivation()
            }
        }
        self.artistReconciliations[key] = ArtistReconciliation(token: token, task: task)
    }

    /// Clears the key, but only if it still holds the reconciliation that just ended: a task cancelled by
    /// a newer one for the same artist must not unregister its replacement, or a reader waiting for the
    /// work to settle sees "nothing running" while the replacement is still waiting on the backend.
    private static func finishArtistReconciliation(key: ArtistReconciliationKey, token: UInt64) {
        guard self.artistReconciliations[key]?.token == token else { return }
        self.artistReconciliations.removeValue(forKey: key)
    }

    private static func addArtistToLibrary(
        _ artist: Artist,
        channelId: String,
        libraryViewModel: LibraryViewModel
    ) {
        let libraryArtistId = self.preferredLibraryArtistId(for: artist, channelId: channelId)
        libraryViewModel.addToLibrary(artist: artist, libraryArtistId: libraryArtistId)
        for artistId in self.artistLibraryAliases(for: artist, channelId: channelId) {
            libraryViewModel.addToLibrarySet(artistId: artistId)
        }
    }

    private static func removeArtistFromLibrary(
        _ artist: Artist,
        channelId: String,
        libraryViewModel: LibraryViewModel
    ) {
        for artistId in self.artistLibraryAliases(for: artist, channelId: channelId) {
            libraryViewModel.removeFromLibrary(artistId: artistId)
        }
    }

    private static func isArtistInLibrary(
        _ artist: Artist,
        channelId: String,
        libraryViewModel: LibraryViewModel
    ) -> Bool {
        self.artistLibraryAliases(for: artist, channelId: channelId)
            .contains(where: { libraryViewModel.isInLibrary(artistId: $0) })
    }

    /// Likes a song via the API (does not play the song).
    static func likeSong(_ song: Song, likeStatusManager: SongLikeStatusManager) {
        let activeAccountID = likeStatusManager.activeAccountID
        Task {
            await likeStatusManager.like(song, accountID: activeAccountID)
        }
    }

    /// Unlikes a song (removes the like rating) via the API.
    static func unlikeSong(_ song: Song, likeStatusManager: SongLikeStatusManager) {
        let activeAccountID = likeStatusManager.activeAccountID
        Task {
            await likeStatusManager.unlike(song, accountID: activeAccountID)
        }
    }

    /// Dislikes a song via the API (does not play the song).
    static func dislikeSong(_ song: Song, likeStatusManager: SongLikeStatusManager) {
        let activeAccountID = likeStatusManager.activeAccountID
        Task {
            await likeStatusManager.dislike(song, accountID: activeAccountID)
        }
    }

    /// Undislikes a song (removes the dislike rating) via the API.
    static func undislikeSong(_ song: Song, likeStatusManager: SongLikeStatusManager) {
        let activeAccountID = likeStatusManager.activeAccountID
        Task {
            await likeStatusManager.undislike(song, accountID: activeAccountID)
        }
    }

    /// Adds a song to the library by playing it and toggling library status.
    /// Note: This still requires playing because library toggle works on current track.
    static func addToLibrary(_ song: Song, playerService: PlayerService) {
        Task {
            await playerService.play(song: song)
            try? await Task.sleep(for: .milliseconds(100))
            playerService.toggleLibraryStatus()
        }
    }

    /// Adds a song to the library **without starting it**.
    ///
    /// The library is written through the song's own `feedbackTokens`, so nothing has to play: a menu
    /// action on a queue row must never move the playhead, which is what the toggle above did when the
    /// row named a song that was not the one playing.
    ///
    /// The row usually carries the tokens already — its queue entry came from a page that read them.
    /// When it does not, the record is asked for, the same `next` endpoint `PlayerService` uses.
    static func addSongToLibrary(
        _ song: Song,
        client: any YTMusicClientProtocol,
        libraryViewModel: LibraryViewModel?
    ) {
        Task {
            do {
                let record = song.feedbackTokens?.add == nil
                    ? try await client.getSong(videoId: song.videoId)
                    : song

                guard record.isInLibrary != true else {
                    ToastCenter.shared.show(String(localized: "Already in Library"))
                    return
                }
                guard let token = record.feedbackTokens?.add else {
                    DiagnosticsLogger.api.info("No add-to-library token for \(song.videoId, privacy: .public)")
                    ToastCenter.shared.show(String(localized: "Couldn't add to Library"), isError: true)
                    return
                }

                try await client.editSongLibraryStatus(feedbackTokens: [token])
                self.invalidateLibraryResponseCaches()
                libraryViewModel?.markNeedsReloadOnActivation()
                DiagnosticsLogger.api.info("Added song to library: \(song.title)")
                ToastCenter.shared.show(String(localized: "Added to Library"))
            } catch {
                DiagnosticsLogger.api.error("Failed to add song to library: \(Self.writeFailure(error), privacy: .public)")
                ToastCenter.shared.show(String(localized: "Couldn't add to Library"), isError: true)
            }
        }
    }

    /// Adds a playlist to the library, reporting whether the write landed. The caller's control shows
    /// what the server holds, so a failure must reach it instead of being swallowed here.
    @discardableResult
    static func addPlaylistToLibrary(
        _ playlist: Playlist,
        client: any YTMusicClientProtocol,
        libraryViewModel: LibraryViewModel?
    ) async -> Bool {
        do {
            try await client.subscribeToPlaylist(playlistId: playlist.id)
            self.invalidateLibraryResponseCaches()
            libraryViewModel?.markNeedsReloadOnActivation()
            if let libraryViewModel {
                libraryViewModel.addToLibrary(playlist: playlist)

                // Library browse responses can lag briefly behind a successful add.
                try? await Task.sleep(for: .milliseconds(500))
                await libraryViewModel.refresh()
                self.invalidateLibraryResponseCaches()

                if !libraryViewModel.isInLibrary(playlistId: playlist.id) {
                    libraryViewModel.addToLibrary(playlist: playlist)
                    self.invalidateLibraryResponseCaches()
                }
            }
            DiagnosticsLogger.api.info("Added playlist to library: \(playlist.title)")
            ToastCenter.shared.show(
                String(localized: "Added to Library"),
                undoTitle: String(localized: "Undo"),
                undo: {
                    Task { @MainActor in
                        _ = await Self.removePlaylistFromLibrary(
                            playlist,
                            client: client,
                            libraryViewModel: libraryViewModel
                        )
                    }
                }
            )
            return true
        } catch {
            DiagnosticsLogger.api.error("Failed to add playlist to library: \(Self.writeFailure(error), privacy: .public)")
            ToastCenter.shared.show(String(localized: "Couldn't add to Library"), isError: true)
            return false
        }
    }

    /// A log-safe summary of a failed library write: the error's kind and any HTTP or URL code, never
    /// the message the service sent back.
    ///
    /// The log is read over a shared console, so a failure has to say *how* it failed without restating
    /// what the service said about the ID the write named. Logged as plain text the whole description is
    /// `<private>`, which is how a control that failed every time it was clicked left no trace at all.
    static func writeFailure(_ error: Error) -> String {
        switch error {
        case YTMusicError.authExpired: "authExpired"
        case YTMusicError.notAuthenticated: "notAuthenticated"
        case let YTMusicError.networkError(underlying as URLError): "networkError(URLError \(underlying.code.rawValue))"
        case let YTMusicError.networkError(underlying): "networkError(\(type(of: underlying)))"
        case let YTMusicError.apiError(_, code): "apiError(\(code.map { "HTTP \($0)" } ?? "no code"))"
        case YTMusicError.parseError(_): "parseError"
        case YTMusicError.playbackError(_): "playbackError"
        case YTMusicError.invalidInput(_): "invalidInput"
        case YTMusicError.unknown(_): "unknown"
        default: "\(type(of: error))"
        }
    }

    /// Removes a playlist from the library, reporting whether the write landed (see
    /// `addPlaylistToLibrary`).
    @discardableResult
    static func removePlaylistFromLibrary(
        _ playlist: Playlist,
        client: any YTMusicClientProtocol,
        libraryViewModel: LibraryViewModel?
    ) async -> Bool {
        do {
            try await client.unsubscribeFromPlaylist(playlistId: playlist.id)
            self.invalidateLibraryResponseCaches()
            libraryViewModel?.markNeedsReloadOnActivation()
            if let libraryViewModel {
                libraryViewModel.removeFromLibrary(playlistId: playlist.id)

                // Library browse responses can lag briefly behind a successful removal.
                try? await Task.sleep(for: .milliseconds(500))
                await libraryViewModel.refresh()
                self.invalidateLibraryResponseCaches()

                if libraryViewModel.isInLibrary(playlistId: playlist.id) {
                    libraryViewModel.removeFromLibrary(playlistId: playlist.id)
                    self.invalidateLibraryResponseCaches()
                }
            }
            DiagnosticsLogger.api.info("Removed playlist from library: \(playlist.title)")
            ToastCenter.shared.show(
                String(localized: "Removed from Library"),
                undoTitle: String(localized: "Undo"),
                undo: {
                    Task { @MainActor in
                        _ = await Self.addPlaylistToLibrary(
                            playlist,
                            client: client,
                            libraryViewModel: libraryViewModel
                        )
                    }
                }
            )
            return true
        } catch {
            DiagnosticsLogger.api.error("Failed to remove playlist from library: \(Self.writeFailure(error), privacy: .public)")
            ToastCenter.shared.show(String(localized: "Couldn't remove from Library"), isError: true)
            return false
        }
    }

    /// Subscribes to a podcast show (adds to library).
    static func subscribeToPodcast(
        _ show: PodcastShow,
        client: any YTMusicClientProtocol,
        libraryViewModel: LibraryViewModel?
    ) async throws {
        try await client.subscribeToPodcast(showId: show.id)
        self.invalidateLibraryResponseCaches()
        libraryViewModel?.markNeedsReloadOnActivation()
        if let libraryViewModel {
            libraryViewModel.addToLibrary(podcast: show)

            // Library browse responses can lag briefly behind a successful subscribe.
            try? await Task.sleep(for: .milliseconds(500))
            await libraryViewModel.refresh()
            self.invalidateLibraryResponseCaches()

            if !libraryViewModel.isInLibrary(podcastId: show.id) {
                libraryViewModel.addToLibrary(podcast: show)
                self.invalidateLibraryResponseCaches()
            }
        }
        DiagnosticsLogger.api.info("Subscribed to podcast: \(show.title)")
        ToastCenter.shared.show(String(localized: "Subscribed to Podcast"))
    }

    /// Unsubscribes from a podcast show (removes from library).
    static func unsubscribeFromPodcast(
        _ show: PodcastShow,
        client: any YTMusicClientProtocol,
        libraryViewModel: LibraryViewModel?
    ) async throws {
        DiagnosticsLogger.api.debug("Attempting to unsubscribe from podcast: \(show.id), libraryViewModel is \(libraryViewModel == nil ? "nil" : "present")")
        try await client.unsubscribeFromPodcast(showId: show.id)
        self.invalidateLibraryResponseCaches()
        libraryViewModel?.markNeedsReloadOnActivation()
        if let libraryViewModel {
            libraryViewModel.removeFromLibrary(podcastId: show.id)

            // Library browse responses can lag briefly behind a successful removal.
            try? await Task.sleep(for: .milliseconds(500))
            await libraryViewModel.refresh()
            self.invalidateLibraryResponseCaches()

            if libraryViewModel.isInLibrary(podcastId: show.id) {
                libraryViewModel.removeFromLibrary(podcastId: show.id)
                self.invalidateLibraryResponseCaches()
            }
        }
        DiagnosticsLogger.api.info("Unsubscribed from podcast: \(show.title)")
        ToastCenter.shared.show(String(localized: "Unsubscribed from Podcast"))
    }

    /// Subscribes to an artist (adds to library).
    static func subscribeToArtist(
        _ artist: Artist,
        channelId: String,
        client: any YTMusicClientProtocol,
        libraryViewModel: LibraryViewModel?
    ) async throws {
        if let libraryViewModel {
            self.addArtistToLibrary(artist, channelId: channelId, libraryViewModel: libraryViewModel)
            libraryViewModel.markNeedsReloadOnActivation()
        }

        do {
            try await client.subscribeToArtist(channelId: channelId)
            self.invalidateLibraryResponseCaches()
            if let libraryViewModel {
                self.scheduleArtistLibraryReconciliation(
                    artist,
                    channelId: channelId,
                    expectedInLibrary: true,
                    libraryViewModel: libraryViewModel
                )
            }
            DiagnosticsLogger.api.info("Subscribed to artist: \(artist.name)")
            ToastCenter.shared.show(String(localized: "Following Artist"))
        } catch {
            if let libraryViewModel {
                self.removeArtistFromLibrary(artist, channelId: channelId, libraryViewModel: libraryViewModel)
                libraryViewModel.markNeedsReloadOnActivation()
            }
            DiagnosticsLogger.api.error("Failed to subscribe to artist: \(error.localizedDescription)")
            throw error
        }
    }

    /// Unsubscribes from an artist (removes from library).
    static func unsubscribeFromArtist(
        _ artist: Artist,
        channelId: String,
        client: any YTMusicClientProtocol,
        libraryViewModel: LibraryViewModel?
    ) async throws {
        if let libraryViewModel {
            self.removeArtistFromLibrary(artist, channelId: channelId, libraryViewModel: libraryViewModel)
            libraryViewModel.markNeedsReloadOnActivation()
        }

        do {
            try await client.unsubscribeFromArtist(channelId: channelId)
            self.invalidateLibraryResponseCaches()
            if let libraryViewModel {
                self.scheduleArtistLibraryReconciliation(
                    artist,
                    channelId: channelId,
                    expectedInLibrary: false,
                    libraryViewModel: libraryViewModel
                )
            }
            DiagnosticsLogger.api.info("Unsubscribed from artist: \(artist.name)")
            ToastCenter.shared.show(String(localized: "Unfollowed Artist"))
        } catch {
            if let libraryViewModel {
                self.addArtistToLibrary(artist, channelId: channelId, libraryViewModel: libraryViewModel)
                libraryViewModel.markNeedsReloadOnActivation()
            }
            DiagnosticsLogger.api.error("Failed to unsubscribe from artist: \(error.localizedDescription)")
            throw error
        }
    }

    private static func invalidateLibraryResponseCaches() {
        // Library mutations can leave stale data in both the app-level cache and URL loading cache.
        APICache.shared.invalidate(matching: "browse:")
        URLCache.shared.removeAllCachedResponses()
    }

    // MARK: - Queue Actions

    /// Adds a song to play next (immediately after current track).
    static func addToQueueNext(_ song: Song, playerService: PlayerService) {
        playerService.insertNextInQueue([song])
        DiagnosticsLogger.ui.info("Added song to play next: \(song.title)")
        ToastCenter.shared.show(String(localized: "Playing Next"))
    }

    /// Adds a song to the end of the queue.
    static func addToQueueLast(_ song: Song, playerService: PlayerService) {
        playerService.appendToQueue([song])
        DiagnosticsLogger.ui.info("Added song to end of queue: \(song.title)")
        ToastCenter.shared.show(String(localized: "Added to Queue"))
    }

    /// Adds multiple songs (e.g., from an album) to play next.
    /// - Parameters:
    ///   - fallbackArtist: Artist name to use when songs have empty artists (e.g., album author)
    ///   - fallbackAlbum: Album info to use when songs don't have album metadata (e.g., album title/cover)
    static func addSongsToQueueNext(
        _ songs: [Song],
        playerService: PlayerService,
        fallbackArtist: String? = nil,
        fallbackAlbum: Album? = nil
    ) {
        guard !songs.isEmpty else { return }

        // Clean artists and use fallback when empty
        let cleanedSongs = songs.map { song in
            var cleanedArtists = song.artists.compactMap { artist -> Artist? in
                if artist.name == "Album" { return nil }
                var cleanName = artist.name
                if cleanName.hasPrefix("Album, ") {
                    cleanName = String(cleanName.dropFirst(7))
                }
                return Artist(id: artist.id, name: cleanName)
            }

            // Use fallback artist if artists are empty (and clean the fallback too)
            if cleanedArtists.isEmpty, let fallback = fallbackArtist, !fallback.isEmpty {
                // Clean the fallback string - it might have "Album, " prefix or be "Album"
                var cleanFallback = fallback
                if cleanFallback == "Album" {
                    cleanFallback = "Unknown Artist"
                } else if cleanFallback.hasPrefix("Album, ") {
                    cleanFallback = String(cleanFallback.dropFirst(7))
                }
                // Also handle case where it's "Album, Artist" but we got it as a combined string
                if cleanFallback.contains("Album,") {
                    // Try to extract just the artist part after "Album,"
                    let parts = cleanFallback.split(separator: ",", maxSplits: 1)
                    if parts.count > 1 {
                        cleanFallback = String(parts[1]).trimmingCharacters(in: .whitespaces)
                    }
                }
                cleanedArtists = [Artist(id: "unknown", name: cleanFallback)]
            }

            // Use fallback album if song doesn't have album info
            let finalAlbum = song.album ?? fallbackAlbum
            // Use fallback thumbnail if song doesn't have one
            let finalThumbnail = song.thumbnailURL ?? fallbackAlbum?.thumbnailURL

            return Song(
                id: song.id,
                title: song.title,
                artists: cleanedArtists,
                album: finalAlbum,
                duration: song.duration,
                thumbnailURL: finalThumbnail,
                videoId: song.videoId
            )
        }

        playerService.insertNextInQueue(cleanedSongs)
        DiagnosticsLogger.ui.info("Added \(cleanedSongs.count) songs to play next")
    }

    /// Adds multiple songs (e.g., from an album) to the end of the queue.
    /// - Parameters:
    ///   - fallbackArtist: Artist name to use when songs have empty artists (e.g., album author)
    ///   - fallbackAlbum: Album info to use when songs don't have album metadata (e.g., album title/cover)
    static func addSongsToQueueLast(
        _ songs: [Song],
        playerService: PlayerService,
        fallbackArtist: String? = nil,
        fallbackAlbum: Album? = nil
    ) {
        guard !songs.isEmpty else { return }

        // Clean artists and use fallback when empty
        let cleanedSongs = songs.map { song in
            var cleanedArtists = song.artists.compactMap { artist -> Artist? in
                if artist.name == "Album" { return nil }
                var cleanName = artist.name
                if cleanName.hasPrefix("Album, ") {
                    cleanName = String(cleanName.dropFirst(7))
                }
                return Artist(id: artist.id, name: cleanName)
            }

            // Use fallback artist if artists are empty (and clean the fallback too)
            if cleanedArtists.isEmpty, let fallback = fallbackArtist, !fallback.isEmpty {
                // Clean the fallback string - it might have "Album, " prefix or be "Album"
                var cleanFallback = fallback
                if cleanFallback == "Album" {
                    cleanFallback = "Unknown Artist"
                } else if cleanFallback.hasPrefix("Album, ") {
                    cleanFallback = String(cleanFallback.dropFirst(7))
                }
                // Also handle case where it's "Album, Artist" but we got it as a combined string
                if cleanFallback.contains("Album,") {
                    // Try to extract just the artist part after "Album,"
                    let parts = cleanFallback.split(separator: ",", maxSplits: 1)
                    if parts.count > 1 {
                        cleanFallback = String(parts[1]).trimmingCharacters(in: .whitespaces)
                    }
                }
                cleanedArtists = [Artist(id: "unknown", name: cleanFallback)]
            }

            // Use fallback album if song doesn't have album info
            let finalAlbum = song.album ?? fallbackAlbum
            // Use fallback thumbnail if song doesn't have one
            let finalThumbnail = song.thumbnailURL ?? fallbackAlbum?.thumbnailURL

            return Song(
                id: song.id,
                title: song.title,
                artists: cleanedArtists,
                album: finalAlbum,
                duration: song.duration,
                thumbnailURL: finalThumbnail,
                videoId: song.videoId
            )
        }

        playerService.appendToQueue(cleanedSongs)
        DiagnosticsLogger.ui.info("Added \(cleanedSongs.count) songs to end of queue")
    }

    // MARK: - Album Queue Actions

    /// Adds an album's songs to play next (immediately after current track).
    static func addAlbumToQueueNext(
        _ album: Album,
        client: any YTMusicClientProtocol,
        playerService: PlayerService
    ) {
        Task {
            do {
                // Fetch album tracks - albums are treated as playlists
                let response = try await client.getPlaylist(id: album.id)
                var songs = response.detail.tracks

                guard !songs.isEmpty else { return }

                // Clean up album artists - filter out "Album" keyword and clean names
                let cleanAlbumArtists = (album.artists ?? []).compactMap { artist -> Artist? in
                    var cleanName = artist.name

                    // Skip artists that are literally just "Album" (the keyword, not an artist name)
                    if cleanName == "Album" {
                        return nil
                    }

                    // Also clean "Album, " prefix if present
                    if cleanName.hasPrefix("Album, ") {
                        cleanName = String(cleanName.dropFirst(7))
                    }

                    return Artist(id: artist.id, name: cleanName)
                }

                // Populate album and artist info for each song
                songs = songs.map { song in
                    // Use song artists if available and not empty, otherwise use cleaned album artists
                    let baseArtists = !song.artists.isEmpty ? song.artists : cleanAlbumArtists

                    // Also clean song artists - filter "Album" keyword and clean names
                    let effectiveArtists = baseArtists.compactMap { artist -> Artist? in
                        var cleanName = artist.name

                        // Skip artists that are literally just "Album"
                        if cleanName == "Album" {
                            return nil
                        }

                        // Clean "Album, " prefix if present
                        if cleanName.hasPrefix("Album, ") {
                            cleanName = String(cleanName.dropFirst(7))
                        }
                        return Artist(id: artist.id, name: cleanName)
                    }

                    // Create updated song with album info and proper artists
                    return Song(
                        id: song.id,
                        title: song.title,
                        artists: effectiveArtists,
                        album: Album(
                            id: album.id,
                            title: album.title,
                            artists: cleanAlbumArtists,
                            thumbnailURL: album.thumbnailURL,
                            year: nil,
                            trackCount: album.trackCount
                        ),
                        duration: song.duration,
                        thumbnailURL: song.thumbnailURL ?? album.thumbnailURL,
                        videoId: song.videoId,
                        hasVideo: song.hasVideo,
                        musicVideoType: song.musicVideoType,
                        counterpart: song.counterpart
                    )
                }

                // The album's own queue says which song stands at each video's place.
                songs = await AlbumSongResolver.songs(for: songs, album: album, client: client)

                playerService.insertNextInQueue(songs)
                DiagnosticsLogger.ui.info("Added album '\(album.title)' (\(songs.count) songs) to play next")
            } catch {
                DiagnosticsLogger.ui.error("Failed to add album to queue: \(error.localizedDescription)")
            }
        }
    }

    /// Adds an album's songs to the end of the queue.
    static func addAlbumToQueueLast(
        _ album: Album,
        client: any YTMusicClientProtocol,
        playerService: PlayerService
    ) {
        Task {
            do {
                // Fetch album tracks - albums are treated as playlists
                let response = try await client.getPlaylist(id: album.id)
                var songs = response.detail.tracks

                guard !songs.isEmpty else { return }

                // Clean up album artists - filter out "Album" keyword and clean names
                let cleanAlbumArtists = (album.artists ?? []).compactMap { artist -> Artist? in
                    var cleanName = artist.name

                    // Skip artists that are literally just "Album" (the keyword, not an artist name)
                    if cleanName == "Album" {
                        return nil
                    }

                    // Also clean "Album, " prefix if present
                    if cleanName.hasPrefix("Album, ") {
                        cleanName = String(cleanName.dropFirst(7))
                    }

                    return Artist(id: artist.id, name: cleanName)
                }

                // Populate album and artist info for each song
                songs = songs.map { song in
                    // Use song artists if available and not empty, otherwise use cleaned album artists
                    let baseArtists = !song.artists.isEmpty ? song.artists : cleanAlbumArtists

                    // Also clean song artists - filter "Album" keyword and clean names
                    let effectiveArtists = baseArtists.compactMap { artist -> Artist? in
                        var cleanName = artist.name

                        // Skip artists that are literally just "Album"
                        if cleanName == "Album" {
                            return nil
                        }

                        // Clean "Album, " prefix if present
                        if cleanName.hasPrefix("Album, ") {
                            cleanName = String(cleanName.dropFirst(7))
                        }
                        return Artist(id: artist.id, name: cleanName)
                    }

                    // Create updated song with album info and proper artists
                    return Song(
                        id: song.id,
                        title: song.title,
                        artists: effectiveArtists,
                        album: Album(
                            id: album.id,
                            title: album.title,
                            artists: cleanAlbumArtists,
                            thumbnailURL: album.thumbnailURL,
                            year: nil,
                            trackCount: album.trackCount
                        ),
                        duration: song.duration,
                        thumbnailURL: song.thumbnailURL ?? album.thumbnailURL,
                        videoId: song.videoId,
                        hasVideo: song.hasVideo,
                        musicVideoType: song.musicVideoType,
                        counterpart: song.counterpart
                    )
                }

                songs = await AlbumSongResolver.songs(for: songs, album: album, client: client)

                playerService.appendToQueue(songs)
                DiagnosticsLogger.ui.info("Added album '\(album.title)' (\(songs.count) songs) to end of queue")
            } catch {
                DiagnosticsLogger.ui.error("Failed to add album to queue: \(error.localizedDescription)")
            }
        }
    }

    /// Plays an album immediately, replacing the current queue.
    static func playAlbum(
        _ album: Album,
        client: any YTMusicClientProtocol,
        playerService: PlayerService,
        shuffled: Bool = false
    ) {
        Task {
            do {
                // Fetch album tracks - albums are treated as playlists
                let response = try await client.getPlaylist(id: album.id)
                var songs = response.detail.tracks

                guard !songs.isEmpty else { return }

                // Clean up album artists - filter out "Album" keyword and clean names
                let cleanAlbumArtists = (album.artists ?? []).compactMap { artist -> Artist? in
                    var cleanName = artist.name

                    // Skip artists that are literally just "Album" (the keyword, not an artist name)
                    if cleanName == "Album" {
                        return nil
                    }

                    // Also clean "Album, " prefix if present
                    if cleanName.hasPrefix("Album, ") {
                        cleanName = String(cleanName.dropFirst(7))
                    }

                    return Artist(id: artist.id, name: cleanName)
                }

                // Populate album and artist info for each song
                songs = songs.map { song in
                    // Use song artists if available and not empty, otherwise use cleaned album artists
                    let baseArtists = !song.artists.isEmpty ? song.artists : cleanAlbumArtists

                    // Also clean song artists - filter "Album" keyword and clean names
                    let effectiveArtists = baseArtists.compactMap { artist -> Artist? in
                        var cleanName = artist.name

                        // Skip artists that are literally just "Album"
                        if cleanName == "Album" {
                            return nil
                        }

                        // Clean "Album, " prefix if present
                        if cleanName.hasPrefix("Album, ") {
                            cleanName = String(cleanName.dropFirst(7))
                        }
                        return Artist(id: artist.id, name: cleanName)
                    }

                    // Create album object for the song
                    let songAlbum = Album(
                        id: album.id,
                        title: album.title,
                        artists: cleanAlbumArtists.isEmpty ? nil : cleanAlbumArtists,
                        thumbnailURL: album.thumbnailURL,
                        year: album.year,
                        trackCount: songs.count
                    )

                    // Create updated song with album info and proper artists
                    return Song(
                        id: song.id,
                        title: song.title,
                        artists: effectiveArtists.isEmpty ? cleanAlbumArtists : effectiveArtists,
                        album: songAlbum,
                        duration: song.duration,
                        thumbnailURL: song.thumbnailURL ?? album.thumbnailURL,
                        videoId: song.videoId,
                        hasVideo: song.hasVideo,
                        musicVideoType: song.musicVideoType,
                        counterpart: song.counterpart
                    )
                }

                songs = await AlbumSongResolver.songs(for: songs, album: album, client: client)

                // Stop current playback and play the album
                let queue = shuffled ? songs.shuffled() : songs
                await playerService.playQueue(queue, startingAt: 0)
                DiagnosticsLogger.ui.info(
                    "Playing album '\(album.title)' (\(queue.count) songs)\(shuffled ? ", shuffled" : "")"
                )
            } catch {
                DiagnosticsLogger.ui.error("Failed to play album: \(error.localizedDescription)")
            }
        }
    }

    /// Shuffles an artist's songs, fetching the artist page for them first.
    ///
    /// The search row carries no tracks, so the page is what has the songs to shuffle — the same fetch
    /// the artist page's own Shuffle button makes.
    static func shuffleArtist(
        _ artist: Artist,
        client: any YTMusicClientProtocol,
        playerService: PlayerService
    ) {
        Task {
            do {
                let detail = try await client.getArtist(id: artist.id)
                guard !detail.songs.isEmpty else { return }

                await playerService.playQueue(detail.songs.shuffled(), startingAt: 0)
                DiagnosticsLogger.ui.info("Shuffled artist '\(artist.name)' (\(detail.songs.count) songs)")
            } catch {
                DiagnosticsLogger.ui.error("Failed to shuffle artist: \(error.localizedDescription)")
            }
        }
    }

    /// Plays an artist's mix, the personalized radio the artist page offers beside Shuffle.
    ///
    /// The mix's playlist ID is a property of the artist page, so it is fetched here; an artist whose
    /// page names no mix has nothing to play, which the log records.
    static func playArtistMix(
        _ artist: Artist,
        client: any YTMusicClientProtocol,
        playerService: PlayerService
    ) {
        Task {
            do {
                let detail = try await client.getArtist(id: artist.id)
                guard let mixPlaylistId = detail.mixPlaylistId else {
                    DiagnosticsLogger.ui.info("Artist '\(artist.name)' has no mix to play")
                    return
                }

                await playerService.playWithMix(playlistId: mixPlaylistId, startVideoId: nil)
                DiagnosticsLogger.ui.info("Playing the mix for artist '\(artist.name)'")
            } catch {
                DiagnosticsLogger.ui.error("Failed to play artist mix: \(error.localizedDescription)")
            }
        }
    }

    /// Plays a playlist immediately, replacing the current queue.
    ///
    /// The playlist's tracks are fetched first, as its own page does: a search row carries only the
    /// header, so there is nothing to queue until the tracks arrive.
    static func playPlaylist(
        _ playlist: Playlist,
        client: any YTMusicClientProtocol,
        playerService: PlayerService,
        shuffled: Bool = false
    ) {
        Task {
            do {
                let tracks = try await client.getPlaylistAllTracks(playlistId: playlist.id)
                guard !tracks.isEmpty else { return }

                let queue = shuffled ? tracks.shuffled() : tracks
                await playerService.playQueue(queue, startingAt: 0)
                DiagnosticsLogger.ui.info(
                    "Playing playlist '\(playlist.title)' (\(queue.count) songs)\(shuffled ? ", shuffled" : "")"
                )
            } catch {
                DiagnosticsLogger.ui.error("Failed to play playlist: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - LikeDislikeContextMenu

/// Reusable context menu items for like/dislike actions.
@available(macOS 26.0, *)
struct LikeDislikeContextMenu: View {
    let song: Song
    let likeStatusManager: SongLikeStatusManager

    var body: some View {
        // Show Unlike if already liked, otherwise show Like
        if self.likeStatusManager.isLiked(self.song) {
            Button {
                SongActionsHelper.unlikeSong(self.song, likeStatusManager: self.likeStatusManager)
            } label: {
                Label("Unlike", systemImage: "hand.thumbsup.fill")
            }
        } else {
            Button {
                SongActionsHelper.likeSong(self.song, likeStatusManager: self.likeStatusManager)
            } label: {
                Label("Like", systemImage: "hand.thumbsup")
            }

            // Only show Dislike if not already liked
            if self.likeStatusManager.isDisliked(self.song) {
                Button {
                    SongActionsHelper.undislikeSong(self.song, likeStatusManager: self.likeStatusManager)
                } label: {
                    Label("Remove Dislike", systemImage: "hand.thumbsdown.fill")
                }
            } else {
                Button {
                    SongActionsHelper.dislikeSong(self.song, likeStatusManager: self.likeStatusManager)
                } label: {
                    Label("Dislike", systemImage: "hand.thumbsdown")
                }
            }
        }
    }
}

// MARK: - AddToQueueContextMenu

/// Reusable context menu items for adding songs to the queue.
@available(macOS 26.0, *)
struct AddToQueueContextMenu: View {
    let song: Song
    let playerService: PlayerService

    var body: some View {
        Button {
            SongActionsHelper.addToQueueNext(self.song, playerService: self.playerService)
        } label: {
            Label("Play Next", systemImage: "text.insert")
        }

        Button {
            SongActionsHelper.addToQueueLast(self.song, playerService: self.playerService)
        } label: {
            Label("Add to Queue", systemImage: "text.append")
        }
    }
}
