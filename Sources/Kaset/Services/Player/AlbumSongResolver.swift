import Foundation

// MARK: - AlbumSongResolver

/// Puts an album's songs in place of the music videos its queue lists.
///
/// An album page can list the music video of a track, sometimes with no `musicVideoType` at all.
/// The album's own queue says which song stands at each place (`AlbumQueueParser`), so an album of
/// videos plays as songs from the first note instead of playing the video and searching for it.
@MainActor
enum AlbumSongResolver {
    /// The tracks with their music-video rows replaced by the album's songs.
    ///
    /// The song keeps the album's metadata and carries the video as its counterpart, so the sidebar's
    /// Video toggle still finds the upload the album listed. Rows the queue names no song for are
    /// left untouched, and play the way they did before.
    ///
    /// - Parameters:
    ///   - tracks: The album page's rows, in album order.
    ///   - album: The album the rows belong to, for the metadata a queue entry does not carry.
    ///   - preferAudioVariants: Whether the setting asks for song versions at all.
    ///   - fetch: Reads the album's song variants, injected so the mapping can be tested on its own.
    static func songs(
        for tracks: [Song],
        album: Album,
        preferAudioVariants: Bool,
        fetch: (String) async throws -> [AlbumSongVariant]
    ) async -> [Song] {
        guard preferAudioVariants, album.hasNavigableId, !tracks.isEmpty else { return tracks }

        // A row typed as a song has no video to replace. A row with no type is looked up too: an
        // album whose entry is the music video lists it under the song's title with none.
        guard tracks.contains(where: { $0.isVideoVariant || $0.musicVideoType == nil }) else {
            return tracks
        }

        let variants: [AlbumSongVariant]
        do {
            variants = try await fetch(album.id)
        } catch {
            DiagnosticsLogger.player.warning(
                "Album \(album.id) named no songs: \(error.localizedDescription)"
            )
            return tracks
        }
        guard !variants.isEmpty else { return tracks }

        let songsByVideoId = variants.reduce(into: [String: Song]()) { songs, variant in
            songs[variant.videoId] = variant.song
        }

        let resolved = tracks.map { track in
            guard let song = songsByVideoId[track.videoId] else { return track }
            return Self.merged(song, withVideo: track, album: album)
        }

        DiagnosticsLogger.player.info(
            "Album \(album.id): \(tracks.count) rows, \(tracks.filter { songsByVideoId[$0.videoId] != nil }.count) play as their song"
        )
        return resolved
    }

    /// The same replacement, reading the album's queue through the app's client.
    static func songs(
        for tracks: [Song],
        album: Album,
        client: any YTMusicClientProtocol
    ) async -> [Song] {
        await self.songs(
            for: tracks,
            album: album,
            preferAudioVariants: SettingsManager.shared.preferAudioVersionsEnabled
        ) { albumId in
            try await client.getAlbumSongVariants(albumId: albumId)
        }
    }

    // MARK: - Private

    /// The album's song at the video's place: album metadata in, the video kept as the counterpart.
    private static func merged(_ song: Song, withVideo videoSong: Song, album: Album) -> Song {
        // The album's upload is the song's music video — the queue paired the two, which is why this
        // row is being replaced — but a page can list it without a type. An untyped counterpart reads
        // as the *audio* variant, so the matcher would play the upload and the sidebar would have no
        // video to offer. Only `.omv` has video content, so that is what an untyped upload gets.
        var upload = videoSong
        upload.musicVideoType = upload.musicVideoType ?? .omv

        return Song(
            id: song.videoId,
            title: song.title,
            artists: song.artists.isEmpty ? videoSong.artists : song.artists,
            album: videoSong.album ?? Album(
                id: album.id,
                title: album.title,
                artists: album.artists,
                thumbnailURL: album.thumbnailURL,
                year: album.year,
                trackCount: album.trackCount
            ),
            duration: song.duration ?? videoSong.duration,
            thumbnailURL: videoSong.thumbnailURL ?? song.thumbnailURL ?? album.thumbnailURL,
            videoId: song.videoId,
            hasVideo: videoSong.hasVideo,
            musicVideoType: .atv,
            counterpart: SongCounterpart(song: upload),
            likeStatus: videoSong.likeStatus,
            isInLibrary: videoSong.isInLibrary,
            feedbackTokens: videoSong.feedbackTokens
        )
    }

}
