import AppKit

// MARK: - HomeCardMenuBuilder

/// Builds the AppKit context menu for a Home card.
///
/// The menu is assembled when the right click happens, so it reads the live like status and the
/// current library playlists, and nothing is attached to a card while it scrolls.
@available(macOS 26.0, *)
@MainActor
final class HomeCardMenuBuilder: NSObject {
    private let client: any YTMusicClientProtocol
    private let playerService: PlayerService
    private let likeStatusManager: SongLikeStatusManager
    private let libraryViewModel: LibraryViewModel?

    var onOpenPlaylist: ((Playlist) -> Void)?
    var onOpenArtist: ((Artist) -> Void)?

    init(environment: HomeCardEnvironment) {
        self.client = environment.client
        self.playerService = environment.playerService
        self.likeStatusManager = environment.likeStatusManager
        self.libraryViewModel = environment.libraryViewModel
        super.init()
    }

    func makeMenu(for cardView: HomeCardView) -> NSMenu? {
        guard let item = cardView.item else { return nil }

        let sections: [[NSMenuItem]]
        switch item {
        case let .song(song):
            sections = self.songSections(for: song, cardView: cardView)
        case let .album(album):
            sections = self.albumSections(for: album, cardView: cardView)
        case let .playlist(playlist):
            sections = self.playlistSections(for: playlist, cardView: cardView)
        case let .artist(artist):
            sections = self.artistSections(for: artist, cardView: cardView)
        }

        let menu = NSMenu()
        for section in sections where !section.isEmpty {
            if !menu.items.isEmpty {
                menu.addItem(.separator())
            }
            section.forEach(menu.addItem)
        }
        return menu.items.isEmpty ? nil : menu
    }

    // MARK: - Menus

    private func songSections(for song: Song, cardView: HomeCardView) -> [[NSMenuItem]] {
        var sections: [[NSMenuItem]] = []

        sections.append([
            self.makeItem(
                String(localized: "Play"),
                systemImage: "play.fill",
                action: #selector(self.playSong(_:)),
                representedObject: song
            ),
        ])

        var rating: [NSMenuItem] = []
        if self.likeStatusManager.isLiked(song) {
            rating.append(self.makeItem(
                String(localized: "Unlike"),
                systemImage: "hand.thumbsup.fill",
                action: #selector(self.unlikeSong(_:)),
                representedObject: song
            ))
        } else {
            rating.append(self.makeItem(
                String(localized: "Like"),
                systemImage: "hand.thumbsup",
                action: #selector(self.likeSong(_:)),
                representedObject: song
            ))
            if self.likeStatusManager.isDisliked(song) {
                rating.append(self.makeItem(
                    String(localized: "Remove Dislike"),
                    systemImage: "hand.thumbsdown.fill",
                    action: #selector(self.undislikeSong(_:)),
                    representedObject: song
                ))
            } else {
                rating.append(self.makeItem(
                    String(localized: "Dislike"),
                    systemImage: "hand.thumbsdown",
                    action: #selector(self.dislikeSong(_:)),
                    representedObject: song
                ))
            }
        }
        sections.append(rating)

        sections.append([
            self.makeItem(
                String(localized: "Start Radio"),
                systemImage: StartRadioContextMenu.systemImage,
                action: #selector(self.startRadio(_:)),
                representedObject: song
            ),
        ])

        sections.append(song.shareURL == nil ? [] : [
            self.makeItem(
                String(localized: "Share"),
                systemImage: "square.and.arrow.up",
                action: #selector(self.share(_:)),
                representedObject: cardView
            ),
        ])

        sections.append([
            self.makeItem(
                String(localized: "Play Next"),
                systemImage: "text.insert",
                action: #selector(self.playNext(_:)),
                representedObject: song
            ),
            self.makeItem(
                String(localized: "Add to Queue"),
                systemImage: "text.append",
                action: #selector(self.addToQueue(_:)),
                representedObject: song
            ),
        ])

        sections.append([self.makeAddToPlaylistItem(for: song)])

        var pages: [NSMenuItem] = []
        if let artist = song.artists.first(where: { $0.hasNavigableId }) {
            pages.append(self.makeItem(
                String(localized: "Go to Artist"),
                systemImage: "person",
                action: #selector(self.goToArtist(_:)),
                representedObject: artist
            ))
        }
        if let album = song.album, album.hasNavigableId {
            let playlist = Playlist(album: album, thumbnailFallback: song.thumbnailURL)
            pages.append(self.makeItem(
                String(localized: "Go to Album"),
                systemImage: "square.stack",
                action: #selector(self.goToAlbum(_:)),
                representedObject: playlist
            ))
        }
        sections.append(pages)

        return sections
    }

    private func albumSections(for album: Album, cardView: HomeCardView) -> [[NSMenuItem]] {
        var sections: [[NSMenuItem]] = []

        sections.append([
            self.makeItem(
                String(localized: "View Album"),
                systemImage: "square.stack",
                action: #selector(self.goToAlbum(_:)),
                representedObject: Playlist(album: album, thumbnailFallback: album.thumbnailURL)
            ),
        ])

        sections.append([
            self.makeItem(
                String(localized: "Play"),
                systemImage: "play.fill",
                action: #selector(self.playAlbum(_:)),
                representedObject: album
            ),
            self.makeItem(
                String(localized: "Play Next"),
                systemImage: "text.insert",
                action: #selector(self.playAlbumNext(_:)),
                representedObject: album
            ),
            self.makeItem(
                String(localized: "Add to Queue"),
                systemImage: "text.append",
                action: #selector(self.addAlbumToQueue(_:)),
                representedObject: album
            ),
        ])

        sections.append(album.shareURL == nil ? [] : [
            self.makeItem(
                String(localized: "Share"),
                systemImage: "square.and.arrow.up",
                action: #selector(self.share(_:)),
                representedObject: cardView
            ),
        ])

        return sections
    }

    private func playlistSections(for playlist: Playlist, cardView: HomeCardView) -> [[NSMenuItem]] {
        var sections: [[NSMenuItem]] = [
            [
                self.makeItem(
                    String(localized: "View Playlist"),
                    systemImage: "music.note.list",
                    action: #selector(self.goToPlaylist(_:)),
                    representedObject: playlist
                ),
            ],
        ]
        sections.append(playlist.shareURL == nil ? [] : [
            self.makeItem(
                String(localized: "Share"),
                systemImage: "square.and.arrow.up",
                action: #selector(self.share(_:)),
                representedObject: cardView
            ),
        ])
        return sections
    }

    private func artistSections(for artist: Artist, cardView: HomeCardView) -> [[NSMenuItem]] {
        var sections: [[NSMenuItem]] = [
            [
                self.makeItem(
                    String(localized: "View Artist"),
                    systemImage: "person",
                    action: #selector(self.goToArtist(_:)),
                    representedObject: artist
                ),
            ],
        ]
        sections.append(artist.shareURL == nil ? [] : [
            self.makeItem(
                String(localized: "Share"),
                systemImage: "square.and.arrow.up",
                action: #selector(self.share(_:)),
                representedObject: cardView
            ),
        ])
        return sections
    }

    /// The Add to Playlist submenu: the library's song playlists, then Create Playlist.
    private func makeAddToPlaylistItem(for song: Song) -> NSMenuItem {
        let playlists = (self.libraryViewModel?.playlists ?? []).filter { playlist in
            !AddToPlaylistOrdering.podcastAutoPlaylistIds.contains(
                AddToPlaylistOrdering.normalizedPlaylistId(playlist.id)
            )
        }

        let submenu = NSMenu(title: String(localized: "Add to Playlist"))
        if playlists.isEmpty {
            let empty = NSMenuItem(
                title: String(localized: "No playlists in library"),
                action: nil,
                keyEquivalent: ""
            )
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for playlist in playlists.prefix(12) {
                submenu.addItem(self.makeItem(
                    playlist.title,
                    systemImage: "music.note.list",
                    action: #selector(self.addSongToPlaylist(_:)),
                    representedObject: AddToPlaylistPayload(song: song, playlistId: playlist.id)
                ))
            }
        }

        submenu.addItem(.separator())
        submenu.addItem(self.makeItem(
            String(localized: "Create Playlist"),
            systemImage: "plus.circle",
            action: #selector(self.createPlaylistWithSong(_:)),
            representedObject: song
        ))

        let item = NSMenuItem(
            title: String(localized: "Add to Playlist"),
            action: nil,
            keyEquivalent: ""
        )
        item.image = NSImage(systemSymbolName: "text.badge.plus", accessibilityDescription: nil)
        item.submenu = submenu
        return item
    }

    private func makeItem(
        _ title: String,
        systemImage: String,
        action: Selector?,
        representedObject: Any? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = representedObject
        item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
        return item
    }

    // MARK: - Actions

    @objc private func playSong(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        Task { await self.playerService.play(song: song) }
    }

    @objc private func playAlbum(_ sender: NSMenuItem) {
        guard let album = sender.representedObject as? Album else { return }
        SongActionsHelper.playAlbum(album, client: self.client, playerService: self.playerService)
    }

    @objc private func playAlbumNext(_ sender: NSMenuItem) {
        guard let album = sender.representedObject as? Album else { return }
        SongActionsHelper.addAlbumToQueueNext(album, client: self.client, playerService: self.playerService)
    }

    @objc private func addAlbumToQueue(_ sender: NSMenuItem) {
        guard let album = sender.representedObject as? Album else { return }
        SongActionsHelper.addAlbumToQueueLast(album, client: self.client, playerService: self.playerService)
    }

    @objc private func likeSong(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        SongActionsHelper.likeSong(song, likeStatusManager: self.likeStatusManager)
    }

    @objc private func unlikeSong(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        SongActionsHelper.unlikeSong(song, likeStatusManager: self.likeStatusManager)
    }

    @objc private func dislikeSong(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        SongActionsHelper.dislikeSong(song, likeStatusManager: self.likeStatusManager)
    }

    @objc private func undislikeSong(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        SongActionsHelper.undislikeSong(song, likeStatusManager: self.likeStatusManager)
    }

    @objc private func startRadio(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        Task { await self.playerService.playWithRadio(song: song) }
    }

    @objc private func share(_ sender: NSMenuItem) {
        guard let cardView = sender.representedObject as? HomeCardView,
              let url = cardView.item?.shareURL
        else { return }
        ShareContextMenu.showSharePicker(for: url, anchor: ShareAnchor(view: cardView))
    }

    @objc private func playNext(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        SongActionsHelper.addToQueueNext(song, playerService: self.playerService)
    }

    @objc private func addToQueue(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        SongActionsHelper.addToQueueLast(song, playerService: self.playerService)
    }

    @objc private func addSongToPlaylist(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? AddToPlaylistPayload else { return }
        Task {
            do {
                _ = try await self.client.addSongToPlaylist(
                    videoId: payload.song.videoId,
                    playlistId: payload.playlistId
                )
                self.libraryViewModel?.markNeedsReloadOnActivation()
            } catch {
                DiagnosticsLogger.api.error(
                    "Failed to add song to playlist from context menu: \(error.localizedDescription)"
                )
            }
        }
    }

    @objc private func createPlaylistWithSong(_ sender: NSMenuItem) {
        guard let song = sender.representedObject as? Song else { return }
        Task {
            do {
                let created = try await self.client.createPlaylist(title: song.title, privacy: .private)
                _ = try await self.client.addSongToPlaylist(videoId: song.videoId, playlistId: created.id)
                self.libraryViewModel?.addToLibrary(playlist: created)
            } catch {
                DiagnosticsLogger.api.error(
                    "Failed to create playlist from context menu: \(error.localizedDescription)"
                )
            }
        }
    }

    @objc private func goToArtist(_ sender: NSMenuItem) {
        guard let artist = sender.representedObject as? Artist else { return }
        self.onOpenArtist?(artist)
    }

    @objc private func goToAlbum(_ sender: NSMenuItem) {
        guard let playlist = sender.representedObject as? Playlist else { return }
        self.onOpenPlaylist?(playlist)
    }

    @objc private func goToPlaylist(_ sender: NSMenuItem) {
        guard let playlist = sender.representedObject as? Playlist else { return }
        self.onOpenPlaylist?(playlist)
    }
}

// MARK: - AddToPlaylistPayload

/// The song and playlist an Add to Playlist menu item carries.
private struct AddToPlaylistPayload {
    let song: Song
    let playlistId: String
}

// MARK: - HomeSectionItem share URL

@available(macOS 26.0, *)
private extension HomeSectionItem {
    var shareURL: URL? {
        switch self {
        case let .song(song): song.shareURL
        case let .album(album): album.shareURL
        case let .playlist(playlist): playlist.shareURL
        case let .artist(artist): artist.shareURL
        }
    }
}
