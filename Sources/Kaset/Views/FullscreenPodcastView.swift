import AppKit
import SwiftUI

// MARK: - PodcastVideoSlotAnchor

/// Carries the episode video slot's bounds up to `MainWindow`, which owns the singleton WebView.
///
/// The slot is passed as an *anchor* rather than a measured frame: `MainWindow` resolves it against
/// the very container it draws the layer in, so the video lands on the slot in the first layout pass
/// and no coordinate space has to be kept in sync between the two views.
struct PodcastVideoSlotAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

// MARK: - PodcastVideoPreferences

/// State the fullscreen podcast view and `MainWindow` share about the episode video.
///
/// The WebView can only live in one place, so the fullscreen view never hosts it directly: it
/// declares where the video belongs (see ``PodcastVideoSlotAnchor``) and `MainWindow` places the
/// shared layer there, which keeps playback untouched as the experience opens and closes.
@MainActor
@Observable
final class PodcastVideoPreferences {
    /// Whether the user wants the episode video shown (the "Turn Off Video" toggle).
    var isVideoEnabled = true
}

// MARK: - FullscreenPodcastView

/// Fullscreen podcast listening experience: the episode video beside YouTube's transcript.
///
/// Shown instead of ``FullscreenNowPlayingView`` whenever the current playback item is a podcast
/// episode. Layout and controls follow the Apple Podcasts-style player: video and episode metadata
/// on the left, the episode transcript — which is also the seek bar of the experience — on the right.
@available(macOS 26.0, *)
struct FullscreenPodcastView: View {
    @Environment(PlayerService.self) private var playerService
    @Environment(PodcastTranscriptService.self) private var transcriptService

    /// Video preferences shared with `MainWindow`, which owns the player WebView layer.
    let videoPreferences: PodcastVideoPreferences

    private enum Layout {
        static let artworkSize: CGFloat = 52
        /// Vertical offset of the top bar, keeping the controls clear of the window traffic lights.
        static let topBarTopPadding: CGFloat = 46
        /// Gap between the columns and the bottom edge of the window.
        static let bottomGap: CGFloat = 28
        /// Side of the square Liquid Glass buttons that float over the video.
        static let topBarControlSize: CGFloat = 30
        /// Spacing between those buttons.
        static let topBarControlSpacing: CGFloat = 12
        /// Blend distance for the top bar's glass cluster. Deliberately smaller than
        /// `topBarControlSpacing` so the buttons stay distinct circles instead of fusing into a pill.
        static let topBarGlassClusterSpacing: CGFloat = 8
    }

    /// Darkening tint for the top bar's Liquid Glass controls.
    ///
    /// Liquid Glass picks its light or dark look from the *appearance*, not from the surface it
    /// happens to sit on. This surface is dark by construction — `backgroundLayer` puts the episode
    /// artwork behind a 62% black plate and a gradient that starts at 45%, so whatever is under the
    /// top bar is at most 21% of the artwork's brightness — while the app itself follows the system
    /// appearance. Left alone, the controls therefore rendered their light variant over a near-black
    /// backdrop, which is what made them read as white and left the white glyphs with almost no
    /// contrast. The tint holds the lens in the dark range the backdrop is in, and it is cheap to
    /// tune in one place if it wants to be lighter or heavier.
    private static let glassTint = Color.black.opacity(0.25)

    /// Playback rates offered by the speed control.
    private static let playbackRates: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    /// Sleep-timer durations, in minutes.
    private static let sleepTimerOptions: [Int] = [5, 15, 30, 45, 60]

    @State private var seekValue: Double = 0
    @State private var isSeeking = false
    @State private var transcriptTimeMs: Int = 0
    @State private var volumeValue: Double = 1.0
    @State private var isAdjustingVolume = false
    @State private var showsTranscript = true
    @State private var escapeKeyMonitor: Any?
    @State private var sleepTimerEnd: Date?
    @State private var sleepTimerRemaining: TimeInterval?
    @State private var loadTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { proxy in
            // The columns divide the window they are given (see `FullscreenPodcastGeometry`), so the
            // experience fills a large window instead of sitting in a capped strip in the middle of it.
            let geometry = FullscreenPodcastGeometry(
                windowSize: proxy.size,
                showsTranscript: self.showsTranscript
            )

            ZStack {
                self.backgroundLayer(size: proxy.size)

                VStack(spacing: 0) {
                    self.topBar
                        .padding(.horizontal, 24)
                        // Clears the window's traffic lights: the view ignores the safe area, so the
                        // buttons would otherwise sit on top of them.
                        .padding(.top, Layout.topBarTopPadding)

                    HStack(alignment: .center, spacing: geometry.columnSpacing) {
                        self.mediaColumn(width: geometry.videoWidth)

                        if self.showsTranscript {
                            self.transcriptPanel
                                .frame(width: geometry.transcriptWidth)
                                .frame(maxHeight: .infinity)
                                .transition(.opacity)
                        }
                    }
                    // The pair is exactly as wide as its two columns and centres in whatever the
                    // window has left over, so a capped transcript measure never pushes the video
                    // against one side.
                    .frame(width: geometry.contentWidth, alignment: .center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .padding(.bottom, Layout.bottomGap)
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
        // The experience is an immersive dark surface, so it declares dark appearance instead of
        // following the system one. Liquid Glass, the control glyphs and the menus opened from the
        // top bar all then agree with the backdrop they are actually drawn on.
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier(AccessibilityID.FullscreenPodcast.container)
        // Escape is the key monitor's, and nowhere else: the declarative `onExitCommand` also answers an
        // exit command from the window's own bookkeeping, which closed the music player unasked
        // (ADR-0072). One route, and it is the one that asks whose key it is.
        .onAppear {
            self.startPresentation()
        }
        .onDisappear {
            self.endPresentation()
        }
        .onChange(of: self.playerService.progress) { _, _ in
            if !self.isSeeking {
                self.seekValue = self.progressSeconds
            }
        }
        .onChange(of: self.playerService.currentTimeMs) { _, newTimeMs in
            self.transcriptTimeMs = newTimeMs
        }
        .onChange(of: self.playerService.volume) { _, newValue in
            if !self.isAdjustingVolume {
                self.volumeValue = newValue
            }
        }
        .onChange(of: self.playerService.currentTrack?.videoId) { _, _ in
            self.startTranscriptLoad()
        }
        .onChange(of: self.playerService.currentTrack?.title) { _, _ in
            self.startTranscriptLoad()
        }
        .task(id: self.sleepTimerEnd) {
            await self.runSleepTimer()
        }
    }

    // MARK: - Presentation

    @MainActor
    private func startPresentation() {
        self.isSeeking = false
        self.seekValue = self.progressSeconds
        self.transcriptTimeMs = self.playerService.currentTimeMs
        self.volumeValue = self.playerService.volume
        self.showsTranscript = true
        self.videoPreferences.isVideoEnabled = true
        self.installEscapeKeyMonitorIfNeeded()
        // The transcript highlights the paragraph being spoken, so it needs the same
        // high-resolution playback clock the synced lyrics use.
        SingletonPlayerWebView.shared.startLyricsPoll()
        self.startTranscriptLoad()
    }

    @MainActor
    private func endPresentation() {
        self.loadTask?.cancel()
        self.loadTask = nil
        self.removeEscapeKeyMonitor()
        self.sleepTimerEnd = nil
        self.sleepTimerRemaining = nil
        self.transcriptService.reset()
        // The transcript only needs the shared high-frequency clock while it is on screen. The
        // sidebar lyrics panel can take it over in the same update (the lyrics shortcut opens it
        // while exiting fullscreen), so it is only stopped when nothing else is consuming it.
        if !self.playerService.showLyrics {
            SingletonPlayerWebView.shared.stopLyricsPoll()
        }
    }

    /// Kicks off the transcript lookup once the episode metadata has settled, cancelling any
    /// lookup still waiting on the previous episode.
    @MainActor
    private func startTranscriptLoad() {
        guard let videoId = self.playerService.currentTrack?.videoId else { return }
        self.loadTask?.cancel()
        self.loadTask = Task { [videoId] in
            for _ in 0 ..< 40 {
                guard !Task.isCancelled else { return }
                guard self.playerService.currentTrack?.videoId == videoId else { return }
                if let track = self.playerService.currentTrack,
                   !track.title.isEmpty,
                   track.title != "Loading..."
                {
                    await self.transcriptService.loadTranscript(for: videoId)
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func installEscapeKeyMonitorIfNeeded() {
        guard self.escapeKeyMonitor == nil else { return }
        self.escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            // A key destined for another window is not ours to answer: the player is behind whatever the
            // reader is typing into. The host is resolved per keystroke rather than remembered.
            guard FullscreenKeyRouting.owns(
                eventWindowNumber: event.window?.windowNumber,
                hostWindowNumber: FullscreenNowPlayingView.fullscreenHostWindow()?.windowNumber,
                isSheet: event.window?.sheetParent != nil
            ) else { return event }
            guard event.keyCode == 53 else { return event }
            self.close()
            return nil
        }
    }

    private func removeEscapeKeyMonitor() {
        guard let monitor = escapeKeyMonitor else { return }
        NSEvent.removeMonitor(monitor)
        self.escapeKeyMonitor = nil
    }

    private func close() {
        withAnimation(AppAnimation.standard) {
            self.playerService.showFullscreenNowPlaying = false
        }
    }

    // MARK: - Background

    /// The blurred episode artwork, under the dark plates that carry the transcript's text.
    ///
    /// The blur is the music player's recipe: the artwork is blurred at 1.5× the window with an opaque
    /// blur and then cropped to it, so the soft edge a plain blur leaves falls outside the window and no
    /// part of the player shows the page through it (ADR-0072, and the same report here). The plates stay:
    /// they are what the white text and the glass controls are drawn against.
    private func backgroundLayer(size: CGSize) -> some View {
        ZStack {
            if let artwork = self.playerService.currentTrack?.thumbnailURL?.highQualityThumbnailURL {
                CachedAsyncImage(
                    url: artwork,
                    fallbackURL: self.playerService.currentTrack?.thumbnailURL,
                    identity: self.playerService.currentTrack?.videoId
                ) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                        .frame(width: size.width * 1.5, height: size.height * 1.5)
                        .blur(radius: 72, opaque: true)
                        .frame(width: size.width, height: size.height)
                        .clipped()
                } placeholder: {
                    Rectangle().fill(.black)
                }
            } else {
                Rectangle().fill(.black)
            }

            Rectangle().fill(.black.opacity(0.62))
            Rectangle().fill(
                LinearGradient(
                    colors: [.black.opacity(0.45), .black.opacity(0.72), .black.opacity(0.86)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }

    // MARK: - Top bar

    private var topBar: some View {
        // Liquid Glass cluster: one rendering pass for the controls that float over the video.
        GlassEffectContainer(spacing: Layout.topBarGlassClusterSpacing) {
            HStack(spacing: Layout.topBarControlSpacing) {
                Button {
                    HapticService.toggle()
                    self.close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .frame(width: Layout.topBarControlSize, height: Layout.topBarControlSize)
                        // The whole glass is the button, not the glyph in it: a plain button hits its
                        // label's content, and the glyph is 14 of the circle's 30 points.
                        .contentShape(Circle())
                        .glassEffect(.regular.tint(Self.glassTint).interactive(), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Close"))
                .accessibilityIdentifier(AccessibilityID.FullscreenPodcast.closeButton)

                Button {
                    HapticService.toggle()
                    withAnimation(AppAnimation.standard) {
                        self.showsTranscript.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(self.showsTranscript ? .white : .white.opacity(0.55))
                        .frame(width: Layout.topBarControlSize, height: Layout.topBarControlSize)
                        // The whole glass is the button (see the close button).
                        .contentShape(Circle())
                        .glassEffect(.regular.tint(Self.glassTint).interactive(), in: .circle)
                }
                .buttonStyle(.plain)
                // The glass itself stays identical in both states, so the shared backdrop keeps its
                // depth; the dimmed glyph and the eased opacity are what read as "off".
                .opacity(self.showsTranscript ? 1 : 0.72)
                .help(self.showsTranscript ? String(localized: "Hide Transcript") : String(localized: "Show Transcript"))
                .accessibilityIdentifier(AccessibilityID.FullscreenPodcast.transcriptToggle)
                .accessibilityLabel(self.showsTranscript ? String(localized: "Hide Transcript") : String(localized: "Show Transcript"))

                Spacer(minLength: 0)

                self.volumeControl
            }
        }
    }

    private var volumeControl: some View {
        HStack(spacing: 10) {
            Image(systemName: self.volumeIcon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 18)

            Slider(value: self.$volumeValue, in: 0 ... 1) { editing in
                self.isAdjustingVolume = editing
                if !editing {
                    Task { await self.playerService.setVolume(self.volumeValue) }
                }
            }
            .frame(width: 120)
            .controlSize(.small)
            .tint(.white)
            .onChange(of: self.volumeValue) { _, newValue in
                guard self.isAdjustingVolume else { return }
                Task { await self.playerService.setVolume(newValue) }
            }
            .accessibilityLabel(String(localized: "Volume"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .glassEffect(.regular.tint(Self.glassTint).interactive(), in: .capsule)
    }

    private var volumeIcon: String {
        let currentVolume = self.isAdjustingVolume ? self.volumeValue : self.playerService.volume
        if currentVolume == 0 {
            return "speaker.slash.fill"
        }
        if currentVolume < 0.5 {
            return "speaker.wave.1.fill"
        }
        return "speaker.wave.2.fill"
    }

    // MARK: - Media column

    private func mediaColumn(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // The visual is always part of the layout: the shared WebView layer covers it with the
            // episode video when there is one, and the still artwork stands in otherwise.
            self.mediaVisual(width: width)
                .padding(.bottom, 20)

            self.episodeMeta
                .padding(.bottom, 16)

            self.progressRow
                .padding(.bottom, 10)

            self.videoToggleRow
                .padding(.bottom, 18)

            self.transportRow
        }
        .frame(width: width, alignment: .leading)
    }

    /// The episode's video slot: the still artwork, plus the anchor `MainWindow` places the WebView
    /// layer on. The video is drawn over this view, never inside it.
    private func mediaVisual(width: CGFloat) -> some View {
        let slotHeight = width / FullscreenPodcastGeometry.videoAspectRatio

        return CachedAsyncImage(
            url: self.artworkURL?.highQualityThumbnailURL ?? self.videoStillURL,
            // The still is deliberately the fallback for *both* cases: it carries no signature, and
            // an expired `sqp`/`rs` signature on the API's URL fails every variant of that URL.
            fallbackURL: self.videoStillURL,
            identity: self.playerService.currentTrack?.videoId,
            targetSize: CGSize(width: width, height: slotHeight)
        ) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            ZStack {
                Rectangle().fill(.black)
                CassetteIcon(size: 60).foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(width: width, height: slotHeight)
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        }
        .anchorPreference(key: PodcastVideoSlotAnchor.self, value: .bounds) { $0 }
    }

    /// Artwork reported for the episode, if the API served one for this playback item.
    private var artworkURL: URL? {
        self.playerService.currentTrack?.thumbnailURL
    }

    /// Generated still for the episode's YouTube video, used when the API's artwork is missing.
    ///
    /// Episodes played from a queue or a restored session can arrive without a thumbnail, and the
    /// still is requested without the API's signed query, whose signature expires: it is the one
    /// picture that always resolves, so neither the slot nor the small episode icon stays on its
    /// placeholder.
    private var videoStillURL: URL? {
        guard let videoId = self.playerService.currentTrack?.videoId, !videoId.isEmpty else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    private var episodeMeta: some View {
        HStack(alignment: .top, spacing: 12) {
            CachedAsyncImage(
                url: self.artworkURL ?? self.videoStillURL,
                fallbackURL: self.videoStillURL,
                identity: self.playerService.currentTrack?.videoId,
                targetSize: CGSize(width: Layout.artworkSize * 2, height: Layout.artworkSize * 2)
            ) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Rectangle().fill(.white.opacity(0.12))
            }
            .frame(width: Layout.artworkSize, height: Layout.artworkSize)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                Text(self.showName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)

                Text(self.playerService.currentTrack?.title ?? String(localized: "Loading…"))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }

            Spacer(minLength: 0)

            self.episodeMenu
        }
    }

    private var showName: String {
        let artists = self.playerService.currentTrack?.artistsDisplay ?? ""
        return artists.isEmpty ? String(localized: "Podcast") : artists
    }

    private var episodeMenu: some View {
        Menu {
            Button {
                guard let videoId = self.playerService.currentTrack?.videoId else { return }
                Task { await self.transcriptService.loadTranscript(for: videoId, forceRefresh: true) }
            } label: {
                Label(String(localized: "Refresh Transcript"), systemImage: "arrow.clockwise")
            }
            .disabled(self.playerService.currentTrack?.videoId == nil)

            Button {
                self.copyEpisodeLink()
            } label: {
                Label(String(localized: "Copy Link"), systemImage: "link")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 30, height: 30)
                .background(.white.opacity(0.08), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 30, height: 30)
        .accessibilityLabel(String(localized: "Episode Options"))
    }

    // MARK: - Progress

    private var progressRow: some View {
        VStack(spacing: 6) {
            Slider(value: self.$seekValue, in: 0 ... max(1, self.totalSeconds)) { editing in
                self.isSeeking = editing
                if !editing {
                    Task { await self.playerService.seek(to: self.seekValue) }
                }
            }
            .tint(.white)
            .disabled(self.totalSeconds <= 0)
            .accessibilityLabel(String(localized: "Playback Position"))

            HStack {
                Text(self.formatTime(self.isSeeking ? self.seekValue : self.playerService.progress))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))

                Spacer(minLength: 0)

                Text("-\(self.formatTime(max(0, self.totalSeconds - (self.isSeeking ? self.seekValue : self.playerService.progress))))")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }

    @ViewBuilder
    private var videoToggleRow: some View {
        if self.playerService.hasVideoSurface {
            HStack {
                Spacer(minLength: 0)
                Button {
                    HapticService.toggle()
                    withAnimation(AppAnimation.standard) {
                        self.videoPreferences.isVideoEnabled.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: self.videoPreferences.isVideoEnabled ? "video.slash" : "video")
                            .font(.system(size: 11, weight: .medium))
                        Text(self.videoPreferences.isVideoEnabled ? String(localized: "Turn Off Video") : String(localized: "Turn On Video"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.1), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Transport

    private var transportRow: some View {
        HStack(spacing: 0) {
            self.speedControl

            Spacer(minLength: 0)

            self.skipButton(seconds: -15, systemImage: "gobackward.15")
            Spacer(minLength: 0)

            Button {
                HapticService.playback()
                Task { await self.playerService.playPause() }
            } label: {
                Image(systemName: self.playerService.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(self.playerService.isPlaying ? String(localized: "Pause") : String(localized: "Play"))

            Spacer(minLength: 0)

            self.skipButton(seconds: 30, systemImage: "goforward.30")
            Spacer(minLength: 0)

            self.sleepTimerControl
        }
    }

    private var speedControl: some View {
        Menu {
            ForEach(Self.playbackRates, id: \.self) { rate in
                Button {
                    HapticService.toggle()
                    self.playerService.setPlaybackRate(rate)
                } label: {
                    if abs(rate - self.playerService.playbackRate) < 0.01 {
                        Label(self.rateLabel(rate), systemImage: "checkmark")
                    } else {
                        Text(self.rateLabel(rate))
                    }
                }
            }
        } label: {
            Text(self.rateLabel(self.playerService.playbackRate))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 28)
                .background(.white.opacity(0.1), in: Capsule())
                .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(String(localized: "Playback Speed"))
    }

    private var sleepTimerControl: some View {
        Menu {
            if self.sleepTimerEnd != nil {
                Button(String(localized: "Turn Off Sleep Timer")) {
                    self.stopSleepTimer()
                }
                Divider()
            }
            ForEach(Self.sleepTimerOptions, id: \.self) { minutes in
                Button(String(localized: "\(minutes) minutes")) { // key: "%lld minutes"
                    self.startSleepTimer(minutes: minutes)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: self.sleepTimerEnd == nil ? "moon" : "moon.fill")
                    .font(.system(size: 14, weight: .semibold))
                if let remaining = self.sleepTimerRemaining {
                    Text(self.countdownLabel(remaining))
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(self.sleepTimerEnd == nil ? .white.opacity(0.85) : .white)
            .frame(minWidth: 44, minHeight: 28)
            .padding(.horizontal, self.sleepTimerRemaining == nil ? 0 : 8)
            .background(
                .white.opacity(self.sleepTimerEnd == nil ? 0 : 0.14),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Sleep Timer"))
        .accessibilityLabel(String(localized: "Sleep Timer"))
    }

    private func skipButton(seconds: Int, systemImage: String) -> some View {
        Button {
            HapticService.playback()
            let target = max(0, min(self.totalSeconds, self.playerService.progress + Double(seconds)))
            Task { await self.playerService.seek(to: target) }
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .disabled(self.totalSeconds <= 0)
        .accessibilityLabel(
            seconds < 0
                ? String(localized: "Back 15 Seconds")
                : String(localized: "Forward 30 Seconds")
        )
    }

    // MARK: - Transcript

    private var transcriptPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(String(localized: "Transcript"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))

                if let languageCode = self.transcriptService.transcript.languageCode,
                   self.transcriptService.transcript.isAvailable
                {
                    Text(self.transcriptCaption(languageCode))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.4))
                }

                Spacer(minLength: 0)
            }

            Group {
                if self.transcriptService.isLoading {
                    self.transcriptPlaceholder(
                        icon: nil,
                        title: String(localized: "Loading transcript…"),
                        message: nil
                    )
                } else if self.transcriptService.transcript.isAvailable {
                    PodcastTranscriptView(
                        transcript: self.transcriptService.transcript,
                        currentTimeMs: self.transcriptTimeMs,
                        onSeek: { timeMs in
                            HapticService.toggle()
                            self.transcriptTimeMs = timeMs
                            Task { await self.playerService.seek(to: TimeInterval(timeMs) / 1000) }
                        }
                    )
                } else {
                    self.transcriptPlaceholder(
                        icon: "text.bubble",
                        title: String(localized: "No Transcript Available"),
                        message: self.transcriptService.errorMessage
                            ?? String(localized: "This episode has no captions on YouTube, so there is no transcript to show.")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier(AccessibilityID.FullscreenPodcast.transcript)
        }
        .padding(.top, 4)
    }

    private func transcriptCaption(_ languageCode: String) -> String {
        let language = Locale.current.localizedString(forLanguageCode: languageCode) ?? languageCode.uppercased()
        guard self.transcriptService.transcript.isAutoGenerated else { return language }
        return "\(language) · \(String(localized: "Auto-generated"))"
    }

    private func transcriptPlaceholder(icon: String?, title: String, message: String?) -> some View {
        VStack(spacing: 12) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 30))
                    .foregroundStyle(.white.opacity(0.5))
            } else {
                ProgressView().controlSize(.regular).tint(.white)
            }

            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))

            if let message {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private var totalSeconds: Double {
        self.playerService.duration
    }

    private var progressSeconds: Double {
        min(self.playerService.progress, max(0, self.totalSeconds))
    }

    private func rateLabel(_ rate: Double) -> String {
        if abs(rate - rate.rounded()) < 0.001 {
            return "\(Int(rate.rounded()))x"
        }
        return String(format: "%.2gx", rate)
    }

    private func countdownLabel(_ remaining: TimeInterval) -> String {
        let totalSeconds = max(0, Int(remaining.rounded()))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func formatTime(_ time: TimeInterval) -> String {
        guard time.isFinite else { return "0:00" }
        let totalSeconds = max(Int(time), 0)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private func copyEpisodeLink() {
        guard let videoId = self.playerService.currentTrack?.videoId,
              let url = URL(string: "https://music.youtube.com/watch?v=\(videoId)")
        else {
            return
        }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    // MARK: - Sleep timer

    private func startSleepTimer(minutes: Int) {
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        self.sleepTimerEnd = end
        self.sleepTimerRemaining = TimeInterval(minutes * 60)
    }

    private func stopSleepTimer() {
        self.sleepTimerEnd = nil
        self.sleepTimerRemaining = nil
    }

    @MainActor
    private func runSleepTimer() async {
        guard let end = self.sleepTimerEnd else { return }

        while !Task.isCancelled, self.sleepTimerEnd == end {
            let remaining = end.timeIntervalSinceNow
            if remaining <= 0 {
                await self.playerService.pause()
                self.stopSleepTimer()
                return
            }

            self.sleepTimerRemaining = remaining
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

// MARK: - FullscreenPodcastGeometry

/// How the fullscreen podcast experience divides a window between the episode video and the
/// transcript.
///
/// The video is sized from the height the experience has left — the way the music player sizes its
/// artwork — instead of from a share of the window's width. That makes the layout answer to the
/// window rather than to a fixed number: a wide window grows the video and the transcript instead of
/// leaving the pair in a capped strip with wide empty margins, a short one shrinks the video instead
/// of pushing the transport row off the stage, and hiding the transcript hands its column to the
/// video.
struct FullscreenPodcastGeometry {
    /// The window the experience was given.
    var windowSize: CGSize
    var showsTranscript: Bool

    /// The window's height less the top bar above the columns and the gap under them, plus a few
    /// points of slack so a bar that lays out a little taller than its 30pt controls never makes the
    /// columns overflow the bottom edge.
    static let chromeHeight: CGFloat = 112
    /// Height of what the media column draws under the video: episode meta, the progress row, the
    /// video toggle's row and the transport row, with the gaps between them.
    static let mediaChromeHeight: CGFloat = 256
    static let videoAspectRatio: CGFloat = 16.0 / 9.0
    /// Share of the window's width the video may take while the transcript sits beside it. Past this
    /// the transcript would lose its measure, so the video stops growing and the pair centres.
    static let maximumVideoWidthRatio: CGFloat = 0.58
    /// The narrowest transcript kept, so a window too short for a large video still leaves it readable.
    static let minimumTranscriptWidth: CGFloat = 300
    /// The widest measure the transcript takes, so a very wide window does not turn a 24pt paragraph
    /// into one very long line.
    static let maximumTranscriptWidth: CGFloat = 980
    /// The smallest the video gets when the stage has no height left for it.
    static let minimumVideoHeight: CGFloat = 160

    /// Side margins, scaling with the window.
    var horizontalPadding: CGFloat {
        min(max(self.windowSize.width * 0.028, 24), 72)
    }

    /// Width the two columns share, once the margins have theirs.
    var availableWidth: CGFloat {
        max(0, self.windowSize.width - (self.horizontalPadding * 2))
    }

    /// Gap between the columns, scaling with the window.
    var columnSpacing: CGFloat {
        min(max(self.availableWidth * 0.025, 24), 48)
    }

    /// Vertical room the columns are given.
    var stageHeight: CGFloat {
        max(0, self.windowSize.height - Self.chromeHeight)
    }

    /// Width the video would take if the stage's height were the only limit on it.
    private var heightBudget: CGFloat {
        max(Self.minimumVideoHeight, self.stageHeight - Self.mediaChromeHeight)
    }

    /// Width of the video: the height the stage has left, capped by the window (and, while the
    /// transcript is beside it, by the video's share of the width and by the transcript's own floor).
    var videoWidth: CGFloat {
        guard self.availableWidth > 0 else { return 0 }

        let heightDriven = self.heightBudget * Self.videoAspectRatio
        guard self.showsTranscript else {
            return min(heightDriven, self.availableWidth)
        }

        let widthDriven = self.availableWidth * Self.maximumVideoWidthRatio
        let transcriptDriven = self.availableWidth - self.columnSpacing - Self.minimumTranscriptWidth
        return max(1, min(heightDriven, widthDriven, transcriptDriven))
    }

    /// Height of the video: its 16:9 shape at whatever width it was given.
    var videoHeight: CGFloat {
        self.videoWidth / Self.videoAspectRatio
    }

    /// Width the transcript gets: what the video leaves, within its own floor and measure.
    var transcriptWidth: CGFloat {
        guard self.showsTranscript, self.availableWidth > 0 else { return 0 }

        let leftover = self.availableWidth - self.videoWidth - self.columnSpacing
        return min(max(leftover, Self.minimumTranscriptWidth), Self.maximumTranscriptWidth)
    }

    /// Width of the whole pair, which is what the columns are centred as.
    var contentWidth: CGFloat {
        self.showsTranscript
            ? self.videoWidth + self.columnSpacing + self.transcriptWidth
            : self.videoWidth
    }
}
