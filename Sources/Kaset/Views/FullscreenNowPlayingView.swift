import AppKit
import SwiftUI

/// In-window fullscreen now-playing experience with artwork, synced lyrics, and transport controls.
@available(macOS 26.0, *)
struct FullscreenNowPlayingView: View {
    @Environment(PlayerService.self) private var playerService
    @Environment(SyncedLyricsService.self) private var syncedLyricsService
    @Environment(CanvasService.self) private var canvasService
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

    /// How far a new track's artwork travels in from the side it was skipped from, in points.
    private static let trackArrivalDistance: CGFloat = 26

    /// Widest the lyrics column is allowed to get. A 36pt line needs a measure, not the whole of a
    /// wide window; past this the sheet would put a handful of words on a very long line.
    private static let maxLyricsWidth: CGFloat = 720

    @State private var lastLoadedIdentity: String?
    @State private var lastLoadedSignature: String?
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
    /// How far the incoming artwork is currently nudged off its resting place: positive for a skip
    /// forward, negative for a skip back, zero when nothing is arriving.
    @State private var trackArrivalOffset: CGFloat = 0
    /// Queue row the last track change animated from, so a change can tell which way it went.
    /// `nil` while the queue has no highlight (YouTube autoplay, standalone episodes).
    @State private var lastTrackQueueIndex: Int?
    /// Whether the pointer is inside the left column, so the transport buttons fade in.
    @State private var isLeftColumnHovered = false
    /// Which seek is the latest, so one that lands late cannot unlock a drag that began after it.
    @State private var seekGeneration = 0

    private var hasLyricsForCurrentTrack: Bool {
        guard let videoId = self.playerService.currentTrack?.videoId else { return false }
        return self.syncedLyricsService.currentLyricsVideoId == videoId
    }

    var body: some View {
        GeometryReader { proxy in
            let stageWidth = proxy.size.width
            let stageHeight = min(max(300, proxy.size.height - 96), 900)
            // The artwork is sized first and the lyrics column begins where it ends, with the pair
            // centred. Splitting the stage into fractions instead gave the lyrics a share of the
            // *window* while the art sat centred in a share of its own: the dead room in between was
            // whatever the two shares left over, and the lyrics were pushed to the right edge.
            let artworkWidth = FullscreenArtworkGeometry(columnWidth: .infinity, stageHeight: stageHeight).side
            let columnGap = max(24, min(56, stageWidth * 0.028))
            let lyricsWidth = min(Self.maxLyricsWidth, max(1, stageWidth - artworkWidth - columnGap))

            ZStack {
                self.backgroundLayer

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
        .ignoresSafeArea()
        .overlay(alignment: .top) {
            HStack {
                Spacer(minLength: 0)
                self.fullscreenCloseButton
            }
            .padding(.top, 12)
            .padding(.trailing, 20)
            .zIndex(10_000)
        }
        .onExitCommand {
            self.closeFullscreenNowPlaying(route: .escape)
        }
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
            guard self.playerService.showFullscreenNowPlaying else { return }
            self.startLyricsLoad(for: newVideoId)
            self.animateTrackArrival()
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
            self.endPresentation()
        }
    }

    private var backgroundLayer: some View {
        ZStack {
            if let thumbnailURL = self.playerService.currentTrack?.thumbnailURL?.highQualityThumbnailURL {
                CachedAsyncImage(
                    url: thumbnailURL,
                    fallbackURL: self.playerService.currentTrack?.thumbnailURL,
                    identity: self.playerService.currentTrack?.videoId,
                    // Same decode target as the artwork card: the two views share one fetch per URL, so
                    // matching targets keeps that shared decode at the size the card needs.
                    targetSize: CGSize(
                        width: FullscreenArtworkGeometry.maxSide,
                        height: FullscreenArtworkGeometry.maxSide
                    )
                ) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: { Rectangle().fill(.black) }
                .blur(radius: 68).scaleEffect(1.18)
                .saturation(1.25)
                .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            } else {
                LinearGradient(colors: [.black, .gray.opacity(0.6), .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            // Apple Music lets the cover's colour carry the backdrop: only enough darkening here to
            // keep white text readable where the art is pale.
            Rectangle().fill(.black.opacity(0.14))
            Rectangle().fill(LinearGradient(colors: [.black.opacity(0.10), .clear, .black.opacity(0.14)], startPoint: .top, endPoint: .bottom))
        }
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
                self.artworkCard
                    .frame(minWidth: mediaWidth, idealWidth: mediaWidth, maxWidth: mediaWidth, maxHeight: mediaWidth)

                self.progressScrubber
                    .frame(width: mediaWidth)
                    .padding(.top, 2)

                self.trackMeta
                    .frame(width: mediaWidth)
            }
            .offset(x: self.trackArrivalOffset)
            .opacity(self.trackArrivalOpacity)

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

    /// The arriving artwork's opacity: it fades up as it travels back to its resting place, so a
    /// skip reads as one motion rather than a jump.
    private var trackArrivalOpacity: Double {
        let travelled = min(abs(self.trackArrivalOffset) / Self.trackArrivalDistance, 1)
        return 1 - 0.55 * travelled
    }

    /// Falls the artwork back to full size and full presence from the side a skip came from, and
    /// does nothing at all when the track changed for another reason (the first song of a session,
    /// YouTube autoplay, a station) or when Reduce Motion is on.
    @MainActor
    private func animateTrackArrival() {
        let queueIndex = self.playerService.queueHighlightIndex
        defer { self.lastTrackQueueIndex = queueIndex }

        guard self.playerService.showFullscreenNowPlaying,
              !self.reduceMotion,
              let queueIndex,
              let previousIndex = self.lastTrackQueueIndex,
              queueIndex != previousIndex
        else {
            self.trackArrivalOffset = 0
            return
        }

        // The nudge has to be on screen for a frame before it can be animated away from, so the
        // fall back to rest happens in the next update.
        self.trackArrivalOffset = queueIndex > previousIndex ? Self.trackArrivalDistance : -Self.trackArrivalDistance
        Task { @MainActor in
            withAnimation(AppAnimation.smooth) { self.trackArrivalOffset = 0 }
        }
    }

    private var fullscreenCloseButton: some View {
        Button { self.closeFullscreenNowPlaying(route: .closeButton) } label: {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white.opacity(0.95))
                .padding(10).background(.black.opacity(0.36), in: Circle())
        }
        .buttonStyle(.plain)
        // Deliberately no `.keyboardShortcut(.cancelAction)` here. It reads like a free second route for
        // `Escape`, but it registers the button with AppKit's key-equivalent machinery, and the button's
        // action removes the view that key-equivalent registration belongs to — mutating the window's
        // chrome and its command table from inside the dispatch of the key that just ran. `Escape`
        // already has two routes that do not do that: `.onExitCommand` above, which is the responder
        // chain's own cancel action, and the monitor below.
        .accessibilityLabel(String(localized: "Exit Fullscreen Now Playing"))
    }

    private var artworkCard: some View {
        ZStack {
            // The clear square the card *is*. Both artwork layers are sized to it and the card's
            // own clip crops them, so art that is not 1:1 — a video thumbnail, a 4:3 upload —
            // covers the square proportionally instead of letterboxing inside it. The artwork sits
            // in an `overlay` so the oversized `aspectRatio(contentMode: .fill)` layer cannot
            // stretch the square itself.
            Rectangle()
                .fill(.clear)
                .overlay { self.artworkStill }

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
        .aspectRatio(1, contentMode: .fit)
        // Invisible switch: a click anywhere on the artwork flips between the still cover and the
        // animated canvas.
        .overlay { self.canvasSwitch }
        .clipShape(RoundedRectangle(cornerRadius: Layout.artworkCornerRadius, style: .continuous))
        .shadow(color: .black.opacity(0.5), radius: 24, y: 10)
        .scaleEffect(self.artworkScale)
        .animation(self.reduceMotion ? nil : AppAnimation.spring, value: self.artworkScale)
    }

    /// The invisible switch over the artwork card: a click flips between the still cover and the
    /// animated canvas, the same choice the sidebar's artwork makes. Nothing is drawn, and it exists
    /// only when there is a canvas to switch to, so a click on the art never does nothing.
    @ViewBuilder
    private var canvasSwitch: some View {
        if self.canToggleCanvas {
            Button {
                HapticService.toggle()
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

    /// The YouTube Music still album art: always the base layer, always filling the square card.
    private var artworkStill: some View {
        CachedAsyncImage(
            url: self.playerService.currentTrack?.thumbnailURL?.highQualityThumbnailURL,
            fallbackURL: self.playerService.currentTrack?.thumbnailURL,
            identity: self.playerService.currentTrack?.videoId,
            targetSize: CGSize(
                width: FullscreenArtworkGeometry.maxSide,
                height: FullscreenArtworkGeometry.maxSide
            )
        ) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            ZStack {
                RoundedRectangle(cornerRadius: Layout.artworkCornerRadius, style: .continuous).fill(.white.opacity(0.08))
                CassetteIcon(size: 76).foregroundStyle(.white.opacity(0.7))
            }
        }
    }

    /// Full size while the song plays, a little smaller while it is paused — the way Apple Music
    /// settles the artwork down when playback stops. Reduce Motion keeps the full size: the shrink
    /// is decoration, nothing reads from it.
    private var artworkScale: CGFloat {
        (self.reduceMotion || self.playerService.isPlaying) ? 1 : Layout.pausedArtworkScale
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
            ) { HapticService.toggle(); self.playerService.toggleShuffle() }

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
            ) { HapticService.toggle(); self.playerService.cycleRepeatMode() }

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
            Group {
                // Scoped so a lyrics swap in the same update is not animated
                // along with the caption.
                if self.syncedLyricsService.searchingForBetterLyrics {
                    ShimmerLine(text: String(localized: "Still searching for lyrics"), onDark: true)
                        .padding(.horizontal, 8)
                        .transition(.lyricsSearchingCaption)
                }
            }
            .animation(.smooth(duration: 0.4), value: self.syncedLyricsService.searchingForBetterLyrics)
            Group {
                if self.playerService.currentTrack == nil {
                    self.emptyLyricsState(icon: "play.circle", title: String(localized: "No Song Playing"), message: String(localized: "Play a song to view synced lyrics."))
                } else if !self.hasLyricsForCurrentTrack || self.syncedLyricsService.isLoading || self.isLoadingFallback {
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.regular).tint(.white)
                        Text(String(localized: "Loading lyrics...")).font(.subheadline).foregroundStyle(.white)
                        if let provider = self.syncedLyricsService.loadingProvider {
                            Text(String(localized: "Searching \(provider)"))
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    switch self.syncedLyricsService.currentLyrics {
                    case let .synced(synced):
                        // The clock stream stops at the sheet (`LyricsClockReader`). This overlay is
                        // mounted for the whole session — a blurred backdrop, the artwork card, the
                        // transport controls, this sheet — and it used to mirror the playback
                        // position into its own state, which rebuilt all of that ten times a second
                        // to hand the sheet a number only the sheet uses.
                        LyricsClockReader { currentTimeMs, isPlaying, isFullscreenPresented in
                            FullscreenSyncedLyricsView(
                                lyrics: synced,
                                currentTimeMs: currentTimeMs,
                                isPlaying: isPlaying,
                                // This sheet is covered by *not* being presented: the overlay is
                                // faded out rather than unmounted between presentations.
                                isCovered: !isFullscreenPresented,
                                onSeek: { timeMs in Task { await self.playerService.seek(to: Double(timeMs) / 1000.0) } }
                            )
                        }
                        .background(.clear).mask(self.lyricsFadeMask)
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
                    case .unavailable:
                        self.emptyLyricsState(icon: "quote.bubble", title: String(localized: "No Lyrics Available"), message: self.syncedLyricsService.errorMessage ?? String(localized: "Try another song to see synced lyrics here."))
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var lyricsFadeMask: some View { LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08), .init(color: .black, location: 0.92), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom) }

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
        self.removeKeyMonitor()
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

    /// Starts (or restarts) the lyric lookup for a track, cancelling any lookup still waiting for the
    /// previous track's metadata so a stale result can never land in the panel.
    @MainActor
    private func startLyricsLoad(for videoId: String?, forceRefresh: Bool = false) {
        guard let videoId else {
            self.loadTask?.cancel()
            self.loadTask = nil
            return
        }
        // A new song, a refined metadata signature, or an explicit refresh all warrant a rerun; the
        // song that is already singing its lyrics does not — including when the page switches between
        // the song and its video, which changes the title and duration but not the song (see
        // `LyricsLoadDecision`). Deciding that *before* cancelling matters: these callers are
        // `onChange`s that fire while a search is still in flight (playback starting, the title
        // settling), and cancelling one of those left the track with no search at all until a refresh.
        let identity = self.playerService.lyricsEntryId(for: videoId)
        guard LyricsLoadDecision.shouldSearch(
            videoId: identity,
            lastSearchedVideoId: self.lastLoadedIdentity,
            signature: self.lyricsSignature(for: videoId),
            lastSearchedSignature: self.lastLoadedSignature,
            hasDisplayedLyrics: self.hasDisplayedLyrics(for: identity),
            isSearching: self.syncedLyricsService.isLoading && self.lastLoadedIdentity == identity,
            forceRefresh: forceRefresh
        ) else { return }

        self.loadTask?.cancel()
        self.loadTask = Task { await self.loadLyricsWhenReady(for: videoId, forceRefresh: forceRefresh) }
    }

    /// Re-runs a search that already ran for this track when the metadata it used has
    /// since been refined — the failure mode where the pane searched before the WebView
    /// reported the new song and then stayed on "No Lyrics Available". A result already
    /// on screen is never re-searched on a metadata tweak.
    @MainActor
    private func retryLyricsLoadIfMetadataImproved() {
        guard let videoId = self.playerService.currentTrack?.videoId,
              self.playerService.hasObservedWebMetadata(for: videoId)
        else { return }
        let identity = self.playerService.lyricsEntryId(for: videoId)
        guard self.lyricsSignature(for: videoId) != self.lastLoadedSignature,
              !self.hasDisplayedLyrics(for: identity)
        else { return }
        self.startLyricsLoad(for: videoId, forceRefresh: self.lastLoadedIdentity == identity)
    }

    /// Whether a found sheet for the queue entry is on screen — whichever page of it is playing.
    private func hasDisplayedLyrics(for identity: String) -> Bool {
        guard let loadedVideoId = self.syncedLyricsService.currentLyricsVideoId else { return false }
        return self.playerService.lyricsEntryId(for: loadedVideoId) == identity
            && self.syncedLyricsService.currentLyrics.isAvailable
    }

    /// Identity of the metadata a search would run with. It changes when the WebView
    /// refines the title/artist or the duration settles, which is exactly when a search
    /// that ran against incomplete metadata should be retried.
    private func lyricsSignature(for videoId: String) -> String? {
        guard let metadata = self.playerService.lyricsSearchMetadata(for: videoId) else { return nil }
        let duration = self.playerService.duration > 0 ? self.playerService.duration : (self.playerService.currentTrack?.duration ?? 0)
        return LyricsSearchSignature.make(
            videoId: videoId,
            title: metadata.title,
            artist: metadata.artist,
            duration: duration
        )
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
    @MainActor
    static func fullscreenHostWindow() -> NSWindow? {
        NSApplication.shared.windows.first { $0.frameAutosaveName == AppDelegate.mainWindowAutosaveName }
            ?? NSApplication.shared.windows.first { $0.isMainWindow }
            ?? NSApplication.shared.keyWindow
    }
    private func removeKeyMonitor() { guard let monitor = self.keyMonitor else { return }; NSEvent.removeMonitor(monitor); self.keyMonitor = nil }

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

    @MainActor
    private func loadLyricsWhenReady(for videoId: String, forceRefresh: Bool = false) async {
        for _ in 0 ..< 40 {
            guard !Task.isCancelled,
                  self.playerService.currentTrack?.videoId == videoId
            else { return }
            // Wait for the WebView's observed metadata before searching: it is the
            // authoritative, normalized title/artist. Searching on the queue entry or the
            // "Loading..." placeholder makes the providers match the wrong song (or
            // nothing) and can leave the wrong lyrics on screen.
            if self.playerService.hasObservedWebMetadata(for: videoId),
               self.playerService.lyricsSearchMetadata(for: videoId) != nil
            {
                await self.loadLyrics(for: videoId, forceRefresh: forceRefresh)
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }

        // The WebView never reported metadata in time: fall back to the current track's
        // metadata rather than leaving the pane empty forever.
        if self.playerService.lyricsSearchMetadata(for: videoId) != nil {
            await self.loadLyrics(for: videoId, forceRefresh: forceRefresh)
        }
    }

    @MainActor
    private func loadLyrics(for videoId: String, forceRefresh: Bool = false) async {
        self.isLoadingFallback = false
        guard let track = self.playerService.currentTrack, track.videoId == videoId else { return }
        // Search with the WebView's observed, normalized metadata when it has arrived: a
        // queue entry can carry a title/artist YouTube has since refined, which makes the
        // providers match the wrong song (or nothing) and caches the miss.
        guard let metadata = self.playerService.lyricsSearchMetadata(for: videoId) else { return }
        self.lastLoadedIdentity = self.playerService.lyricsEntryId(for: videoId)
        self.lastLoadedSignature = self.lyricsSignature(for: videoId)
        let info = LyricsSearchInfo(title: metadata.title, artist: metadata.artist, album: track.album?.title, duration: self.playerService.duration > 0 ? self.playerService.duration : track.duration, videoId: videoId)
        if SettingsManager.shared.syncedLyricsEnabled { await self.syncedLyricsService.fetchLyrics(for: info, forceRefresh: forceRefresh) } else { self.syncedLyricsService.currentLyrics = .unavailable; self.syncedLyricsService.activeProvider = nil; self.syncedLyricsService.currentLyricsVideoId = videoId }
        guard self.lastLoadedIdentity == self.playerService.lyricsEntryId(for: videoId),
              self.playerService.currentTrack?.videoId == videoId
        else { return }
        if case .unavailable = self.syncedLyricsService.currentLyrics { self.isLoadingFallback = false; return }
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The word animation the reader chose, read here so a change of style reaches every row.
    @State private var settings = SettingsManager.shared
    /// Interpolated playback clock for the karaoke wipe. Owned here so the highlight
    /// survives line changes and re-renders.
    @State private var clock = LyricsPlaybackClock()
    /// Measured line layouts, kept across the sheet's re-renders.
    @State private var layoutCache = KaraokeLayoutCache()
    /// Every moment this sheet's line state changes, built from its lines once
    /// (`KaraokeFillModel.lineChanges`). Playback only ever searches this.
    @State private var changes: [KaraokeLineChange]
    /// The pending wake-up at the next change, so a line change lands on its own moment instead of
    /// on the next 10 Hz sample.
    @State private var wakeUp = KaraokeChangeWakeUp()
    @State private var armedChangeMs: Double?
    /// The line being sung: what the rows' emphasis and liveness are keyed to, and the only row
    /// drawn bright. It moves when a line's own content opens (see `KaraokeFillModel.lineChanges`).
    @State private var currentLineIndex: Int?
    /// Every row being sung at the current position: usually just the highlight, and more when a
    /// provider overlaps two lines in time, so both are drawn bright and filling at once
    /// (`KaraokeFillModel.activeLineIndices`).
    @State private var activeLineIndices: [Int]
    /// The line the sheet is travelling to — the line being sung, or the one after it once its first
    /// word is `KaraokeTiming.scrollLeadMs` away (`KaraokeFillModel.scrollIndex`).
    @State private var scrollLineId: UUID?
    /// The index behind `scrollLineId`, so the rows can anchor their emphasis on the line the sheet
    /// has travelled to without resolving an id per row (`LyricLineEmphasis`).
    @State private var scrollLineIndex: Int?
    /// Whether the player is still putting itself in position: its first paint (a whole lyric
    /// sheet) is the most expensive frame of its life, so during that window the sheet *jumps*
    /// instead of scrolling. This is about where the sheet is, never about how a line changes —
    /// it must not gate the rows' emphasis (see the initializer).
    @State private var isSettling = true
    @State private var userIsScrolling = false
    @State private var scrollResumeTask: Task<Void, Never>?
    @State private var resumeScrollGeneration = 0
    @State private var hoveredLineId: UUID?

    /// Seeds the highlight from the playback position so the sheet's first frame is already
    /// the right one, which means the rows' emphasis animation never has to be switched off
    /// while the player opens — see `SyncedLyricsDisplayView.init` for the bug that caused.
    init(lyrics: SyncedLyrics, currentTimeMs: Int, isPlaying: Bool, isCovered: Bool = false, onSeek: @escaping (Int) -> Void) {
        self.lyrics = lyrics
        self.currentTimeMs = currentTimeMs
        self.isPlaying = isPlaying
        self.isCovered = isCovered
        self.onSeek = onSeek

        let changes = KaraokeFillModel.lineChanges(in: lyrics)
        _changes = State(initialValue: changes)

        let highlightIndex = KaraokeFillModel.highlightIndex(in: changes, at: Double(currentTimeMs))
        _currentLineIndex = State(initialValue: highlightIndex)
        _activeLineIndices = State(
            initialValue: KaraokeFillModel.activeLineIndices(in: changes, at: Double(currentTimeMs))
        )

        let scrollIndex = KaraokeFillModel.scrollIndex(in: changes, at: Double(currentTimeMs))
        _scrollLineId = State(initialValue: scrollIndex.map { lyrics.lines[$0].id })
        _scrollLineIndex = State(initialValue: scrollIndex)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Spacer().frame(height: 28)
                    ForEach(Array(self.lyrics.lines.enumerated()), id: \.element.id) { index, line in
                        let status = self.currentStatus(for: index)
                        // A line is drawn against the edge its singer has; a row with nothing to
                        // sing follows the line above it (`SyncedLyrics.isTrailingAligned(at:)`).
                        let isTrailingAligned = self.lyrics.isTrailingAligned(at: index)
                        let plan = self.plan(forLineAt: index)
                        // Anchored on the line the sheet has travelled to, not the one still being
                        // sung: the scale-in belongs to the scroll, the brightness waits for the
                        // first word, and the row being sung loses the full look as soon as the sheet
                        // travels past it — its scale-back is the scroll's, not a second animation
                        // arriving after the page has already moved (`LyricLineEmphasis.emphasis`).
                        let resolvedEmphasis = LyricLineEmphasis.emphasis(
                            forLineAt: index,
                            status: status,
                            focusIndex: self.scrollLineIndex ?? self.currentLineIndex,
                            surfaceBlur: 1.3,
                            isHovered: self.hoveredLineId == line.id
                        )
                        // Reduce Motion keeps the brightness and drops the travel.
                        let lineEmphasis = self.reduceMotion ? resolvedEmphasis.settled : resolvedEmphasis
                        if self.lyrics.isPauseLine(at: index) {
                            // The interlude is settled once for the row, not once per frame: only the
                            // dots' state is a function of the display position.
                            let interlude = self.lyrics.pauseInterlude(forLineAt: index)
                            KaraokeTimeSource(
                                line: line,
                                status: status,
                                isLive: plan.isLive,
                                clock: self.clock,
                                minimumFrameInterval: plan.minimumInterval
                            ) { displayTimeMs in
                                FullscreenPauseDotsLineView(
                                    dots: SyncedLyrics.PauseDots(interlude: interlude, at: Int(displayTimeMs)),
                                    status: status,
                                    lineEmphasis: lineEmphasis,
                                    isTrailingAligned: isTrailingAligned
                                )
                            }
                            .animation(AppAnimation.lyricEmphasis, value: lineEmphasis)
                            .animation(.easeOut(duration: 0.16), value: self.hoveredLineId)
                            .frame(maxWidth: .infinity, alignment: isTrailingAligned ? .trailing : .leading)
                            .contentShape(Rectangle())
                            .onHover { isHovered in if status != .current { self.hoveredLineId = isHovered ? line.id : nil } }
                            .onTapGesture { self.onSeek(line.timeInMs) }
                            .id(line.id)
                        } else {
                            FullscreenSyncedLineView(
                                line: line,
                                isTrailingAligned: isTrailingAligned,
                                status: status,
                                lineEmphasis: lineEmphasis,
                                isLive: plan.isLive,
                                clock: self.clock,
                                layoutCache: self.layoutCache,
                                minimumFrameInterval: plan.minimumInterval,
                                emphasis: self.karaokeEmphasis,
                                style: self.settings.lyricsAnimationStyle,
                                richTiming: self.richTiming
                            )
                            .foregroundStyle(.white)
                            .opacity(lineEmphasis.opacity)
                            // Anchored to the edge the row sits on: an other-singer line grows
                            // and shrinks from its own side.
                            .scaleEffect(
                                lineEmphasis.scale,
                                anchor: isTrailingAligned ? .trailing : .leading
                            )
                            // Distant lines recede out of focus the way Apple Music lets go
                            // of the lines around the one being sung.
                            .blur(radius: lineEmphasis.blur)
                            .animation(AppAnimation.lyricEmphasis, value: lineEmphasis)
                            .animation(.easeOut(duration: 0.16), value: self.hoveredLineId)
                            .frame(maxWidth: .infinity, alignment: isTrailingAligned ? .trailing : .leading)
                            .contentShape(Rectangle())
                            .onHover { isHovered in if status != .current { self.hoveredLineId = isHovered ? line.id : nil } }
                            .onTapGesture { self.onSeek(line.timeInMs) }
                            .id(line.id)
                        }
                    }
                    // The submitter credit sits at the end of the sheet, out of the
                    // way until the reader reaches the bottom.
                    if let attribution = self.lyrics.attribution, attribution.hasSubmitter {
                        LyricsSubmitterCredit(attribution: attribution, color: .white.opacity(0.55))
                            .padding(.top, 28)
                    }

                    Spacer().frame(height: 84)
                }
                // A margin on the trailing edge only, because that is the edge a duet's other
                // singer is drawn against: the sheet runs to the panel's right edge, so a
                // right-aligned line would otherwise end exactly on it. The leading edge is
                // where the lyrics column starts, next to the artwork, and stays there.
                .padding(.trailing, 16)
            }
            .scrollIndicators(.hidden)
            .onScrollPhaseChange { _, phase in
                switch phase {
                case .interacting:
                    self.userIsScrolling = true
                    self.resumeScrollGeneration += 1
                    self.scrollResumeTask?.cancel()
                case .decelerating:
                    let generation = self.resumeScrollGeneration
                    self.scrollResumeTask?.cancel()
                    self.scrollResumeTask = Task {
                        try? await Task.sleep(for: .seconds(4))
                        guard !Task.isCancelled, generation == self.resumeScrollGeneration else { return }
                        self.userIsScrolling = false
                        if let scrollLineId = self.scrollLineId {
                            Self.travel(using: proxy, to: scrollLineId)
                        }
                    }
                default:
                    break
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 1).onChanged { _ in self.userIsScrolling = true; self.resumeScrollGeneration += 1; self.scrollResumeTask?.cancel() }.onEnded { _ in let generation = self.resumeScrollGeneration; self.scrollResumeTask = Task { try? await Task.sleep(for: .seconds(4)); guard !Task.isCancelled, generation == self.resumeScrollGeneration else { return }; self.userIsScrolling = false; if let scrollLineId = self.scrollLineId { Self.travel(using: proxy, to: scrollLineId) } } })
            .onChange(of: self.currentTimeMs) { _, newTimeMs in
                self.receiveClockSample(timeMs: newTimeMs, isPlaying: self.isPlaying)
                self.syncCurrentLine(at: Double(newTimeMs), proxy: proxy, animate: !self.userIsScrolling)
                self.armNextChange(using: proxy)
            }
            .onChange(of: self.isPlaying) { _, newIsPlaying in
                // The poll keeps reporting the same position while paused, so freezing
                // the clock takes the play state rather than a fresh sample.
                self.receiveClockSample(timeMs: self.currentTimeMs, isPlaying: newIsPlaying)
                self.armNextChange(using: proxy)
            }
            .onChange(of: self.lyrics) { _, newLyrics in
                // A new track's lyrics start at zero: without this the old clock
                // position would flash the new first line as already sung.
                self.changes = KaraokeFillModel.lineChanges(in: newLyrics)
                self.clock.reset()
                self.armedChangeMs = nil
                self.receiveClockSample(timeMs: self.currentTimeMs, isPlaying: self.isPlaying)
                self.syncCurrentLine(at: 0, proxy: proxy, animate: false)
                self.armNextChange(using: proxy)
                Task { await self.settleScroll(using: proxy) }
            }
            .onAppear {
                self.receiveClockSample(timeMs: self.currentTimeMs, isPlaying: self.isPlaying)
                self.syncCurrentLine(at: Double(self.currentTimeMs), proxy: proxy, animate: false)
                self.armNextChange(using: proxy)
            }
            .task {
                await self.settleScroll(using: proxy)
            }
            .onDisappear {
                self.scrollResumeTask?.cancel()
                self.wakeUp.cancel()
                self.hoveredLineId = nil
            }
        }
    }
    /// How this row draws this frame: whether it runs on the display clock at all, and how often it
    /// may redraw. The same decision the panel and the sidebar's sheets take
    /// (`KaraokeFrameBudget.plan`), so a rate or a covered rule cannot drift between surfaces.
    private func plan(forLineAt index: Int) -> KaraokeRowPlan {
        KaraokeFrameBudget.plan(
            isLive: self.isLive(lineIndex: index),
            isCurrent: index == self.currentLineIndex || self.activeLineIndices.contains(index),
            isCovered: self.isCovered,
            reduceMotion: self.reduceMotion,
            isPlaying: self.isPlaying
        )
    }
    private var karaokeEmphasis: Double { self.reduceMotion ? 0 : 1 }

    /// The Better Lyrics timing the rows draw with, resolved by the setting itself so both sheets
    /// agree about what "off" means.
    private var richTiming: RichLyricsTiming {
        self.settings.richLyricsTiming
    }

    private func receiveClockSample(timeMs: Int, isPlaying: Bool) {
        self.clock.receive(LyricsClockSample(hostTime: Date(), timeMs: timeMs, isPlaying: isPlaying))
        // A covered sheet has no row on the display clock, so the clock is advanced here instead:
        // the player is mounted between presentations, and its sheet must already be on the right
        // line — and not slew towards it — the moment it is presented again.
        if self.isCovered {
            self.clock.advance(to: Date())
        }
    }

    /// Puts the sheet in position after it appears or is replaced, and turns the sheet's
    /// transitions back on once it has. A jump is repeated because the lazy stack usually
    /// has not materialized the scroll target yet, and scrolling to a row that does not
    /// exist does nothing; jumping never animates, so repeating it is invisible.
    private func settleScroll(using proxy: ScrollViewProxy) async {
        self.isSettling = true
        defer { self.isSettling = false }

        // Bounded by wall clock rather than by iteration count, so a busy main thread (the
        // very thing this window is for) cannot stretch how long scrolls jump instead of
        // animating.
        let deadline = Date().addingTimeInterval(0.6)
        for _ in 0 ..< 10 {
            guard !Task.isCancelled, !self.userIsScrolling else { return }
            await Task.yield()
            if let scrollLineId = self.scrollLineId {
                proxy.scrollTo(scrollLineId, anchor: .center)
            }
            guard Date() < deadline else { return }
            try? await Task.sleep(for: .milliseconds(70))
        }
    }
    private func currentStatus(for lineIndex: Int) -> SyncedLyrics.LineStatus {
        KaraokeFillModel.status(
            forLineAt: lineIndex,
            highlightIndex: self.currentLineIndex,
            activeIndices: self.activeLineIndices
        )
    }
    /// Whether this row draws from the live display clock: the line being sung, the line
    /// after it (so a line is never first seen part-way through its own first word), and
    /// the line that has just finished until the clock is past its end — see
    /// `KaraokeFillModel.isLiveRow` for why that last one keeps its scale-down smooth.
    private func isLive(lineIndex: Int) -> Bool {
        let line = self.lyrics.lines.indices.contains(lineIndex) ? self.lyrics.lines[lineIndex] : nil
        return KaraokeFillModel.isLiveRow(
            lineIndex: lineIndex,
            currentLineIndex: self.currentLineIndex,
            line: line,
            clockMs: self.clock.displayPositionMs,
            activeIndices: self.activeLineIndices
        )
    }
    /// Moves the highlight and the scroll together, from one playback sample. The baton passes when
    /// a line's first word starts filling; the scroll leads by `KaraokeTiming.scrollLeadMs` and takes
    /// that whole lead to travel, so the sheet is there when it does
    /// (`SyncedLyricsDisplayView.syncCurrentLine` has the full reasoning).
    private func syncCurrentLine(at positionMs: Double, proxy: ScrollViewProxy, animate: Bool) {
        self.updateHighlight(at: positionMs)

        guard let scrollIndex = KaraokeFillModel.scrollIndex(in: self.changes, at: positionMs) else { return }
        let newId = self.lyrics.lines[scrollIndex].id
        let targetChanged = newId != self.scrollLineId
        self.scrollLineId = newId
        self.scrollLineIndex = scrollIndex
        guard targetChanged else { return }
        guard !self.userIsScrolling else { return }
        // While the player is still opening, jump: an animated scroll competing with the
        // sheet's first paint is what made opening it stutter.
        if animate, !self.isSettling {
            Self.travel(using: proxy, to: newId)
        } else {
            proxy.scrollTo(newId, anchor: .center)
        }
    }

    /// Wakes the sheet at the next moment its line state changes, so a line change is not left
    /// waiting for the next playback sample (`KaraokeChangeWakeUp`).
    private func armNextChange(using proxy: ScrollViewProxy) {
        guard self.isPlaying, !self.isCovered, !self.changes.isEmpty else {
            self.armedChangeMs = nil
            self.wakeUp.cancel()
            return
        }
        let now = self.clock.displayPositionMs
        guard let due = KaraokeFillModel.nextChangeMs(in: self.changes, after: now), due != self.armedChangeMs else {
            return
        }
        self.armedChangeMs = due
        self.wakeUp.arm(afterMs: max(1, due - now)) {
            self.syncCurrentLine(at: self.clock.displayPositionMs, proxy: proxy, animate: !self.userIsScrolling)
            self.armedChangeMs = nil
            self.armNextChange(using: proxy)
        }
    }

    /// The sheet's own travel: the one move every scroll to a line uses — the lead's own span, on the
    /// long ease-out of `AppAnimation.lyricTravel`, so the page and the rows are one gesture.
    private static func travel(using proxy: ScrollViewProxy, to id: UUID) {
        withAnimation(AppAnimation.lyricTravel) {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    /// Moves the highlight onto the line being sung (see `KaraokeFillModel.lineChanges`).
    private func updateHighlight(at positionMs: Double) {
        self.activeLineIndices = KaraokeFillModel.activeLineIndices(in: self.changes, at: positionMs)
        guard let index = KaraokeFillModel.highlightIndex(in: self.changes, at: positionMs) else { return }
        self.currentLineIndex = index
    }
}

@available(macOS 26.0, *)
private struct FullscreenSyncedLineView: View {
    let line: SyncedLyricLine
    /// The edge this row is drawn against, resolved by the sheet like every other row's.
    let isTrailingAligned: Bool
    let status: SyncedLyrics.LineStatus
    /// This row's place on the column's emphasis falloff, resolved by the sheet.
    let lineEmphasis: LyricLineEmphasis
    let isLive: Bool
    let clock: LyricsPlaybackClock
    /// Measured line layouts, so a re-render of the sheet never measures a line again.
    let layoutCache: KaraokeLayoutCache
    let minimumFrameInterval: Double?
    let emphasis: Double
    /// How the line's words animate as they are sung.
    let style: LyricsAnimationStyle
    /// The Better Lyrics timing to draw with, when that is the style.
    var richTiming: RichLyricsTiming = .standard

    private static let fontSize: CGFloat = 36

    var body: some View {
        // Measured once per line, not once per frame or per sheet re-render. The backing
        // vocal is measured at its own smaller size — the cache keys by size, so the two
        // layouts of one row never evict each other.
        let layout = self.layoutCache.layout(for: self.line, fontSize: Self.fontSize)
        let backgroundLayout = self.layoutCache.backgroundLayout(
            for: self.line,
            fontSize: Self.fontSize * Self.backgroundFontSizeRatio
        )

        return KaraokeTimeSource(
            line: self.line,
            words: layout.words,
            status: self.status,
            isLive: self.isLive,
            clock: self.clock,
            minimumFrameInterval: self.minimumFrameInterval
        ) { displayTimeMs in
            let hasLead = !self.line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            if !hasLead, backgroundLayout == nil {
                // A short instrumental gap that is not long enough for the pause dots.
                Text("♪")
                    .font(.system(size: Self.fontSize, weight: .bold))
                    .lineSpacing(18)
                    .foregroundStyle(.white)
            } else {
                VStack(alignment: self.isTrailingAligned ? .trailing : .leading, spacing: 6) {
                    if hasLead {
                        KaraokeLyricsLineView(
                            layout: layout,
                            displayTimeMs: displayTimeMs,
                            color: .white,
                            emphasis: self.emphasis,
                            // Wrapped rows inside one line sit close, while the gap between lines
                            // comes from the sheet's own stack spacing and stays as it was.
                            lineSpacing: 2,
                            style: self.style,
                            isSettled: self.status == .previous,
                            richTiming: self.richTiming,
                            isTrailingAligned: self.isTrailingAligned
                        )
                    }
                    if let backgroundLayout {
                        // The backing vocal is driven by the same display clock position as the
                        // lead: a word-timed one runs the same per-character wipe, and a phrase
                        // the source never timed is drawn as a line-synced row — revealed whole
                        // at the line's start, with no invented word boundaries. It is dimmer
                        // and smaller so it reads as accompaniment.
                        KaraokeLyricsLineView(
                            layout: backgroundLayout,
                            displayTimeMs: displayTimeMs,
                            color: .white.opacity(0.55),
                            emphasis: self.emphasis,
                            lineSpacing: 2,
                            style: self.style,
                            isSettled: self.status == .previous,
                            richTiming: self.richTiming,
                            isTrailingAligned: self.isTrailingAligned
                        )
                    }
                }
            }
        }
        .offset(y: self.lineEmphasis.drift)
    }

    private static let backgroundFontSizeRatio: CGFloat = 0.62
}

@available(macOS 26.0, *)
private struct FullscreenPauseDotsLineView: View {
    let dots: SyncedLyrics.PauseDots
    let status: SyncedLyrics.LineStatus
    /// This row's place on the column's emphasis falloff, resolved by the sheet.
    let lineEmphasis: LyricLineEmphasis
    /// The dots belong on the edge of the line above them — an interlude inside the other
    /// singer's section is a pause in *their* part.
    var isTrailingAligned: Bool = false
    var body: some View { HStack(spacing: 9) { ForEach(0 ..< 3, id: \.self) { dotIndex in self.dotView(for: self.status(of: dotIndex)) } }.frame(maxWidth: .infinity, alignment: self.isTrailingAligned ? .trailing : .leading).padding(.vertical, 13).opacity(self.lineEmphasis.opacity).scaleEffect(self.lineEmphasis.scale, anchor: self.isTrailingAligned ? .trailing : .leading).offset(y: self.lineEmphasis.drift).animation(.easeInOut(duration: 0.35), value: self.dots.statuses).animation(AppAnimation.lyricEmphasis, value: self.lineEmphasis) }
    /// The bounce is a value off the row's own display clock rather than a timeline of its own:
    /// the row is already redrawing per frame while it is the one being sung, and two clocks on
    /// one row are two chances to disagree about when that is.
    @ViewBuilder private func dotView(for dotStatus: SyncedLyrics.PauseDotStatus) -> some View { Circle().fill(Color.white).frame(width: 13, height: 13).opacity(self.dotOpacity(for: dotStatus)).offset(y: dotStatus == .active ? -5.2 * self.dots.lift : 0) }
    private func status(of index: Int) -> SyncedLyrics.PauseDotStatus { self.dots.statuses.indices.contains(index) ? self.dots.statuses[index] : .notSung }
    private func dotOpacity(for status: SyncedLyrics.PauseDotStatus) -> Double { switch status { case .notSung: 0.28; case .active: 1; case .sung: 0.65 } }
}
