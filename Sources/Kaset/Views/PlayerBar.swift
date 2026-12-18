import AppKit
import SwiftUI

// MARK: - PlayerBar

/// Player bar shown at the bottom of the content area, styled like Apple Music with Liquid Glass.
///
/// The bar is drawn **once**, by the window's content pane (`PagePaneController`), and no longer by the
/// pages. A page's own bar is part of the page, so it moved with the page on every push and pop — the
/// reader's report was that the player bar was in the slide (`PageSlideTransition`). The pane hosts it as a
/// sibling of the page's hosting view, and each page reserves its band here, inside its own stack, so the
/// page's content still ends above the bar whether it is the root or a pushed page.
@available(macOS 26.0, *)
struct PlayerBar: View {
    private static let brandAccent = PackageResourceLookup.brandAccent

    /// The bar's height, and the height of the capsule its glass — and its loading wash — are drawn in.
    private static let height: CGFloat = 52
    /// The space the bar keeps under that capsule.
    private static let bottomPadding: CGFloat = 12

    /// The band the bar occupies at the bottom of the content pane: the capsule and the space under it.
    ///
    /// The pane hosts the bar in exactly this band, and every page reserves it with ``reservedBand`` — so
    /// the two are one number rather than two that have to be kept in step.
    static let bandHeight: CGFloat = PlayerBar.height + PlayerBar.bottomPadding

    /// What a page leaves at its bottom for the bar: the band the pane draws it in.
    static var reservedBand: some View {
        Color.clear.frame(height: Self.bandHeight)
    }

    @Environment(PlayerService.self) private var playerService
    @Environment(WebKitManager.self) private var webKitManager
    @Environment(LibraryViewModel.self) private var libraryViewModel: LibraryViewModel?

    /// Namespace for glass effect morphing and unioning.
    @Namespace private var playerNamespace

    /// How long the expanded seek bar takes to arrive and to fold away again.
    private static let revealAnimation = Animation.easeOut(duration: 0.12)
    /// How wide the scrubber would like to be, and how much bar is left for the ends it does not cover.
    ///
    /// A scrubber is only worth summoning if it is long enough to aim at — 460pt is roughly a third of a
    /// wide window's bar and the length a slider wants — but never at the cost of the buttons that stay
    /// outside it: `scrubberEndRoom` is what the transport controls on the left and the actions, volume
    /// and fullscreen on the right keep, and the scrubber takes what is left on either side of the title.
    private static let preferredScrubberWidth: CGFloat = 460
    private static let scrubberEndRoom: CGFloat = 92
    /// Below this the scrubber stops being a scrubber, so a bar squeezed into a very narrow pane gives
    /// it this and lets the space at the ends go rather than growing it down to a sliver again.
    private static let minimumScrubberWidth: CGFloat = 240
    /// How far the controls the scrubber covers fade out at either end of it. This is the gradient the
    /// row dissolves into, and the reason a covered control is faded and not clipped: an edge would give
    /// the scrubber a surface of its own to sit on, and it is meant to be a part of the bar.
    private static let dissolveRamp: CGFloat = 26

    /// The bar's controls row, and the track info inside it, as measured off the layout: the row is what
    /// the scrubber is sized against (it spans the bar minus its insets) and the title is what it is
    /// centred on. Both are read in `.global`, as they are only ever compared with each other.
    @State private var controlsFrame: CGRect = .zero
    @State private var titleFrame: CGRect = .zero

    /// Whether the pointer is resting on the bar's track info.
    ///
    /// The track info is the bar's **only** hover hotspot: the expanded seek bar is a large layer to
    /// put under the pointer, so the pointer opts into it by resting on the track it seeks in, rather
    /// than by being anywhere on the bar at all.
    @State private var isHoveringTrackInfo = false

    /// Whether the pointer is on the expanded seek bar itself.
    ///
    /// Once the layer is up the pointer is over the *slider*, which is far wider than the track info it
    /// came from; without this the bar would fold the slider away from under the hand dragging it.
    @State private var isHoveringExpandedSeekBar = false

    /// Local seek value for smooth slider dragging without network calls on every change.
    @State private var seekValue: Double = 0
    @State private var isSeeking = false

    /// Local volume value for smooth slider dragging.
    @State private var volumeValue: Double = 1.0
    @State private var isAdjustingVolume = false

    var body: some View {
        self.barBody
    }

    private var barBody: some View {
        GlassEffectContainer(spacing: 0) {
            ZStack(alignment: .leading) {
                // Under the controls, over the glass: the bar's own capsule is what the wash is masked
                // to, so the bar itself looks busy and nothing the user is reaching for is covered.
                self.loadingWash

                HStack(spacing: 0) {
                    // Left section: Playback controls
                    self.playbackControls

                    Spacer()

                    // Center section: Track info — and the hotspot the seek bar is summoned from
                    self.centerSection

                    Spacer()

                    // Right section: Volume control
                    self.volumeControl
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                // Measured before the mask is applied, so the frame is the row's own; the bar's width is
                // read off it (the row spans the bar minus its insets) rather than measured separately.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    self.controlsFrame = frame
                }
                // The controls the scrubber has grown over are **dissolved, not covered**: no surface is
                // laid on the bar for the scrubber to sit on — the bar's own glass is what shows behind it
                // — and the row fades out over a gradient across the scrubber's span, so what goes with it
                // goes softly. See `controlsMask`.
                .mask(self.controlsMask)
            }
            // Pinned here rather than on the controls: the wash is a flexible layer, and an inset's
            // content is offered a tall proposal, which without this it would take.
            .frame(height: Self.height)
            // The seek bar is a *layer above* the bar rather than a column in it, which is what lets it
            // be a scrubber with something to grab — as wide as the bar can afford to lend it — instead
            // of the sliver the buttons either side of it left over. An overlay is offered the bar's size
            // and cannot give one back, so the slider's width is never the bar's minimum and hovering can
            // no longer widen the pane: the middle column it used to be had to be laid out in both hover
            // states for exactly that reason, and paid for it with a slider too small to drag.
            .overlay {
                if self.showsExpandedSeekBar {
                    self.expandedSeekBar
                }
            }
            .modifier(PlayerBarGlassModifier(namespace: self.playerNamespace))
            .animation(AppAnimation.standard, value: self.playerService.playerBarLoading)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, Self.bottomPadding)
        .background {
            // Keyboard shortcuts for media controls.
            //
            // Deliberately re-enabled while the fullscreen overlay hides and disables this bar: these key
            // equivalents are the window's media controls, and the overlay disables the whole subtree it
            // covers (which is what resigns focus so no hidden control can be activated). `allowsHitTesting`
            // keeps these invisible buttons unclickable while they are covered.
            Group {
                // Space: Play/Pause
                Button("") {
                    Task { await self.playerService.playPause() }
                }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)

                // Command + Right Arrow: Next track, or forward 30s for a podcast episode
                Button("") {
                    if self.playerService.isCurrentTrackPodcast {
                        Task { await self.seek(by: 30) }
                    } else {
                        Task { await self.playerService.next() }
                    }
                }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(self.playerService.currentEpisode != nil)
                .opacity(0)

                // Command + Left Arrow: Previous track, or back 15s for a podcast episode
                Button("") {
                    if self.playerService.isCurrentTrackPodcast {
                        Task { await self.seek(by: -15) }
                    } else {
                        Task { await self.playerService.previous() }
                    }
                }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(self.playerService.currentEpisode != nil)
                .opacity(0)

                // Command + Up Arrow: Volume up
                Button("") {
                    Task { await self.playerService.setVolume(min(1.0, self.playerService.volume + 0.1)) }
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .opacity(0)

                // Command + Down Arrow: Volume down
                Button("") {
                    Task { await self.playerService.setVolume(max(0.0, self.playerService.volume - 0.1)) }
                }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .opacity(0)
            }
            .disabled(false)
        }
        .onChange(of: self.playerService.progress) { _, newValue in
            self.syncProgressDisplay(to: newValue)
        }
        // The length and the position are one row of the bar: a restored session has both before
        // anything plays, and a length can arrive on its own once the API knows the track.
        .onChange(of: self.playerService.duration) { _, _ in
            self.syncProgressDisplay(to: self.playerService.progress)
        }
        .onChange(of: self.playerService.volume) { _, newValue in
            // Sync local volume value when not actively adjusting
            if !self.isAdjustingVolume {
                self.volumeValue = newValue
            }
        }
        .onAppear {
            // Sync local volume value from saved state on initial load
            self.volumeValue = self.playerService.volume
            // A bar that appears on a session that is already under way — a restored one waiting for
            // its first press of play, a song playing while the window was rebuilt — has to show that
            // session's position from its first frame. Everything below is written by `onChange`, which
            // never fires for a value that did not move while this bar existed, so the bar read 0:00 at
            // an empty slider until the first observation after launch.
            self.syncProgressDisplay(to: self.playerService.progress)
        }
    }

    // MARK: - Loading Wash

    /// The wash shown while the WebView is loading a page or bringing a track up.
    ///
    /// It fills the bar's glass capsule end to end and sits *under* the controls, so it never covers a
    /// button or the track it is loading: the whole bar takes on a light grey that deepens as the page
    /// comes in, which is the feedback and all of it. The capsule it is masked to is the same one the
    /// glass is drawn in, so the two cannot drift apart.
    @ViewBuilder
    private var loadingWash: some View {
        if let indicator = self.playerService.playerBarLoading {
            PlayerBarLoadingWash(indicator: indicator)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    // MARK: - Center Section (the track info, and the seek bar's hotspot)

    /// The track info at rest, and the hotspot the expanded seek bar is summoned from.
    ///
    /// A hotspot spans the track info's whole frame, not just the glyphs in it, so it is one rectangle
    /// that reads as "the track that is playing" rather than a text run the pointer has to find. It is
    /// deliberately no wider than that: the seek bar is a layer over the bar, so the pointer asks for it
    /// from the track, and only from the track.
    private var centerSection: some View {
        Group {
            // Error state display with retry option
            if case let .error(message) = playerService.state {
                self.errorView(message: message)
            } else {
                self.trackInfoView
                    .contentShape(.rect)
                    .onHover { hovering in
                        withAnimation(Self.revealAnimation) {
                            self.isHoveringTrackInfo = hovering
                        }
                    }
            }
        }
        .frame(maxWidth: 400)
        // Where the title sits, which is not the bar's middle: the scrubber is aligned to *this*, so the
        // pointer that asked for it from the track finds it under the track and not wherever the bar's
        // centre happens to be.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            self.titleFrame = frame
        }
    }

    /// Whether the seek bar — or, on a live stream, the LIVE badge — is expanded over the bar.
    ///
    /// True while the pointer is on the track info or on the layer it summoned, and for as long as a
    /// seek is in flight — a drag can leave both behind, and the slider going away under the pointer
    /// mid-drag is the one thing this must never do.
    private var showsExpandedSeekBar: Bool {
        guard self.playerService.currentTrack != nil else { return false }
        // A bar that failed and is offering Retry is not a scrubber: its middle belongs to the message.
        if case .error = self.playerService.state { return false }
        return self.isHoveringTrackInfo || self.isHoveringExpandedSeekBar || self.isSeeking
    }

    // MARK: - Expanded Seek Bar (the scrubber laid over the bar, aligned to the title)

    /// The seek bar — or, for a live stream, the LIVE badge — laid over the bar, aligned to the title.
    ///
    /// It is a scrubber, not a second bar: it takes the width the bar can lend around the track info (see
    /// ``scrubberWidth``) and sits where that track info is, rather than filling the bar or centring itself
    /// on it. The buttons it does not reach — the transport on the left, the actions, volume and fullscreen
    /// on the right — keep both their places and their clicks, which is the point of leaving the ends alone.
    ///
    /// It has no surface of its own: what it covers is dissolved out of the row instead (`controlsMask`),
    /// so the bar keeps its own glass and the scrubber reads as the bar becoming a scrubber rather than as
    /// a pill dropped on the bar — which is what it looked like with one, whatever the pill was made of.
    ///
    /// It arrives by growing out of the track info (`scale` from a little over half its width, about what
    /// the title is), so the reader watches it come rather than finding it there.
    @ViewBuilder
    private var expandedSeekBar: some View {
        if self.playerService.isCurrentItemLive {
            self.liveIndicatorView
                .offset(x: self.titleOffsetFromBarCentre)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // A label, not a target: the controls stay reachable underneath it.
                .allowsHitTesting(false)
                .transition(.opacity)
        } else if self.scrubberWidth > 0 {
            self.seekBarView
                .frame(width: self.scrubberWidth, height: Self.height)
                // The capsule is the whole scrubber's shape, not just the slider's: everything it covers is
                // the scrubber's to answer for, so a click on a dissolved button cannot get past it.
                .contentShape(.capsule)
                // Hover is this view's own shape too, which is what lets the pointer leave it for a button
                // at either end and get that button back without the scrubber staying up over it.
                .onHover { hovering in
                    withAnimation(Self.revealAnimation) {
                        self.isHoveringExpandedSeekBar = hovering
                    }
                }
                // Anchored to the title rather than to the bar: it is the track's scrubber, and the title
                // is only the bar's middle when the controls either side of it are the same width.
                .offset(x: self.titleOffsetFromBarCentre)
                // A plain fade. It arrives cross-fading with the controls dissolving under it, which
                // reads as the bar becoming a scrubber; a scale on top of that reads as a pop.
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// How far the title sits from the bar's centre — where the scrubber is centred, and how wide it may be.
    private var titleOffsetFromBarCentre: CGFloat {
        self.titleFrame.midX - self.controlsFrame.midX
    }

    /// The bar's own width, read off the controls row, which spans it minus its insets.
    private var barWidth: CGFloat {
        self.controlsFrame.width + 40
    }

    /// How wide the scrubber is where the bar can afford it.
    ///
    /// It grows about the *track info*, so what it needs is not the bar's width but the room from the title
    /// to the nearer end of the bar — half of the bar on a bar whose controls are even either side of it,
    /// and less when they are not (the actions and volume take more than the transport does). Zero until the
    /// row has been measured, which is what keeps it off the bar until there is a width to give it.
    private var scrubberWidth: CGFloat {
        guard self.controlsFrame.width > 0, self.titleFrame.width > 0 else { return 0 }
        let roomToEnd = self.barWidth / 2 - abs(self.titleOffsetFromBarCentre)
        let roomy = min(Self.preferredScrubberWidth, 2 * (roomToEnd - Self.scrubberEndRoom))
        // `roomToEnd` also caps it: a scrubber wider than the room about the title would hang off the bar.
        return min(max(Self.minimumScrubberWidth, roomy), 2 * roomToEnd - 16)
    }

    /// What is left of the bar's controls once the scrubber has grown over them.
    ///
    /// A mask, so the row keeps its layout — and with it the bar's footprint and the pane's width — while
    /// the controls under the scrubber fade out rather than being cut out. Black is shown, clear is hidden,
    /// and the two gradients at either end of the clear span are what make the dissolve a gradient: only
    /// the span's core is fully gone, so a button the scrubber only half reaches is half there, which is
    /// what the pointer sees as it arrives.
    private var controlsMask: some View {
        // The span is laid out where it will *open to*, always, and only the alpha of its core changes.
        // Animating the span's widths instead stretched its gradients as it grew, and — with the leading
        // edge fixed at the span's start — could only unfold it towards the right. A dissolve in place
        // has no width to animate and no edge to unfold from: the controls simply go, under the scrubber
        // that arrives where they were.
        let hidden = self.showsExpandedSeekBar ? 0.0 : 1.0
        let leading = self.titleFrame.midX - self.scrubberWidth / 2 - self.controlsFrame.minX
        let core = max(0, self.scrubberWidth - Self.dissolveRamp * 2)
        return HStack(spacing: 0) {
            Color.black.frame(width: max(0, leading))
            LinearGradient(colors: [.black, .black.opacity(hidden)], startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.dissolveRamp)
            Color.black.opacity(hidden).frame(width: core)
            LinearGradient(colors: [.black.opacity(hidden), .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.dissolveRamp)
            Color.black
        }
    }

    // MARK: - Live Indicator View (replaces seek bar for live streams)

    private var liveIndicatorView: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(.red)
                .frame(width: 8, height: 8)

            Text("LIVE", comment: "Label shown on the player bar when playing a live radio stream")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.red)
                .tracking(0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "Live stream"))
    }

    // MARK: - Error View

    private func errorView(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 14))

            Text(message)
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(.secondary)

            Button {
                Task {
                    if let track = playerService.currentTrack {
                        await self.playerService.play(song: track)
                    }
                }
            } label: {
                Text("Retry", comment: "Button to retry failed playback")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary)
            .clipShape(.capsule)
        }
    }

    // MARK: - Track Info View

    private var trackInfoView: some View {
        HStack(spacing: 10) {
            // Thumbnail
            CachedAsyncImage(
                url: self.playerService.currentTrack?.thumbnailURL?.highQualityThumbnailURL,
                fallbackURL: self.playerService.currentTrack?.thumbnailURL,
                identity: self.playerService.currentTrack?.videoId
            ) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: FullscreenCoverEntrance.barThumbnailCornerRadius)
                    .fill(.quaternary)
                    .overlay {
                        CassetteIcon(size: 20)
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: FullscreenCoverEntrance.barThumbnailCornerRadius))
            // The fullscreen player's cover grows out of this thumbnail, so its frame is recorded here in
            // window coordinates — the same space the player measures its own cover in.
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                FullscreenCoverOrigin.playerBarArtworkFrame = frame
            }
            // While the fullscreen player is up, its cover is the one artwork on screen — it starts and
            // lands exactly here. Drawing this thumbnail too would leave two overlapping copies that
            // merge through the move (`FullscreenCoverMotion`).
            .opacity(FullscreenCoverMotion.shared.isCoverStandingInForBarThumbnail ? 0 : 1)

            // Track info
            if let track = playerService.currentTrack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(.primary)

                    Text(track.artistsDisplay.isEmpty ? String(localized: "Unknown Artist") : track.artistsDisplay)
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 200, alignment: .leading)
            }
        }
        // What this bar was handed, next to what the service holds: the Now Playing column renders the
        // same value, so the two lines together say whether a wrong title is the value or a surface.
        .onChange(of: self.playerService.currentTrack?.title) { _, newTitle in
            DiagnosticsLogger.player.notice(
                "TRACE bar title -> '\(newTitle ?? "nil", privacy: .public)' (service: '\(self.playerService.currentTrack?.title ?? "-", privacy: .public)' / \(self.playerService.currentTrack?.videoId ?? "-", privacy: .public))"
            )
        }
    }

    // MARK: - Seek Bar View (the expanded seek bar's row)

    /// Elapsed and remaining times beside the bar, laid out inside the scrubber once it has grown into
    /// the space the bar lent it, rather than in whatever the buttons either side of the middle left
    /// over.
    ///
    /// It is the same scrubber the fullscreen player draws (``PlaybackScrubber``), so the two cannot
    /// drift apart; only the placement of its times differs, which the row shape here has always had.
    /// The row is inset by exactly the dissolve's ramp, so the times and the ends of the bar sit on the
    /// part of the span the mask clears completely, rather than over a control that is still half there.
    private var seekBarView: some View {
        PlaybackScrubber(
            value: self.$seekValue,
            duration: self.playerService.duration,
            tint: .primary,
            labelColor: .secondary,
            timePlacement: .beside,
            formatTime: self.formatTime,
            accessibilityLabel: String(localized: "Playback Position"),
            accessibilityIdentifier: AccessibilityID.PlayerBar.seekSlider,
            onEditingChanged: { editing in
                if editing {
                    // The drag owns the position until it is let go.
                    self.isSeeking = true
                } else {
                    self.performSeek()
                }
            }
        )
        .padding(.horizontal, Self.dissolveRamp)
    }

    /// Performs the actual seek operation after a scrub ends.
    private func performSeek() {
        let seekTime = self.seekValue * self.playerService.duration
        Task {
            await self.playerService.seek(to: seekTime)
            self.isSeeking = false
        }
    }

    /// Takes the service's position into the bar's own seek value, unless a drag owns it.
    ///
    /// The scrubber draws the fraction it is given and formats its own times, so there is nothing else
    /// to keep in step here.
    private func syncProgressDisplay(to progress: TimeInterval) {
        guard !self.isSeeking else { return }
        let duration = self.playerService.duration
        if duration > 0 {
            self.seekValue = progress / duration
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let totalSeconds = Int(seconds)
        let hours = totalSeconds / 3600
        let mins = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        } else {
            return String(format: "%d:%02d", mins, secs)
        }
    }

    // MARK: - Playback Controls

    private var playbackControls: some View {
        HStack(spacing: 16) {
            // Shuffle
            Button {
                self.playerService.toggleShuffle()
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(self.playerService.shuffleEnabled ? .red : .primary.opacity(0.85))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(String(localized: "Shuffle"))
            .accessibilityValue(self.playerService.shuffleEnabled ? String(localized: "On") : String(localized: "Off"))

            // Previous track, or back 15 seconds while a podcast episode is playing.
            //
            // `isCurrentTrackPodcast` — not `currentEpisode` — is the signal here: a podcast played
            // from a show page is a queued `Song` with the "podcast" artist marker and leaves
            // `currentEpisode` nil. `currentEpisode` is set only for standalone artist-page episodes
            // (live streams), which have no duration and therefore keep the track controls disabled.
            if self.playerService.isCurrentTrackPodcast {
                self.skipButton(seconds: -15, systemImage: "gobackward.15")
            } else {
                Button {
                    HapticService.playback()
                    Task {
                        await self.playerService.previous()
                    }
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.pressable)
                .disabled(self.playerService.currentEpisode != nil)
                .accessibilityLabel(String(localized: "Previous track"))
            }

            // Play/Pause
            Button {
                HapticService.playback()
                Task {
                    await self.playerService.playPause()
                }
            } label: {
                Image(systemName: self.playerService.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.primary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.pressable)
            .glassEffectID("playPause", in: self.playerNamespace)
            .accessibilityLabel(self.playerService.isPlaying ? String(localized: "Pause") : String(localized: "Play"))

            // Next track, or forward 30 seconds while a podcast episode is playing.
            if self.playerService.isCurrentTrackPodcast {
                self.skipButton(seconds: 30, systemImage: "goforward.30")
            } else {
                Button {
                    HapticService.playback()
                    Task {
                        await self.playerService.next()
                    }
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.pressable)
                .disabled(self.playerService.currentEpisode != nil)
                .accessibilityLabel(String(localized: "Next track"))
            }

            // Repeat
            Button {
                self.playerService.cycleRepeatMode()
            } label: {
                Image(systemName: self.repeatIcon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(self.playerService.repeatMode != .off ? .red : .primary.opacity(0.85))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(String(localized: "Repeat"))
            .accessibilityValue(self.repeatAccessibilityValue)
        }
    }

    /// A rewind/forward button used in place of the previous/next controls while a podcast
    /// episode is playing, mirroring the transport row of the fullscreen podcast view.
    private func skipButton(seconds: Int, systemImage: String) -> some View {
        Button {
            HapticService.playback()
            Task {
                await self.seek(by: seconds)
            }
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.primary)
        }
        .buttonStyle(.pressable)
        .disabled(self.playerService.duration <= 0)
        .accessibilityLabel(
            seconds < 0
                ? String(localized: "Back 15 Seconds")
                : String(localized: "Forward 30 Seconds")
        )
    }

    /// Seeks relative to the current position, clamped to the episode's bounds.
    private func seek(by seconds: Int) async {
        guard self.playerService.duration > 0 else { return }
        let target = max(0, min(self.playerService.duration, self.playerService.progress + Double(seconds)))
        await self.playerService.seek(to: target)
    }

    private var repeatIcon: String {
        switch self.playerService.repeatMode {
        case .off, .all:
            "repeat"
        case .one:
            "repeat.1"
        }
    }

    private var repeatAccessibilityValue: String {
        switch self.playerService.repeatMode {
        case .off:
            String(localized: "Off")
        case .all:
            String(localized: "All")
        case .one:
            String(localized: "One")
        }
    }

    // MARK: - Volume Control

    private var volumeControl: some View {
        HStack(spacing: 8) {
            // Like/Dislike/Library actions
            self.actionButtons


            Divider()
                .frame(height: 20)
                .padding(.horizontal, 4)

            Image(systemName: self.volumeIcon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
                .frame(width: 18)

            // Volume slider with immediate updates
            Slider(value: self.$volumeValue, in: 0 ... 1) { editing in
                if editing {
                    // User started dragging
                    self.isAdjustingVolume = true
                } else {
                    // User finished dragging/clicking - apply volume change
                    self.isAdjustingVolume = false
                    // Always apply volume when interaction ends to ensure WebView is synced
                    Task {
                        await self.playerService.setVolume(self.volumeValue)
                    }
                }
            }
            .frame(width: 80)
            .controlSize(.small)
            .tint(Self.brandAccent)
            .onChange(of: self.volumeValue) { oldValue, newValue in
                // Apply volume changes in real-time during dragging for immediate feedback
                if self.isAdjustingVolume {
                    Task {
                        await self.playerService.setVolume(newValue)
                    }
                }
            }
            

            // Cast button
            CastButton()
        }
    }

    // MARK: - Action Buttons (Like/Dislike/Lyrics/Queue)

    private var actionButtons: some View {
        @Bindable var player = self.playerService

        return HStack(spacing: 12) {
            // An episode is not a song: it has no like of its own and no playlist row to land in, so
            // the transport keeps only the actions it can answer.
            if !self.playerService.isCurrentTrackPodcast {
                // Dislike button
                Button {
                    HapticService.toggle()
                    self.playerService.dislikeCurrentTrack()
                } label: {
                    Image(systemName: self.playerService.currentTrackLikeStatus == .dislike
                        ? "hand.thumbsdown.fill"
                        : "hand.thumbsdown")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(self.playerService.currentTrackLikeStatus == .dislike ? .red : .primary.opacity(0.85))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.pressable)
                .symbolEffect(.bounce, value: self.playerService.currentTrackLikeStatus == .dislike)
                .accessibilityLabel(String(localized: "Dislike"))
                .accessibilityValue(self.playerService.currentTrackLikeStatus == .dislike ? String(localized: "Disliked") : String(localized: "Not disliked"))
                .disabled(self.playerService.currentTrack == nil)

                // Like button
                Button {
                    HapticService.toggle()
                    self.playerService.likeCurrentTrack()
                } label: {
                    Image(systemName: self.playerService.currentTrackLikeStatus == .like
                        ? "hand.thumbsup.fill"
                        : "hand.thumbsup")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(self.playerService.currentTrackLikeStatus == .like ? .red : .primary.opacity(0.85))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.pressable)
                .symbolEffect(.bounce, value: self.playerService.currentTrackLikeStatus == .like)
                .accessibilityLabel(String(localized: "Like"))
                .accessibilityValue(self.playerService.currentTrackLikeStatus == .like ? String(localized: "Liked") : String(localized: "Not liked"))
                .disabled(self.playerService.currentTrack == nil)

                // Add to Playlist button
                if let currentTrack = self.playerService.currentTrack,
                   let client = self.libraryViewModel?.client ?? self.playerService.ytMusicClient
                {
                    AddToPlaylistPopoverButton(
                        song: currentTrack,
                        client: client,
                        libraryViewModel: self.libraryViewModel,
                        preferredLikeStatus: self.playerService.currentTrackLikeStatus,
                        icon: "plus.circle",
                        iconSize: 15,
                        usePressableStyle: true
                    )
                    .accessibilityLabel(String(localized: "Add to Playlist"))
                }
            }

            if !self.playerService.showFullscreenNowPlaying {
                // Lyrics button — the transcript's button on an episode, which has no lyrics to show:
                // it opens the column's transcript page rather than the lyric sheet.
                Button {
                    withAnimation(AppAnimation.standard) {
                        if self.playerService.isNowPlayingSidebarEnabled {
                            self.playerService.toggleNowPlayingSidebar(
                                page: self.playerService.isCurrentTrackPodcast ? .transcript : .lyrics
                            )
                        } else {
                            player.showLyrics.toggle()
                        }
                    }
                } label: {
                    Image(systemName: self.playerService.isCurrentTrackPodcast ? "text.bubble" : "quote.bubble")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(self.playerService.isLyricsPanelActive ? .red : .primary.opacity(0.85))
                }
                .buttonStyle(.pressable)
                .glassEffectID("lyrics", in: self.playerNamespace)
                .accessibilityIdentifier(AccessibilityID.PlayerBar.lyricsButton)
                .accessibilityLabel(self.lyricsButtonLabel)
                .accessibilityValue(self.playerService.isLyricsPanelActive ? String(localized: "Showing") : String(localized: "Hidden"))

                // Queue button
                Button {
                    withAnimation(AppAnimation.standard) {
                        if self.playerService.isNowPlayingSidebarEnabled {
                            self.playerService.toggleNowPlayingSidebar(page: .queue)
                        } else {
                            player.showQueue.toggle()
                        }
                    }
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(self.playerService.isQueuePanelActive ? .red : .primary.opacity(0.85))
                }
                .buttonStyle(.pressable)
                .glassEffectID("queue", in: self.playerNamespace)
                .accessibilityIdentifier(AccessibilityID.PlayerBar.queueButton)
                .accessibilityLabel(String(localized: "Queue"))
                .accessibilityValue(self.playerService.isQueuePanelActive ? String(localized: "Showing") : String(localized: "Hidden"))

            }

            // Fullscreen now-playing button
            Button {
                DiagnosticsLogger.player.debug(
                    "Fullscreen button clicked, toggling showFullscreenNowPlaying from \(self.playerService.showFullscreenNowPlaying)"
                )
                // Written **without** an animation, like every other route into the player (the key, the
                // menu, the player's own close). The move is the player's own: its cover and its chrome
                // animate from its local state. An animated write made the window animate the change as
                // well, which moved the titlebar row and the three window buttons with it (ADR-0072).
                player.showFullscreenNowPlaying.toggle()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(self.playerService.showFullscreenNowPlaying ? .red : .primary.opacity(0.85))
            }
            .buttonStyle(.pressable)
            .glassEffectID("fullscreenNowPlaying", in: self.playerNamespace)
            .accessibilityIdentifier(AccessibilityID.PlayerBar.videoButton)
            .accessibilityLabel(
                self.playerService.isCurrentTrackPodcast
                    ? String(localized: "Fullscreen Podcast")
                    : String(localized: "Fullscreen Now Playing")
            )
            .help(
                self.playerService.isCurrentTrackPodcast
                    ? String(localized: "Fullscreen Podcast")
                    : String(localized: "Fullscreen Now Playing")
            )
            .accessibilityValue(self.playerService.showFullscreenNowPlaying ? String(localized: "On") : String(localized: "Off"))
        }
    }

    /// What the lyrics button names: the lyric sheet, or — on an episode — the transcript it opens.
    private var lyricsButtonLabel: String {
        self.playerService.isCurrentTrackPodcast
            ? String(localized: "Transcript")
            : String(localized: "Lyrics")
    }

    private var volumeIcon: String {
        let currentVolume = self.isAdjustingVolume ? self.volumeValue : self.playerService.volume
        if currentVolume == 0 {
            return "speaker.slash.fill"
        } else if currentVolume < 0.5 {
            return "speaker.wave.1.fill"
        } else {
            return "speaker.wave.2.fill"
        }
    }
}

// MARK: - PlayerBarGlassModifier

/// Applies the player bar's Liquid Glass treatment.
@available(macOS 26.0, *)
private struct PlayerBarGlassModifier: ViewModifier {
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        content
            .glassEffect(.regular.interactive(), in: .capsule)
            .glassEffectID("playerBar", in: self.namespace)
    }
}

@available(macOS 26.0, *)
#Preview {
    PlayerBar()
        .environment(PlayerService())
        .environment(WebKitManager.shared)
        .environment(CastService())
        .frame(width: 600)
        .padding()
        .background(Color(nsColor: .windowBackgroundColor))
}
