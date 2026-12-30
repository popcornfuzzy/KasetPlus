import SwiftUI

/// New Releases view displaying recently released music.
@available(macOS 26.0, *)
struct NewReleasesView: View {
    @State var viewModel: NewReleasesViewModel
    @Environment(PlayerService.self) private var playerService
    @Environment(SongLikeStatusManager.self) private var likeStatusManager
    @Environment(LibraryViewModel.self) private var libraryViewModel: LibraryViewModel?
    @Environment(AccountService.self) private var accountService: AccountService?
    @State private var navigationPath = NavigationPath()
    @State private var networkMonitor = NetworkMonitor.shared

    var body: some View {
        PageNavigationStack(id: "newReleases", path: self.$navigationPath) {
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
                        LoadingView(String(localized: "Loading new releases..."))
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
            .pageTitle(id: "newReleases", title: String(localized: "New Releases"))
            .navigationDestinations(client: self.viewModel.client, artistPath: self.$navigationPath)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PlayerBar.reservedBand
            }
        }
        // The feed is the account's, so the page tells its model which account it is showing: a
        // change of account discards the old feed instead of leaving it up under the new request.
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

    /// The shelves, as one native collection view — the same shape Home and Radios use (ADR-0046).
    private var contentView: some View {
        HomeFeedCollectionView(
            sections: self.viewModel.sections,
            client: self.viewModel.client,
            playerService: self.playerService,
            likeStatusManager: self.likeStatusManager,
            libraryViewModel: self.libraryViewModel,
            onSelect: { item in self.playItem(item) },
            onOpenPlaylist: { self.navigationPath.append($0) },
            onOpenArtist: { self.navigationPath.append($0) }
        )
        .ignoresSafeArea(.container, edges: [.top, .bottom])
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

#Preview {
    let authService = AuthService()
    let client = YTMusicClient(authService: authService, webKitManager: .shared)
    NewReleasesView(viewModel: NewReleasesViewModel(client: client))
        .environment(PlayerService())
}
