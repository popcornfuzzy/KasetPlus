import SwiftUI

/// The widths a top-songs row gives its columns.
///
/// Every column is measured from the songs the section actually lists, so no column is narrower than its
/// content needs and a column with no content at all (no album on any row, no play count on any row) is not
/// drawn. Each column takes its widest row's width, capped, so the columns line up across rows.
///
/// Those widths are the columns' minimums. The row then shares out whatever width is left, so the columns
/// fill the page — title, artist, album, play count and length spread across the row — instead of hugging
/// the left and leaving a hole before the length. The title takes the largest share and the play count the
/// smallest, so the brief count never claims a title's worth of room.
///
/// The row also has to survive the page's own widths: 765 pt at the app's narrowest window, and 500 pt
/// while a divider is dragged to the page's floor (`MainWindow.Layout.pageSqueezeWidth`), which is 452 pt
/// of row once the page's 24 pt padding on either side is taken off. Content that does not fit loses the
/// album first; the play count stays at every width, and the text columns are scaled down together rather
/// than left to run past the page.
struct ArtistTopSongLayout {
    /// What the columns ask for, measured from the listed songs.
    struct Natural {
        var title: CGFloat
        var artist: CGFloat
        /// `nil` when no listed song has an album.
        var album: CGFloat?
        /// `nil` when no listed song reports its plays.
        var playCount: CGFloat?

        init(title: CGFloat, artist: CGFloat, album: CGFloat?, playCount: CGFloat?) {
            self.title = title
            self.artist = artist
            self.album = album
            self.playCount = playCount
        }

        /// Measures the section's songs: each column wants its widest row.
        init(songs: [Song]) {
            var title: CGFloat = 0
            var artist: CGFloat = 0
            var album: CGFloat?
            var playCount: CGFloat?

            for song in songs {
                title = max(title, Self.textWidth(song.title, size: 14))
                artist = max(artist, Self.textWidth(song.artistsDisplay, size: 14))
                if let albumTitle = song.album?.title {
                    album = max(album ?? 0, Self.textWidth(albumTitle, size: 14))
                }
                if let plays = song.playCount {
                    playCount = max(playCount ?? 0, Self.textWidth(plays, size: 12))
                }
            }

            self.init(title: title, artist: artist, album: album, playCount: playCount)
        }

        /// The width SwiftUI draws `text` at, off the same system font the rows use, plus a point of slack
        /// so a column measured to the letter still fits its glyphs.
        private static func textWidth(_ text: String, size: CGFloat) -> CGFloat {
            guard !text.isEmpty else { return 0 }
            let width = (text as NSString)
                .size(withAttributes: [.font: NSFont.systemFont(ofSize: size)])
                .width
            return ceil(width) + 1
        }
    }

    let title: CGFloat
    let artist: CGFloat
    /// `nil` when the column has no content or the row has no room for it.
    let album: CGFloat?
    /// `nil` when the column has no content or the row has no room for it.
    let playCount: CGFloat?

    static let artworkWidth: CGFloat = 40
    static let durationWidth: CGFloat = 50
    /// The row's own insets: 4 pt inside the button on either side, plus the library button and its gap.
    static let chromeWidth: CGFloat = 36
    /// The gap between the row's columns.
    static let columnGap: CGFloat = 12

    /// The row's height: the 40 pt artwork and its own 8 pt padding above and below.
    static let rowHeight: CGFloat = 56

    /// Caps for the measured columns: one unusually long row must not take the page.
    static let maxTitleWidth: CGFloat = 420
    static let maxArtistWidth: CGFloat = 200
    static let maxAlbumWidth: CGFloat = 200
    static let maxPlayCountWidth: CGFloat = 120

    /// The share of the row's spare width each column takes when the row fills the page.
    static let titleShare: CGFloat = 3
    static let artistShare: CGFloat = 2
    static let albumShare: CGFloat = 2
    static let playCountShare: CGFloat = 1

    /// The width the row's columns need once gaps and chrome are counted.
    ///
    /// The spacer that holds the length off the columns is a slot of its own, so the row has one gap
    /// more than it has content columns.
    var requiredWidth: CGFloat {
        let slots = 5 + (self.album == nil ? 0 : 1) + (self.playCount == nil ? 0 : 1)
        return Self.chromeWidth + Self.artworkWidth + Self.durationWidth
            + self.title + self.artist + (self.album ?? 0) + (self.playCount ?? 0)
            + Self.columnGap * CGFloat(slots - 1)
    }

    /// Sizes the columns to `natural`, giving up the album as `width` runs out.
    ///
    /// The play count is not given up: it is the column the page added, and it stays visible at every
    /// width. The album is what a narrow row loses, and below that the title and artist are scaled down
    /// together so the row truncates instead of running past the page.
    static func fitting(natural: Natural, in width: CGFloat) -> Self {
        let title = min(max(natural.title, 0), Self.maxTitleWidth)
        let artist = min(max(natural.artist, 0), Self.maxArtistWidth)
        let album = natural.album.map { min(max($0, 0), Self.maxAlbumWidth) }
        let playCount = natural.playCount.map { min(max($0, 0), Self.maxPlayCountWidth) }

        // Widest first. The play count stays; the album goes when the row cannot hold both. There is no
        // shape without the count when the section has one: below the last shape the columns are scaled
        // down instead, so no width can take that column away.
        var candidates: [(album: CGFloat?, playCount: CGFloat?)] = []
        if let album, let playCount {
            candidates.append((album, playCount))
            candidates.append((nil, playCount))
        } else if let album {
            candidates.append((album, nil))
            candidates.append((nil, nil))
        } else if let playCount {
            candidates.append((nil, playCount))
        } else {
            candidates.append((nil, nil))
        }

        for candidate in candidates {
            let layout = Self(title: title, artist: artist, album: candidate.album, playCount: candidate.playCount)
            if layout.requiredWidth <= width {
                return layout.filled(in: width)
            }
        }

        // Nothing fits: the title and artist shrink together, in proportion, so the row always fits the
        // page — the play count and length keep their own columns.
        let slots = 5 + (playCount == nil ? 0 : 1)
        let fixed = Self.chromeWidth + Self.artworkWidth + Self.durationWidth + (playCount ?? 0)
            + Self.columnGap * CGFloat(slots - 1)
        let room = max(0, width - fixed)
        let text = title + artist
        let scale = text > 0 ? min(1, room / text) : 0

        return Self(
            title: (title * scale).rounded(.down),
            artist: (artist * scale).rounded(.down),
            album: nil,
            playCount: playCount
        )
    }

    /// Spreads the row's spare width across its content columns, in shares of their role, so the columns
    /// fill the page the way a table does.
    ///
    /// Each column only ever grows from its measured width, and the shares are floored, so the row can
    /// never round itself past the width it was given.
    private func filled(in width: CGFloat) -> Self {
        let spare = width - self.requiredWidth
        guard spare > 0.5 else { return self }

        var shares = Self.titleShare + Self.artistShare
        if self.album != nil { shares += Self.albumShare }
        if self.playCount != nil { shares += Self.playCountShare }
        let unit = spare / shares
        return Self(
            title: self.title + (Self.titleShare * unit).rounded(.down),
            artist: self.artist + (Self.artistShare * unit).rounded(.down),
            album: self.album.map { $0 + (Self.albumShare * unit).rounded(.down) },
            playCount: self.playCount.map { $0 + (Self.playCountShare * unit).rounded(.down) }
        )
    }
}

/// Detail view for an artist showing their songs and albums.
@available(macOS 26.0, *)
struct ArtistDetailView: View {
    let artist: Artist
    /// Keeps the page's model across the view values the window builds while the page opens.
    @State private var modelBox = PageModelBox<ArtistDetailViewModel>()
    /// Makes the page's model the first time the page is evaluated.
    private let makeViewModel: () -> ArtistDetailViewModel
    /// Whether the first frame is the loading view while the real page is built on the next pass, so
    /// the push and its slide do not wait for the full page to lay out.
    private let defersContentUntilOnScreen: Bool
    /// True once the page has appeared; before that the page draws the loading view when it defers.
    @State private var hasAppeared = false
    /// True once the loading view has been taken away, so its fade runs after the page is laid out.
    @State private var loadingOverlayDismissed: Bool
    @Environment(PlayerService.self) private var playerService
    @Environment(SongLikeStatusManager.self) private var likeStatusManager
    @Environment(LibraryViewModel.self) private var libraryViewModel: LibraryViewModel?
    @Environment(\.colorScheme) private var colorScheme
    /// The artist's wordmark from Apple Music, decoded and ready to draw. The name stays until it arrives.
    @State private var artistLogoImage: NSImage?
    /// Whether the wordmark is a single-colour drawing, which the header tints to stay visible.
    @State private var artistLogoIsMonochrome = false

    /// The page's model. Built once, on the first evaluation, and kept in `modelBox`.
    private var viewModel: ArtistDetailViewModel {
        if let existing = self.modelBox.model {
            return existing
        }
        let model = self.makeViewModel()
        self.modelBox.model = model
        return model
    }

    init(
        artist: Artist,
        viewModel: ArtistDetailViewModel
    ) {
        self.artist = artist
        self.makeViewModel = { viewModel }
        self.defersContentUntilOnScreen = false
        _loadingOverlayDismissed = State(initialValue: true)
    }

    init(
        artist: Artist,
        client: any YTMusicClientProtocol,
        libraryViewModel: LibraryViewModel?
    ) {
        self.artist = artist
        self.makeViewModel = {
            ArtistDetailViewModel(artist: artist, client: client, libraryViewModel: libraryViewModel)
        }
        self.defersContentUntilOnScreen = true
        _loadingOverlayDismissed = State(initialValue: false)
    }

    /// Whether the page shows its loading view rather than its content.
    private var isShowingLoading: Bool {
        if self.defersContentUntilOnScreen, !self.hasAppeared { return true }
        switch self.viewModel.loadingState {
        case .idle, .loading: return true
        case .loaded, .loadingMore, .error: return false
        }
    }

    /// The short fade that takes the loading view away once the page is on screen.
    private var loadingFade: Animation? {
        AccessibilityMotion.shared.reduceMotion ? nil : .easeOut(duration: 0.12)
    }

    /// The page itself, once there is something to show.
    @ViewBuilder
    private var loadedContent: some View {
        switch self.viewModel.loadingState {
        case .idle, .loading:
            EmptyView()
        case .loaded, .loadingMore:
            if let detail = viewModel.artistDetail {
                self.contentView(detail)
            } else {
                ErrorView(title: String(localized: "Unable to load artist"), message: String(localized: "Artist not found")) {
                    Task { await self.viewModel.load() }
                }
            }
        case let .error(error):
            ErrorView(error: error) {
                Task { await self.viewModel.load() }
            }
        }
    }

    var body: some View {
        ZStack {
            if !self.isShowingLoading {
                self.loadedContent
                    // The page is drawn and on screen now: fade the loading view away over it.
                    .onAppear {
                        withAnimation(self.loadingFade) {
                            self.loadingOverlayDismissed = true
                        }
                    }
            }

            if !self.loadingOverlayDismissed || self.isShowingLoading {
                LoadingView(String(localized: "Loading artist..."))
                    .allowsHitTesting(self.isShowingLoading)
                    .transition(.opacity)
            }
        }
        .onChange(of: self.isShowingLoading) { _, isLoading in
            if isLoading {
                self.loadingOverlayDismissed = false
            }
        }
        .accentBackground(from: self.viewModel.artistDetail?.thumbnailURL?.highQualityThumbnailURL)
        .pageTitle(id: "artist-\(self.artist.id)", title: self.artist.name)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PlayerBar.reservedBand
        }
        .task {
            // The page is on screen now: let it draw the real page (header, rows) on the next pass.
            self.hasAppeared = true
            if self.viewModel.loadingState == .idle {
                await self.viewModel.load()
            }
        }
        .refreshable {
            await self.viewModel.refresh()
        }
    }

    // MARK: - Views

    private func contentView(_ detail: ArtistDetail) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // Header
                self.headerView(detail)

                // Newest album or single, while it is still a new release
                if let release = detail.latestRelease() {
                    self.latestReleaseCard(release)
                        .padding(.top, 8)
                }

                Divider()

                // Songs section
                if !detail.songs.isEmpty {
                    self.songsSection()
                }

                // Latest episodes (includes live radio streams)
                if !detail.episodes.isEmpty {
                    self.episodesSection(detail.episodes)
                }

                // Albums section
                if !detail.albums.isEmpty {
                    self.albumsSection(detail.albums)
                }

                // Singles & EPs section
                if !detail.singles.isEmpty {
                    self.singlesSection(detail.singles)
                }

                // Playlists curated by this artist
                if !detail.playlistsByArtist.isEmpty {
                    self.playlistsByArtistSection(detail.playlistsByArtist)
                }

                // Podcast shows owned by this artist
                if !detail.podcasts.isEmpty {
                    self.podcastsSection(detail.podcasts)
                }

                // Related artists ("Fans might also like")
                if !detail.relatedArtists.isEmpty {
                    self.relatedArtistsSection(detail.relatedArtists)
                }
            }
            .padding(24)
        }
        // The page's "drop": the artist's picture, blown up and softened, fading into the page. It is the
        // scroll view's own background rather than the content's, and it ignores the top safe area, so the
        // window bar above samples the same colour the page opens with — a drop only under the header left
        // the bar reading as a separate, differently tinted strip.
        .background(alignment: .top) {
            self.headerBackdrop(detail)
                .ignoresSafeArea(edges: .top)
        }
    }

    private func headerBackdrop(_ detail: ArtistDetail) -> some View {
        CachedAsyncImage(
            url: detail.thumbnailURL?.squareArtistAvatarURL ?? detail.thumbnailURL?.highQualityThumbnailURL,
            targetSize: CGSize(width: 640, height: 640)
        ) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
        } placeholder: {
            Color.clear
        }
        .frame(height: 380)
        .clipped()
        .blur(radius: 70)
        .opacity(self.colorScheme == .dark ? 0.35 : 0.22)
        .mask {
            LinearGradient(
                colors: [.black, .black.opacity(0.4), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
    }

    /// The page hands the header the facts the artist has and the actions it can take; `ArtistHeaderView`
    /// decides how that content is laid out, at any width and with any of the lines missing.
    private func headerView(_ detail: ArtistDetail) -> some View {
        // The header carries the channel's banner, not the artist's picture: the square cut is the
        // avatar YouTube itself renders here (see `squareArtistAvatarURL`), and the banner stays the
        // fallback for a picture the square cut cannot serve.
        let avatarURL = detail.thumbnailURL?.squareArtistAvatarURL
            ?? detail.thumbnailURL?.highQualityThumbnailURL
        return ArtistHeaderView(
            name: detail.name,
            monthlyListeners: detail.monthlyListeners,
            description: detail.description,
            subscriberCount: detail.subscriberCount,
            avatarURL: avatarURL,
            thumbnailURL: detail.thumbnailURL,
            logoImage: self.artistLogoImage,
            logoIsMonochrome: self.artistLogoIsMonochrome,
            isSubscribed: detail.isSubscribed,
            canSubscribe: detail.channelId != nil,
            isSubscribing: self.viewModel.isSubscribing,
            canShuffle: !detail.songs.isEmpty || detail.hasMoreSongs,
            hasMix: detail.mixPlaylistId != nil,
            onShuffle: {
                Task { await self.shuffleAllSongs() }
            },
            onMix: {
                guard let mixPlaylistId = detail.mixPlaylistId else { return }
                self.playMix(playlistId: mixPlaylistId, startVideoId: nil)
            },
            onSubscribe: {
                Task { await self.viewModel.toggleSubscription() }
            }
        )
        .task(id: detail.id) {
            await self.loadArtistLogo(detail)
        }
    }

    /// Looks the artist's wordmark up in the background. The header draws the name meanwhile, so a slow
    /// or missing lookup never delays the page.
    private func loadArtistLogo(_ detail: ArtistDetail) async {
        self.artistLogoImage = nil
        guard SettingsManager.shared.artistLogosEnabled else { return }

        let titles = detail.albums.map(\.title) + detail.singles.map(\.title) + detail.songs.map(\.title)
        guard let logo = await AppleArtistLogoService.shared.logo(
            forArtistNamed: detail.name,
            identifiedBy: detail.id,
            catalogueTitles: titles
        ) else { return }

        // Decoded here rather than by a view that fades in on its own: the crossfade needs the picture in
        // hand before the name goes away, or the header dips through an empty frame.
        let image = await ImageCache.shared.image(for: logo.url, targetSize: CGSize(width: 720, height: 112))
        guard !Task.isCancelled, let image else { return }
        // Apple pads its wordmarks differently from artist to artist: the ink is trimmed out of the
        // transparent margins first, so every logo fills the same box instead of some arriving small.
        let wordmark = ArtistLogoRendering.trimmed(image)
        // Written plainly, never wrapped in `withAnimation`: this runs in a `.task`, where there is no
        // update to attach a transaction to, and the animated commit it leaves behind is what crashed
        // the window inside `NSHostingView.layout` (see docs/common-bug-patterns.md). The crossfade is
        // declared on the slot below, against the value it animates.
        self.artistLogoIsMonochrome = ArtistLogoRendering.isMonochrome(wordmark)
        self.artistLogoImage = wordmark
    }

    // MARK: - Latest Release

    /// Promotes the artist's newest release: cover, year, title and kind on a quiet tile whose whole
    /// surface opens the album or single, with a play control of its own on the trailing edge.
    private func latestReleaseCard(_ release: ArtistLatestRelease) -> some View {
        ShareAnchorHost { anchor in
            self.latestReleaseCardContent(release, shareAnchor: anchor)
        }
    }

    private func latestReleaseCardContent(_ release: ArtistLatestRelease, shareAnchor: ShareAnchor?) -> some View {
        ZStack(alignment: .trailing) {
            NavigationLink(value: self.playlistFromAlbum(release.album)) {
                HStack(spacing: 12) {
                    CachedAsyncImage(
                        url: release.album.thumbnailURL?.highQualityThumbnailURL,
                        targetSize: CGSize(width: 60, height: 60)
                    ) { image in
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } placeholder: {
                        Rectangle()
                            .fill(.quaternary)
                            .overlay {
                                Image(systemName: "square.stack")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.secondary)
                            }
                    }
                    .frame(width: 60, height: 60)
                    .clipShape(.rect(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 1) {
                        if let year = release.album.year {
                            Text(year)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }

                        Text(release.album.title)
                            .font(.system(size: 17, weight: .bold))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        Text(self.releaseKindLabel(release.kind))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(11)
                // Keeps the title clear of the play control that sits on top of this label.
                .padding(.trailing, 32)
                .contentShape(.rect(cornerRadius: 16))
            }
            .buttonStyle(.plain)

            self.latestReleasePlayButton(release)
                .padding(.trailing, 11)
        }
        // A flat tile, not glass: the material read as a floating control on a page whose backdrop is
        // itself a picture, where the card only has to hold its own content together.
        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
        }
        .contextMenu {
            AlbumContextMenuContent(
                album: release.album,
                client: self.viewModel.client,
                playerService: self.playerService,
                showsViewAlbum: true,
                shareAnchor: shareAnchor
            )
        }
    }

    /// Plays the promoted release without leaving the page. Drawn on top of the card's navigation
    /// link so a click here plays rather than opening the release.
    private func latestReleasePlayButton(_ release: ArtistLatestRelease) -> some View {
        Button {
            SongActionsHelper.playAlbum(
                release.album,
                client: self.viewModel.client,
                playerService: self.playerService
            )
        } label: {
            Image(systemName: "play.fill")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(Circle().fill(.primary.opacity(0.08)))
                .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 1))
                .contentShape(.circle)
        }
        .buttonStyle(.pressable)
        .help("Play \(release.album.title)")
        .accessibilityLabel("Play \(release.album.title)")
    }

    private func releaseKindLabel(_ kind: ArtistLatestRelease.Kind) -> String {
        switch kind {
        case .album:
            String(localized: "New Album")
        case .single:
            String(localized: "New Single")
        }
    }

    private func songsSection() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Top songs")
                    .font(.title2)
                    .fontWeight(.semibold)

                Spacer()

                // See all button - navigates to full top songs view
                if self.viewModel.hasMoreSongs, let detail = viewModel.artistDetail {
                    NavigationLink(value: TopSongsDestination(
                        artistId: detail.id,
                        artistName: detail.name,
                        songs: detail.songs,
                        songsBrowseId: detail.songsBrowseId,
                        songsParams: detail.songsParams
                    )) {
                        Text("See all")
                            .font(.subheadline)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
            }

            // Measured once for the whole section: every row draws the same columns, so they line up.
            let natural = ArtistTopSongLayout.Natural(songs: self.viewModel.displayedSongs)
            VStack(spacing: 0) {
                ForEach(Array(self.viewModel.displayedSongs.enumerated()), id: \.element.id) { index, song in
                    self.topSongRow(song, index: index, natural: natural)

                    if index < self.viewModel.displayedSongs.count - 1 {
                        Divider()
                            .padding(.leading, 44)
                    }
                }
            }
        }
    }

    /// Song row for top songs section - fetches all songs and plays as queue.
    ///
    /// The row is fitted to the width it is *offered*, read on every layout pass. Nothing about the row's
    /// columns is stored: a stored width outlives the window it was measured in, which is how a fullscreen
    /// round trip used to leave the page laid out at the fullscreen width — and cropped. A
    /// `GeometryReader` takes the width it is given rather than the width its content wants, so the row
    /// can neither keep a stale width nor widen the page it sits in.
    private func topSongRow(_ song: Song, index: Int, natural: ArtistTopSongLayout.Natural) -> some View {
        GeometryReader { proxy in
            ShareAnchorHost { anchor in
                self.topSongRowContent(
                    song,
                    index: index,
                    layout: ArtistTopSongLayout.fitting(natural: natural, in: proxy.size.width),
                    shareAnchor: anchor
                )
            }
        }
        .frame(height: ArtistTopSongLayout.rowHeight)
    }

    private func topSongRowContent(_ song: Song, index: Int, layout: ArtistTopSongLayout, shareAnchor: ShareAnchor?) -> some View {
        HStack(spacing: 8) {
            Button {
                // Fetch all songs and play as queue starting from the selected song
                Task {
                    let allSongs = await self.viewModel.getAllSongs()
                    // Find the index of the selected song in the full list
                    let startIndex = allSongs.firstIndex(where: { $0.videoId == song.videoId }) ?? index
                    await self.playerService.playQueue(allSongs, startingAt: startIndex)
                }
            } label: {
                HStack(spacing: ArtistTopSongLayout.columnGap) {
                    // Thumbnail
                    CachedAsyncImage(url: song.thumbnailURL?.highQualityThumbnailURL) { image in
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } placeholder: {
                        Rectangle()
                            .fill(.quaternary)
                    }
                    .frame(width: ArtistTopSongLayout.artworkWidth, height: ArtistTopSongLayout.artworkWidth)
                    .clipShape(.rect(cornerRadius: 4))

                    // Title column, as wide as the section's longest title asks for
                    Text(song.title)
                        .font(.system(size: 14))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(width: layout.title, alignment: .leading)

                    // Artist column
                    Text(song.artistsDisplay)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: layout.artist, alignment: .leading)

                    // Album column, when a row lists one and the row has room for it
                    if let albumWidth = layout.album {
                        Text(song.album?.title ?? "")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: albumWidth, alignment: .leading)
                    }

                    // Play count column, when the section reports one and the row has room for it
                    if let playCountWidth = layout.playCount {
                        Text(song.playCount ?? "")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: playCountWidth, alignment: .trailing)
                    }

                    // The columns hug the content; the length keeps its column at the row's right edge.
                    // No minimum of its own: the row's fit counts the columns' gaps, not a gap plus a spacer.
                    Spacer(minLength: 0)

                    // Duration
                    Text(song.durationDisplay)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: ArtistTopSongLayout.durationWidth, alignment: .trailing)
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    Task {
                        let allSongs = await self.viewModel.getAllSongs()
                        let startIndex = allSongs.firstIndex(where: { $0.videoId == song.videoId }) ?? index
                        await self.playerService.playQueue(allSongs, startingAt: startIndex)
                    }
                } label: {
                    Label("Play", systemImage: "play.fill")
                }

                Divider()

                LikeDislikeContextMenu(song: song, likeStatusManager: self.likeStatusManager)

                Divider()

                StartRadioContextMenu.menuItem(for: song, playerService: self.playerService)

                Divider()

                Button {
                    SongActionsHelper.addToLibrary(song, playerService: self.playerService)
                } label: {
                    Label("Add to Library", systemImage: "plus.circle")
                }

                Divider()

                ShareContextMenu.menuItem(for: song, anchor: shareAnchor)

                Divider()

                AddToQueueContextMenu(song: song, playerService: self.playerService)

                Divider()

                AddToPlaylistContextMenu(
                    song: song,
                    client: self.viewModel.client,
                    libraryViewModel: self.libraryViewModel
                )

                // Go to Album - show if album has valid browse ID
                if let album = song.album, album.hasNavigableId {
                    Divider()

                    let playlist = Playlist(album: album, thumbnailFallback: song.thumbnailURL)
                    NavigationLink(value: playlist) {
                        Label("Go to Album", systemImage: "square.stack")
                    }
                }
            }

            if let libraryViewModel = self.libraryViewModel {
                AddToPlaylistPopoverButton(
                    song: song,
                    client: self.viewModel.client,
                    libraryViewModel: libraryViewModel,
                    icon: "text.badge.plus"
                )
                .frame(width: 20)
            }
        }
    }

    private func albumsSection(_ albums: [Album]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            self.sectionHeader(title: "Albums", shelfKind: .albums)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(albums) { album in
                        NavigationLink(value: self.playlistFromAlbum(album)) {
                            self.albumCard(album)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .horizontalRowEdgeFade()
        }
    }

    private func playlistFromAlbum(_ album: Album) -> Playlist {
        Playlist(album: album)
    }

    private func albumCard(_ album: Album) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Thumbnail
            CachedAsyncImage(url: album.thumbnailURL?.highQualityThumbnailURL, targetSize: CGSize(width: 140, height: 140)) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "square.stack")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 140, height: 140)
            .clipShape(.rect(cornerRadius: 8))

            // Title
            Text(album.title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(width: 140, alignment: .leading)

            // Year
            if let year = album.year {
                Text(year)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 140, alignment: .leading)
            }
        }
    }

    // MARK: - Actions

    private func playMix(playlistId: String, startVideoId: String?) {
        Task {
            await self.playerService.playWithMix(playlistId: playlistId, startVideoId: startVideoId)
        }
    }

    /// Fetches all artist songs and plays them shuffled.
    private func shuffleAllSongs() async {
        let allSongs = await self.viewModel.getAllSongs()
        guard !allSongs.isEmpty else { return }
        let shuffledSongs = allSongs.shuffled()
        await self.playerService.playQueue(shuffledSongs, startingAt: 0)
    }

    // MARK: - Episodes Section (Latest episodes / live radios)

    private func episodesSection(_ episodes: [ArtistEpisode]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            self.sectionHeader(title: "Latest episodes", shelfKind: .episodes)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(episodes) { episode in
                        Button {
                            Task {
                                await self.playerService.playEpisode(episode)
                            }
                        } label: {
                            self.episodeCard(episode)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .horizontalRowEdgeFade()
        }
    }

    private func episodeCard(_ episode: ArtistEpisode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                CachedAsyncImage(url: episode.thumbnailURL?.highQualityThumbnailURL, targetSize: CGSize(width: 220, height: 124)) { image in
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } placeholder: {
                    Rectangle()
                        .fill(.quaternary)
                        .overlay {
                            Image(systemName: "play.rectangle")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                        }
                }
                .frame(width: 220, height: 124)
                .clipShape(.rect(cornerRadius: 8))

                if episode.isLive {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(.white)
                            .frame(width: 6, height: 6)
                        Text("LIVE", comment: "Live badge on artist episode card")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .tracking(0.5)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.red, in: .capsule)
                    .padding(8)
                }
            }

            Text(episode.title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(width: 220, alignment: .leading)

            if let subtitle = episode.subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 220, alignment: .leading)
            }
        }
    }

    // MARK: - Singles & EPs Section

    private func singlesSection(_ singles: [Album]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            self.sectionHeader(title: "Singles & EPs", shelfKind: .singles)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(singles) { album in
                        NavigationLink(value: self.playlistFromAlbum(album)) {
                            self.albumCard(album)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .horizontalRowEdgeFade()
        }
    }

    // MARK: - Playlists by Artist Section

    private func playlistsByArtistSection(_ playlists: [Playlist]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            self.sectionHeader(title: "Playlists", shelfKind: .playlistsByArtist)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(playlists) { playlist in
                        NavigationLink(value: playlist) {
                            VStack(alignment: .leading, spacing: 8) {
                                CachedAsyncImage(url: playlist.thumbnailURL?.highQualityThumbnailURL, targetSize: CGSize(width: 140, height: 140)) { image in
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } placeholder: {
                                    Rectangle()
                                        .fill(.quaternary)
                                        .overlay {
                                            Image(systemName: "music.note.list")
                                                .font(.largeTitle)
                                                .foregroundStyle(.secondary)
                                        }
                                }
                                .frame(width: 140, height: 140)
                                .clipShape(.rect(cornerRadius: 8))

                                Text(playlist.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .frame(width: 140, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .horizontalRowEdgeFade()
        }
    }

    // MARK: - Podcasts Section

    private func podcastsSection(_ podcasts: [PodcastShow]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            self.sectionHeader(title: "Podcasts", shelfKind: .podcasts)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(podcasts) { show in
                        NavigationLink(value: show) {
                            self.podcastCard(show)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .horizontalRowEdgeFade()
        }
    }

    private func podcastCard(_ show: PodcastShow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CachedAsyncImage(url: show.thumbnailURL?.highQualityThumbnailURL, targetSize: CGSize(width: 140, height: 140)) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "mic")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 140, height: 140)
            .clipShape(.rect(cornerRadius: 8))

            Text(show.title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(width: 140, alignment: .leading)
        }
    }

    // MARK: - Related Artists Section

    private func relatedArtistsSection(_ artists: [Artist]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            self.sectionHeader(title: "Fans might also like", shelfKind: .relatedArtists)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(artists) { artist in
                        NavigationLink(value: artist) {
                            self.relatedArtistCard(artist)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .horizontalRowEdgeFade()
        }
    }

    private func relatedArtistCard(_ artist: Artist) -> some View {
        VStack(alignment: .center, spacing: 8) {
            CachedAsyncImage(url: artist.thumbnailURL?.highQualityThumbnailURL, targetSize: CGSize(width: 120, height: 120)) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle()
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "person.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 120, height: 120)
            .clipShape(.circle)

            Text(artist.name)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: 120, alignment: .center)
        }
    }

    // MARK: - Section Header with Optional See-all

    private func sectionHeader(title: String, shelfKind: ArtistShelfKind) -> some View {
        HStack {
            Text(LocalizedStringKey(title))
                .font(.title2)
                .fontWeight(.semibold)

            Spacer()

            if let detail = viewModel.artistDetail,
               let more = detail.moreEndpoints[shelfKind]
            {
                self.seeAllLink(more: more, sectionTitle: title, artistName: detail.name)
            }
        }
    }

    @ViewBuilder
    private func seeAllLink(
        more: ShelfMoreEndpoint,
        sectionTitle: String,
        artistName: String
    ) -> some View {
        switch more.pageType {
        case .playlist:
            // Playlist-backed See-all destinations reuse the existing
            // `Playlist` navigation route so `PlaylistDetailView` can render
            // the full list.
            NavigationLink(value: Playlist(
                id: more.browseId,
                title: sectionTitle,
                description: nil,
                thumbnailURL: nil,
                trackCount: nil,
                author: artistName
            )) {
                Text("See all").font(.subheadline)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
        case .artist, .discography:
            NavigationLink(value: ArtistSeeAllDestination(
                artistName: artistName,
                sectionTitle: sectionTitle,
                endpoint: more
            )) {
                Text("See all").font(.subheadline)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
        }
    }
}

#Preview {
    let artist = Artist(
        id: "test",
        name: "Test Artist",
        thumbnailURL: nil
    )
    let authService = AuthService()
    let client = YTMusicClient(authService: authService, webKitManager: .shared)
    ArtistDetailView(
        artist: artist,
        viewModel: ArtistDetailViewModel(
            artist: artist,
            client: client
        )
    )
    .environment(PlayerService())
}
