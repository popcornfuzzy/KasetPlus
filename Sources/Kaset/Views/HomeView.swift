import SwiftUI

/// Home view displaying personalized content sections.
@available(macOS 26.0, *)
struct HomeView: View {
    @State var viewModel: HomeViewModel
    @Environment(PlayerService.self) private var playerService
    @Environment(SongLikeStatusManager.self) private var likeStatusManager
    @Environment(LibraryViewModel.self) private var libraryViewModel: LibraryViewModel?
    @Environment(AccountService.self) private var accountService: AccountService?
    @State private var navigationPath = NavigationPath()
    @State private var networkMonitor = NetworkMonitor.shared

    var body: some View {
        PageNavigationStack(id: "home", path: self.$navigationPath) {
            Group {
                if !self.networkMonitor.isConnected, !self.viewModel.loadingState.hasContent {
                    ErrorView(
                        title: String(localized: "No Connection"),
                        message: String(localized: "Please check your internet connection and try again.")
                    ) {
                        Task { await self.viewModel.refresh() }
                    }
                } else {
                    switch self.viewModel.loadingState {
                    case .idle, .loading:
                        HomeLoadingView()
                    case .loaded, .loadingMore:
                        self.contentView
                    case let .error(error):
                        ErrorView(error: error) {
                            Task { await self.viewModel.refresh() }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .pageTitle(id: "home", title: String(localized: "Home"))
            .navigationDestinations(client: self.viewModel.client, artistPath: self.$navigationPath)
            // The pane draws the bar itself (`PlayerBar`); the page reserves the band it sits in.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PlayerBar.reservedBand
            }
        }
        // The feed is the account's, so the page tells its model which account it is showing. The model
        // shows the skeleton until that account's fresh feed arrives.
        .onAppear {
            let accountID = self.accountService?.currentAccount?.id
            Task {
                await self.viewModel.activate(accountID: accountID)
            }
        }
        .onChange(of: self.accountService?.currentAccount?.id) { _, accountID in
            Task {
                await self.viewModel.activate(accountID: accountID)
            }
        }
        .refreshable {
            await self.viewModel.refresh()
        }
    }

    // MARK: - Views

    private var contentView: some View {
        HomeFeedCollectionView(
            sections: self.viewModel.sections,
            client: self.viewModel.client,
            playerService: self.playerService,
            likeStatusManager: self.likeStatusManager,
            libraryViewModel: self.libraryViewModel,
            onSelect: { item in self.playItem(item) }
        )
    }

    // MARK: - Actions

    private func playItem(_ item: HomeSectionItem) {
        item.performDefaultAction(
            playerService: self.playerService,
            openPlaylist: { self.navigationPath.append($0) },
            openArtist: { self.navigationPath.append($0) }
        )
    }
}

// MARK: - HomeCardMenuContent

/// The card's context menu, as its own view.
///
/// Dedicated for the same reason as `PlaylistTrackMenuContent`: the like lookup happens inside *this*
/// view's body, which SwiftUI evaluates when the menu opens. Evaluating it in `HomeView`'s body
/// subscribed the whole page to `SongLikeStatusManager`, so rating a song anywhere rebuilt every
/// visible card.
@available(macOS 26.0, *)
struct HomeCardMenuContent: View {
    let item: HomeSectionItem
    let client: any YTMusicClientProtocol
    let likeStatusManager: SongLikeStatusManager
    let playerService: PlayerService
    let libraryViewModel: LibraryViewModel?
    let shareAnchor: ShareAnchor?

    var body: some View {
        switch self.item {
        case let .song(song):
            Button {
                Task { await self.playerService.play(song: song) }
            } label: {
                Label("Play", systemImage: "play.fill")
            }

            Divider()

            LikeDislikeContextMenu(song: song, likeStatusManager: self.likeStatusManager)

            Divider()

            StartRadioContextMenu.menuItem(for: song, playerService: self.playerService)

            Divider()

            ShareContextMenu.menuItem(for: song, anchor: self.shareAnchor)

            Divider()

            AddToQueueContextMenu(song: song, playerService: self.playerService)

            Divider()

            AddToPlaylistContextMenu(
                song: song,
                client: self.client,
                libraryViewModel: self.libraryViewModel
            )

            Divider()

            if let artist = song.artists.first(where: { $0.hasNavigableId }) {
                NavigationLink(value: artist) {
                    Label("Go to Artist", systemImage: "person")
                }
            }

            if let album = song.album, album.hasNavigableId {
                NavigationLink(value: Self.playlist(for: album, thumbnailURL: album.thumbnailURL ?? song.thumbnailURL)) {
                    Label("Go to Album", systemImage: "square.stack")
                }
            }

        case let .album(album):
            NavigationLink(value: Self.playlist(for: album, thumbnailURL: album.thumbnailURL)) {
                Label("View Album", systemImage: "square.stack")
            }

            Divider()

            // Play / Play Next / Add to Queue for albums
            Button {
                SongActionsHelper.playAlbum(
                    album,
                    client: self.client,
                    playerService: self.playerService
                )
            } label: {
                Label("Play", systemImage: "play.fill")
            }

            Button {
                SongActionsHelper.addAlbumToQueueNext(
                    album,
                    client: self.client,
                    playerService: self.playerService
                )
            } label: {
                Label("Play Next", systemImage: "text.insert")
            }

            Button {
                SongActionsHelper.addAlbumToQueueLast(
                    album,
                    client: self.client,
                    playerService: self.playerService
                )
            } label: {
                Label("Add to Queue", systemImage: "text.append")
            }

            Divider()

            ShareContextMenu.menuItem(for: album, anchor: self.shareAnchor)

        case let .playlist(playlist):
            NavigationLink(value: playlist) {
                Label("View Playlist", systemImage: "music.note.list")
            }

            Divider()

            ShareContextMenu.menuItem(for: playlist, anchor: self.shareAnchor)

        case let .artist(artist):
            NavigationLink(value: artist) {
                Label("View Artist", systemImage: "person")
            }

            Divider()

            ShareContextMenu.menuItem(for: artist, anchor: self.shareAnchor)
        }
    }

    private static func playlist(for album: Album, thumbnailURL: URL?) -> Playlist {
        Playlist(album: album, thumbnailFallback: thumbnailURL)
    }
}

#Preview {
    let authService = AuthService()
    let client = YTMusicClient(authService: authService, webKitManager: .shared)
    HomeView(viewModel: HomeViewModel(client: client))
        .environment(PlayerService())
}
