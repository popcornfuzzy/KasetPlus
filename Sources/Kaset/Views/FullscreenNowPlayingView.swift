import AppKit
import Observation
import SwiftUI

/// In-window fullscreen now-playing experience with artwork, synced lyrics, and transport controls.
@available(macOS 26.0, *)
struct FullscreenNowPlayingView: View {
    @Environment(PlayerService.self) private var playerService
    @Environment(SyncedLyricsService.self) private var syncedLyricsService
    @Environment(CanvasService.self) private var canvasService
    @Environment(VocalSeparationService.self) private var vocalSeparationService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let client: any YTMusicClientProtocol

    private enum Layout {
        /// Corner radius of the artwork card. Apple Music's full-screen artwork is only gently rounded —
        /// noticeably squarer than the 22pt card this replaced.
        static let artworkCornerRadius: CGFloat = 14
        /// Where the artwork settles while playback is paused. Apple Music lets the art — and the
        /// shadow under it — dip away from the viewer when the song stops, and springs it back on resume.
        static let pausedArtworkScale: CGFloat = 0.94
    }



    @State private var loadTask: Task<Void, Never>?
    @State private var isLoadingFallback = false
    @State private var seekValue: Double = 0
    @State private var isSeeking = false
    /// The fullscreen player's key monitor, installed for one presentation.
    ///
    /// Two things go through it. `Escape` closes the player. Everything else is offered to the
    /// app's own menu first, and swallowed if the menu took it.
    ///
    /// That second part is the fix for the playback shortcuts working or not in here with nothing
    /// to see: a key equivalent is resolved against the window's view hierarchy *before* the main
    /// menu is consulted, and the player puts a seek slider, seven transport buttons and a
    /// scrolling lyric sheet into that window. Whichever of them held keyboard focus last was the
    /// one that got the key, so `Space` and `⌘←`/`⌘→` behaved differently depending on where the
    /// last click landed. A local monitor runs ahead of the responder chain *and* ahead of the key
    /// window, so while the player is on screen the app's commands are answered first and never
    /// depend on focus. It does not restate them — the event is handed to the same menu the
    /// shortcuts are declared in, so there is still exactly one definition of what `Space` does.
    ///
    /// Scoped to the presentation: installed when the player is presented and removed when it is
    /// not (see `startPresentation`/`endPresentation`), so nothing outside the player is affected.
    ///
    /// It is deliberately not remembered *which* window it answers for: the host is resolved per
    /// keystroke (see `FullscreenKeyRouting` and `fullscreenHostWindow`), because a window number
    /// captured at install time is a number that can be wrong for every key after it.
    @State private var keyMonitor: Any?
    @State private var canvasReady = false
    @State private var canvasFailed = false
    /// When the reader asked to leave, so the exit can report how long it took to land. The one number
    /// that says whether "leaving sometimes takes really long" is happening in the build in front of them.
    @State private var dismissalRequestedAt: Date?
    /// The track artwork the card is showing, so a track change can leave its cover behind.
    @State private var displayedArtwork: FullscreenArtworkSnapshot?
    /// The last artwork asked for, so an unchanged track does not start another load.
    @State private var requestedArtwork: FullscreenArtworkSnapshot?
    /// Queue row the last track change started from, so a skip can tell forward from back.
    @State private var lastTrackQueueIndex: Int?
    /// The still cover the card draws. It comes from `ImageCache` directly so both covers of a swap
    /// are already decoded when the move starts.
    @State private var currentArtworkImage: NSImage?
    /// The two-cover artwork slide: progress, direction, the outgoing cover and whether it is running.
    ///
    /// A model read only by the stage that draws the covers and the arrival modifiers, never by this
    /// view's body: an animated value read in the body re-evaluates the whole player — the lyric
    /// sheet included — on every frame of the slide, which is what made a skip stutter.
    @State private var artworkSwap = FullscreenArtworkSwapModel()
    @State private var artworkSwapTask: Task<Void, Never>?
    /// The synced sheet the lyrics panel draws and the next one, waiting for the artwork slide to
    /// land.
    ///
    /// A model rather than `@State`: writing `pending` in stored state dirtied this whole view — the
    /// sheet included — at the moment the lyrics arrived, even though the body never reads it.
    @State private var lyricsSheet = FullscreenLyricsSheetModel()
    @State private var artworkLoadTask: Task<Void, Never>?
    /// Whether the pointer is inside the left column, so the transport buttons fade in.
    @State private var isLeftColumnHovered = false
    /// Which seek is the latest, so one that lands late cannot unlock a drag that began after it.
    @State private var seekGeneration = 0
    /// The opening move: 0 has the flying cover at the player bar's thumbnail, 1 is its resting place.
    ///
    /// At rest — closed — this is 0, never 1, so the spring always starts from the value already on
    /// screen. See ADR-0072 for why the reverse never animated.
    @State private var entranceProgress: CGFloat = 0
    /// The track text, the lyrics and the close button follow the cover in, a beat later.
    @State private var chromeProgress: CGFloat = 0
    /// The backdrop's own fade: 0 is the page, 1 is the song's art. It fades in with the cover and out
    /// with it.
    @State private var backdropProgress: CGFloat = 0
    /// A presentation whose move is waiting for the two frames it needs.
    @State private var entranceWaiting = false
    /// Where the cover rests, measured in window coordinates so it can be grown out of the bar's
    /// thumbnail, which is measured in the same space.
    @State private var artworkRestFrame: CGRect = .zero
    /// The artwork card's resting frame in the stage's own coordinates, where the two-cover slide
    /// travels across the whole stage (over the backdrop, behind the lyrics).
    @State private var stageArtworkFrame: CGRect = .zero
    @State private var entranceTask: Task<Void, Never>?
    @State private var closeResetTask: Task<Void, Never>?
    /// Whether the player is drawn. Set by the presentation's own lifecycle, not by the window, so a slow
    /// window update cannot leave the player invisible while it is presenting.
    @State private var isVisible = false
    /// When the presentation began, so the log can say how long the move waited for its frames and
    /// artwork before it started.
    @State private var presentationStartedAt: Date?
    @State private var frameGapTask: Task<Void, Never>?
    /// Whether the right-edge pill (vocal balance and close) is shown: it hides a few seconds after
    /// the pointer last moved, and any pointer movement brings it back.
    @State private var areEdgeControlsVisible = true
    @State private var edgeControlsHideTask: Task<Void, Never>?
    @State private var pointerMonitor: Any?

    /// The coordinate space of the player's stage: the window the covers travel across.
    private static let stageCoordinateSpace = "fullscreenStage"

    private var hasLyricsForCurrentTrack: Bool {
        guard let videoId = self.playerService.currentTrack?.videoId else { return false }
        return self.syncedLyricsService.currentLyricsVideoId == videoId
    }

    var body: some View {
        GeometryReader { proxy in
            let stageWidth = proxy.size.width
            let stageHeight = min(max(300, proxy.size.height - 96), 900)
            // The artwork is sized first and the lyrics column begins after the same gap that sits
            // before the art. The pair is centred, so the gaps left of the art, between the columns
            // and right of the lyrics are equal and scale with the stage (see `FullscreenStageLayout`).
            let artworkWidth = FullscreenArtworkGeometry(columnWidth: .infinity, stageHeight: stageHeight).side
            let stageLayout = FullscreenStageLayout(stageWidth: stageWidth, artworkWidth: artworkWidth)
            let columnGap = stageLayout.columnGap
            let lyricsWidth = stageLayout.lyricsWidth
            // The left edge of the lyrics column: the covers travel to and from behind it and are
            // never drawn in the stage right of it.
            let lyricsMinX = (stageWidth - artworkWidth - lyricsWidth - columnGap) / 2 + artworkWidth + columnGap

            ZStack {
                // The backdrop is one opaque panel, drawn in the same frame the player is shown. It does not
                // move: only the cover and the chrome animate, over a panel that is already there. A rising
                // panel was tried and removed — the move competed with the window's own appearance and the
                // close had nothing left to land on.
                self.backgroundLayer(size: proxy.size)

                // The two covers of a track change travel between the artwork card and the edges of
                // the stage — under the lyrics column and never visible to the right of it — over
                // the backdrop. Driven by Core Animation, so the stage (and the sheet in it) is not
                // re-rendered per frame; see `FullscreenArtworkSlide`.
                FullscreenArtworkSlide(
                    token: self.artworkSwap.token,
                    outgoingImage: self.artworkSwap.outgoingImage,
                    incomingImage: self.currentArtworkImage,
                    direction: self.artworkSwap.direction,
                    cardFrame: self.stageArtworkFrame,
                    cardScale: self.artworkScale,
                    clipMaxX: lyricsMinX,
                    clipFadeWidth: columnGap,
                    cornerRadius: self.artworkCornerRadius,
                    shadowOpacity: 0.5 * Double(self.entranceProgress),
                    reduceMotion: self.reduceMotion,
                    onFinished: { token in self.finishArtworkSwap(token: token) }
                )
                .frame(width: proxy.size.width, height: proxy.size.height)
                .allowsHitTesting(false)

                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: columnGap) {
                        self.leftColumn(width: artworkWidth, availableHeight: stageHeight)
                            .frame(width: artworkWidth, height: stageHeight, alignment: .center)

                        self.lyricsPanel
                            .frame(width: lyricsWidth, height: stageHeight, alignment: .leading)
                    }
                    .frame(width: stageWidth, height: stageHeight, alignment: .center)
                    .padding(.top, 56)

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .coordinateSpace(name: Self.stageCoordinateSpace)
        .ignoresSafeArea()
        // The pill sits at the middle of the right edge, clear of the window's toolbar row (52pt).
        .overlay(alignment: .trailing) {
            VocalBalanceControl(onClose: { self.closeFullscreenNowPlaying(route: .closeButton) })
                .padding(.trailing, 18)
                .opacity(self.chromeProgress * (self.areEdgeControlsVisible ? 1 : 0))
                .allowsHitTesting(self.chromeProgress > 0.5 && self.areEdgeControlsVisible)
                .animation(.easeInOut(duration: 0.25), value: self.areEdgeControlsVisible)
                .zIndex(10_000)
        }
        // The player is its own visibility: the flag reaches its body directly, and the window it sits in
        // is a much larger view whose update can be a second late. It goes in one frame, and comes back
        // down in one frame after the closing move has landed.
        .opacity(self.isVisible ? 1 : 0)
        // Escape is the key monitor's (`installKeyMonitorIfNeeded`), and nowhere else. The declarative
        // `onExitCommand` is not here: an exit command arriving from the window's own bookkeeping closed a
        // player nobody asked to close — measured about a second after it opened, with no keystroke and no
        // line from the monitor. One route, and it is the one that asks whose key it is.
        // Every feature below is scoped to one *presentation* and is (re)initialized from the flag
        // transition, never from this view instance being new. `MainWindow` keeps the content alive
        // behind the overlay, so the presentation is a state machine owned by `showFullscreenNowPlaying`
        // and nothing here may depend on being destroyed and rebuilt between opens.
        .onAppear {
            if self.playerService.showFullscreenNowPlaying {
                self.startPresentation()
            }
        }
        .onChange(of: self.playerService.showFullscreenNowPlaying) { _, isPresented in
            if isPresented {
                self.startPresentation()
            } else {
                self.endPresentation()
            }
        }
        // These three mirrors stop while the player is hidden. It is mounted for the whole session from its
        // first presentation on (so leaving it is not an insertion/removal that has to complete), which
        // makes the hidden player's cost something to state explicitly: a karaoke sheet redrawing four
        // times a second behind an invisible overlay, and a lyric lookup fetched for a player nobody has
        // open. `startPresentation` seeds all of it again when the reader comes back.
        .onChange(of: self.playerService.progress) { _, _ in
            guard self.playerService.showFullscreenNowPlaying else { return }
            if !self.isSeeking { self.seekValue = self.normalizedProgress }
        }
        .onChange(of: self.playerService.currentTrack?.videoId) { _, newVideoId in
            self.vocalSeparationService.deactivate()
            let queueIndex = self.playerService.queueHighlightIndex
            if let queueIndex, let previousIndex = self.lastTrackQueueIndex, queueIndex < previousIndex {
                self.artworkSwap.direction = .backward
            } else {
                self.artworkSwap.direction = .forward
            }
            self.lastTrackQueueIndex = queueIndex
            // Anything still waiting was for the track that was just replaced.
            self.lyricsSheet.pending = nil
            self.scheduleArtworkLoad()
            guard self.playerService.showFullscreenNowPlaying else { return }
            self.startLyricsLoad(for: newVideoId)
            self.syncDisplayedLyrics()
        }
        .onChange(of: self.playerService.currentTrack?.thumbnailURL) { _, _ in
            self.scheduleArtworkLoad()
        }
        .onChange(of: self.playerService.observedWebMetadata) { _, _ in
            self.retryLyricsLoadIfMetadataImproved()
        }
        .onChange(of: self.playerService.currentTrack?.title) { _, _ in
            self.startLyricsLoad(for: self.playerService.currentTrack?.videoId)
        }
        .onChange(of: self.playerService.duration) { _, newDuration in
            guard newDuration > 0 else { return }
            self.retryLyricsLoadIfMetadataImproved()
        }
        .onChange(of: self.syncedLyricsService.currentLyrics) { _, newLyrics in
            self.updateLyricsPolling(for: newLyrics)
            self.syncDisplayedLyrics()
        }
        .onChange(of: self.canvasService.currentCanvasURL) { _, _ in
            self.canvasReady = false
            self.canvasFailed = false
        }
        .onChange(of: self.canvasService.isCanvasVisible) { _, _ in
            // The player was torn down while the still artwork was on screen, so the canvas that
            // comes back has to prove it is drawing again before it crossfades in.
            self.canvasReady = false
        }
        .task(id: self.canvasTaskID) {
            await self.loadCanvasWhenReady()
        }
        .onDisappear {
            // The cover is gone with the view, so the bar's own thumbnail is the only artwork left.
            FullscreenCoverMotion.shared.coverReturnedToBar()
            self.endPresentation()
        }
    }

    /// The blurred backdrop for a window of `size`.
    ///
    /// The image is filled into an explicit frame and clipped: giving it the frame it is drawn into is
    /// what keeps its own proportions. An aspect fill left to infer its size from the panel could be
    /// scaled to the window's shape instead, which reads as a stretched backdrop.
    private func backgroundLayer(size: CGSize) -> some View {
        ZStack {
            // The cover's colours flow, warp and cycle through a Metal shader. It loads its own
            // artwork, so the backdrop stays independent of the player bar and the artwork card.
            WarpedArtworkBackdrop(
                url: self.playerService.currentTrack?.thumbnailURL?.highQualityThumbnailURL,
                fallbackURL: self.playerService.currentTrack?.thumbnailURL,
                identity: self.playerService.currentTrack?.videoId,
                targetSize: CGSize(
                    width: FullscreenArtworkGeometry.maxSide,
                    height: FullscreenArtworkGeometry.maxSide
                ),
                isPresented: self.playerService.showFullscreenNowPlaying,
                reduceMotion: self.reduceMotion,
                slideToken: self.artworkSwap.isRunning ? self.artworkSwap.token : 0
            )
            // Apple Music lets the cover's colour carry the backdrop: only enough darkening here to
            // keep white text readable where the art is pale.
            Rectangle().fill(.black.opacity(0.14))
            Rectangle().fill(LinearGradient(colors: [.black.opacity(0.10), .clear, .black.opacity(0.14)], startPoint: .top, endPoint: .bottom))
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        // The backdrop fades in with the cover and fades out with it. It is a fade and not a move: the
        // panel is drawn where it belongs from the first frame (ADR-0072).
        .opacity(self.backdropProgress)
    }

    private func leftColumn(width: CGFloat, availableHeight: CGFloat) -> some View {
        let columnSpacing = max(8, min(14, availableHeight * 0.016))
        // The art takes the height the column has *left*, not a share of the stage. Transport buttons
        // are overlaid on hover and do not reserve space — see `FullscreenArtworkGeometry`.
        let mediaWidth = FullscreenArtworkGeometry(columnWidth: width, stageHeight: availableHeight).side
        return VStack(alignment: .center, spacing: columnSpacing) {
            // Artwork, scrubber and meta move as one on a skip: Apple Music hands the new
            // song in from the side it was skipped from instead of cutting to it.
            VStack(alignment: .center, spacing: columnSpacing) {
                // The card and a marker beside it. The marker is what measures the resting frame: the
                // card's own geometry follows the entrance's scale and offset, so measuring it reported
                // a shrinking, moving target — the cover then flew toward a frame that ran away from it.
                ZStack {
                    self.artworkCard()
                        .frame(minWidth: mediaWidth, idealWidth: mediaWidth, maxWidth: mediaWidth, maxHeight: mediaWidth)
                        // The real card is what flies: it is the image the reader pressed in the bar, so
                        // it is the image that has to travel. Nothing is swapped in at the end.
                        .scaleEffect(self.coverEntranceScale)
                        .offset(self.coverEntranceOffset)
                        // While the two covers cross the stage the card's own content steps aside:
                        // the incoming cover is still on its way in, and the resting card under it
                        // would show the new art before it arrives.
                        .opacity(self.artworkSwap.isRunning ? 0 : 1)
                    Color.clear
                        .allowsHitTesting(false)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                            self.artworkRestFrame = frame
                        }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.stageCoordinateSpace)) } action: { frame in
                            self.stageArtworkFrame = frame
                        }
                }
                // The clear marker is flexible; without this the ZStack grows to eat the column's
                // spare height and pushes the scrubber, title and transport to the bottom.
                .frame(width: mediaWidth, height: mediaWidth)

                self.progressScrubber
                    .frame(width: mediaWidth)
                    .padding(.top, 2)
                    .opacity(self.chromeProgress)
                    .offset(y: 18 * (1 - self.chromeProgress))

                self.trackMeta
                    .frame(width: mediaWidth)
                    .opacity(self.chromeProgress)
                    .offset(y: 18 * (1 - self.chromeProgress))
            }

            // The transport row keeps its slot whether or not it is drawn, so revealing it on hover
            // can never land on top of the title above it. Hidden, it is only empty room the column
            // is centred around.
            self.transportButtonRow(contentWidth: mediaWidth)
                .frame(width: mediaWidth, height: FullscreenArtworkGeometry.transportHeight, alignment: .bottom)
                .opacity(self.isLeftColumnHovered ? 1 : 0)
                .allowsHitTesting(self.isLeftColumnHovered)
                .animation(.easeInOut(duration: 0.25), value: self.isLeftColumnHovered)
        }
        .frame(width: width, height: availableHeight, alignment: .center)
        .onHover { hovering in
            self.isLeftColumnHovered = hovering
        }
    }

    /// The track's artwork as the swap needs it: the id and the URLs the card draws.
    private func artworkSnapshot() -> FullscreenArtworkSnapshot? {
        guard let track = self.playerService.currentTrack else { return nil }
        return FullscreenArtworkSnapshot(
            videoId: track.videoId,
            url: track.thumbnailURL?.highQualityThumbnailURL,
            fallbackURL: track.thumbnailURL
        )
    }

    /// Loads the cover for the current track in the background. The swap starts when the image has
    /// arrived, so the old cover stays on screen instead of being replaced by a placeholder.
    @MainActor
    private func scheduleArtworkLoad() {
        guard let snapshot = self.artworkSnapshot() else { return }
        if self.requestedArtwork == snapshot { return }
        self.requestedArtwork = snapshot
        self.artworkLoadTask?.cancel()
        // A cover the app already decoded goes on the card now, so the swap does not wait a turn.
        if let cached = Self.cachedArtworkImage(for: snapshot) {
            self.artworkLoadTask = nil
            self.applyLoadedArtwork(cached, snapshot: snapshot)
            return
        }
        self.artworkLoadTask = Task { @MainActor in
            var retryIndex = 0
            while !Task.isCancelled {
                let image = await Self.loadArtworkImage(for: snapshot)
                guard !Task.isCancelled else { return }
                if let image {
                    self.applyLoadedArtwork(image, snapshot: snapshot)
                    return
                }
                // Failed: show the placeholder once, then keep trying quietly while the track is up.
                if retryIndex == 0 {
                    self.applyLoadedArtwork(nil, snapshot: snapshot)
                }
                let delay = min(1 << min(retryIndex, 5), 30)
                try? await Task.sleep(for: .seconds(delay))
                retryIndex += 1
            }
        }
    }

    /// The artwork's URL candidates, best quality first, ending with the exact URLs.
    private static func artworkCandidates(for snapshot: FullscreenArtworkSnapshot) -> [URL] {
        var candidates: [URL] = []
        if let url = snapshot.url {
            candidates.append(contentsOf: url.highQualityThumbnailCandidates)
            candidates.append(url)
        }
        if let fallback = snapshot.fallbackURL {
            candidates.append(contentsOf: fallback.highQualityThumbnailCandidates)
            candidates.append(fallback)
        }
        var seen: Set<String> = []
        return candidates.filter { seen.insert($0.absoluteString).inserted }
    }

    /// The fullscreen-size decode for a snapshot when it is already in memory, without a task hop.
    private static func cachedArtworkImage(for snapshot: FullscreenArtworkSnapshot) -> NSImage? {
        let targetSize = CGSize(
            width: FullscreenArtworkGeometry.maxSide,
            height: FullscreenArtworkGeometry.maxSide
        )
        for candidate in self.artworkCandidates(for: snapshot) {
            if let cached = ImageCache.shared.cachedImage(for: candidate, targetSize: targetSize) {
                return cached
            }
        }
        return nil
    }

    /// Loads the fullscreen-size decode for a snapshot, from memory when it is already there.
    private static func loadArtworkImage(for snapshot: FullscreenArtworkSnapshot) async -> NSImage? {
        if let cached = self.cachedArtworkImage(for: snapshot) {
            return cached
        }
        let targetSize = CGSize(
            width: FullscreenArtworkGeometry.maxSide,
            height: FullscreenArtworkGeometry.maxSide
        )
        for candidate in self.artworkCandidates(for: snapshot) {
            if let image = await ImageCache.shared.image(for: candidate, targetSize: targetSize) {
                return image
            }
        }
        return nil
    }

    /// Puts a loaded cover on the card. A cover for a new track swaps in once the image is really
    /// there, so the old cover is never replaced by a placeholder on the way; a same-track URL
    /// upgrade (YouTube rotating the thumbnail) just replaces the picture in place.
    @MainActor
    private func applyLoadedArtwork(_ image: NSImage?, snapshot: FullscreenArtworkSnapshot) {
        let previousSnapshot = self.displayedArtwork
        let previousImage = self.currentArtworkImage

        if let previousSnapshot, previousSnapshot.videoId == snapshot.videoId {
            guard let image else { return }
            self.displayedArtwork = snapshot
            if self.reduceMotion {
                self.currentArtworkImage = image
            } else {
                withAnimation(.easeIn(duration: 0.2)) { self.currentArtworkImage = image }
            }
            return
        }

        self.displayedArtwork = snapshot
        guard let image else {
            self.currentArtworkImage = nil
            self.resetArtworkSwap()
            return
        }

        if self.playerService.showFullscreenNowPlaying,
           !self.reduceMotion,
           previousSnapshot != nil,
           let previousImage
        {
            self.artworkSwap.outgoingImage = previousImage
            self.currentArtworkImage = image
            self.startArtworkSwap(previous: previousSnapshot?.videoId, next: snapshot.videoId)
        } else {
            self.currentArtworkImage = image
            self.resetArtworkSwap()
        }
    }

    /// Runs the two-cover move: the old cover leaves to the left while the new one arrives from the
    /// right. Both images are already decoded and stay opaque, so the move is a slide, not a fade.
    ///
    /// The move itself is a Core Animation slide on the cover layers (see ``FullscreenArtworkSlide``).
    @MainActor
    private func startArtworkSwap(previous: String?, next: String) {
        let directionName = self.artworkSwap.direction == .forward ? "forward" : "backward"
        let message = "Fullscreen artwork swap started: \(previous ?? "none") -> \(next) (\(directionName))"
        DiagnosticsLogger.ui.notice("\(message, privacy: .public)")
        self.artworkSwapTask?.cancel()
        self.artworkSwap.token += 1
        self.artworkSwap.isRunning = true
        let token = self.artworkSwap.token
        // Core Animation reports when the covers land. This timer only makes sure that a slide which
        // never runs (a hidden window, no display ticks) cannot leave the lyric sheet waiting.
        self.artworkSwapTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self.finishArtworkSwap(token: token)
        }
    }

    /// Ends the slide: the covers have landed, so the previous cover image can go and the lyric
    /// sheet that waited for the slide swaps in.
    @MainActor
    private func finishArtworkSwap(token: Int) {
        guard self.artworkSwap.isRunning, token == self.artworkSwap.token else { return }
        self.artworkSwapTask?.cancel()
        self.artworkSwapTask = nil
        self.artworkSwap.outgoingImage = nil
        self.artworkSwap.isRunning = false
        self.applyPendingLyricsIfPossible()
    }

    /// Drops any swap in flight and draws the current cover at rest.
    @MainActor
    private func resetArtworkSwap() {
        self.artworkSwapTask?.cancel()
        self.artworkSwapTask = nil
        self.artworkSwap.token += 1
        self.artworkSwap.outgoingImage = nil
        self.artworkSwap.isRunning = false
        self.applyPendingLyricsIfPossible()
    }

    /// The cover's opening move, from the player bar's thumbnail to the resting stage (ADR-0072).
    @MainActor
    private func beginEntrance() {
        self.entranceTask?.cancel()
        self.entranceTask = nil
        self.closeResetTask?.cancel()
        self.closeResetTask = nil
        self.entranceWaiting = true
        guard !self.reduceMotion else {
            self.landEntranceInstantly()
            return
        }
        // A reopen before the previous close's reset has landed: what is on screen is 1, and the jump
        // back to the bar has to be drawn before the spring can move away from it.
        var resetForThisOpen = false
        if self.entranceProgress > 0 || self.chromeProgress > 0 {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                self.entranceProgress = 0
                self.chromeProgress = 0
            }
            resetForThisOpen = true
        }
        self.entranceTask = Task { @MainActor in
            await self.waitForEntranceReadiness()
            guard !Task.isCancelled, self.entranceWaiting,
                  self.playerService.showFullscreenNowPlaying
            else { return }
            if resetForThisOpen {
                // One drawn frame at the bar, so a reset made in this same update is not coalesced
                // into the target.
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, self.entranceWaiting else { return }
            }
            self.startEntranceMove()
        }
    }

    /// Waits until the two frames and the cover's own artwork are ready, or 300 ms have passed.
    ///
    /// The artwork gate is what keeps the move honest: an uncached decode made the card fly as its
    /// placeholder and the picture appear when it landed — the pop this move exists to remove.
    @MainActor
    private func waitForEntranceReadiness() async {
        let deadline = Date().addingTimeInterval(0.3)
        while !Task.isCancelled {
            if self.coverEntrance.isMeasurable, self.coverArtworkIsReady { return }
            if Date() >= deadline { return }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Whether the fullscreen-size decode the card draws is already in memory.
    private var coverArtworkIsReady: Bool {
        guard let url = self.playerService.currentTrack?.thumbnailURL else { return true }
        var candidates: [URL] = []
        if let highQuality = url.highQualityThumbnailURL { candidates.append(highQuality) }
        candidates.append(contentsOf: url.highQualityThumbnailCandidates)
        candidates.append(url)
        let targetSize = CGSize(
            width: FullscreenArtworkGeometry.maxSide,
            height: FullscreenArtworkGeometry.maxSide
        )
        return candidates.contains { candidate in
            guard let image = ImageCache.shared.cachedImage(for: candidate) else { return false }
            return ImageCache.isSufficientResolution(image, for: targetSize)
        }
    }

    @MainActor
    private func startEntranceMove() {
        self.entranceWaiting = false
        self.entranceTask = nil
        let entrance = self.coverEntrance
        if !entrance.isMeasurable {
            DiagnosticsLogger.ui.notice("Fullscreen opening move without measured frames")
        }
        let wait = self.presentationStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        let message = "Fullscreen opening move after \(wait)ms: bar=\(Int(entrance.originFrame.width))pt "
            + "at (\(Int(entrance.originFrame.midX)),\(Int(entrance.originFrame.midY))) "
            + "cover=\(Int(entrance.restFrame.width))pt "
            + "at (\(Int(entrance.restFrame.midX)),\(Int(entrance.restFrame.midY)))"
        DiagnosticsLogger.ui.notice("\(message, privacy: .public)")
        withAnimation(Self.entranceCurve) {
            self.entranceProgress = 1
        }
        // The rest of the player comes up from below and fades in a beat later, so the cover reads as
        // arriving first rather than everything appearing at once.
        withAnimation(Self.chromeCurve.delay(0.06)) {
            self.chromeProgress = 1
        }
        self.measureFrameGaps()
    }

    /// One line per opening: the worst gap between main-actor turns while the cover flies.
    ///
    /// A stutter is the main thread doing work between two display passes. This reports the number
    /// instead of leaving "it feels laggy" to be argued about — a 60 Hz frame is 16.7 ms, so a worst
    /// gap near that is a smooth move and anything past 25 ms is a dropped frame.
    @MainActor
    private func measureFrameGaps() {
        self.frameGapTask?.cancel()
        self.frameGapTask = Task { @MainActor in
            let clock = ContinuousClock()
            var last = clock.now
            var worst = 0.0
            var dropped = 0
            let end = clock.now.advanced(by: .milliseconds(600))
            while !Task.isCancelled, clock.now < end {
                try? await Task.sleep(for: .milliseconds(8))
                let gap = last.duration(to: clock.now)
                let milliseconds = Double(gap.components.seconds) * 1000
                    + Double(gap.components.attoseconds) / 1e15
                worst = max(worst, milliseconds)
                if milliseconds > 25 { dropped += 1 }
                last = clock.now
            }
            guard !Task.isCancelled else { return }
            let report = String(format: "Fullscreen opening move frame gaps: worst=%.0fms over-25ms=%d", worst, dropped)
            DiagnosticsLogger.ui.notice("\(report, privacy: .public)")
        }
    }

    @MainActor
    private func landEntranceInstantly() {
        self.entranceWaiting = false
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            self.entranceProgress = 1
            self.chromeProgress = 1
            self.backdropProgress = 1
        }
    }

    /// The backdrop's fade, started with the presentation rather than with the cover's move: the move waits
    /// for two measured frames, and the page must not sit uncovered while it does.
    @MainActor
    private func fadeInBackdrop() {
        self.backdropProgress = 0
        guard !self.reduceMotion else {
            self.backdropProgress = 1
            return
        }
        // The next turn, so the 0 is drawn before the fade starts from it.
        Task { @MainActor in
            withAnimation(Self.backdropCurve) { self.backdropProgress = 1 }
        }
    }

    /// The opening move backwards: the cover flies back into the player bar while the rest of the player
    /// sinks and fades, and the player takes itself away in one frame once the move lands (ADR-0072).
    ///
    /// The landing frame is the bar's own thumbnail, so the overlay leaving at that moment cannot be
    /// seen: what it uncovers is the same cover in the same place.
    @MainActor
    private func beginExit() {

        self.entranceTask?.cancel()
        self.entranceTask = nil
        self.entranceWaiting = false
        self.frameGapTask?.cancel()
        self.frameGapTask = nil
        self.closeResetTask?.cancel()
        self.artworkSwapTask?.cancel()
        self.artworkSwapTask = nil
        self.artworkSwap.token += 1
        self.artworkSwap.outgoingImage = nil
        self.artworkSwap.isRunning = false
        self.lyricsSheet.pending = nil
        if self.reduceMotion {
            self.closeResetTask = nil
            self.isVisible = false
            self.entranceProgress = 0
            self.chromeProgress = 0
            self.backdropProgress = 0
            FullscreenCoverMotion.shared.coverReturnedToBar()
            return
        }
        // The cover flies back to the bar and the chrome sinks and fades over the panel. The panel itself
        // does not move: it fades out with the cover and goes in one frame once the move has landed.
        withAnimation(Self.exitCurve) {
            self.entranceProgress = 0
            self.chromeProgress = 0
            self.backdropProgress = 0
        }
        // After the move has landed and the window has removed the overlay: the values are already 0,
        // this only makes sure a later open starts from a clean state.
        self.closeResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            guard !Task.isCancelled, !self.playerService.showFullscreenNowPlaying else { return }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                self.entranceProgress = 0
                self.chromeProgress = 0
                self.backdropProgress = 0
                // The move has landed, so the player can go in one frame. The window keeps it mounted.
                self.isVisible = false
                // The bar's thumbnail comes back in the same frame the cover leaves: it landed on it.
                FullscreenCoverMotion.shared.coverReturnedToBar()
            }
        }
    }

    private var coverEntrance: FullscreenCoverEntrance {
        FullscreenCoverEntrance(
            restFrame: self.artworkRestFrame,
            originFrame: self.coverOrigin,
            // The paused card is drawn a little smaller, and the cover has to start exactly as wide as
            // the bar's thumbnail whatever size the card is drawn at.
            restScale: self.artworkScale
        )
    }

    private var coverEntranceScale: CGFloat { self.coverEntrance.scale(at: self.entranceProgress) }

    private var coverEntranceOffset: CGSize { self.coverEntrance.offset(at: self.entranceProgress) }

    /// Where the bar's thumbnail is, in the window coordinates both frames are measured in.
    private var coverOrigin: CGRect { FullscreenCoverOrigin.playerBarArtworkFrame }

    /// The opening move settles rather than bounces: the cover is arriving at a place, not being thrown
    /// at it. The rest of the player follows 70 ms later, which is what makes the cover read as arriving
    /// first rather than everything fading in together.
    private static let entranceCurve = Animation.spring(response: 0.42, dampingFraction: 0.86)
    private static let chromeCurve = Animation.easeOut(duration: 0.25)
    /// The backdrop's fade. Short, and a fade: the panel is already where it belongs.
    private static let backdropCurve = Animation.easeOut(duration: 0.24)
    /// The way back: it settles rather than bounces, because the cover is landing on the bar's thumbnail
    /// and a bounce would read as a miss.
    private static let exitCurve = Animation.easeInOut(duration: 0.28)
    /// The artwork card: the current cover, the outgoing cover while a track swap is running, and the
    /// canvas when it is on.
    private func artworkCard() -> some View {
        ZStack {
            // The clear square the card *is*. Both artwork layers are sized to it and the card's
            // own clip crops them, so art that is not 1:1 — a video thumbnail, a 4:3 upload —
            // covers the square proportionally instead of letterboxing inside it. The artwork sits
            // in an `overlay` so the oversized `aspectRatio(contentMode: .fill)` layer cannot
            // stretch the square itself.
            Rectangle()
                .fill(.clear)
                .overlay { self.artworkSwapLayers }
        }
        .aspectRatio(1, contentMode: .fit)
        // Invisible switch: a click anywhere on the artwork flips between the still cover and the
        // animated canvas.
        .overlay { self.canvasSwitch }
        .clipShape(RoundedRectangle(cornerRadius: self.artworkCornerRadius, style: .continuous))
        // No shadow at the bar's size: the thumbnail in the bar has none, so a shadow present at the
        // handoff would pop. It appears as the cover grows away from the bar. The shadow sits on a
        // plain shape behind the card, not on the card itself: a shadow under the moving covers has
        // to be rendered offscreen again on every frame of the slide, a static shape does not.
        .background {
            RoundedRectangle(cornerRadius: self.artworkCornerRadius, style: .continuous)
                .fill(.black)
                .shadow(color: .black.opacity(0.5 * Double(self.entranceProgress)), radius: 24, y: 10)
        }
        .scaleEffect(self.artworkScale)
        .animation(self.reduceMotion ? nil : AppAnimation.spring, value: self.artworkScale)
    }

    /// The artwork at rest on the card: the current cover, or the canvas when it is on. The moving
    /// covers of a track change are drawn by the stage-wide ``FullscreenArtworkSlide`` instead.
    private var artworkSwapLayers: some View {
        ZStack {
            self.currentArtworkLayer

            if self.shouldShowCanvas, let canvasURL = self.canvasService.currentCanvasURL {
                CanvasVideoView(
                    url: canvasURL,
                    onReadyToPlay: { self.canvasReady = true },
                    onFailure: {
                        // Keep the still artwork: stop showing and unmount the
                        // failed player so it is not retried every render.
                        self.canvasReady = false
                        self.canvasFailed = true
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(self.canvasReady ? 1 : 0)
                .animation(self.shouldAnimateCanvas ? .easeInOut(duration: 0.6) : nil, value: self.canvasReady)
            }
        }
    }

    /// The current track's still cover, or the placeholder until its image is loaded.
    @ViewBuilder
    private var currentArtworkLayer: some View {
        if let image = self.currentArtworkImage {
            self.artworkLayer(image: image)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: Layout.artworkCornerRadius, style: .continuous).fill(.white.opacity(0.08))
                CassetteIcon(size: 76).foregroundStyle(.white.opacity(0.7))
            }
        }
    }

    /// One still cover, filling the square card proportionally.
    private func artworkLayer(image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fill)
    }

    /// The invisible switch over the artwork card: a click flips between the still cover and the
    /// animated canvas, the same choice the sidebar's artwork makes. Nothing is drawn, and it exists
    /// only when there is a canvas to switch to, so a click on the art never does nothing.
    @ViewBuilder
    private var canvasSwitch: some View {
        if self.canToggleCanvas {
            Button {
                self.canvasService.toggleCanvasVisibility()
            } label: {
                Color.clear.contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(AccessibilityID.FullscreenNowPlaying.canvasToggle)
            .accessibilityLabel(self.canvasSwitchLabel)
            .help(self.canvasSwitchHelp)
        }
    }

    private var canvasSwitchLabel: String {
        self.canvasService.isCanvasVisible
            ? String(localized: "Show Still Artwork")
            : String(localized: "Show Animated Canvas")
    }

    private var canvasSwitchHelp: String {
        self.canvasService.isCanvasVisible
            ? String(localized: "Show the still artwork")
            : String(localized: "Play the animated canvas")
    }

    /// The YouTube Music still album art is drawn from `currentArtworkImage` (see
    /// `scheduleArtworkLoad`), so both covers of a swap are decoded before the move starts.

    /// Full size while the song plays, a little smaller while it is paused — the way Apple Music
    /// settles the artwork down when playback stops. Reduce Motion keeps the full size: the shrink
    /// is decoration, nothing reads from it.
    ///
    /// Loading and buffering count as the full size: a skip briefly puts playback into `.loading`, and
    /// dipping the card to the paused size for that would make it shrink and pop on every skip. It
    /// goes from the paused size to the full size once, when the skip starts — which is the growth the
    /// cover slide carries while it travels.
    private var artworkScale: CGFloat {
        guard !self.reduceMotion else { return 1 }
        switch self.playerService.state {
        case .paused, .idle, .ended, .error:
            return Layout.pausedArtworkScale
        case .playing, .loading, .buffering:
            return 1
        }
    }

    /// The clip's corner radius at the current progress, in the card's own (unscaled) space.
    ///
    /// The card is clipped before it is scaled, so the radius on screen is this one times the scales
    /// on the card. It starts as the bar thumbnail's corner and lands as the card's own, which is
    /// what keeps the handoff between the bar's thumbnail and the flying cover seamless.
    private var artworkCornerRadius: CGFloat {
        self.coverEntrance.cornerRadius(at: self.entranceProgress, restRadius: Layout.artworkCornerRadius)
    }

    /// Title and artist, centred under the artwork the way Apple Music stacks them.
    private var trackMeta: some View {
        VStack(spacing: 3) {
            Text(self.playerService.currentTrack?.title ?? String(localized: "No Song Playing"))
                .font(.system(size: 22, weight: .semibold)).lineLimit(2).foregroundStyle(.white)
                .multilineTextAlignment(.center)
            Text(self.playerService.currentTrack?.artistsDisplay.isEmpty == false ? self.playerService.currentTrack?.artistsDisplay ?? "" : String(localized: "Unknown Artist"))
                .font(.system(size: 15, weight: .medium)).lineLimit(1).foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    /// The same scrubber the player bar draws (``PlaybackScrubber``): times above the bar at its two
    /// ends, a thin white line with no knob, swollen while a drag is in flight.
    private var progressScrubber: some View {
        PlaybackScrubber(
            value: self.$seekValue,
            duration: self.playerService.duration,
            tint: .white,
            labelColor: .white.opacity(0.72),
            formatTime: self.formatTime,
            onEditingChanged: { editing in
                self.isSeeking = editing
                guard !editing, self.playerService.duration > 0 else { return }
                // The seek is held as the bar's position until it lands, so the bar does not jump
                // back to where playback was before the seek took effect.
                self.seekGeneration += 1
                let generation = self.seekGeneration
                let target = self.seekValue * self.playerService.duration
                Task {
                    await self.playerService.seek(to: target)
                    if generation == self.seekGeneration { self.isSeeking = false }
                }
            }
        )
    }

    /// The transport button row — hidden by default, revealed on hover over the left column.
    private func transportButtonRow(contentWidth: CGFloat) -> some View {
        let buttonRowSpacing = max(12, min(22, contentWidth * 0.055))
        return HStack(spacing: buttonRowSpacing) {
            self.transportButton(
                systemImage: self.playerService.currentTrackLikeStatus == .dislike ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                size: 18,
                tint: self.playerService.currentTrackLikeStatus == .dislike ? .red : .white,
                accessibilityLabel: String(localized: "Dislike"),
                accessibilityValue: self.playerService.currentTrackLikeStatus == .dislike ? String(localized: "Disliked") : String(localized: "Not disliked")
            ) { HapticService.toggle(); self.playerService.dislikeCurrentTrack() }

            self.transportButton(
                systemImage: "shuffle",
                size: 17,
                tint: self.playerService.shuffleEnabled ? .red : .white,
                accessibilityLabel: String(localized: "Shuffle"),
                accessibilityValue: self.playerService.shuffleEnabled ? String(localized: "On") : String(localized: "Off")
            ) { self.playerService.toggleShuffle() }

            self.transportButton(
                systemImage: "backward.fill",
                size: 20,
                accessibilityLabel: String(localized: "Previous track")
            ) { HapticService.playback(); Task { await self.playerService.previous() } }

            // The play/pause button is the row's anchor: it dips further on press and its
            // glyph morphs between the two states rather than swapping.
            self.transportButton(
                systemImage: self.playerService.isPlaying ? "pause.circle.fill" : "play.circle.fill",
                size: 54,
                weight: .regular,
                pressScale: 0.92,
                accessibilityLabel: self.playerService.isPlaying ? String(localized: "Pause") : String(localized: "Play")
            ) { HapticService.playback(); Task { await self.playerService.playPause() } }

            self.transportButton(
                systemImage: "forward.fill",
                size: 20,
                accessibilityLabel: String(localized: "Next track")
            ) { HapticService.playback(); Task { await self.playerService.next() } }

            self.transportButton(
                systemImage: self.repeatIcon,
                size: 17,
                tint: self.playerService.repeatMode != .off ? .red : .white,
                accessibilityLabel: String(localized: "Repeat"),
                accessibilityValue: self.repeatAccessibilityValue
            ) { self.playerService.cycleRepeatMode() }

            self.transportButton(
                systemImage: self.playerService.currentTrackLikeStatus == .like ? "hand.thumbsup.fill" : "hand.thumbsup",
                size: 18,
                tint: self.playerService.currentTrackLikeStatus == .like ? .red : .white,
                accessibilityLabel: String(localized: "Like"),
                accessibilityValue: self.playerService.currentTrackLikeStatus == .like ? String(localized: "Liked") : String(localized: "Not liked")
            ) { HapticService.toggle(); self.playerService.likeCurrentTrack() }
        }
    }

    /// One button of the transport row.
    ///
    /// The press dip is Apple Music's: the glyph shrinks under the pointer and springs back, and
    /// whichever glyphs *change* — play ⇄ pause, repeat ⇄ repeat-one, like ⇄ liked — morph between
    /// their two states instead of swapping.
    private func transportButton(
        systemImage: String,
        size: CGFloat,
        tint: Color = .white,
        weight: Font.Weight = .semibold,
        pressScale: CGFloat = 0.86,
        accessibilityLabel: String,
        accessibilityValue: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: weight))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(PressableButtonStyle(pressScale: pressScale))
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue ?? "")
    }

    private var lyricsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The animation sits on the stack, not on a transparent `Group`: an
            // animation on a `Group` leaves with the caption and its removal runs
            // unanimated. Only a sheet on screen shows the caption, never the
            // loading skeleton.
            if self.showsLyricsSearchingCaption {
                LyricsSearchingCaption(onDark: true, horizontalPadding: 8, verticalPadding: 0)
            }
            Group {
                if self.playerService.currentTrack == nil {
                    self.emptyLyricsState(icon: "play.circle", title: String(localized: "No Song Playing"), message: String(localized: "Play a song to view synced lyrics."))
                        .transition(.opacity)
                } else if self.lyricsPanelPhase == .loading {
                    LyricsSkeletonView(
                        palette: .fullscreen,
                        statusTitle: String(localized: "Loading lyrics...", comment: "Lyrics panel loading state"),
                        statusMessage: self.syncedLyricsService.loadingProvider.map { String(localized: "Searching \($0)") }
                    )
                    .transition(LyricsSurfaceMotion.skeletonSwap(reduceMotion: self.reduceMotion))
                } else {
                    switch self.syncedLyricsService.currentLyrics {
                    case let .synced(synced):
                        // The sheet the panel draws: this track's own, or the last one held on screen
                        // while the new track's lyrics load and the artwork slides. A new sheet also
                        // waits for the artwork slide to land, so the rows are not built mid-slide.
                        let sheetLyrics = self.lyricsSheet.displayed ?? synced
                        // The clock stream stops at the sheet (`LyricsClockReader`). This overlay is
                        // mounted for the whole session — a blurred backdrop, the artwork card, the
                        // transport controls, this sheet — and it used to mirror the playback
                        // position into its own state, which rebuilt all of that ten times a second
                        // to hand the sheet a number only the sheet uses.
                        LyricsClockReader { currentTimeMs, isPlaying, isFullscreenPresented in
                            FullscreenSyncedLyricsView(
                                lyrics: sheetLyrics,
                                currentTimeMs: currentTimeMs,
                                isPlaying: isPlaying,
                                // This sheet is covered by *not* being presented: the overlay is
                                // faded out rather than unmounted between presentations. A sheet
                                // held over from the previous track is covered too, so it draws no
                                // frames while the new song plays.
                                isCovered: !isFullscreenPresented || !self.isDisplayedLyricsCurrent,
                                onSeek: { timeMs in Task { await self.playerService.seek(to: Double(timeMs) / 1000.0) } }
                            )
                        }
                        .background(.clear)
                        // Give the karaoke glow room to fade past the sheet's edges, then place
                        // the masked sheet back where it was: the fade mask clips to its own
                        // bounds, so it has to cover the glow's reach as well as the sheet.
                        .padding(.horizontal, SyncedLyricsDisplayView.glowHorizontalBleed(forLineFontSize: LyricsSheetPalette.fullscreen.lineFontSize))
                        .mask(self.lyricsFadeMask)
                        .padding(.horizontal, -SyncedLyricsDisplayView.glowHorizontalBleed(forLineFontSize: LyricsSheetPalette.fullscreen.lineFontSize))
                        // A better sheet arrives in the same update that removes the caption:
                        // exempt the sheet so its rows swap without animating.
                        .animation(nil, value: self.syncedLyricsService.currentLyrics)
                        .transition(LyricsSurfaceMotion.contentReveal(reduceMotion: self.reduceMotion))
                    case let .plain(plain):
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(plain.text).font(.system(size: 36, weight: .bold)).lineSpacing(18).foregroundStyle(.white).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                                if let attribution = plain.attribution, attribution.hasSubmitter {
                                    LyricsSubmitterCredit(attribution: attribution, color: .white.opacity(0.55))
                                        .padding(.top, 24)
                                }
                            }
                        }.scrollIndicators(.hidden).mask(self.lyricsFadeMask)
                        .animation(nil, value: self.syncedLyricsService.currentLyrics)
                        .transition(LyricsSurfaceMotion.contentReveal(reduceMotion: self.reduceMotion))
                    case .unavailable:
                        self.emptyLyricsState(icon: "quote.bubble", title: String(localized: "No Lyrics Available"), message: self.syncedLyricsService.errorMessage ?? String(localized: "Try another song to see synced lyrics here."))
                            .transition(.opacity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(self.reduceMotion ? nil : LyricsSurfaceMotion.reveal, value: self.lyricsPanelPhase)
        }
        .animation(
            self.reduceMotion ? nil : LyricsSurfaceMotion.searchingCaption,
            value: self.showsLyricsSearchingCaption
        )
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .opacity(self.chromeProgress)
        // The lyrics come up from the bottom edge as they fade in, which is what makes the rest of the
        // player arrive behind the cover instead of being there already.
        .offset(y: 28 * (1 - self.chromeProgress))
    }

    private enum LyricsPanelPhase: Equatable {
        case loading
        case content
    }

    /// Whether the lyrics panel is waiting for its sheet or has one: a better sheet arriving while
    /// one is already shown leaves this unchanged so only the arrival is animated.
    ///
    /// While the next track's lyrics load, a sheet already on screen is held instead of switching
    /// back to the loading skeleton — a skip between two songs keeps its lyrics column and swaps the
    /// new sheet in when it arrives.
    private var lyricsPanelPhase: LyricsPanelPhase {
        guard self.playerService.currentTrack != nil else { return .content }
        if !self.hasLyricsForCurrentTrack || self.syncedLyricsService.isLoading || self.isLoadingFallback {
            return self.lyricsSheet.displayed == nil ? .loading : .content
        }
        return .content
    }

    /// Whether the sheet on screen is the current track's own (not one held over from the last).
    private var isDisplayedLyricsCurrent: Bool {
        guard let displayed = self.lyricsSheet.displayed else { return true }
        guard self.hasLyricsForCurrentTrack,
              case let .synced(current) = self.syncedLyricsService.currentLyrics
        else { return false }
        return current == displayed
    }

    /// The current track's synced lyrics when they are ready to draw, or `nil`.
    private func readySyncedLyrics() -> SyncedLyrics? {
        guard self.hasLyricsForCurrentTrack,
              !self.syncedLyricsService.isLoading,
              !self.isLoadingFallback,
              case let .synced(lyrics) = self.syncedLyricsService.currentLyrics
        else { return nil }
        return lyrics
    }

    /// Puts the current track's ready lyrics on screen, or holds the previous sheet while they load.
    @MainActor
    private func syncDisplayedLyrics() {
        guard self.playerService.currentTrack != nil,
              self.hasLyricsForCurrentTrack,
              !self.syncedLyricsService.isLoading,
              !self.isLoadingFallback
        else { return }
        guard case let .synced(lyrics) = self.syncedLyricsService.currentLyrics else {
            // Plain or no lyrics: the panel draws its own state, so a held sheet goes away.
            self.lyricsSheet.pending = nil
            self.lyricsSheet.displayed = nil
            return
        }
        if self.lyricsSheet.displayed == lyrics {
            self.lyricsSheet.pending = nil
            return
        }
        self.lyricsSheet.pending = lyrics
        self.applyPendingLyricsIfPossible()
    }

    /// Swaps in the pending sheet once the artwork slide has landed. The sheet is built in one burst
    /// of main-thread work (row layouts, text rasters, karaoke layers); running that while the two
    /// covers move was what made a skip drop frames.
    @MainActor
    private func applyPendingLyricsIfPossible() {
        guard let pending = self.lyricsSheet.pending else { return }
        if self.artworkSwap.isRunning, !self.reduceMotion { return }
        self.lyricsSheet.pending = nil
        self.lyricsSheet.displayed = pending
    }

    /// Whether the lyrics panel shows the "still searching for lyrics" caption: only over a sheet
    /// that is on screen, never above the loading skeleton or the empty state.
    private var showsLyricsSearchingCaption: Bool {
        self.syncedLyricsService.searchingForBetterLyrics
            && self.lyricsPanelPhase == .content
            && self.syncedLyricsService.currentLyrics.isAvailable
    }

    private var lyricsFadeMask: some View { LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08), .init(color: .black, location: 0.92), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom) }

    // MARK: - Lyrics Loading

    /// The search state lives in `SyncedLyricsService` (`LyricsSearchCoordinator`), so this surface and
    /// the other two ask the same question — has this entry been searched, with these words? — and get
    /// the same answer. The task is still this surface's: leaving the player cancels this search and no
    /// one else's.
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

    private func emptyLyricsState(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 10) { Image(systemName: icon).font(.system(size: 34)).foregroundStyle(.white.opacity(0.7)); Text(title).font(.headline).foregroundStyle(.white.opacity(0.9)); Text(message).font(.subheadline).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center).padding(.horizontal, 20) }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var normalizedProgress: Double { guard self.playerService.duration > 0 else { return 0 }; return min(max(self.playerService.progress / self.playerService.duration, 0), 1) }
    private var repeatIcon: String { switch self.playerService.repeatMode { case .off, .all: "repeat"; case .one: "repeat.1" } }
    private var repeatAccessibilityValue: String {
        switch self.playerService.repeatMode {
        case .off: String(localized: "Off")
        case .all: String(localized: "All")
        case .one: String(localized: "One")
        }
    }
    private func formatTime(_ time: TimeInterval) -> String { guard time.isFinite else { return "0:00" }; let totalSeconds = max(Int(time), 0); return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60) }
    private func updateLyricsPolling(for result: LyricResult) { if case .synced = result { SingletonPlayerWebView.shared.startLyricsPoll() } else { SingletonPlayerWebView.shared.stopLyricsPoll() } }
    /// Which control asked to leave, so the log says how a presentation ended — the difference
    /// between "the close button does nothing" and "the player was never presented" is this line.
    private enum ExitRoute: String {
        case closeButton = "close button"
        case escape = "Escape"
    }

    private func closeFullscreenNowPlaying(route: ExitRoute) {
        guard self.playerService.showFullscreenNowPlaying else { return }
        DiagnosticsLogger.ui.notice("Fullscreen now playing dismissed (\(route.rawValue, privacy: .public))")
        MainThreadStallReporter.shared.note("the fullscreen player was asked to leave (\(route.rawValue))")
        self.dismissalRequestedAt = Date()
        // The dismissal leaves the event that asked for it before it touches the flag.
        //
        // Every route in here is a key or a click: `Escape` arrives inside AppKit's event dispatch (the
        // monitor runs from `nextEventMatchingMask`, `.onExitCommand` from the responder chain) and the
        // button inside the mouse event that pressed it. Clearing the flag from there tears down the
        // overlay, restores the window's toolbar and re-lays the titlebar *while AppKit is still inside
        // that dispatch* — and a titlebar layout that waits on the runloop turn the event itself is
        // holding is a window that stops responding until something else happens. Reported as "it hangs
        // when I press Escape or the button, and then pressing play/pause with the mouse lets it go".
        // One turn of the runloop later none of it is re-entrant, and the reader cannot see the turn.
        Task { @MainActor in
            guard self.playerService.showFullscreenNowPlaying else { return }
            MainThreadStallReporter.shared.note("the fullscreen dismissal is being applied")
            // Deliberately **no** `withAnimation` around this write: called from this `Task` it is a
            // transaction belonging to no update, and the write then left the window's own update (the
            // overlay's opacity, the toolbar, the titlebar) unflushed for 5 to 33 seconds, with the player
            // still covering the window and both of its controls inert for the whole of it. The fade is
            // declared on the value (`MainWindow`'s overlay), so nothing is lost. See ADR-0026.
            self.playerService.showFullscreenNowPlaying = false
            DiagnosticsLogger.ui.notice("Fullscreen now playing dismissal applied")
        }
    }

    /// Sets up everything scoped to one fullscreen presentation: the local seek/lyrics mirrors, the
    /// canvas crossfade state, the Escape key monitor, the shared lyrics poll, and the lyric lookup for
    /// the track that is on screen.
    ///
    /// Driven by the presentation change rather than by view creation, so no fullscreen feature depends
    /// on this view being destroyed and rebuilt between opens.
    @MainActor
    private func startPresentation() {
        // A previous presentation may have ended mid-drag; the slider has to follow playback again.
        self.isSeeking = false
        self.seekValue = self.normalizedProgress
        // A fresh canvas player reports readiness again; a canvas that failed last time gets retried.
        self.canvasReady = false
        self.canvasFailed = false
        DiagnosticsLogger.ui.notice("Fullscreen now playing presentation started")
        MainThreadStallReporter.shared.note("the fullscreen player is being presented")
        self.scheduleClaimHostWindow()
        self.installKeyMonitorIfNeeded()
        self.installPointerMonitorIfNeeded()
        self.areEdgeControlsVisible = true
        self.scheduleEdgeControlsHide()
        self.presentationStartedAt = Date()
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            // Up in one frame: the cover starts its move from here, and a fade-in would show it twice.
            // The bar's own thumbnail leaves in the same frame, so the cover replaces it instead of
            // overlapping it.
            self.isVisible = true
            FullscreenCoverMotion.shared.coverTookOverFromBar()
        }
        self.lyricsSheet.pending = nil
        self.resetArtworkSwap()
        self.displayedArtwork = self.artworkSnapshot()
        // The player opens on the track's own sheet when it is already in hand; otherwise it starts
        // on the loading skeleton (there is no previous sheet to hold here).
        self.lyricsSheet.displayed = self.readySyncedLyrics()
        self.lastTrackQueueIndex = self.playerService.queueHighlightIndex
        self.scheduleArtworkLoad()
        self.beginEntrance()
        self.fadeInBackdrop()
        self.updateLyricsPolling(for: self.syncedLyricsService.currentLyrics)
        self.startLyricsLoad(for: self.playerService.currentTrack?.videoId)
    }

    /// The claim, one runloop turn after the update that asked for it.
    ///
    /// Outside that update for the same reason the dismissal is (see `closeFullscreenNowPlaying`):
    /// making a window key and active re-enters the window's own layout, and this is not the only code
    /// that responds to the presentation flag.
    @MainActor
    private func scheduleClaimHostWindow() {
        Task { @MainActor in
            self.claimHostWindow()
        }
    }

    /// Takes the window's focus for the presentation, because the player now covers that window.
    ///
    /// Without it a presentation begun over a window the app no longer keys — the floating mini player
    /// was clicked, another app came forward, the reader was in a second window — leaves `Escape`
    /// going to that other window and the first click on the close button being spent activating the
    /// window instead of pressing the button. Both look exactly like a player that cannot be left.
    @MainActor
    private func claimHostWindow() {
        guard self.playerService.showFullscreenNowPlaying,
              let window = Self.fullscreenHostWindow()
        else { return }
        // A sheet on the window is presenting something of its own; taking the key back from it would
        // put the sheet behind the window it belongs to.
        guard window.attachedSheet == nil else { return }
        let wasActive = NSApp.isActive
        let wasKey = window.isKeyWindow
        if !wasActive { NSApp.activate() }
        if !wasKey { window.makeKeyAndOrderFront(nil) }
        // Only when something actually had to change: the line answers "did the presentation have to
        // take the window back", which is the state the exit routes used to fail in.
        if !wasActive || !wasKey {
            let message = "Fullscreen now playing took the window: appActive=\(wasActive) "
                + "windowKey=\(wasKey) window=\(window.title)"
            DiagnosticsLogger.ui.notice("\(message, privacy: .public)")
        }
    }

    /// Tears the presentation down and hands the shared lyrics poll over when the sidebar lyrics panel
    /// takes it (exiting fullscreen through the lyrics shortcut opens that panel in the same update).
    ///
    /// Called from the presentation change *and* from `onDisappear`, so it must be idempotent.
    @MainActor
    private func endPresentation() {
        DiagnosticsLogger.ui.notice("Fullscreen now playing presentation ended")
        // The balance belongs to the fullscreen lyrics; leaving it hands the sound back to the page.
        self.vocalSeparationService.deactivate()
        self.presentationStartedAt = nil
        MainThreadStallReporter.shared.note("the fullscreen presentation ended")
        // How long the reader's exit actually took, end to end: the number that turns "leaving sometimes
        // takes really long" into something a log can be read against.
        if let requestedAt = self.dismissalRequestedAt {
            self.dismissalRequestedAt = nil
            let seconds = Date().timeIntervalSince(requestedAt)
            let message = "Fullscreen now playing exit sequence completed in "
                + "\(String(format: "%.2f", seconds))s"
            DiagnosticsLogger.ui.notice("\(message, privacy: .public)")
        }
        self.loadTask?.cancel()
        self.loadTask = nil
        self.artworkLoadTask?.cancel()
        self.artworkLoadTask = nil
        self.requestedArtwork = nil
        self.lyricsSheet.pending = nil
        self.beginExit()
        self.removeKeyMonitor()
        self.removePointerMonitor()
        self.edgeControlsHideTask?.cancel()
        self.edgeControlsHideTask = nil
        self.areEdgeControlsVisible = true
        // The poll is *reconciled* here, not merely stopped. It is what reports playback time
        // (`PlayerService.currentTimeMs`), so stopping it while a lyrics sheet is still on screen freezes
        // that sheet — and the sheet that remains is now usually the reader's own sidebar, whose column
        // stays open behind the player. Asking only the classic panel's flag stopped the poll out from
        // under the sidebar's lyrics and left its karaoke stuck on the line it had reached.
        let hasSyncedLyrics = self.syncedLyricsService.hasSyncedLyrics(
            for: self.playerService.currentTrack?.videoId
        )
        let isLyricsSheetVisible = LyricsPollHandoff.isLyricsSheetVisible(
            isClassicPanelVisible: self.playerService.showLyrics,
            nowPlayingSidebarPage: self.playerService.nowPlayingSidebarPage
        )
        if LyricsPollHandoff.shouldStopPollingAfterFullscreenDismiss(
            isLyricsSheetVisible: isLyricsSheetVisible,
            hasSyncedLyrics: hasSyncedLyrics
        ) {
            SingletonPlayerWebView.shared.stopLyricsPoll()
            DiagnosticsLogger.player.notice("Lyrics poll stopped: no lyrics sheet left on screen")
        } else {
            // Something is still showing lyrics, so the poll is left running — and started again if it had
            // been stopped, which is the state that froze the sidebar's karaoke.
            SingletonPlayerWebView.shared.startLyricsPoll()
            SingletonPlayerWebView.shared.sendCurrentLyricsTime()
            let message = "Lyrics poll handed over on leaving the player: "
                + "sheetVisible=\(isLyricsSheetVisible) sidebarPage="
                + "\(self.playerService.nowPlayingSidebarPage?.rawValue ?? "hidden") "
                + "synced=\(hasSyncedLyrics)"
            DiagnosticsLogger.player.notice("\(message, privacy: .public)")
        }
    }

    private func installKeyMonitorIfNeeded() {
        guard self.keyMonitor == nil else { return }
        self.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            // A key destined for another window is not ours to answer: the player is behind
            // whatever the user is actually typing into. The host is resolved per keystroke rather
            // than remembered at install time — see `FullscreenKeyRouting`.
            guard FullscreenKeyRouting.owns(
                eventWindowNumber: event.window?.windowNumber,
                hostWindowNumber: Self.fullscreenHostWindow()?.windowNumber,
                isSheet: event.window?.sheetParent != nil
            ) else { return event }
            if event.keyCode == 53 {
                DiagnosticsLogger.ui.notice("Escape reached the fullscreen player's key monitor")
                self.closeFullscreenNowPlaying(route: .escape)
                return nil
            }
            return NSApp.mainMenu?.performKeyEquivalent(with: event) == true ? nil : event
        }
    }

    /// The window the player is drawn in: the app's main window, found the way the rest of the app
    /// finds it, with the key window as the fallback for a presentation that happens before the shell
    /// is installed.
    ///
    /// The player is a view in that window's theme frame (ADR-0072), so the window the keys arrive at
    /// and the window the player is drawn in are the same one.
    @MainActor
    static func fullscreenHostWindow() -> NSWindow? {
        NSApplication.shared.windows.first { $0.frameAutosaveName == AppDelegate.mainWindowAutosaveName }
            ?? NSApplication.shared.windows.first { $0.isMainWindow }
            ?? NSApplication.shared.keyWindow
    }
    private func removeKeyMonitor() { guard let monitor = self.keyMonitor else { return }; NSEvent.removeMonitor(monitor); self.keyMonitor = nil }

    /// Brings the right-edge pill back whenever the pointer moves or is used, so it hides again a
    /// few still seconds later.
    private func installPointerMonitorIfNeeded() {
        guard self.pointerMonitor == nil else { return }
        self.pointerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .scrollWheel]
        ) { event in
            // Only pointer events for the fullscreen host window count; other windows keep their own.
            guard FullscreenKeyRouting.owns(
                eventWindowNumber: event.window?.windowNumber,
                hostWindowNumber: Self.fullscreenHostWindow()?.windowNumber,
                isSheet: event.window?.sheetParent != nil
            ) else { return event }
            self.pointerMoved()
            return event
        }
    }

    private func removePointerMonitor() {
        guard let monitor = self.pointerMonitor else { return }
        NSEvent.removeMonitor(monitor)
        self.pointerMonitor = nil
    }

    private func pointerMoved() {
        if !self.areEdgeControlsVisible {
            self.areEdgeControlsVisible = true
        }
        self.scheduleEdgeControlsHide()
    }

    private func scheduleEdgeControlsHide() {
        self.edgeControlsHideTask?.cancel()
        self.edgeControlsHideTask = Task { @MainActor in
            // Progress stays on screen while separation works; the idle count starts again after it.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                if self.vocalSeparationService.isWorking { continue }
                self.areEdgeControlsVisible = false
                return
            }
        }
    }

    /// Canvas is shown only for the current non-podcast track when the feature
    /// is enabled, the reader has not switched it off by clicking the artwork, and the video did not
    /// fail to load.
    private var shouldShowCanvas: Bool {
        guard self.playerService.showFullscreenNowPlaying,
              self.canvasService.isCanvasVisible
        else { return false }
        return self.canToggleCanvas
    }

    /// Whether the artwork has something to switch between: the feature is on, a canvas resolved for
    /// this track, and its player did not fail to load.
    private var canToggleCanvas: Bool {
        guard SettingsManager.shared.animatedCanvasEnabled,
              !self.canvasFailed,
              !self.playerService.isCurrentTrackPodcast,
              let track = self.playerService.currentTrack
        else { return false }
        return self.canvasService.currentCanvasVideoId == track.videoId
            && self.canvasService.currentCanvasURL != nil
    }

    private var shouldAnimateCanvas: Bool {
        !AccessibilityMotion.shared.reduceMotion
    }

    /// Restarts the canvas lookup whenever the fullscreen view is presented or the track changes
    /// (`.task(id:)` cancels the previous lookup). The presentation flag is part of the key so the
    /// lookup does not depend on this view being created; the lookup is cache-backed, so re-running it
    /// for an unchanged track costs no network request.
    private var canvasTaskID: String {
        "\(self.playerService.showFullscreenNowPlaying)|\(self.playerService.currentTrack?.videoId ?? "none")"
    }

    @MainActor
    private func loadCanvasWhenReady() async {
        guard self.playerService.showFullscreenNowPlaying else { return }
        guard let videoId = self.playerService.currentTrack?.videoId else { return }
        for _ in 0 ..< 40 {
            guard !Task.isCancelled,
                  self.playerService.showFullscreenNowPlaying,
                  self.playerService.currentTrack?.videoId == videoId
            else { return }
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

}

// MARK: - FullscreenCoverOrigin

/// Where the player bar's thumbnail sits, for the fullscreen player's opening move.
///
/// The bar writes it (`PlayerBar`), the player reads it (`FullscreenNowPlayingView`). A shared box
/// rather than a preference because the player is an overlay over the window's content, not a child of
/// the bar: a preference travels up from the bar and would never reach it. Both frames are read in
/// `.global`, which on macOS is the window's own coordinate space, so the two are comparable.
@MainActor
enum FullscreenCoverOrigin {
    /// The bar's 36pt thumbnail, in window coordinates. `.zero` until the bar has been laid out.
    static var playerBarArtworkFrame: CGRect = .zero

}

// MARK: - FullscreenCoverMotion

/// Whether the fullscreen player's cover is standing in for the player bar's thumbnail.
///
/// The cover is a second view of the same artwork, and it starts and lands exactly on the bar's
/// 36pt thumbnail. With the bar's own thumbnail still drawn, the reader saw two copies through the
/// whole move: one left in the bar and one flying, overlapping and then merging. The bar hides its
/// thumbnail while this is true — from the frame the cover appears to the frame the overlay leaves
/// after landing — so only one artwork is ever on screen.
@MainActor
@Observable
final class FullscreenCoverMotion {
    static let shared = FullscreenCoverMotion()

    /// True while the fullscreen player owns the artwork: the opening move, the presentation and
    /// the return to the bar.
    private(set) var isCoverStandingInForBarThumbnail = false

    func coverTookOverFromBar() {
        self.isCoverStandingInForBarThumbnail = true
    }

    func coverReturnedToBar() {
        self.isCoverStandingInForBarThumbnail = false
    }
}

// MARK: - FullscreenCoverEntrance

/// The opening move's arithmetic: the cover starts at the player bar's thumbnail and lands at the frame
/// it rests in.
///
/// Both frames are in window coordinates, so the two are comparable. A scale and an offset are what the
/// move needs rather than a frame of its own: the cover is laid out at rest from the first frame and only
/// drawn smaller and closer to the bar, which keeps the artwork, its shadow and its canvas from
/// re-laying out while they move.
struct FullscreenCoverEntrance: Equatable {
    /// Corner radius of the bar's 36pt thumbnail.
    ///
    /// The flying cover starts and lands with this radius, so swapping between the bar's thumbnail
    /// and the cover does not change the shape of the artwork.
    static let barThumbnailCornerRadius: CGFloat = 4

    /// The cover's resting frame, in window coordinates.
    var restFrame: CGRect
    /// The bar's thumbnail, in window coordinates.
    var originFrame: CGRect
    /// The scale the resting cover is drawn at — the paused dip. The flying cover lands on what it
    /// replaces, not on the layout frame.
    var restScale: CGFloat = 1

    /// Whether both frames have been measured. Before that the cover is drawn where it rests.
    var isMeasurable: Bool {
        self.originFrame.width > 1 && self.originFrame.height > 1
            && self.restFrame.width > 1 && self.restFrame.height > 1
    }

    /// Scale of the resting card, so at 0 it is exactly the bar's thumbnail and at 1 it is drawn at rest.
    func scale(at progress: CGFloat) -> CGFloat {
        guard self.isMeasurable else { return 1 }
        let drawnRest = self.restFrame.width * self.restScale
        let start = self.originFrame.width / drawnRest
        return start + (1 - start) * progress
    }

    /// How far the card still sits from its resting centre: the gap to the bar's thumbnail, shrinking to
    /// nothing as the move lands.
    func offset(at progress: CGFloat) -> CGSize {
        guard self.isMeasurable else { return .zero }
        let remaining = 1 - progress
        return CGSize(
            width: (self.originFrame.midX - self.restFrame.midX) * remaining,
            height: (self.originFrame.midY - self.restFrame.midY) * remaining
        )
    }

    /// The card's clip corner radius at a progress, in the card's own (unscaled) coordinates.
    ///
    /// The card is clipped and then scaled, so the radius that reaches the screen is this one times
    /// the scales on the card. It is the bar thumbnail's corner at 0 and the resting card's radius
    /// at 1, so the shape changes continuously through the move.
    func cornerRadius(at progress: CGFloat, restRadius: CGFloat) -> CGFloat {
        guard self.isMeasurable else { return restRadius }
        let start = Self.barThumbnailCornerRadius
        let drawn = start + (restRadius * self.restScale - start) * progress
        let scale = self.scale(at: progress) * self.restScale
        return drawn / max(scale, 0.001)
    }
}

// MARK: - FullscreenArtworkSwap

/// A track's artwork as the fullscreen card draws it: the identity the cache keys on and the two
/// URLs it tries. Held for the cover on screen so a track change can leave that cover behind.
struct FullscreenArtworkSnapshot: Equatable {
    let videoId: String
    let url: URL?
    let fallbackURL: URL?
}

/// The arithmetic of the fullscreen artwork swap: one cover slides out while the next slides in,
/// matching the direction of the skip.
struct FullscreenArtworkSwap {
    /// Which way a track change travels: forward puts the old cover out to the left and the new one
    /// in from the right; backward is the reverse, for a skip back.
    enum Direction {
        case forward
        case backward

        /// +1 for forward, -1 for backward: the sign every horizontal travel is multiplied by.
        var sign: CGFloat {
            switch self {
            case .forward: 1
            case .backward: -1
            }
        }
    }

    /// How far each cover travels, as a fraction of the card's side. One full card width: the old
    /// cover's edge leaves the card exactly as the new cover's edge enters it.
    static let travelFraction: CGFloat = 1

    /// Travel of the outgoing cover at `progress`: it rests at 0 and has left the card at 1.
    static func outgoingOffset(
        progress: CGFloat,
        side: CGFloat,
        direction: Direction = .forward
    ) -> CGFloat {
        -direction.sign * Self.clamped(progress) * side * Self.travelFraction
    }

    /// Travel of the incoming cover at `progress`: it waits off the card at 0 and rests at 1.
    static func incomingOffset(
        progress: CGFloat,
        side: CGFloat,
        direction: Direction = .forward
    ) -> CGFloat {
        direction.sign * (1 - Self.clamped(progress)) * side * Self.travelFraction
    }

    private static func clamped(_ progress: CGFloat) -> CGFloat {
        min(max(progress, 0), 1)
    }
}

// MARK: - FullscreenStageLayout

/// The fullscreen player's two columns on the stage.
///
/// The artwork and the lyrics are separated by the same gap the artwork keeps from the window's left
/// edge, and the lyrics keep the same gap on their right: the pair is centred and all three spaces
/// are equal and scale with the stage. The gap is whatever the fixed lyric measure leaves over, split
/// three ways; on a narrow stage the lyric column shrinks so the gap keeps scaling with the width.
struct FullscreenStageLayout {
    /// Widest the lyrics column is allowed to get. A 36pt line needs a measure, not the whole of a
    /// wide window; past this the sheet would put a handful of words on a very long line.
    static let maxLyricsWidth: CGFloat = 720
    /// Smallest gap, and the share of the stage the gap takes when the lyrics are not capped.
    static let minGap: CGFloat = 24
    static let gapFraction: CGFloat = 0.045

    let stageWidth: CGFloat
    let artworkWidth: CGFloat

    private var minimumGap: CGFloat { max(Self.minGap, self.stageWidth * Self.gapFraction) }

    var lyricsWidth: CGFloat {
        min(Self.maxLyricsWidth, max(1, self.stageWidth - self.artworkWidth - self.minimumGap * 3))
    }

    var columnGap: CGFloat {
        max(self.minimumGap, (self.stageWidth - self.artworkWidth - self.lyricsWidth) / 3)
    }
}

// MARK: - FullscreenArtworkGeometry

/// How wide and tall the fullscreen player's artwork card ends up, given the column it lives in.
///
/// The card is given whatever height the column has left once the progress scrubber, the track meta
/// and the transport row's slot under it have theirs. The transport buttons only draw on hover, but
/// their slot is reserved so they never overlap the title.
struct FullscreenArtworkGeometry {
    /// Width the column gives the artwork. The view passes the artwork's own width here, so this
    /// caps the side only when the art would be wider than the column it was given.
    var columnWidth: CGFloat
    /// Height the column is given: the window's, minus the room the player's own chrome takes above and
    /// below it (see the stage arithmetic in `body`).
    var stageHeight: CGFloat

    /// Height of the progress scrubber between artwork and meta: the time labels above the bar plus
    /// the bar's own touch height.
    static let scrubberHeight: CGFloat = 40
    /// Height of the meta under the scrubber: a title that can wrap to two lines at 22pt, the artist
    /// line under it, and the spacing between them.
    static let metaHeight: CGFloat = 76
    /// Height of the transport row's slot, including the gap between the row and the artist line above
    /// it. The buttons only draw on hover, but the slot is always there: revealing them must not land
    /// them on top of the title.
    static let transportHeight: CGFloat = 64
    /// The artwork's own padding and the spacing the column puts around its contents.
    static let undrawnInsets: CGFloat = 36

    /// What the column needs besides the artwork — the scrubber, the meta, the transport slot and
    /// the insets — so the art can be given the rest.
    static var reservedHeight: CGFloat {
        self.scrubberHeight + self.metaHeight + self.transportHeight + self.undrawnInsets
    }

    /// Largest square the artwork card can take. Also the card's decode target: on a Retina display the
    /// card draws at up to 760px, so leaving the default 320 (a 640px cap) made the still — the largest
    /// artwork surface in the app — render slightly upscaled from its own downloaded data.
    static let maxSide: CGFloat = 380
    /// The smallest the art is allowed to get. A very short window is the only way here, and the column
    /// would rather overflow its stage than shrink the art further.
    static let minSide: CGFloat = 200

    /// Side of the square the artwork card gets: what is left of the stage once the scrubber and the
    /// meta have theirs, capped by the column's width and by ``maxSide``, and floored at
    /// ``minSide``.
    var side: CGFloat {
        let leftover = self.stageHeight - Self.reservedHeight
        return min(
            self.columnWidth,
            Self.maxSide,
            max(Self.minSide, leftover)
        )
    }
}

@available(macOS 26.0, *)
private struct FullscreenSyncedLyricsView: View {
    let lyrics: SyncedLyrics
    let currentTimeMs: Int
    let isPlaying: Bool
    /// Whether something is drawn over this sheet. For this sheet that is the player **not** being
    /// presented: the overlay is mounted for the whole session and merely faded out between
    /// presentations, so its timelines keep running behind an invisible cover — a line being sung
    /// for nobody. A covered sheet draws no frames and keeps its clock from the playback samples.
    var isCovered: Bool = false
    let onSeek: (Int) -> Void

    var body: some View {
        // The player's sheet *is* the panel's sheet — one clock, one scroll and its four-second
        // resume, one set of line-change rules — drawn in white over artwork at twice the size, with
        // the rows receding out of focus (`LyricsSheetPalette.fullscreen`). The player used to carry
        // a second copy of the whole controller that differed only in these numbers.
        SyncedLyricsDisplayView(
            lyrics: self.lyrics,
            currentTimeMs: self.currentTimeMs,
            isPlaying: self.isPlaying,
            // The full glow; the panel carries a little less of it.
            emphasis: 1,
            isCovered: self.isCovered,
            palette: .fullscreen,
            onSeek: self.onSeek
        )
    }
}

// MARK: - FullscreenArtworkSwapModel

/// The state of the two-cover artwork slide: which slide is in flight, which way it travels, and
/// the previous cover it draws leaving.
///
/// The move itself is animated by Core Animation (see ``FullscreenArtworkSlide``); nothing here is
/// read on every frame, only when a slide starts or ends.
@MainActor
@Observable
final class FullscreenArtworkSwapModel {
    /// Bumped for every slide and every reset, so the cover layers can tell a new slide from the one
    /// they are already showing.
    var token = 0
    /// Which way the covers travel: with the skip, or against it for a skip back.
    var direction: FullscreenArtworkSwap.Direction = .forward
    /// The previous cover's image, drawn sliding out while the new one arrives.
    var outgoingImage: NSImage?
    /// Whether the slide is still running. The lyric sheet waits for it to land before it swaps in
    /// the new track's rows: building a sheet is a burst of main-thread work (row layouts, text
    /// rasters, karaoke layers), and doing that mid-slide dropped the artwork's frames.
    var isRunning = false
}

/// The lyric sheet as a track change moves through it: the sheet on screen (which can be the
/// previous track's, held while the next one loads) and the sheet waiting for the artwork slide to
/// land. Separate from the view's stored state so writing the pending sheet does not dirty the whole
/// player body.
@MainActor
@Observable
final class FullscreenLyricsSheetModel {
    /// The synced sheet the lyrics panel draws. It stays on the previous track's sheet while the next
    /// track's lyrics load, so a skip does not flash the loading skeleton between two songs.
    var displayed: SyncedLyrics?
    /// The next track's sheet, waiting for the artwork slide to land before it replaces the sheet
    /// on screen.
    var pending: SyncedLyrics?
}

/// The two covers of a track change, drawn by Core Animation on two layers that travel between
/// the artwork card and the stage's edges.
///
/// A SwiftUI animation ticks the whole hosting view's display list on every frame — the lyric sheet
/// rows included — which made a skip stutter while the sheet was on screen. Core Animation moves
/// the two cover layers on the render server, so the slide costs the main thread nothing per frame
/// and the sheet simply stays where it is. The covers are clipped only at the lyrics column's left
/// edge and at the stage's left edge: a cover that enters from or leaves to the right slips behind
/// the lyrics column and is never drawn in the stage to the right of it. Each cover carries the
/// card's drop shadow, and it grows or shrinks with the playing state's spring while it travels, so
/// it lands on the card at the size the card is drawn at.
private struct FullscreenArtworkSlide: NSViewRepresentable {
    /// Changes for every slide and every reset (see ``FullscreenArtworkSwapModel/token``).
    let token: Int
    let outgoingImage: NSImage?
    let incomingImage: NSImage?
    let direction: FullscreenArtworkSwap.Direction
    /// The artwork card's resting frame, in the stage's top-leading coordinates.
    let cardFrame: CGRect
    /// The scale the card rests at: the playing size is 1, the paused dip is smaller.
    let cardScale: CGFloat
    /// The right edge of the slide's clip window — the lyrics column's left edge, in stage points.
    let clipMaxX: CGFloat
    /// How wide the soft fade is just inside the clip window's right edge: the gap between the
    /// artwork card and the lyrics column, so the fade never touches the card itself.
    let clipFadeWidth: CGFloat
    /// The corner radius the covers draw at, in stage points.
    let cornerRadius: CGFloat
    /// Opacity of the card's drop shadow, which each cover carries while it travels.
    let shadowOpacity: Double
    let reduceMotion: Bool
    let onFinished: (Int) -> Void

    func makeNSView(context: Context) -> FullscreenArtworkSlideView {
        let view = FullscreenArtworkSlideView()
        view.onFinished = self.onFinished
        return view
    }

    func updateNSView(_ view: FullscreenArtworkSlideView, context: Context) {
        view.onFinished = self.onFinished
        view.update(
            token: self.token,
            outgoingImage: self.outgoingImage,
            incomingImage: self.incomingImage,
            direction: self.direction,
            cardFrame: self.cardFrame,
            cardScale: self.cardScale,
            clipMaxX: self.clipMaxX,
            clipFadeWidth: self.clipFadeWidth,
            cornerRadius: self.cornerRadius,
            shadowOpacity: self.shadowOpacity,
            reduceMotion: self.reduceMotion
        )
    }
}

/// One cover of the slide: an unclipped container that casts the drop shadow, holding the clipped
/// rounded image layer. The container is what moves and scales.
@MainActor
private final class FullscreenSlideCover {
    let container = CALayer()
    let image = CALayer()

    init() {
        self.container.shadowColor = NSColor.black.cgColor
        self.container.shadowOffset = CGSize(width: 0, height: -10)
        self.container.shadowRadius = 24
        self.container.shadowOpacity = 0
        self.container.isHidden = true
        self.container.actions = Self.staticActions
        self.image.contentsGravity = .resizeAspectFill
        self.image.masksToBounds = true
        self.image.cornerCurve = .continuous
        self.image.actions = Self.staticActions
        self.container.addSublayer(self.image)
    }

    private static let staticActions: [String: CAAction] = [
        "contents": NSNull(),
        "hidden": NSNull(),
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "cornerRadius": NSNull(),
        "shadowPath": NSNull(),
        "shadowOpacity": NSNull(),
        "transform": NSNull()
    ]

    /// Places the cover, unscaled, at `center` in the clip layer's coordinates. The size is the
    /// card's resting size; `scale` and the travel are applied through the transform.
    func place(center: CGPoint, side: CGFloat, cornerRadius: CGFloat, scale: CGFloat, contents: CGImage, contentsScale: CGFloat) {
        self.container.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        self.container.position = center
        self.container.transform = CATransform3DMakeScale(scale, scale, 1)
        self.image.bounds = self.container.bounds
        self.image.position = CGPoint(x: side / 2, y: side / 2)
        self.image.cornerRadius = cornerRadius
        self.image.contentsScale = contentsScale
        self.image.contents = contents
    }

    /// Updates the shadow path to the rounded card silhouette the shadow is cast from.
    func updateShadowPath(side: CGFloat, cornerRadius: CGFloat) {
        self.container.shadowPath = CGPath(
            roundedRect: CGRect(x: 0, y: 0, width: side, height: side),
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
    }

    func hide() {
        self.container.removeAnimation(forKey: FullscreenArtworkSlideView.travelKey)
        self.container.removeAnimation(forKey: FullscreenArtworkSlideView.scaleKey)
        self.container.isHidden = true
        self.container.transform = CATransform3DIdentity
        self.container.shadowOpacity = 0
        self.image.contents = nil
    }
}

/// The layer host of ``FullscreenArtworkSlide``: a clip window ending at the lyrics column, holding
/// the outgoing and incoming covers. Each cover travels with a `position.x` animation and, when the
/// playing state changes, grows or shrinks with a spring on `transform.scale`.
@MainActor
final class FullscreenArtworkSlideView: NSView {
    /// One slide's duration. Long and softly eased: the covers cross the stage, so the move reads
    /// as a wide glide rather than a quick nudge.
    static let duration: CFTimeInterval = 0.55
    /// A smooth ease in and out — slow at both ends, with the fastest part in the middle.
    static let timing = CAMediaTimingFunction(controlPoints: 0.32, 0.0, 0.18, 1.0)
    /// The playing-state spring the card itself uses (response 0.35 s, damping fraction 0.7).
    private static let scaleStiffness: CGFloat = 322.2
    private static let scaleDamping: CGFloat = 25.1
    /// How much the covers change size while they travel: the old cover shrinks to this share of
    /// its size by the time it leaves, the new one starts at this share and grows as it arrives.
    private static let travelScaleFactor: CGFloat = 0.85

    static let travelKey = "travel"
    static let scaleKey = "scale"

    private let clipLayer = CALayer()
    /// Softens the clip window's right edge: opaque up to the gap before the lyrics column, then
    /// fading out, so a cover slips behind the lyrics instead of ending at a hard vertical line.
    private let fadeMask = CAGradientLayer()
    private let outgoingCover = FullscreenSlideCover()
    private let incomingCover = FullscreenSlideCover()
    /// The token last seen, so an unrelated update does not restart or hide a running slide.
    private var shownToken = 0
    private var runningToken: Int?
    /// The scale target the last update asked for, so a change is seen once.
    private var displayedScale: CGFloat = 1
    /// The card's scale spring, tracked so the slide can read the scale the card is drawn at when
    /// a cover has to start there. It mirrors the SwiftUI spring on the card (stiffness 322.2,
    /// damping 25.1, zero initial velocity, mass 1).
    private var scaleTarget: CGFloat = 1
    private var scaleStart: CGFloat = 1
    private var scaleStartTime: CFTimeInterval = 0
    var onFinished: ((Int) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
        self.clipLayer.masksToBounds = true
        self.clipLayer.backgroundColor = NSColor.clear.cgColor
        self.clipLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "hidden": NSNull()
        ]
        self.fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        self.fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        self.fadeMask.colors = [
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.clear.cgColor
        ]
        self.fadeMask.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "locations": NSNull()
        ]
        self.clipLayer.mask = self.fadeMask
        self.layer?.addSublayer(self.clipLayer)
        self.clipLayer.addSublayer(self.outgoingCover.container)
        self.clipLayer.addSublayer(self.incomingCover.container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("FullscreenArtworkSlideView is created in code only") }

    func update(
        token: Int,
        outgoingImage: NSImage?,
        incomingImage: NSImage?,
        direction: FullscreenArtworkSwap.Direction,
        cardFrame: CGRect,
        cardScale: CGFloat,
        clipMaxX: CGFloat,
        clipFadeWidth: CGFloat,
        cornerRadius: CGFloat,
        shadowOpacity: Double,
        reduceMotion: Bool
    ) {
        let now = CACurrentMediaTime()
        let previousScale = self.displayedScale
        if cardScale != self.scaleTarget {
            // The card starts a new spring now; remember where it starts from, so a slide that
            // begins while the card is still on its way starts at the scale the card shows now.
            self.scaleStart = self.currentCardScale(at: now)
            self.scaleStartTime = now
            self.scaleTarget = cardScale
        }
        self.displayedScale = cardScale
        if token != self.shownToken {
            self.shownToken = token
            // Whatever slide this replaces is dropped at once.
            self.hideCovers()
            guard token > 0, !reduceMotion,
                  let outgoingImage, let incomingImage,
                  let outgoing = outgoingImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let incoming = incomingImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
            else { return }
            self.runSlide(
                token: token,
                outgoing: outgoing,
                incoming: incoming,
                direction: direction,
                cardFrame: cardFrame,
                startScale: self.currentCardScale(at: now),
                targetScale: cardScale,
                clipMaxX: clipMaxX,
                clipFadeWidth: clipFadeWidth,
                cornerRadius: cornerRadius,
                shadowOpacity: shadowOpacity
            )
        } else if self.runningToken != nil {
            // The playing state changed while the covers travel: grow or shrink them with the
            // card's own spring so they land at the size the card is drawn at.
            if cardScale != previousScale {
                self.animateScale(to: cardScale)
            }
        } else if outgoingImage == nil {
            // The parent ended the slide (the covers have landed and the resting card is back in
            // the same commit): hide the covers so neither stays drawn over the card.
            self.hideCovers()
        }
    }

    /// Places both covers at the card and starts them: the old cover leaves to the side it came
    /// from at the lyrics column (or the stage's left edge), the new one enters from the opposite
    /// side and lands on the card.
    private func runSlide(
        token: Int,
        outgoing: CGImage,
        incoming: CGImage,
        direction: FullscreenArtworkSwap.Direction,
        cardFrame: CGRect,
        startScale: CGFloat,
        targetScale: CGFloat,
        clipMaxX: CGFloat,
        clipFadeWidth: CGFloat,
        cornerRadius: CGFloat,
        shadowOpacity: Double
    ) {
        let stage = self.bounds
        let side = cardFrame.width
        let clipWidth = min(max(clipMaxX, 1), stage.width)
        guard stage.width > 1, side > 1, clipWidth > 1 else { return }

        let scale = self.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        // Top-leading (SwiftUI) coordinates to the layer's bottom-left origin.
        let cardCenter = CGPoint(
            x: cardFrame.midX,
            y: stage.height - cardFrame.midY
        )
        // The clip window covers the stage left of the lyrics column, at full height.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.clipLayer.frame = CGRect(x: 0, y: 0, width: clipWidth, height: stage.height)
        self.clipLayer.contentsScale = scale
        self.fadeMask.frame = self.clipLayer.bounds
        self.fadeMask.contentsScale = scale
        // Opaque up to the gap before the lyrics column, then clear at the clip edge.
        let fadeWidth = min(max(clipFadeWidth, 1), clipWidth)
        let opaqueEnd = max(0, 1 - fadeWidth / clipWidth)
        self.fadeMask.locations = [0, NSNumber(value: Double(opaqueEnd)), 1]
        let leftHide = CGPoint(x: -side / 2, y: cardCenter.y)
        let rightHide = CGPoint(x: clipWidth + side / 2, y: cardCenter.y)
        let forward = direction == .forward
        let outgoingEnd = forward ? leftHide : rightHide
        let incomingStart = forward ? rightHide : leftHide

        for cover in [self.outgoingCover, self.incomingCover] {
            cover.updateShadowPath(side: side, cornerRadius: cornerRadius)
            cover.container.shadowOpacity = Float(shadowOpacity)
            cover.container.isHidden = false
        }
        // The old cover leaves at the size it has now and shrinks on the way out; the new one starts
        // smaller and grows to the card's size as it arrives. The model values are where each cover
        // rests when the slide is done.
        let leaveScale = startScale * Self.travelScaleFactor
        let emergeScale = targetScale * Self.travelScaleFactor
        self.outgoingCover.place(center: cardCenter, side: side, cornerRadius: cornerRadius, scale: targetScale, contents: outgoing, contentsScale: scale)
        self.incomingCover.place(center: cardCenter, side: side, cornerRadius: cornerRadius, scale: targetScale, contents: incoming, contentsScale: scale)
        self.outgoingCover.container.transform = CATransform3DMakeScale(leaveScale, leaveScale, 1)
        self.outgoingCover.container.position = outgoingEnd
        self.incomingCover.container.position = cardCenter
        CATransaction.commit()

        // One transaction for every animation of the slide, so its completion fires when the
        // covers have landed.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                self?.finishSlide(token: token)
            }
        }
        self.addTravel(to: self.outgoingCover, from: cardCenter.x, to: outgoingEnd.x)
        self.addTravel(to: self.incomingCover, from: incomingStart.x, to: cardCenter.x)
        self.addGrow(to: self.outgoingCover, from: startScale, to: leaveScale)
        self.addGrow(to: self.incomingCover, from: emergeScale, to: targetScale)
        self.runningToken = token
        CATransaction.commit()
    }

    private func addTravel(to cover: FullscreenSlideCover, from: CGFloat, to: CGFloat) {
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = Self.duration
        animation.timingFunction = Self.timing
        animation.isRemovedOnCompletion = false
        cover.container.add(animation, forKey: Self.travelKey)
    }

    /// The scale the card is drawn at at `now`, read from the tracked spring. The closed form is
    /// the underdamped spring with zero initial velocity, so a slide that starts in the middle of a
    /// grow begins exactly where the card is.
    private func currentCardScale(at now: CFTimeInterval) -> CGFloat {
        let from = self.scaleStart
        let to = self.scaleTarget
        guard from != to else { return to }
        let elapsed = now - self.scaleStartTime
        guard elapsed > 0, elapsed < 1 else { return elapsed > 0 ? to : from }
        let omega = sqrt(Self.scaleStiffness)
        let fraction = Self.scaleDamping / (2 * omega)
        guard fraction < 1 else { return to }
        let omegaDamped = omega * sqrt(1 - fraction * fraction)
        let decay = exp(-fraction * omega * elapsed)
        let wave = cos(omegaDamped * elapsed) + fraction / sqrt(1 - fraction * fraction) * sin(omegaDamped * elapsed)
        return to + (from - to) * decay * wave
    }

    /// A size change that follows the travel: same duration and easing, so the cover grows or
    /// shrinks at the pace it moves.
    private func addGrow(to cover: FullscreenSlideCover, from: CGFloat, to: CGFloat) {
        guard from != to else { return }
        let animation = CABasicAnimation(keyPath: "transform.scale")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = Self.duration
        animation.timingFunction = Self.timing
        animation.isRemovedOnCompletion = false
        cover.container.add(animation, forKey: Self.scaleKey)
    }

    private func addScale(to cover: FullscreenSlideCover, from: CGFloat, to: CGFloat) {
        guard from != to else { return }
        let animation = CASpringAnimation(keyPath: "transform.scale")
        animation.mass = 1
        animation.stiffness = Self.scaleStiffness
        animation.damping = Self.scaleDamping
        animation.initialVelocity = 0
        animation.fromValue = from
        animation.toValue = to
        animation.duration = animation.settlingDuration
        animation.isRemovedOnCompletion = false
        cover.container.add(animation, forKey: Self.scaleKey)
    }

    /// Re-targets the running covers' scale when the playing state changes mid-slide.
    private func animateScale(to target: CGFloat) {
        // The old cover still ends smaller than the card, the new one at the card's size.
        let targets: [(cover: FullscreenSlideCover, scale: CGFloat)] = [
            (self.outgoingCover, target * Self.travelScaleFactor),
            (self.incomingCover, target)
        ]
        for entry in targets where !entry.cover.container.isHidden {
            let shown = entry.cover.container.presentation()?.transform.m11 ?? entry.cover.container.transform.m11
            self.addScale(to: entry.cover, from: shown, to: entry.scale)
            entry.cover.container.transform = CATransform3DMakeScale(entry.scale, entry.scale, 1)
        }
    }

    /// Hides both covers at once, with no implicit animation. The landing cover stays up until the
    /// parent shows the resting card in the same commit, so the card never flickers empty.
    private func hideCovers() {
        for cover in [self.outgoingCover, self.incomingCover] {
            cover.hide()
        }
        self.runningToken = nil
    }

    /// The covers have landed: tell the parent, which drops the slide and brings the resting card
    /// back in its next commit. The covers stay drawn here until that commit reaches `update`.
    private func finishSlide(token: Int) {
        guard self.runningToken == token else { return }
        self.runningToken = nil
        self.onFinished?(token)
    }
}
