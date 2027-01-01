import AppKit
import SwiftUI

// MARK: - NowPlayingSidebarCredits

/// What the title and the artist line under the artwork open, as data.
///
/// A song can arrive with one artist or several, with an artist that has no channel ID, with an album
/// that has no browse ID, or as a podcast episode that has neither. Those are the rules the credits
/// follow, so they are stated once here and the column only draws the result.
struct NowPlayingSidebarCredits {
    struct ArtistCredit: Identifiable {
        let artist: Artist
        /// Whether this name is a page that can be opened. A name without a channel ID stays plain text.
        let opensPage: Bool

        var id: String {
            self.artist.id
        }
    }

    /// The album page the title opens, or `nil` when there is no album to open.
    let album: Playlist?

    /// Every credited artist, in the order the track credits them.
    let artists: [ArtistCredit]

    /// The first credited artist that has a page to open: whose "About the artist" card the overview draws.
    var leadArtist: Artist? {
        self.artists.first(where: \.opensPage)?.artist
    }

    /// Whether there is a track at all, which is what tells an uncredited song from an idle column.
    let hasSong: Bool

    /// - Parameters:
    ///   - song: the playing track, which is what the column draws. It already carries the artists' IDs
    ///     and the album: the page's byline is written over the queue's row rather than replacing it
    ///     (`PlayerService.heldTrack`), and the record fills in what the row lacked
    ///     (`PlayerService.enrichSongMetadataIfNeeded`).
    ///   - isPodcast: whether the track is an episode, whose "album" is its show and whose credit is not
    ///     an artist page.
    init(song: Song?, isPodcast: Bool) {
        guard let song else {
            self.album = nil
            self.artists = []
            self.hasSong = false
            return
        }
        self.hasSong = true

        // A song opens its album and its artists' pages; an episode opens neither, and its names still
        // read as they always did.
        if !isPodcast, let album = song.album, album.hasNavigableId {
            // An album page is a playlist page in this app: the value the song menus' Go to Album pushes.
            self.album = Playlist(album: album, thumbnailFallback: song.thumbnailURL, author: song.artistsDisplay)
        } else {
            self.album = nil
        }

        self.artists = song.artists.map { artist in
            ArtistCredit(artist: artist, opensPage: !isPodcast && artist.hasNavigableId)
        }
    }
}

// MARK: - NowPlayingSidebarTrackCredits

/// The title and the credited artists under the artwork.
///
/// Split out of the column so the credit rows can be hosted on their own: this is the one place in the
/// sidebar with several click targets on one line, and the hitboxes are the whole of whether a click
/// lands (`NowPlayingSidebarTrackCreditsClickTests` presses them).
struct NowPlayingSidebarTrackCredits: View {
    let title: String
    let credits: NowPlayingSidebarCredits
    /// A trailing control beside the title (the column passes its Add to Playlist button).
    var accessory: AnyView? = nil
    var onOpen: (DetailNavigationRoute) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Whether the pointer is over the title row, which reveals its chevron.
    @State private var isHoveringTitle = false

    /// IDs of the credited artists whose name is under the pointer, underlined while hovered.
    @State private var hoveredArtistIDs: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                self.titleView
                if let accessory = self.accessory {
                    accessory
                }
            }
            self.artistView
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The title, which opens the song's album when there is one to open. Otherwise it is the plain text
    /// it has always been, with the full title one hover away when it truncates.
    ///
    /// Its button takes the row's whole width so the row is the target, not the glyphs: a title that
    /// truncated after three words was a click that landed on nothing. The chevron rides inside that
    /// button beside the text, so it is as clickable as the title once it shows.
    @ViewBuilder
    private var titleView: some View {
        let font = Font.system(size: 17, weight: .bold)

        Group {
            if let album = self.credits.album {
                Button {
                    self.onOpen(.album(album))
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(self.title)
                            .font(font)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                        self.titleChevron
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Open the album"))
                .onHover { hovering in
                    withAnimation(AppAnimation.quick) {
                        self.isHoveringTitle = hovering
                    }
                }
            } else {
                Text(self.title)
                    .font(font)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(self.title)
            }
        }
        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.trackTitle)
    }

    /// The small chevron beside a clickable title: it slides in while the title is hovered.
    private var titleChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .opacity(self.isHoveringTitle ? 1 : 0)
            .offset(x: self.titleChevronOffset)
    }

    private var titleChevronOffset: CGFloat {
        guard !self.reduceMotion else { return 0 }
        return self.isHoveringTitle ? 0 : -3
    }

    /// The credited artists on one line, each opening its own page.
    ///
    /// One button per name, the way the album header's credit is built (ADR-0023): a song can credit
    /// one artist or several, and every name must open the artist it names rather than the last of them.
    /// Names without a channel ID stay plain text, so the line reads the same either way.
    @ViewBuilder
    private var artistView: some View {
        Group {
            if self.credits.artists.isEmpty {
                Text(self.credits.hasSong
                    ? String(localized: "Unknown Artist")
                    : String(localized: "Nothing playing"))
            } else {
                HStack(spacing: 0) {
                    ForEach(Array(self.credits.artists.enumerated()), id: \.element.id) { index, credit in
                        if index > 0 {
                            Text(verbatim: ", ")
                        }

                        self.artistCredit(credit)
                    }
                }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }

    /// A credited artist that opens its page on click.
    @ViewBuilder
    private func artistCredit(_ credit: NowPlayingSidebarCredits.ArtistCredit) -> some View {
        if credit.opensPage {
            Button {
                self.onOpen(.artist(credit.artist))
            } label: {
                Text(credit.artist.name)
                    // Stated on the label, not only on the row: a name that opens a page must not look
                    // different from one that does not.
                    .foregroundStyle(.secondary)
                    .underline(self.hoveredArtistIDs.contains(credit.artist.id))
                    .padding(.vertical, Self.artistHitboxInset)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering {
                    self.hoveredArtistIDs.insert(credit.artist.id)
                } else {
                    self.hoveredArtistIDs.remove(credit.artist.id)
                }
            }
            .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.trackArtist(credit.artist.id))
        } else {
            Text(credit.artist.name)
        }
    }

    /// How far a credited name's click area reaches past its glyphs: a line of 13pt names is otherwise
    /// a target a couple of points tall (`NowPlayingSidebarTrackCreditsClickTests` measures the band).
    static let artistHitboxInset: CGFloat = 4
}

// MARK: - NowPlayingSidebarView

/// The artwork-first right sidebar: a real column of the window, not a panel floating over it.
///
/// `MainWindow` lays it out in an `HStack` beside the navigation split view, so it behaves like the
/// navigation sidebar — a resizable column with a toolbar toggle — rather than floating over the
/// content. (The system `.inspector` is not used: resizing its nested split controller aborts the
/// app.) It is the alternative to the classic `LyricsView`/`QueueSidePanelView` panels and is chosen
/// in Settings (`SettingsManager.nowPlayingSidebarEnabled`); both designs stay in the app and each
/// keeps its own presentation state.
///
/// The overview *is* the column: the cover art edge to edge at the top, the title and artist under
/// it, then a live three-line lyric window and the next song. Each of those two sections opens its
/// full page inside the same column.
@available(macOS 26.0, *)
struct NowPlayingSidebarView: View {
    @Environment(PlayerService.self) private var playerService
    @Environment(SyncedLyricsService.self) private var syncedLyricsService
    @Environment(CanvasService.self) private var canvasService
    @Environment(PodcastTranscriptService.self) private var transcriptService
    @Environment(CommentsService.self) private var commentsService
    @Environment(LibraryViewModel.self) private var libraryViewModel: LibraryViewModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settings = SettingsManager.shared

    /// Width of the column this view is drawn in, supplied by the window.
    ///
    /// The column's width is owned by `MainWindow` — the divider drags it and the window's minimum is
    /// derived from it — so the sidebar takes it as input rather than measuring itself. A *measured*
    /// width lags the frame it measures by one layout pass, which is what left the artwork and the
    /// embedded queue a step behind the column while the divider was being dragged, so the contents
    /// looked like they were tearing away from their own width.
    var columnWidth: CGFloat = 380

    /// Height of the column this view is drawn in, supplied by the window's pane.
    ///
    /// Measured by `ShellPane` **in the same layout pass** it is drawn in — the artwork gives up height
    /// on a short window, so it needs the column's height as well as its width, and a height remembered
    /// from a previous pass would make the artwork step a frame behind during a drag.
    var columnHeight: CGFloat = 0

    /// Lyrics lookup state, owned here rather than by the lyric surfaces.
    ///
    /// The three-line window, the expanded sheet and the empty states are views over one lookup, and
    /// the page can flip between them at any moment; keeping the state on the root (which stays
    /// mounted for as long as the sidebar is up) means a page change never looks like a new track and
    /// never re-runs the search. Same pipeline as `LyricsView`, so the sidebar states lyrics exactly
    /// the way the classic panel does.
    /// AppKit's inset for the window's toolbar, handed down with the column's size (see `ShellPane`).
    ///
    /// The column's pane reaches the window's top edge, but its *content* is inset by this much — the
    /// toolbar band — which is why the cover art used to start below a blank strip. The cover is pulled up
    /// by it (and the overview's scroll view ignores it) so both are flush with the window's top edge (the
    /// documented design: the artwork is genuinely *behind* the toolbar, not below it) while the pages' own
    /// headers stay below it. The number is also the cover's own: the invisible canvas switch over it starts
    /// below the band, where the toolbar's controls are not.
    var topInset: CGFloat = 0

    /// How far the overview's rows have scrolled, for the media's controls — the one part of the media that
    /// has to be drawn in front of those rows (see `NowPlayingSidebarMediaControls`).
    @State private var scrollState = NowPlayingSidebarScrollState()

    /// Opens a page in the window's detail column.
    ///
    /// The column is a sibling of the page, so the credits under the artwork cannot be
    /// `NavigationLink`s — nothing encloses them to push into. They hand the route to the window, which
    /// pushes it onto the stack of the page on screen (`PageNavigationModel`). The default does nothing,
    /// which is what a hosted test or a preview gets.
    var onOpen: (DetailNavigationRoute) -> Void = { _ in }

    @State private var loadTask: Task<Void, Never>?

    /// Whether the podcast episode's transcript is open. Collapsed is the default and shows no
    /// transcript text at all — a paragraph is long, and the overview is the column's quiet part.
    @State private var isTranscriptOpen = false

    /// Names this column's own coordinate space: the cards are measured in it, and the window that
    /// opens one grows in it.
    private static let columnSpace = "NowPlayingSidebar.column"

    /// Where the overview's cards sit in that space (see `NowPlayingSidebarCardWindows`).
    @State private var cardWindows = NowPlayingSidebarCardWindows()

    /// The page the column is drawing.
    ///
    /// `PlayerService.nowPlayingSidebarPage` is the app's state; this is the column's copy of it, and it
    /// trails the app's by the update in which a page change is turned into a move. That trail is the
    /// point: the column draws a page only once the window that page lives in has been installed, so no
    /// frame can show the new page at full size for an instant before the card it comes from has been
    /// measured. `nil` means "follow the app", which is how the column opens.
    @State private var presentedPage: NowPlayingSidebarPage?

    /// The move in flight: a page arriving from a card, or leaving back into it.
    @State private var expansion: NowPlayingSidebarCardExpansion?

    /// How far the window has grown: `0` is the card, `1` is the column. Everything the move draws —
    /// the window, the page's fade and its settle, the overview's own fade — is read from this one
    /// number, so no part of the move can drift from another.
    @State private var expansionProgress: CGFloat = 1

    /// Counts moves, so a completion that lands after a later move began cannot tear that one down.
    @State private var expansionGeneration = 0

    /// What the lyric surfaces can show for the current track.
    private enum LyricsState {
        case noTrack
        case loading
        case synced(SyncedLyrics)
        case plain(Lyrics)
        case unavailable(String?)
    }

    var body: some View {
        if self.playerService.nowPlayingSidebarPage != nil {
            ZStack(alignment: .topLeading) {
                // The overview stays mounted under a page that is arriving, and comes back under one
                // that is leaving, so the window always grows out of — or back into — a card that is
                // really there. Exactly one of the two is at rest; both are on screen for the length
                // of a move, and their opacities always sum to one.
                if self.drawsOverview {
                    self.overview
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .opacity(self.overviewOpacity)
                        // A card is a click target, and a press during the move would begin another one
                        // from a window that is already halfway across the column.
                        .allowsHitTesting(self.expansion == nil)
                }

                if let page = self.windowPage {
                    self.pageContent(page)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        // The page is laid out at its final size on *every* frame of the move and the
                        // window uncovers it; it is never laid out at the card's size. A page re-laid
                        // out per frame would re-column the queue's table and re-wrap every lyric line
                        // as it grew, which is the two-views look this move exists to avoid.
                        .scaleEffect(self.pageArrivalScale, anchor: self.expansionAnchor)
                        .mask {
                            NowPlayingSidebarExpansionWindow(
                                card: self.expansion?.window,
                                progress: self.expansionProgress,
                                cornerRadius: self.expansion?.cornerRadius ?? 0
                            )
                            .fill(.black)
                        }
                        .opacity(self.pageOpacity)
                        // The opening starts here rather than in the action that began it, so the page
                        // is on screen at the card's size before the window begins to grow (see
                        // `startExpansionIfPending`).
                        .onAppear { self.startExpansionIfPending() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // One space for the measurement and the move, so the card's rect and the window that grows
            // from it can never be a layout pass apart.
            .coordinateSpace(.named(Self.columnSpace))
                // The background is a modifier, never a ZStack sibling: it can then fill the column and
                // bleed under the toolbar without ever taking part in the content's layout. As a stack
                // child it could grow the column's layout box and push everything in the page off the
                // column's edge, which is exactly what happened.
                .background {
                    // The wash bleeds *up* only, so the sidebar's colour still reaches the window's top
                    // edge and reads as one surface behind the toolbar. Ignoring every edge (as this
                    // once did) also let it bleed sideways into the content, which looked like the whole
                    // column had been padded on the left. And because it is a background modifier it can
                    // never take part in the content's layout, so it cannot grow the column either.
                    NowPlayingSidebarBackground(
                        artworkURL: self.playerService.currentTrack?.thumbnailURL?.highQualityThumbnailURL
                            ?? self.playerService.currentTrack?.thumbnailURL,
                        identity: self.playerService.currentTrack?.videoId
                    )
                    .ignoresSafeArea(edges: .top)
                }
                // The column's height arrives as `columnHeight`: `ShellPane` resolves it in the layout
                // pass that draws this view, so the artwork follows a resize in the same frame. This
                // used to measure its own height here, which handed the page the *previous* pass's
                // number and made the cover step behind the divider during a drag.
                //
                // The *media* is pulled up over the toolbar band (and the overview's scroll view ignores
                // it, see `overview`), so the cover and the rows reach the window's top edge; nothing else
                // in the column does, so the pages' headers keep their normal place below the toolbar.
                //
                // The inset comes from the pane (`ShellPane`), not from a measurement here — it is a
                // property of the pane's safe area. The cover's canvas switch is laid out below it, so
                // this is the number that says how much of the column's top the toolbar band takes.
                .onChange(of: self.topInset) { _, newInset in
                    let message = "Now Playing column top inset: \(Int(newInset)) "
                        + "columnWidth=\(Int(self.columnWidth)) columnHeight=\(Int(self.columnHeight))"
                    DiagnosticsLogger.ui.info("\(message, privacy: .public)")
                }
                .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.container)
            .onChange(of: self.playerService.currentTrack?.videoId) { _, newVideoId in
                self.loadTask?.cancel()
                // A new episode starts collapsed: the transcript that was open belongs to the one
                // that just ended.
                self.isTranscriptOpen = false
                self.startLyricsLoad(for: newVideoId)
            }
            .onChange(of: self.isTranscriptOpen) { _, _ in
                self.updatePlaybackPoll()
            }
            .onChange(of: self.playerService.nowPlayingSidebarPage) { oldPage, newPage in
                self.pageDidChange(from: oldPage, to: newPage)
            }
            .onChange(of: self.playerService.isCurrentTrackPodcast) { _, isPodcast in
                // The transcript page belongs to an episode. A song takes the column back to its
                // overview rather than standing on a page with nothing to show.
                if !isPodcast, self.playerService.nowPlayingSidebarPage == .transcript {
                    self.playerService.setNowPlayingSidebarPage(.overview)
                }
            }
            .onChange(of: self.playerService.observedWebMetadata) { _, _ in
                self.retryLyricsLoadIfMetadataImproved()
            }
            .onChange(of: self.playerService.currentTrack?.title) { _, newTitle in
                // What this column was handed, next to what the service holds: a mismatch here is the
                // column rendering a value the player bar never saw.
                DiagnosticsLogger.ui.notice(
                    "TRACE sidebar title -> '\(newTitle ?? "nil", privacy: .public)' (service: '\(self.playerService.currentTrack?.title ?? "-", privacy: .public)' / \(self.playerService.currentTrack?.videoId ?? "-", privacy: .public))"
                )
                self.startLyricsLoad(for: self.playerService.currentTrack?.videoId)
            }
            .onChange(of: self.playerService.duration) { _, newDuration in
                guard newDuration > 0 else { return }
                self.retryLyricsLoadIfMetadataImproved()
            }
            .onChange(of: self.playerService.isPlaying) { _, isPlaying in
                guard isPlaying else { return }
                self.startLyricsLoad(for: self.playerService.currentTrack?.videoId)
            }
            .onChange(of: self.syncedLyricsService.currentLyrics) { _, newLyrics in
                self.updateLyricsPolling(for: newLyrics)
            }
            .task(id: self.canvasTaskID) {
                await self.loadCanvasWhenReady()
            }
            .task(id: self.transcriptTaskID) {
                await self.loadTranscriptIfNeeded()
            }
            .task {
                self.updateLyricsPolling(for: self.syncedLyricsService.currentLyrics)
                if case .synced = self.syncedLyricsService.currentLyrics {
                    SingletonPlayerWebView.shared.sendCurrentLyricsTime()
                }
                guard let videoId = self.playerService.currentTrack?.videoId else { return }
                await self.loadLyricsWhenReady(for: videoId)
            }
            .onDisappear {
                // Hand the poll over when the fullscreen player takes the lyrics (opening it closes
                // the sidebar in the same update); otherwise the sidebar was closed for good.
                if !LyricsPollHandoff.shouldKeepPollingAfterSidebarDisappears(
                    isFullscreenPresented: self.playerService.showFullscreenNowPlaying,
                    hasSyncedLyrics: self.syncedLyricsService.hasSyncedLyrics(
                        for: self.playerService.currentTrack?.videoId
                    )
                ) {
                    SingletonPlayerWebView.shared.stopLyricsPoll()
                }
            }
        }
    }

    // MARK: - Pages

    @ViewBuilder
    private func pageContent(_ page: NowPlayingSidebarPage) -> some View {
        switch page {
        case .lyrics:
            self.lyricsPage
        case .transcript:
            self.transcriptPage
        case .queue:
            self.queuePage
        case .comments:
            self.commentsPage
        case .overview:
            self.overview
        }
    }

    // MARK: - Overview

    private var overview: some View {
        // The media stays where it is and the rows scroll over it. The rows used to have a viewport of
        // their own under a fixed cover, which clipped them at the cover's bottom edge the moment the
        // column held more than fit; now they ride on their own copy of the wash (`rowsBackdrop`), so the
        // cover turns into its blur under them and the rows go all the way to the window's top edge.
        ZStack(alignment: .top) {
            self.mediaSection
                .padding(.top, -self.topInset)

            ScrollView {
                VStack(spacing: 0) {
                    // The media's own height: the rows start under it, and scroll up over it.
                    Color.clear
                        .frame(height: self.mediaHeight)
                        .allowsHitTesting(false)

                    self.overviewRows
                        .background { self.rowsBackdrop }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y
            } action: { _, offset in
                self.scrollState.offset = offset
            }
            // The cover is the top of the column and runs behind the toolbar, so the scroll view reaches
            // the window's top edge too. Without this its content is inset by the toolbar band and the
            // rows' spacer starts a band down the column — measured: a plain `ScrollView` starts a 400pt
            // hero at y=52 in a window whose toolbar band is 52, and at y=0 with the safe area ignored.
            .ignoresSafeArea(.container, edges: .top)

            // In front of the scroll view, which takes every click in its bounds: the media's own
            // controls have to be here to be heard, and they take their height out as the rows cover the
            // cover, so a click on the rows never reaches them.
            NowPlayingSidebarMediaControls(
                mediaHeight: self.mediaHeight,
                topInset: self.topInset,
                scroll: self.scrollState,
                canToggleCanvas: self.canvasURL != nil && !self.playerService.isSidebarVideoShowing,
                showsCanvas: self.canvasService.isCanvasVisible,
                onToggleCanvas: self.toggleCanvas,
                showsVideoToggle: self.playerService.hasVideoSurface
                    && self.playerService.pendingPlayVideoId != nil,
                isVideoShowing: self.playerService.isSidebarVideoShowing,
                onToggleVideo: self.toggleVideo
            )
            .offset(y: -self.topInset)
        }
    }

    /// The rows under the media: the title and credits, the lyric card and Up Next.
    private var overviewRows: some View {
        VStack(spacing: 0) {
            self.trackTitles
                .padding(.horizontal, NowPlayingSidebarLayout.padding)
                .padding(.top, 2)
                .padding(.bottom, 14)

            self.lyricsSection
                .padding(.horizontal, NowPlayingSidebarLayout.padding)

            self.artistCardSection

            self.upNextSection
                .padding(.horizontal, NowPlayingSidebarLayout.padding)
                .padding(.top, 10)

            self.commentsSection
                .padding(.horizontal, NowPlayingSidebarLayout.padding)
                .padding(.top, 10)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    /// What the rows ride on: the column's wash, drawn under them and pinned to the **column**, not to the
    /// rows.
    ///
    /// It is the same pixels as the wash behind the media (`NowPlayingSidebarBackground`), so at rest it
    /// cannot be seen at all; the moment the rows pass over the cover it is what is left of it — the
    /// artwork, blurred — and the rows stay legible on it however bright the cover is. Drawn as the rows'
    /// own background rather than as a layer over the whole column, so nothing outside the rows is covered
    /// by it.
    private var rowsBackdrop: some View {
        GeometryReader { proxy in
            // Where the rows' top falls inside the wash: the wash starts a toolbar band above the column
            // (it ignores the top inset), and it is the wash's own pixels that are being copied.
            let rowsTop = proxy.frame(in: .named(Self.columnSpace)).minY
            let rowsTopInWash = rowsTop + self.topInset
            let washHeight = max(self.columnHeight + self.topInset, 1)
            let feather = NowPlayingSidebarLayout.rowsBackdropFeather
            // The fade's two edges as fractions of the wash, clamped: scrolled far enough, the rows' top is
            // nearer the window than the band is tall, and the rows must still stand on the wash at full
            // strength.
            let fadeStart = min(max((rowsTopInWash - feather) / washHeight, 0), 1)
            let fadeEnd = min(max(rowsTopInWash / washHeight, 0), 1)

            NowPlayingSidebarBackground(
                artworkURL: self.playerService.currentTrack?.thumbnailURL?.highQualityThumbnailURL
                    ?? self.playerService.currentTrack?.thumbnailURL,
                identity: self.playerService.currentTrack?.videoId
            )
            .frame(
                width: max(self.columnWidth, 1),
                height: washHeight,
                alignment: .top
            )
            // The cover's own fade continues into the rows. Their backdrop does not begin on a straight
            // edge: the wash comes in over `feather` points *above* the first row, so the artwork's mask is
            // carried on rather than cut off where the rows happen to be. The rows' own glyphs sit below
            // that fade, on the wash at full strength.
            //
            // Masked before the offset: both are then stated in the wash's own pixels. Applied after it,
            // the fade would be measured from the rows' top instead and travel with them.
            .mask(alignment: .top) {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .clear, location: fadeStart),
                        .init(color: .black, location: fadeEnd),
                        .init(color: .black, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .offset(y: -rowsTopInWash)
        }
    }

    /// Title and artist. Not a card: Apple Music puts them straight on the artwork's own color, under
    /// the cover, and so does this.
    ///
    /// Both open a page, and both keep the type they had: the title is the song's album (an album page is
    /// a playlist page), each credited name is that artist's page.
    private var trackTitles: some View {
        NowPlayingSidebarTrackCredits(
            title: self.playerService.currentTrack?.title ?? String(localized: "No Song Playing"),
            credits: self.credits,
            accessory: self.addToPlaylistAccessory,
            onOpen: self.onOpen
        )
    }

    /// The quick Add to Playlist button beside the title: the player bar's own button and popover, for a
    /// song (an episode has no playlist row to land in).
    private var addToPlaylistAccessory: AnyView? {
        guard !self.playerService.isCurrentTrackPodcast,
              let track = self.playerService.currentTrack,
              let client = self.libraryViewModel?.client ?? self.playerService.ytMusicClient
        else { return nil }

        return AnyView(
            AddToPlaylistPopoverButton(
                song: track,
                client: client,
                libraryViewModel: self.libraryViewModel,
                preferredLikeStatus: self.playerService.currentTrackLikeStatus,
                icon: "plus.circle",
                iconSize: 15,
                usePressableStyle: true
            )
            .accessibilityLabel(String(localized: "Add to Playlist"))
        )
    }

    /// What the credits can open for the playing track.
    private var credits: NowPlayingSidebarCredits {
        NowPlayingSidebarCredits(
            song: self.playerService.currentTrack,
            isPodcast: self.playerService.isCurrentTrackPodcast
        )
    }

    /// Height of the media at the top of the column: the video when one is showing, the cover otherwise.
    ///
    /// The rows' spacer and the media's controls are both stated in this number, so a video and the cover
    /// cannot disagree about where the media ends.
    private var mediaHeight: CGFloat {
        self.playerService.isSidebarVideoShowing ? self.sidebarVideoHeight : self.artworkHeight
    }

    /// The media at the top of the column: the video when the reader asked for it and one is
    /// available, the artwork otherwise.
    ///
    /// It is the column's backdrop, not part of the scrolling: the rows scroll over it, and what turns the
    /// cover into its blur as they do is the wash they ride on (see `rowsBackdrop`). Its own controls — the
    /// invisible switch on the cover and the video toggle — are therefore drawn with the media but in front
    /// of the scroll view (`NowPlayingSidebarMediaControls`), which is the only place they can be heard.
    private var mediaSection: some View {
        ZStack(alignment: .bottomLeading) {
            // The video surface stays mounted while the sidebar has a video, even when the
            // artwork is the one on screen: it is the *host* that must not change. A WebView
            // that is parked at 1×1 and hosted again draws the first frames of the picture at
            // the size the page had before the resize — the small, centred picture surrounded
            // by black right after switching to video. See ``SidebarVideoHosting``.
            if let videoId = self.playerService.pendingPlayVideoId,
               self.keepsSidebarVideoSurface
            {
                NowPlayingSidebarVideo(
                    videoId: videoId,
                    height: self.sidebarVideoHeight,
                    prefersVideo: self.playerService.isSidebarVideoShowing,
                    fillsSurface: self.sidebarVideoFillsSurface(for: videoId)
                )
                .opacity(self.playerService.isSidebarVideoShowing ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(!self.playerService.isSidebarVideoShowing)
            }

            if !self.playerService.isSidebarVideoShowing {
                NowPlayingSidebarArtwork(
                    track: self.playerService.currentTrack,
                    canvasURL: self.canvasURL,
                    showsCanvas: self.canvasService.isCanvasVisible,
                    height: self.artworkHeight,
                    reduceMotion: self.reduceMotion
                )
            }
        }
        // The slot is the column's width and the media's own height, and a video taller than it (a
        // clamped portrait behind a square artwork) is clipped rather than shrunk: clipping leaves the
        // WebView's frame alone, so the surface is the same size in both states.
        //
        // The width is stated, not left to `maxWidth: .infinity`: this is a child of the overview's
        // `VStack`, so anything the media asks to be *wider* than the column — a cover whose filled width
        // is larger than its slot, a video surface, the placeholder — would take the whole column with it
        // (the title block and the cards are laid out at the stack's width) and be drawn past the window's
        // right edge. See `NowPlayingSidebarArtwork.artwork`.
        .frame(
            width: self.mediaWidth,
            height: self.mediaHeight,
            alignment: .bottomLeading
        )
        .clipped()
        // Deliberately not animated. The video surface is a live WebView: an animated height
        // change resizes its viewport on every frame of the curve, and WebKit repaints a
        // resizing view asynchronously — so the surface could show a black or half-drawn frame
        // while it grew. The swap is instant, which is also how the picture avoids being
        // scaled through an intermediate shape it will never have again.
    }

    /// Whether the video's WebView stays mounted while the artwork is on screen.
    private var keepsSidebarVideoSurface: Bool {
        SidebarVideoHosting.keepsSurface(
            isSidebarVisible: self.playerService.isNowPlayingSidebarVisible,
            hasVideoSurface: self.playerService.hasVideoSurface,
            hasPendingVideo: self.playerService.pendingPlayVideoId != nil,
            isFullscreenPodcastPresented: self.playerService.isFullscreenPodcastPresented
        )
    }

    /// Width the media is drawn at: the column's own width, never measured here.
    private var mediaWidth: CGFloat {
        self.columnWidth > 0 ? self.columnWidth : NowPlayingSidebarLayout.artworkMaxDimension
    }

    /// The sidebar video's surface: the column width over the observed video ratio, clamped to
    /// a sane range and to the column's own bounds, plus whether that surface is the video's own
    /// shape (see ``SidebarVideoAspect/box(forWidth:observedAspectRatio:availableHeight:reservedHeight:)``).
    ///
    /// The ratio is the content's, not a locked one — but a vertical video is floored before it
    /// can become a tower, and the height itself never leaves the artwork's own floor/ceiling.
    private var sidebarVideoBox: SidebarVideoAspect.Box {
        SidebarVideoAspect.box(
            forWidth: self.mediaWidth,
            observedAspectRatio: self.playerService.miniPlayerVideoAspectRatio,
            availableHeight: self.columnHeight,
            reservedHeight: NowPlayingSidebarLayout.reservedHeight
        )
    }

    private var sidebarVideoHeight: CGFloat {
        self.sidebarVideoBox.height
    }

    /// Whether the video surface is the picture's own shape, so the picture fills it.
    ///
    /// The box is only the picture's shape once the page has reported the video's own dimensions;
    /// before that it is the 16:9 fallback, and letterboxing a picture that is not 16:9 inside it
    /// is the frame of black around the video right after switching to it. The rule for that
    /// moment lives in ``SidebarVideoAspect/fillsSurface(_:shapeIsKnown:)``.
    private func sidebarVideoFillsSurface(for videoId: String) -> Bool {
        SidebarVideoAspect.fillsSurface(
            self.sidebarVideoBox,
            shapeIsKnown: self.playerService.miniPlayerVideoAspectRatioVideoId == videoId
        )
    }

    /// The artwork's shape: square album art for music, fixed 16:9 for podcasts.
    ///
    /// Podcast artwork is the 16:9-ish video still, so forcing the square music frame crops its top
    /// and bottom. Deliberately fixed (not the observed video ratio): reading the live ratio
    /// re-rendered this column on every WebView dimension report and crashed in
    /// `NSProgressIndicator setFont:` (see `SidebarVideoAspect.artworkAspectRatio`).
    private var artworkAspectRatio: CGFloat {
        SidebarVideoAspect.artworkAspectRatio(isPodcast: self.playerService.isCurrentTrackPodcast)
    }

    /// The artwork height: the column width over its aspect, until a short window makes it give up
    /// height to the rows below it.
    ///
    /// It follows the column's authoritative width, so it is always exactly as wide as the column -
    /// no lag, no overshoot that would push it past the column's edge mid-resize.
    private var artworkHeight: CGFloat {
        let rawHeight = self.mediaWidth / self.artworkAspectRatio

        // Before the first layout the height is unknown, not zero: sizing from the width alone
        // is stable and correct on a normal window, whereas treating the height as zero
        // would open the column on a 150pt stub and pop it to full a frame later.
        guard self.columnHeight > 0 else {
            return min(rawHeight, NowPlayingSidebarLayout.artworkMaxHeight)
        }

        let leftover = self.columnHeight - NowPlayingSidebarLayout.reservedHeight
        return min(
            rawHeight,
            NowPlayingSidebarLayout.artworkMaxHeight,
            max(NowPlayingSidebarLayout.artworkMinHeight, leftover)
        )
    }

    // MARK: - Lyrics / Transcript Section

    /// The section under the titles: the lyric card for a song, the transcript card for an episode.
    @ViewBuilder
    private var lyricsSection: some View {
        if self.playerService.isCurrentTrackPodcast {
            self.transcriptSection
        } else {
            self.lyricsCard
        }
    }

    private var lyricsCard: some View {
        NowPlayingSidebarCard(onTap: { self.expand(to: .lyrics) }) {
            VStack(alignment: .leading, spacing: 4) {
                // The animation sits on the stack itself, not on the caption alone: the caption's
                // removal has to take its height with it, so the preview below closes the gap
                // instead of jumping up while the text fades. (A `Group` is transparent — an
                // animation attached to it travels down to the caption and leaves with it, so the
                // removal ran unanimated.)
                self.sectionHeader(
                    title: String(localized: "Lyrics"),
                    expandLabel: String(localized: "Open the full lyrics"),
                    chevron: "arrow.up.left.and.arrow.down.right",
                    identifier: AccessibilityID.NowPlayingSidebar.lyricsSection,
                    action: { self.expand(to: .lyrics) }
                )

                if self.showsLyricsSearchingCaption {
                    LyricsSearchingCaption(horizontalPadding: 0, verticalPadding: 2)
                }

                self.lyricsPreview
                    .frame(height: NowPlayingSidebarLayout.lyricsPreviewHeight)
            }
            .animation(self.reduceMotion ? nil : LyricsSurfaceMotion.searchingCaption, value: self.showsLyricsSearchingCaption)
            .animation(self.reduceMotion ? nil : LyricsSurfaceMotion.reveal, value: self.lyricsPresentationPhase)
        }
        // Where the page this card opens grows out of. Measured here rather than derived from the
        // column's layout: the artwork's height, the title's line count and the overview's scroll
        // position all move this rect, and only the layout knows the answer.
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(Self.columnSpace))
        } action: { window in
            self.cardWindows[.lyrics] = window
        }
    }

    // MARK: - Transcript Section

    /// The lyric card's place on an episode: the transcript, collapsed to its own header.
    ///
    /// A transcript paragraph is long, and the overview is the column's quietest surface — a preview
    /// of it there read as clutter. So the card states only that a transcript exists; the reader
    /// opens it when they want it, and nothing is fetched until they do.
    private var transcriptSection: some View {
        NowPlayingSidebarCard {
            VStack(alignment: .leading, spacing: 8) {
                self.sectionHeader(
                    title: String(localized: "Transcript"),
                    trailing: self.transcriptCaption,
                    expandLabel: self.isTranscriptOpen
                        ? String(localized: "Hide the episode transcript")
                        : String(localized: "Show the episode transcript"),
                    chevron: self.isTranscriptOpen ? "chevron.down" : "chevron.right",
                    identifier: AccessibilityID.NowPlayingSidebar.transcriptSection,
                    action: { self.toggleTranscript() }
                )

                if self.isTranscriptOpen {
                    self.transcriptPanel
                        .frame(height: NowPlayingSidebarLayout.transcriptPanelHeight)
                        .transition(.opacity)
                        .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.transcript)
                }
            }
        }
        .animation(AppAnimation.standard, value: self.isTranscriptOpen)
    }

    /// The transcript inside the overview's card: the card's window, faded at both edges like the lyric
    /// window so the paragraphs run past it instead of being cut through the middle of their glyphs.
    private var transcriptPanel: some View {
        self.transcriptContent(compact: true)
            .mask(NowPlayingSidebarLayout.lyricsPreviewFadeMask)
    }

    /// The transcript as the column's own page — where the transport's lyrics button opens on an
    /// episode (``NowPlayingSidebarPage/transcript``).
    private var transcriptPage: some View {
        self.transcriptContent(compact: false)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, NowPlayingSidebarLayout.padding)
            .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.transcript)
    }

    /// The transcript's three states, shared by the card's window and the column's page: loading, the
    /// rows, and the episode that has no captions to draw.
    @ViewBuilder
    private func transcriptContent(compact: Bool) -> some View {
        if self.transcriptService.isLoading {
            LyricsStateView(
                icon: nil,
                title: String(localized: "Loading transcript…"),
                message: nil,
                isLoading: true,
                compact: compact
            )
        } else if self.hasLoadedTranscript {
            LyricsClockReader { currentTimeMs, _, _ in
                PodcastTranscriptView(
                    transcript: self.transcriptService.transcript,
                    currentTimeMs: currentTimeMs,
                    onSeek: { timeMs in
                        Task { await self.playerService.seek(to: Double(timeMs) / 1000.0) }
                    },
                    style: .sidebar
                )
            }
        } else {
            LyricsStateView(
                icon: "text.bubble",
                title: String(localized: "No Transcript Available"),
                message: self.transcriptService.errorMessage
                    ?? String(localized: "This episode has no captions on YouTube, so there is no transcript to show."),
                compact: compact
            )
        }
    }

    /// Whether the transcript on hand belongs to the episode that is playing.
    private var hasLoadedTranscript: Bool {
        self.transcriptService.transcript.isAvailable
            && self.transcriptService.transcriptVideoId == self.playerService.currentTrack?.videoId
    }

    /// Language of the open transcript, or `nil` while it is collapsed or absent.
    private var transcriptCaption: String? {
        guard self.isTranscriptOpen, self.hasLoadedTranscript else { return nil }
        let transcript = self.transcriptService.transcript
        guard let code = transcript.languageCode else { return nil }
        let language = Locale.current.localizedString(forLanguageCode: code) ?? code.uppercased()
        return transcript.isAutoGenerated
            ? "\(language) · \(String(localized: "Auto-generated"))"
            : language
    }

    /// Three lines of the *same* sheet the classic panel and the fullscreen player render: same rows,
    /// same karaoke wipe, same emphasis, and the sheet's own centering keeps the line being sung in
    /// the middle of the window.
    ///
    /// It is windowed, not a different renderer: the only difference is that it may not be dragged
    /// (a stray scroll in a window this short would push the highlight out of it), and its rows open
    /// the full page rather than seeking, which is what "expandable" means here.
    @ViewBuilder
    private var lyricsPreview: some View {
        switch self.lyricsState {
        case .noTrack:
            LyricsStateView(
                icon: "play.circle",
                title: String(localized: "No Song Playing"),
                message: String(localized: "Play a song to view its lyrics here.", comment: "No song playing lyrics message"),
                compact: true
            )
            .transition(.opacity)
        case .loading:
            LyricsSkeletonView(
                palette: .sidebarPreview,
                compact: true,
                statusTitle: String(localized: "Loading lyrics...", comment: "Lyrics panel loading state"),
                statusMessage: self.loadingProviderText
            )
            .mask(NowPlayingSidebarLayout.lyricsPreviewFadeMask)
            .transition(LyricsSurfaceMotion.skeletonSwap(reduceMotion: self.reduceMotion))
        case let .synced(synced):
            // The clock stream stops at the sheet (`LyricsClockReader`): this column's artwork,
            // cards and wash do not change with playback, and rebuilding all of them ten times a
            // second to hand the preview a position was the largest thing the column did.
            LyricsClockReader { currentTimeMs, isPlaying, isFullscreenPresented in
                SyncedLyricsDisplayView(
                    lyrics: synced,
                    currentTimeMs: currentTimeMs,
                    isPlaying: isPlaying,
                    // The fullscreen player covers the window and deliberately leaves this column
                    // open behind it, so a preview behind the player is covered: it draws no frames
                    // rather than a line being sung at full rate where nobody can see it.
                    isCovered: isFullscreenPresented,
                    allowsScrolling: false,
                    palette: .sidebarPreview,
                    onSeek: { _ in self.expand(to: .lyrics) }
                )
                // A better sheet usually arrives in the same update that removes the caption.
                // Exempt only the sheet (not its branch's transition) so its rows swap without
                // animating; only the card's layout moves with the caption.
                .animation(nil, value: self.syncedLyricsService.currentLyrics)
            }
            // Widen the masked bounds by the glow's reach, then put the card back in place, so a
            // line-edge word's glow is not cut at the preview's edges.
            .padding(.horizontal, SyncedLyricsDisplayView.glowHorizontalBleed(forLineFontSize: LyricsSheetPalette.sidebarPreview.lineFontSize))
            .mask(NowPlayingSidebarLayout.lyricsPreviewFadeMask)
            .padding(.horizontal, -SyncedLyricsDisplayView.glowHorizontalBleed(forLineFontSize: LyricsSheetPalette.sidebarPreview.lineFontSize))
            .transition(LyricsSurfaceMotion.contentReveal(reduceMotion: self.reduceMotion))
        case .plain:
            LyricsStateView(
                icon: "text.quote",
                title: String(localized: "These lyrics aren't synced"),
                message: String(localized: "Open them to read the whole song."),
                compact: true
            )
            .transition(LyricsSurfaceMotion.contentReveal(reduceMotion: self.reduceMotion))
        case .unavailable:
            LyricsStateView(
                icon: "music.note",
                title: String(localized: "No Lyrics Available"),
                message: self.syncedLyricsService.errorMessage
                    ?? String(localized: "There aren't any lyrics available for this song."),
                compact: true
            )
            .transition(.opacity)
        }
    }

    // MARK: - Artist Card Section

    /// The lead artist's card, under the lyric window, when the track credits a page to open.
    @ViewBuilder
    private var artistCardSection: some View {
        if let artist = self.credits.leadArtist,
           let client = self.libraryViewModel?.client ?? self.playerService.ytMusicClient
        {
            NowPlayingSidebarArtistCard(
                artist: artist,
                client: client,
                libraryViewModel: self.libraryViewModel,
                onOpen: self.onOpen
            )
            .padding(.horizontal, NowPlayingSidebarLayout.padding)
            .padding(.top, 10)
        }
    }

    // MARK: - Up Next Section

    private var upNextSection: some View {
        NowPlayingSidebarCard(onTap: { self.expand(to: .queue) }) {
            VStack(alignment: .leading, spacing: 8) {
                self.sectionHeader(
                    title: String(localized: "Up Next"),
                    trailing: self.upNextCountText,
                    expandLabel: String(localized: "Open the queue"),
                    chevron: "arrow.up.left.and.arrow.down.right",
                    identifier: AccessibilityID.NowPlayingSidebar.upNextSection,
                    action: { self.expand(to: .queue) }
                )

                Button {
                    self.expand(to: .queue)
                } label: {
                    NowPlayingSidebarUpNext(song: self.upNextSong)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Open the queue"))
            }
        }
        // See `lyricsCard`: the queue's page grows out of this card's rect.
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(Self.columnSpace))
        } action: { window in
            self.cardWindows[.queue] = window
        }
    }

    // MARK: - Comments Section

    /// The conversation about the playing track, under the queue.
    ///
    /// Both a song and an episode have comments: every track in the app is backed by a YouTube video,
    /// and comments belong to the video. Nothing is fetched for the card — the count and the top comment
    /// only appear once the page has been opened, so a queue that plays all afternoon costs no comment
    /// requests.
    private var commentsSection: some View {
        NowPlayingSidebarCommentsCard(
            countText: self.commentsService.countText(for: self.playerService.currentTrack?.videoId),
            preview: self.commentsService.previewComment(for: self.playerService.currentTrack?.videoId),
            action: { self.expand(to: .comments) }
        )
        // See `lyricsCard`: the comments page grows out of this card's rect.
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(Self.columnSpace))
        } action: { window in
            self.cardWindows[.comments] = window
        }
    }

    // MARK: - Expanded Pages

    /// Line size of the opened lyric page, from the reader's setting.
    private var lyricsPageLineFontSize: CGFloat {
        CGFloat(self.settings.nowPlayingSidebarLyricsFontSize)
    }

    @ViewBuilder
    private var lyricsPage: some View {
        // No header of its own: the back control and this page's name are the window toolbar's, in the
        // band above the column (`NowPlayingSidebarToolbarHeader`). A header drawn here would sit *below*
        // that band — the band is the window's chrome, so content cannot be laid out in it — which is what
        // left a strip of empty column above every page while only the artwork filled it.
        VStack(spacing: 0) {
            switch self.lyricsState {
            case .noTrack:
                LyricsStateView(
                    icon: "play.circle",
                    title: String(localized: "No Song Playing"),
                    message: String(localized: "Play a song to view its lyrics here.", comment: "No song playing lyrics message")
                )
                .transition(.opacity)
            case .loading:
                LyricsSkeletonView(
                    palette: .lyricsPage,
                    lineFontSize: self.lyricsPageLineFontSize,
                    statusTitle: String(localized: "Loading lyrics...", comment: "Lyrics panel loading state"),
                    statusMessage: self.loadingProviderText
                )
                .transition(LyricsSurfaceMotion.skeletonSwap(reduceMotion: self.reduceMotion))
            case let .synced(synced):
                VStack(spacing: 0) {
                    // Same caption and stack animation as the overview card, so the page
                    // says a better sheet is still searching and closes its gap on removal.
                    if self.showsLyricsSearchingCaption {
                        LyricsSearchingCaption(horizontalPadding: 0, verticalPadding: 6)
                    }

                    LyricsClockReader { currentTimeMs, isPlaying, isFullscreenPresented in
                        SyncedLyricsDisplayView(
                            lyrics: synced,
                            currentTimeMs: currentTimeMs,
                            isPlaying: isPlaying,
                            // Covered while the fullscreen player is up: no frames at all.
                            isCovered: isFullscreenPresented,
                            // The page below insets this sheet itself (`lyricsPagePadding`), which
                            // is why its palette carries no inset of its own: the lines run to the
                            // page's edges and wrap later.
                            lineFontSize: self.lyricsPageLineFontSize,
                            palette: .lyricsPage,
                            onSeek: { timeMs in
                                Task { await self.playerService.seek(to: Double(timeMs) / 1000.0) }
                            }
                        )
                    }
                    // A better sheet usually arrives in the same update that removes the
                    // caption: exempt the sheet so its rows swap without animating.
                    .animation(nil, value: self.syncedLyricsService.currentLyrics)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.lyricsPage)

                    LyricsSourceFooter(
                        source: synced.source,
                        horizontalPadding: NowPlayingSidebarLayout.padding,
                        onRefresh: { self.refreshLyrics() }
                    )
                }
                .animation(self.reduceMotion ? nil : LyricsSurfaceMotion.searchingCaption, value: self.showsLyricsSearchingCaption)
                .transition(LyricsSurfaceMotion.contentReveal(reduceMotion: self.reduceMotion))
            case let .plain(plain):
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(plain.text)
                                .font(.system(size: 15, weight: .medium))
                                .lineSpacing(8)
                                .textSelection(.enabled)

                            if let attribution = plain.attribution, attribution.hasSubmitter {
                                LyricsSubmitterCredit(attribution: attribution)
                                    .padding(.top, 24)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                    }
                    .scrollIndicators(.hidden)

                    LyricsSourceFooter(
                        source: plain.source,
                        horizontalPadding: NowPlayingSidebarLayout.padding,
                        onRefresh: { self.refreshLyrics() }
                    )
                }
                .transition(LyricsSurfaceMotion.contentReveal(reduceMotion: self.reduceMotion))
            case let .unavailable(message):
                VStack(spacing: 0) {
                    LyricsStateView(
                        icon: "quote.bubble",
                        title: String(localized: "No Lyrics Available"),
                        message: message ?? String(localized: "There aren't any lyrics available for this song.")
                    )

                    // Nothing to credit, but the footer is still where the reader retries: a search that
                    // failed (or ran against incomplete metadata) is exactly the one worth re-running, and
                    // the classic panel's own control is available in this state too.
                    LyricsSourceFooter(
                        source: nil,
                        horizontalPadding: NowPlayingSidebarLayout.padding,
                        onRefresh: { self.refreshLyrics() }
                    )
                }
                .transition(.opacity)
            }
        }
        .animation(self.reduceMotion ? nil : LyricsSurfaceMotion.reveal, value: self.lyricsPresentationPhase)
        .padding(.horizontal, NowPlayingSidebarLayout.lyricsPagePadding)
    }

    @ViewBuilder
    private var queuePage: some View {
        // The column's own header is the toolbar's (see `lyricsPage`), so the queue starts at the top of
        // the column: its rows run from the toolbar band's bottom edge down to the footer.
        VStack(spacing: 0) {
            // The queue's own header would be a second title under the column's header, and its card
            // chrome belongs to the floating panel — everything else (automix chips, reordering,
            // undo/redo, clear) is the same queue the classic panel shows.
            //
            // The page is the column's one page with no `NowPlayingSidebarLayout.padding` around it, and
            // the width it hands the queue is the width it was given: both are stated where they are
            // decided, on `NowPlayingSidebarQueuePage`.
            // The rows' menus name artist and album pages, which this column's queue has no stack of
            // its own to open them in: the route is the column's, the same one its credits hand on.
            NowPlayingSidebarQueuePage(onOpen: self.onOpen)
        }
    }

    /// The conversation about the playing track.
    ///
    /// The page reads the track from the player rather than from the card that opened it, so the
    /// toolbar's own back/forward and a track change while it is open both land on the right video.
    private var commentsPage: some View {
        NowPlayingSidebarCommentsPage(videoId: self.playerService.currentTrack?.videoId)
    }

    // MARK: - Section Header

    /// A section's label and its expand affordance. The section's *content* is what expands on a
    /// click, so this stays the quiet part of the row — the way a sidebar noun behaves.
    private func sectionHeader(
        title: String,
        trailing: String? = nil,
        expandLabel: String,
        chevron: String = "chevron.right",
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        NowPlayingSidebarSectionHeader(
            title: title,
            trailing: trailing,
            expandLabel: expandLabel,
            chevron: chevron,
            identifier: identifier,
            action: action
        )
    }

    // MARK: - Model

    private enum LyricsPresentationPhase: Equatable {
        case loading
        case content
    }

    /// Whether the lyric surface is waiting for its sheet or has one. Drives the swap between the
    /// skeleton and the content; a better sheet arriving while one is already shown leaves this
    /// unchanged so only the arrival is animated.
    private var lyricsPresentationPhase: LyricsPresentationPhase {
        if case .loading = self.lyricsState { return .loading }
        return .content
    }

    private var lyricsState: LyricsState {
        guard let track = self.playerService.currentTrack else { return .noTrack }
        if self.syncedLyricsService.isLoading
            || self.syncedLyricsService.currentLyricsVideoId != track.videoId
        {
            return .loading
        }

        switch self.syncedLyricsService.currentLyrics {
        case let .synced(synced): return .synced(synced)
        case let .plain(plain): return .plain(plain)
        case .unavailable: return .unavailable(self.syncedLyricsService.errorMessage)
        }
    }

    /// Whether the sheet currently on screen is a synced one. Gates the "still searching for better
    /// lyrics" caption, which only means something while a lower-fidelity synced result is drawn.
    private var hasSyncedLyricsOnScreen: Bool {
        if case .synced = self.lyricsState { return true }
        return false
    }

    /// Whether the lyric card shows the "still searching for lyrics" caption.
    ///
    /// A search can outlive the sheet it was started for, so the caption follows the pair of states
    /// rather than the search flag alone. The caption's animation is keyed on this same pair: a sheet
    /// change that hides the caption then eases out like the search finishing does.
    private var showsLyricsSearchingCaption: Bool {
        self.syncedLyricsService.searchingForBetterLyrics && self.hasSyncedLyricsOnScreen
    }

    private var loadingProviderText: String? {
        guard let provider = self.syncedLyricsService.loadingProvider else { return nil }
        return String(localized: "Searching \(provider)")
    }

    /// Index of the first song still to play: everything after the highlighted row, or the whole
    /// queue while it has no highlight (YouTube autoplay, a station).
    private var upNextIndex: Int {
        (self.playerService.queueHighlightIndex ?? -1) + 1
    }

    private var upNextSong: Song? {
        let queue = self.playerService.queue
        let index = self.upNextIndex
        guard queue.indices.contains(index) else { return nil }
        return queue[index]
    }

    private var upNextCountText: String? {
        let remaining = max(0, self.playerService.queue.count - self.upNextIndex)
        guard remaining > 0 else { return nil }
        return String(localized: "\(remaining) left")
    }

    /// Canvas to crossfade over the still artwork, or `nil` when there is nothing to show: the feature
    /// is off, the track is an episode, or the lookup has not resolved a canvas for this track.
    private var canvasURL: URL? {
        guard SettingsManager.shared.animatedCanvasEnabled,
              !self.playerService.isCurrentTrackPodcast,
              let track = self.playerService.currentTrack,
              self.canvasService.currentCanvasVideoId == track.videoId
        else { return nil }
        return self.canvasService.currentCanvasURL
    }

    // MARK: - Actions

    /// Flips the artwork between the still cover and its animated canvas, the choice the fullscreen
    /// player shares.
    private func toggleCanvas() {
        self.canvasService.toggleCanvasVisibility()
    }

    /// Flips the media between the video and the artwork, the video toggle's own action.
    private func toggleVideo() {
        self.playerService.toggleSidebarVideo()
    }

    private func expand(to page: NowPlayingSidebarPage) {
        // A card is one click target whose own content also handles clicks, so one press can arrive
        // twice (the header's button and the card's gesture). Opening the page that is already open is
        // the same page, so the second arrival is dropped.
        guard self.drawnPage != page else { return }
        // A move is already running: there is no card on screen to grow from any more.
        guard self.expansion == nil else { return }
        // The move is not begun here: the change is all this does, and `pageDidChange` prepares the
        // window in the same update — so the page's first frame already carries the card's shape.
        self.playerService.setNowPlayingSidebarPage(page)
    }

    // MARK: - Page Hand-Off

    private var drawnPage: NowPlayingSidebarPage? {
        self.presentedPage ?? self.playerService.nowPlayingSidebarPage
    }

    /// The page drawn inside the window: the page arriving, or — while one is closing — the page that
    /// is leaving.
    ///
    /// This is what makes a closing the same move backwards rather than a swap: the column's page has
    /// already changed to the overview underneath, and the layer the window is shrinking is still the
    /// page the reader was reading. The slot stays put across the whole change, so the page is never
    /// rebuilt at the moment it starts to leave (a remounted queue table would lose its scroll on the
    /// first frame of the shrink).
    private var windowPage: NowPlayingSidebarPage? {
        if let expansion = self.expansion, expansion.direction == .closing {
            return expansion.page
        }
        return self.drawnPage == .overview ? nil : self.drawnPage
    }

    /// Whether the overview is on screen: at rest on it, or under a page that is arriving or leaving.
    private var drawsOverview: Bool {
        self.drawnPage == .overview || self.expansion != nil
    }

    /// The overview's own fade: whole on the overview, gone once a page's window has grown over it.
    private var overviewOpacity: CGFloat {
        guard self.expansion != nil else { return 1 }
        return max(0, 1 - self.expansionProgress)
    }

    private var pageOpacity: CGFloat {
        self.expansion == nil ? 1 : self.expansionProgress
    }

    /// The page's own settle: laid out at its final size, it arrives a little small and grows into
    /// place as the window does. Without it the move is a wipe — a window opens and the page behind it
    /// stands still — and with it the page *grows* out of the card, which is the motion the card
    /// itself describes.
    private var pageArrivalScale: CGFloat {
        self.expansion == nil ? 1 : 0.94 + 0.06 * self.expansionProgress
    }

    /// The point the page settles around: the middle of the card it comes from, so its own ink moves
    /// outward from where the reader clicked.
    private var expansionAnchor: UnitPoint {
        guard let window = self.expansion?.window,
              self.columnWidth > 0,
              self.columnHeight > 0
        else { return .center }
        return UnitPoint(
            x: min(max(window.midX / self.columnWidth, 0), 1),
            y: min(max(window.midY / self.columnHeight, 0), 1)
        )
    }

    /// Turns a page change into a card's move.
    ///
    /// Every change arrives here — a card's own click, the transport's buttons, the column's back
    /// control in the toolbar — because a move has to be prepared *before* the page is drawn. The
    /// `onChange` is the one hook that sees a change the column did not make, and the column draws
    /// `presentedPage` rather than the service's own value, which is what keeps that change out of the
    /// frame until this has run.
    private func pageDidChange(from oldPage: NowPlayingSidebarPage?, to newPage: NowPlayingSidebarPage?) {
        self.updatePlaybackPoll()

        guard let newPage, newPage != self.presentedPage else { return }
        // A move still running is landed, not re-animated: the column cannot read where its window is
        // mid-spring, and starting the next move from the previous one's end point would jump the card
        // across the column.
        if self.expansion != nil {
            self.landExpansion()
        }

        self.startExpansion(from: oldPage, to: newPage)
        self.presentedPage = newPage
    }

    /// Prepares the window a page change is drawn in.
    private func startExpansion(from oldPage: NowPlayingSidebarPage?, to newPage: NowPlayingSidebarPage) {
        guard let oldPage, oldPage != newPage, !self.reduceMotion else { return }

        let direction: NowPlayingSidebarCardExpansion.Direction
        let page: NowPlayingSidebarPage
        if newPage == .overview {
            direction = .closing
            page = oldPage
        } else if oldPage == .overview {
            direction = .opening
            page = newPage
        } else {
            // One page replaced by another (the transport's own buttons) is not a card's move: nothing
            // in the column was clicked, so there is no card for it to come from.
            return
        }

        guard let window = self.cardWindow(for: page) else { return }

        self.expansionGeneration += 1
        withAnimation(nil) {
            self.expansion = NowPlayingSidebarCardExpansion(
                page: page,
                direction: direction,
                window: window,
                cornerRadius: NowPlayingSidebarLayout.cardCornerRadius,
                generation: self.expansionGeneration,
                startedAt: Date()
            )
            self.expansionProgress = direction == .opening ? 0 : 1
        }
        DiagnosticsLogger.ui.debug(
            "Card expansion started: \(page.rawValue) \(direction == .opening ? "opening" : "closing", privacy: .public) window=\(Int(window.minX)),\(Int(window.minY)) \(Int(window.width))x\(Int(window.height))"
        )

        // A closing page is already on screen in its window, so its move can begin in this same
        // update; an opening has to wait for its page to be laid out (see `startExpansionIfPending`).
        if direction == .closing {
            self.runExpansion(to: 0)
        }
    }

    /// The card a page comes from, as it was last measured.
    ///
    /// `nil` when there is no measurement to trust: the overview has never been laid out (a page opened
    /// from the transport right after launch), or the rect belongs to a column this one no longer is
    /// (a resize while the page was open). The page still opens either way — it simply has no card to
    /// grow out of and fades in instead of moving.
    private func cardWindow(for page: NowPlayingSidebarPage) -> CGRect? {
        guard let window = self.cardWindows[page], !window.isEmpty else { return nil }
        guard self.columnWidth > 0, self.columnHeight > 0 else { return window }
        let column = CGRect(
            origin: .zero,
            size: CGSize(width: self.columnWidth, height: self.columnHeight)
        )
        return column.contains(window) ? window : nil
    }

    /// Starts an opening once its page has been laid out.
    ///
    /// The move cannot begin in the update that mounts the page: an animatable shape has nothing to
    /// interpolate from until a window of the card's own size has been *committed*, and a shape first
    /// drawn at the end of the move never grows at all — the page simply appears, at once, which is
    /// the exact frame this whole arrangement exists to avoid. `onAppear` is normally that later
    /// update, but it can also run inside the update that mounts the page; the pause is the guarantee,
    /// and one frame at the card's size before the window opens is not something a reader can see.
    private func startExpansionIfPending() {
        guard let expansion = self.expansion, expansion.direction == .opening else { return }
        let generation = self.expansionGeneration
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1))
            guard self.expansionGeneration == generation else { return }
            self.runExpansion(to: 1)
        }
    }

    /// Runs the move, and puts the column back at rest once it lands.
    private func runExpansion(to target: CGFloat) {
        let generation = self.expansionGeneration
        withAnimation(AppAnimation.cardExpansion) {
            self.expansionProgress = target
        } completion: {
            // The landing state is the resting one either way — the page is full and whole at `1`, and
            // gone behind the overview at `0` — so dropping the window here cannot show.
            Task { @MainActor in
                guard self.expansionGeneration == generation,
                      let expansion = self.expansion
                else { return }
                DiagnosticsLogger.ui.debug(
                    "Card expansion landed: \(expansion.page.rawValue) in \(Int(Date().timeIntervalSince(expansion.startedAt) * 1000))ms"
                )
                self.expansion = nil
                self.expansionProgress = 1
            }
        }
    }

    /// Ends the move where it is: no window, no fade, the page standing where it belongs.
    private func landExpansion() {
        self.expansionGeneration += 1
        withAnimation(nil) {
            self.expansion = nil
            self.expansionProgress = 1
        }
    }

    // MARK: - Canvas Loading

    /// Restarts the canvas lookup when the sidebar appears or the track changes (`.task(id:)` cancels
    /// the previous lookup). The lookup is cache-backed, so re-running it for an unchanged track costs
    /// no network request.
    private var canvasTaskID: String {
        "\(self.playerService.isNowPlayingSidebarVisible)|\(self.playerService.currentTrack?.videoId ?? "none")"
    }

    @MainActor
    private func loadCanvasWhenReady() async {
        guard self.playerService.isNowPlayingSidebarVisible else { return }
        guard let videoId = self.playerService.currentTrack?.videoId else { return }

        for _ in 0 ..< 40 {
            guard !Task.isCancelled,
                  self.playerService.isNowPlayingSidebarVisible,
                  self.playerService.currentTrack?.videoId == videoId
            else { return }

            // Wait for the WebView's observed metadata: searching on the queue entry or the
            // "Loading..." placeholder matches the wrong artwork.
            if let track = self.playerService.currentTrack,
               !track.title.isEmpty,
               track.title != "Loading...",
               !track.artistsDisplay.isEmpty
            {
                let info = CanvasSearchInfo(
                    title: track.title,
                    artist: track.artistsDisplay,
                    album: track.album?.title,
                    videoId: track.videoId
                )
                await self.canvasService.loadCanvas(for: info)
                return
            }

            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: - Transcript Loading

    /// Whether an episode's transcript is on screen: the card opened on the overview, or the column's
    /// transcript page.
    private var isTranscriptVisible: Bool {
        self.isTranscriptOpen || self.playerService.nowPlayingSidebarPage == .transcript
    }

    /// Identity of the transcript the column would show: opening it (the card, or the page) is what
    /// starts a lookup, and a new episode is a new transcript.
    ///
    /// Whether a transcript is on hand is part of it so the surface heals itself: the fullscreen
    /// podcast experience clears the service when it closes (it owns that reset), and the card that
    /// stayed open behind it would otherwise sit on "No Transcript Available" until re-opened.
    private var transcriptTaskID: String {
        let videoId = self.playerService.currentTrack?.videoId ?? "none"
        return "\(self.isTranscriptVisible)|\(videoId)|\(self.hasLoadedTranscript)"
    }

    /// Shows or hides the episode's transcript. Nothing is fetched while it is closed.
    private func toggleTranscript() {
        withAnimation(AppAnimation.standard) {
            self.isTranscriptOpen.toggle()
        }
    }

    /// Loads the transcript once it is on screen, never while it is closed.
    @MainActor
    private func loadTranscriptIfNeeded() async {
        guard self.isTranscriptVisible,
              self.playerService.isCurrentTrackPodcast,
              let videoId = self.playerService.currentTrack?.videoId
        else { return }
        await self.transcriptService.loadTranscript(for: videoId)
    }

    /// Keeps the high-frequency playback clock running for whichever surface needs it: the visible
    /// transcript, or synced lyrics. Nothing on screen hands it back to the lyric pipeline.
    private func updatePlaybackPoll() {
        self.updateLyricsPolling(for: self.syncedLyricsService.currentLyrics)
    }

    // MARK: - Lyrics Loading

    /// The transcript follows playback on the same clock the synced lyrics use, so a visible transcript
    /// keeps the poll running whatever the lyric search answered — an episode's lyric lookup usually
    /// finds nothing, and that verdict must not freeze the transcript.
    private func updateLyricsPolling(for result: LyricResult) {
        if self.isTranscriptVisible {
            SingletonPlayerWebView.shared.startLyricsPoll()
        } else if case .synced = result {
            SingletonPlayerWebView.shared.startLyricsPoll()
        } else {
            SingletonPlayerWebView.shared.stopLyricsPoll()
        }
    }

    // MARK: - Lyrics Loading

    /// The search state lives in `SyncedLyricsService` (`LyricsSearchCoordinator`), so this surface and
    /// the other two ask the same question — has this entry been searched, with these words? — and get
    /// the same answer. The task is still this surface's: going away cancels this search and no one
    /// else's.
    private func startLyricsLoad(for videoId: String?, forceRefresh: Bool = false) {
        guard let task = self.syncedLyricsService.search.searchTask(
            for: videoId,
            player: self.playerService,
            forceRefresh: forceRefresh
        ) else {
            // Nothing to search: drop the task still waiting for the previous track.
            if videoId == nil {
                self.loadTask?.cancel()
                self.loadTask = nil
            }
            return
        }
        self.loadTask?.cancel()
        self.loadTask = task
    }

    private func retryLyricsLoadIfMetadataImproved() {
        guard let task = self.syncedLyricsService.search.retryTaskIfMetadataImproved(
            player: self.playerService
        ) else { return }
        self.loadTask?.cancel()
        self.loadTask = task
    }

    private func loadLyricsWhenReady(for videoId: String) async {
        await self.syncedLyricsService.search.loadWhenReady(for: videoId, player: self.playerService)
    }

    /// Re-runs the search for the current track, from the sheet's own footer control — the classic
    /// panel keeps that control in its header, and the footer beside the source is where the column's
    /// sheet has room for it.
    private func refreshLyrics() {
        guard let videoId = self.playerService.currentTrack?.videoId else { return }
        self.startLyricsLoad(for: videoId, forceRefresh: true)
    }
}

#if DEBUG
@available(macOS 26.0, *)
#Preview {
    NowPlayingSidebarView()
        .environment(PlayerService())
        .environment(SyncedLyricsService())
        .environment(PodcastTranscriptService(client: MockUITestYTMusicClient()))
        .environment(CommentsService(client: CommentsClientStub()))
        .environment(CanvasService())
        .frame(width: 380, height: 760)
}
#endif
