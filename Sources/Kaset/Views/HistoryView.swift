import SwiftUI

/// View displaying the user's YouTube Music listening history.
/// Fetches history from the API and displays songs grouped by time period.
@available(macOS 26.0, *)
struct HistoryView: View {
    @State var viewModel: HistoryViewModel
    @Environment(PlayerService.self) private var playerService
    @Environment(AccountService.self) private var accountService: AccountService?
    @State private var navigationPath = NavigationPath()
    @State private var networkMonitor = NetworkMonitor.shared

    var body: some View {
        PageNavigationStack(id: "history", path: self.$navigationPath) {
            Group {
                if !self.networkMonitor.isConnected, !self.viewModel.loadingState.hasContent {
                    ErrorView(
                        title: String(localized: "No Connection"),
                        message: String(localized: "Please check your internet connection and try again.")
                    ) {
                        Task { await self.performRefresh() }
                    }
                } else {
                    switch self.viewModel.loadingState {
                    case .idle, .loading:
                        LoadingView(String(localized: "Loading..."))
                    case .loaded, .loadingMore:
                        self.contentView
                    case let .error(error):
                        ErrorView(error: error) {
                            Task { await self.performRefresh() }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .pageTitle(id: "history", title: String(localized: "Listening History"))
            .navigationDestinations(client: self.viewModel.client, artistPath: self.$navigationPath)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                PlayerBar.reservedBand
            }
        }
        .task(id: self.accountService?.currentAccount?.id) {
            await self.viewModel.activate(accountID: self.accountService?.currentAccount?.id)
            self.viewModel.syncObservedPlayback(videoId: self.playerService.currentTrack?.videoId)
        }
        .onChange(of: self.playerService.currentTrack?.videoId) { _, newVideoId in
            self.viewModel.schedulePlaybackRefreshIfNeeded(for: newVideoId)
        }
        .refreshable {
            await self.performRefresh()
        }
        // The page's refresh lives in the window's toolbar, bounded by the Now Playing column's divider
        // (see `PageToolbarContribution`), so it can never be drawn over the column.
        .pageToolbar(id: "history") {
            PageRefreshButton(
                help: "Refresh",
                isRefreshing: { self.viewModel.isRefreshing },
                action: { Task { await self.performRefresh() } }
            )
        }
    }

    /// Refreshes with visual feedback: spinning icon → data swap.
    @discardableResult
    private func performRefresh() async -> Bool {
        await self.viewModel.performRefresh()
    }

    // MARK: - Content

    private var headerView: some View {
        HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(
                        LinearGradient(
                            colors: [.blue, .purple],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 80, height: 80)

                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 32))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "History"))
                    .font(.title2)
                    .fontWeight(.bold)

                let todayCount = self.viewModel.sections.first?.items.count ?? 0
                Text(String(localized: "\(todayCount) songs listened today"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
    }

    private var contentView: some View {
        self.scrollingContent
    }

    /// The rows are an AppKit-backed `List`, whose rows are laid out and reused by NSTableView.
    /// A `ScrollView` + `LazyVStack` re-measures and re-renders the realised page on every scroll
    /// frame, which made the page's cost proportional to its rows' view-tree size (ADR-0014).
    private var scrollingContent: some View {
        List {
            self.headerView
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 8, leading: 24, bottom: 16, trailing: 24))
                .listRowBackground(Color.clear)

            ForEach(self.viewModel.sections) { section in
                Text(section.title)
                    .font(.title3)
                    .fontWeight(.semibold)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 20, leading: 24, bottom: 8, trailing: 24))
                    .listRowBackground(Color.clear)

                let songs = section.items.compactMap { item -> Song? in
                    if case let .song(song) = item { return song }
                    return nil
                }

                ForEach(Array(songs.enumerated()), id: \.offset) { index, song in
                    self.songRow(song, allSongs: songs, index: index)
                        .id("\(section.id)-\(index)")
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .overlay(alignment: .bottom) {
                            if index < songs.count - 1 {
                                Divider()
                                    .padding(.leading, 72)
                            }
                        }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier(AccessibilityID.History.scrollView)
    }

    // MARK: - Song Row

    private func songRow(_ song: Song, allSongs: [Song], index: Int) -> some View {
        ShareAnchorHost { anchor in
            self.songRowButton(song, allSongs: allSongs, index: index, shareAnchor: anchor)
        }
    }

    private func songRowButton(
        _ song: Song,
        allSongs: [Song],
        index: Int,
        shareAnchor: ShareAnchor?
    ) -> some View {
        Button {
            Task {
                await self.playerService.playQueue(allSongs, startingAt: index)
            }
        } label: {
            HStack(spacing: 12) {
                CachedAsyncImage(
                    url: song.thumbnailURL?.highQualityThumbnailURL,
                    fallbackURL: song.thumbnailURL,
                    targetSize: CGSize(width: 48, height: 48)
                ) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } placeholder: {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.2))
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.system(size: 14))
                        .lineLimit(1)

                    Text(song.artistsDisplay)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Text(song.durationDisplay)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Image(systemName: "play.circle")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task { await self.playerService.play(song: song) }
            } label: {
                Label(String(localized: "Play"), systemImage: "play.fill")
            }

            Divider()

            StartRadioContextMenu.menuItem(for: song, playerService: self.playerService)

            Divider()

            ShareContextMenu.menuItem(for: song, anchor: shareAnchor)

            Divider()

            AddToQueueContextMenu(song: song, playerService: self.playerService)

            Divider()

            if let artist = song.artists.first(where: { $0.hasNavigableId }) {
                NavigationLink(value: artist) {
                    Label(String(localized: "Go to Artist"), systemImage: "person")
                }
            }

            if let album = song.album, album.hasNavigableId {
                let playlist = Playlist(album: album, thumbnailFallback: song.thumbnailURL)
                NavigationLink(value: playlist) {
                    Label(String(localized: "Go to Album"), systemImage: "square.stack")
                }
            }
        }
    }
}
