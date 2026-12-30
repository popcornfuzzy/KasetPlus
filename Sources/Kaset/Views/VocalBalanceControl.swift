import SwiftUI

/// The fullscreen player's right-edge control: a vertical liquid-glass pill that holds the vocal
/// balance button and the exit button, with the balance slider opening beside it.
///
/// Off, the vocal button asks to download the model — it is not shipped with the app — in an
/// inline glass notice beside the pill, then separates the playing song with download and
/// separation progress drawn as a wash inside the working pill. On, the slider opens to the left of
/// the pill, drawn like the iOS Control Center volume slider; the centre plays the song unchanged.
///
/// See docs/adr/0081-vocal-separation.md.
@available(macOS 26.0, *)
struct VocalBalanceControl: View {
    @Environment(VocalSeparationService.self) private var service
    @State private var showsDownloadPrompt = false
    /// The exit button's action, owned by the fullscreen view this control sits in.
    let onClose: () -> Void

    var body: some View {
        @Bindable var service = self.service
        VocalBalanceView(
            phase: self.service.phase,
            balance: $service.balance,
            isModelInstalled: self.service.isModelInstalled,
            isHoldingPlayback: self.service.isHoldingPlayback,
            errorMessage: self.service.errorMessage,
            showsDownloadPrompt: self.$showsDownloadPrompt,
            onVocalTap: { self.service.toggle() },
            onDownload: { self.service.toggle() },
            onPauseDownload: { self.service.pauseModelDownload() },
            onResumeDownload: { self.service.resumeModelDownload() },
            onClose: self.onClose
        )
    }
}

/// The pill and its slider, drawn from plain values.
///
/// `VocalBalanceControl` feeds them from the separation service; the canvas preview
/// (`VocalBalancePreviewCanvas`) and the tests feed them from their own state, so every phase can
/// be looked at without a song.
@available(macOS 26.0, *)
struct VocalBalanceView: View {
    let phase: VocalSeparationService.Phase
    @Binding var balance: Double
    let isModelInstalled: Bool
    /// Whether live capture holds the song silent until the first separated audio is ready.
    let isHoldingPlayback: Bool
    let errorMessage: String?
    @Binding var showsDownloadPrompt: Bool
    let onVocalTap: () -> Void
    let onDownload: () -> Void
    let onPauseDownload: () -> Void
    let onResumeDownload: () -> Void
    let onClose: () -> Void

    private var isActive: Bool {
        self.phase == .active
    }

    /// Whether the service is downloading or separating and the button cancels instead.
    private var isWorking: Bool {
        switch self.phase {
        case .downloadingModel, .preparingAudio, .separating: true
        case .idle, .modelDownloadPaused, .active: false
        }
    }

    /// Whether the model download is paused and the pill offers Resume.
    private var isPaused: Bool {
        if case .modelDownloadPaused = self.phase { return true }
        return false
    }

    /// Whether the service is downloading the model and the pill offers Pause.
    private var isDownloadingModel: Bool {
        if case .downloadingModel = self.phase { return true }
        return false
    }

    /// The progress of a paused model download.
    private var pausedProgress: Double? {
        if case let .modelDownloadPaused(progress) = self.phase { return progress }
        return nil
    }

    /// Whether the inline download notice is up: only while no model is installed and nothing runs.
    private var isAskingToDownload: Bool {
        self.showsDownloadPrompt && self.phase == .idle && !self.isModelInstalled
    }

    var body: some View {
        // Tight spacing: the gap between the pill and the slider reads as one thin seam.
        GlassEffectContainer(spacing: 5) {
            HStack(alignment: .center, spacing: 5) {
                if self.isActive {
                    self.sliderPanel
                } else if self.isAskingToDownload {
                    self.downloadNotice
                } else if let message = self.errorMessage {
                    self.statusPill {
                        MaxWidthHugLayout(maxWidth: 220) {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.leading)
                        }
                    }
                } else if self.isHoldingPlayback, self.isWorking {
                    self.holdingPill
                } else if self.isPaused {
                    self.pausedPill
                } else if self.isWorking {
                    self.workingPill
                }
                self.pill
            }
        }
        // Liquid Glass materialises in place; sliding a glass shape across another read badly.
        .glassEffectTransition(.materialize)
        .animation(.smooth(duration: 0.3), value: self.isActive)
        .animation(.smooth(duration: 0.3), value: self.isWorking)
        .animation(.smooth(duration: 0.3), value: self.isPaused)
        .animation(.smooth(duration: 0.3), value: self.isHoldingPlayback)
        .animation(.smooth(duration: 0.3), value: self.isAskingToDownload)
    }

    /// The mic button: with no model it opens the inline download notice instead of separating.
    private func vocalTapped() {
        if self.phase == .idle, !self.isModelInstalled {
            withAnimation(.smooth(duration: 0.3)) {
                self.showsDownloadPrompt.toggle()
            }
        } else {
            self.onVocalTap()
        }
    }

    // MARK: - Pill

    private var pill: some View {
        VStack(spacing: 2) {
            self.closeButton
            Rectangle()
                .fill(.white.opacity(0.18))
                .frame(width: 20, height: 1)
                .accessibilityHidden(true)
            self.vocalButton
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .glassEffect(.regular.tint(.black.opacity(0.25)).interactive(), in: .capsule)
    }

    private var vocalButton: some View {
        Button(action: self.vocalTapped) {
            Group {
                if self.isWorking {
                    SidebarSpinner(side: 12)
                } else {
                    Image(systemName: "music.mic")
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(self.helpText)
        .accessibilityLabel(self.accessibilityLabel)
        .accessibilityIdentifier(AccessibilityID.FullscreenNowPlaying.vocalBalanceButton)
    }

    private var closeButton: some View {
        Button(action: self.onClose) {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Exit Fullscreen Now Playing"))
        .accessibilityLabel(String(localized: "Exit Fullscreen Now Playing"))
    }

    // MARK: - Slider

    private var sliderPanel: some View {
        VStack(spacing: 8) {
            Image(systemName: "music.mic")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .accessibilityHidden(true)
            VocalBalanceSlider(value: self.$balance)
            Image(systemName: "music.note")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .glassEffect(.regular.tint(.black.opacity(0.25)).interactive(), in: .capsule)
    }

    /// A pill beside the buttons, the shape and glass every notice in this control shares.
    ///
    /// With a `progress`, the pill itself is the progress bar (see ``VocalBalanceProgressWash``):
    /// the fill sweeps the whole capsule and no separate bar is added. The wash is a background
    /// under the label, so the glass shows it and draws the label over it; the empty part of the
    /// wash is clear, so the pill's background is the same dark glass as every other pill.
    private func statusPill(progress: Double? = nil, @ViewBuilder content: () -> some View) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background {
                if let progress {
                    VocalBalanceProgressWash(progress: progress)
                }
            }
            .glassEffect(.regular.tint(.black.opacity(0.25)), in: .capsule)
    }

    /// Live capture silences the song until the first delayed segment is ready: the pill says
    /// that the song is paused and when it starts again, so the silence is expected.
    private var holdingPill: some View {
        self.statusPill {
            HStack(alignment: .center, spacing: 8) {
                SidebarSpinner(side: 11)
                MaxWidthHugLayout(maxWidth: 220) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Starting vocal balance…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                        Text("The song is paused while the first part is separated. It starts again in about 12 seconds.")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.leading)
                    }
                }
            }
        }
    }

    /// Working progress: the pill's wash is the bar when there is a fraction, the spinner says
    /// "waiting" when there is not. While the model downloads, a Pause button sits beside the
    /// percentage.
    private var workingPill: some View {
        self.statusPill(progress: self.workingProgress) {
            HStack(spacing: 6) {
                if self.workingProgress == nil {
                    SidebarSpinner(side: 11)
                }
                Text(self.workingLabel)
                if let progress = self.workingProgress {
                    Text(verbatim: "\(Int((progress * 100).rounded()))%")
                        .monospacedDigit()
                }
                if self.isDownloadingModel {
                    self.pillButton(
                        "pause.fill",
                        label: String(localized: "Pause"),
                        action: self.onPauseDownload
                    )
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
        }
    }

    /// Paused download: the wash holds at the paused percentage and a Resume button continues
    /// the download from where it stopped.
    private var pausedPill: some View {
        self.statusPill(progress: self.workingProgress) {
            HStack(spacing: 6) {
                Text("Download paused")
                if let progress = self.workingProgress {
                    Text(verbatim: "\(Int((progress * 100).rounded()))%")
                        .monospacedDigit()
                }
                self.pillButton(
                    "play.fill",
                    label: String(localized: "Resume"),
                    action: self.onResumeDownload
                )
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
        }
    }

    /// A small round icon button inside a status pill: a pause glyph while the model downloads, a
    /// play glyph on the paused pill.
    private func pillButton(
        _ systemImage: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(.white.opacity(0.18)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    /// The notice's inset around its buttons.
    private static let noticePadding: CGFloat = 12
    /// The notice buttons' height: their capsule corners are half of it.
    private static let noticeButtonHeight: CGFloat = 28
    private static let noticeButtonCornerRadius: CGFloat = Self.noticeButtonHeight / 2
    /// Concentric corners: the outer corner is the button's corner plus the padding between them,
    /// so the notice's curve and the button's curve share one centre.
    private static let noticeCornerRadius: CGFloat = Self.noticeButtonCornerRadius + Self.noticePadding

    /// The download question, inline as a notice beside the pill rather than a system alert over
    /// the whole window: the text on top, the two capsule buttons under it filling its width.
    private var downloadNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Download Vocal Separation Model?")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                Text("About 200 MB. Downloaded once and kept on this Mac.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button {
                    withAnimation(.smooth(duration: 0.3)) { self.showsDownloadPrompt = false }
                } label: {
                    self.noticeLabel("Cancel", filled: false)
                }
                .buttonStyle(.plain)
                Button {
                    withAnimation(.smooth(duration: 0.3)) { self.showsDownloadPrompt = false }
                    self.onDownload()
                } label: {
                    self.noticeLabel("Download", filled: true)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(Self.noticePadding)
        .frame(width: 240, alignment: .leading)
        .glassEffect(
            .regular.tint(.black.opacity(0.25)).interactive(),
            in: RoundedRectangle(cornerRadius: Self.noticeCornerRadius, style: .continuous)
        )
    }

    private func noticeLabel(_ title: LocalizedStringKey, filled: Bool) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(filled ? Color.black.opacity(0.9) : Color.white)
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity)
            .frame(height: Self.noticeButtonHeight)
            .background(Capsule().fill(filled ? Color.white.opacity(0.92) : Color.white.opacity(0.16)))
            .contentShape(Capsule())
    }

    private var workingLabel: String {
        switch self.phase {
        case .downloadingModel:
            String(localized: "Downloading model…")
        case .modelDownloadPaused:
            String(localized: "Download paused")
        case .preparingAudio:
            String(localized: "Preparing audio…")
        case .separating:
            String(localized: "Separating vocals…")
        case .idle, .active:
            String(localized: "Vocals")
        }
    }

    private var workingProgress: Double? {
        switch self.phase {
        case let .downloadingModel(progress), let .separating(progress):
            progress
        case let .modelDownloadPaused(progress):
            progress
        case .idle, .preparingAudio, .active:
            nil
        }
    }

    private var helpText: String {
        if self.isActive {
            return String(localized: "Turn vocal balance off")
        }
        if self.isWorking {
            return String(localized: "Cancel vocal separation")
        }
        if self.isPaused {
            return String(localized: "Stop the model download")
        }
        if self.isModelInstalled {
            return String(localized: "Separate the vocals and music of this song")
        }
        return String(localized: "Download the model to separate vocals and music")
    }

    private var accessibilityLabel: String {
        if self.isActive {
            return String(localized: "Turn vocal balance off")
        }
        return String(localized: "Vocal balance")
    }
}

/// A single text that takes its single-line width, capped at `maxWidth`, and wraps past it, so
/// a short error pill hugs its label while a long one still wraps instead of growing or clipping.
@available(macOS 26.0, *)
private struct MaxWidthHugLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let width = min(text.sizeThatFits(.unspecified).width, self.maxWidth)
        let fitted = text.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width, height: fitted.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let text = subviews.first else { return }
        text.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

/// The wash a working pill wears while the model downloads or the song separates, drawn like the
/// player bar's loading wash: the pill's own capsule is the mask and the wash fills it from the
/// leading end under the label, so the pill itself is the progress bar.
@available(macOS 26.0, *)
private struct VocalBalanceProgressWash: View {
    let progress: Double

    /// The fill in the pill's white. The empty part stays clear, so the pill keeps the same dark
    /// glass as every other pill; the fill is a light wash that reads on that glass.
    private static let filledOpacity = 0.24

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Color.clear
                Color.white.opacity(Self.filledOpacity)
                    // A sliver at the very start, like the player bar's wash.
                    .frame(width: max(8, proxy.size.width * min(1, max(0, self.progress))))
                    .animation(AppAnimation.standard, value: self.progress)
            }
            .mask(Capsule())
        }
        .accessibilityHidden(true)
    }
}

/// The vertical balance slider, drawn like the iOS Control Center volume slider: a capsule that
/// fills from the bottom to the current value. 0 (music only) is the bottom, 1 (vocals only) the
/// top.
@available(macOS 26.0, *)
private struct VocalBalanceSlider: View {
    @Binding var value: Double

    private let trackWidth: CGFloat = 30
    private let trackHeight: CGFloat = 148
    /// Distance from the centre at which the slider snaps to the original mix.
    private let snapRange = 0.04

    /// Whether the slider rests on the original mix: the dot marking the centre is hidden then.
    private var isAtOriginal: Bool {
        abs(self.value - VocalBalanceGains.original) <= self.snapRange
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Capsule()
                .fill(.white.opacity(0.24))
            Rectangle()
                .fill(.white.opacity(0.92))
                .frame(height: self.trackHeight * max(0, min(1, self.value)))
        }
        // The fill is masked by the track pill, so it never sticks out past the rounded ends.
        .clipShape(Capsule())
        .overlay {
            Circle()
                .fill(.white.opacity(0.65))
                .frame(width: 5, height: 5)
                .opacity(self.isAtOriginal ? 0 : 1)
                .animation(.easeOut(duration: 0.15), value: self.isAtOriginal)
                .allowsHitTesting(false)
        }
        .frame(width: self.trackWidth, height: self.trackHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    let fraction = 1 - (gesture.location.y / self.trackHeight)
                    let wasAtOriginal = self.isAtOriginal
                    self.value = self.snapped(max(0, min(1, Double(fraction))))
                    // One tap each way across the snap zone, like a detent.
                    if wasAtOriginal != self.isAtOriginal {
                        HapticService.sliderSnap()
                    }
                }
        )
        // Double-click snaps back to the original mix.
        .simultaneousGesture(
            TapGesture(count: 2)
                .onEnded {
                    if !self.isAtOriginal {
                        HapticService.sliderSnap()
                    }
                    withAnimation(.smooth(duration: 0.2)) {
                        self.value = VocalBalanceGains.original
                    }
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Vocal balance"))
        .accessibilityValue(self.accessibilityValue)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                self.value = self.snapped(min(1, self.value + 0.05))
            case .decrement:
                self.value = self.snapped(max(0, self.value - 0.05))
            @unknown default:
                break
            }
        }
        .accessibilityAction(named: Text("Reset to Original Mix")) {
            self.value = VocalBalanceGains.original
        }
        .accessibilityIdentifier(AccessibilityID.FullscreenNowPlaying.vocalBalanceSlider)
    }

    private var accessibilityValue: Text {
        if self.isAtOriginal {
            return Text("Original mix, 50%")
        }
        return Text("\((Int((max(0, min(1, self.value)) * 100).rounded())))%")
    }

    /// Snaps to the original mix near the centre, marked by the dot on the track.
    private func snapped(_ candidate: Double) -> Double {
        abs(candidate - VocalBalanceGains.original) <= self.snapRange
            ? VocalBalanceGains.original
            : candidate
    }
}
