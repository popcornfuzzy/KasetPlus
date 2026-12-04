import SwiftUI

/// Radios view displaying the account's mixes and its artists' radios.
@available(macOS 26.0, *)
struct RadiosView: View {
    @State var viewModel: RadiosViewModel
    @Environment(PlayerService.self) private var playerService
    @Environment(SongLikeStatusManager.self) private var likeStatusManager
    @Environment(LibraryViewModel.self) private var libraryViewModel: LibraryViewModel?
    @Environment(AccountService.self) private var accountService: AccountService?
    @State private var navigationPath = NavigationPath()
    @State private var networkMonitor = NetworkMonitor.shared

    var body: some View {
        PageNavigationStack(id: "radios", path: self.$navigationPath) {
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
            .pageTitle(id: "radios", title: String(localized: "Radios"))
            .navigationDestinations(client: self.viewModel.client, artistPath: self.$navigationPath)
            // The pane draws the bar itself (`PlayerBar`); the page reserves the band it sits in.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PlayerBar.reservedBand
            }
        }
        // The mixes belong to the account, so the page tells its model which account it is showing.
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
        switch item {
        case let .song(song):
            // Play the song and fetch similar songs (radio queue) in the background
            Task {
                await self.playerService.playWithRadio(song: song)
            }
        case let .playlist(playlist):
            // Mixes and artist radios are playlists: their page is the station.
            self.navigationPath.append(playlist)
        case let .album(album):
            let playlist = Playlist(
                id: album.id,
                title: album.title,
                description: nil,
                thumbnailURL: album.thumbnailURL,
                trackCount: album.trackCount,
                author: album.artistsDisplay
            )
            self.navigationPath.append(playlist)
        case let .artist(artist):
            self.navigationPath.append(artist)
        }
    }
}

#Preview {
    let authService = AuthService()
    let client = YTMusicClient(authService: authService, webKitManager: .shared)
    RadiosView(viewModel: RadiosViewModel(client: client))
        .environment(PlayerService())
}
