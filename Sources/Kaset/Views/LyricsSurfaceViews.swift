import SwiftUI

// MARK: - LyricsClockReader

/// Draws a lyric sheet against the live playback clock, and keeps the clock stream to itself.
///
/// The position arrives from the hidden WebView's lyrics poll ten times a second
/// (`PlayerService.currentTimeMs`). A sheet needs it; the surface *around* a sheet does not — a
/// panel's glass, a column's artwork and cards, the fullscreen player's backdrop do not change with
/// playback — so the surface that read the stream itself was rebuilt ten times a second to hand a
/// sheet a number only the sheet uses.
///
/// This is the leaf that reads it. `Observation` tracks a property per view body, so the
/// invalidation stops here: the sheet is rebuilt with the position, and everything above it is left
/// alone. The fullscreen flag is read here for the same reason — whether the player is presented is
/// not a reason to rebuild the window behind it, and it is what tells a sheet it is covered.
@available(macOS 26.0, *)
struct LyricsClockReader<Content: View>: View {
    @Environment(PlayerService.self) private var playerService
    @ViewBuilder let content: (_ currentTimeMs: Int, _ isPlaying: Bool, _ isFullscreenPresented: Bool) -> Content

    var body: some View {
        self.content(
            self.playerService.currentTimeMs,
            self.playerService.isPlaying,
            self.playerService.showFullscreenNowPlaying
        )
    }
}

// MARK: - LyricsStateView

/// The state a lyric surface shows when it has no sheet to draw: loading, no track, or no lyrics.
///
/// Shared by the classic lyrics panel and the Now Playing sidebar so both state the same things the
/// same way — the same wording, the same icons, the same provider name — with `compact` shrinking the
/// type for the sidebar's three-line preview. Extracted from `LyricsView`; see ADR-0029.
@available(macOS 26.0, *)
struct LyricsStateView: View {
    /// Icon above the title, or `nil` while loading, when a progress indicator takes its place.
    let icon: String?
    let title: String
    let message: String?
    var isLoading = false
    /// Smaller type and spacing for the sidebar's preview.
    var compact = false

    var body: some View {
        VStack(spacing: self.compact ? 8 : 12) {
            if self.isLoading {
                // Pure SwiftUI spinner: the AppKit-backed `ProgressView` (`NSProgressIndicator`)
                // crashes when its `setFont:` invalidates intrinsic content size from inside
                // a layout pass re-entered by a mid-layout height change (crash 20:23 17.10).
                // This draws no AppKit view, so it cannot re-enter constraint resolution.
                SidebarSpinner(side: self.compact ? 16 : 20)
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: self.compact ? 26 : 40))
                    .foregroundStyle(.tertiary)
            }

            Text(self.title)
                .font(self.compact ? .subheadline : .headline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let message {
                Text(message)
                    .font(self.compact ? .caption : .subheadline)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, self.compact ? 12 : 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - LyricsSkeletonView

/// The loading state of every lyric surface: a mock sheet whose rows are shaped like the sheet the
/// surface draws, so the swap to the real lyrics lands in place instead of jumping from a centered
/// spinner.
///
/// One `TimelineView` sweeps the whole block (one highlight over all rows, not one timeline per row),
/// and the row pattern is fixed so no re-render or track change reshuffles it. All enter and leave
/// animation belongs to the surface's transition (`LyricsSurfaceMotion.skeletonSwap`), so the
/// skeleton and the arriving sheet crossfade in the same transaction — including a load that
/// finishes in a single frame. Reduced motion drops the sweep and leaves static bars.
@available(macOS 26.0, *)
struct LyricsSkeletonView: View {
    /// The sheet this skeleton is standing in for: the panel's text colours, the sidebar preview's
    /// window, the fullscreen player's white on artwork.
    var palette: LyricsSheetPalette = .panel
    /// A line size this surface draws at instead of its palette's (the Now Playing lyric page).
    var lineFontSize: CGFloat?
    /// The sidebar preview's three-line window: bars only, no status caption.
    var compact = false
    /// The status under the bars, and what accessibility reads out while the sheet is missing.
    var statusTitle: String? = String(localized: "Loading lyrics...", comment: "Lyrics panel loading state")
    /// The provider being searched, when one is.
    var statusMessage: String?

    private struct Row: Sendable {
        let width: CGFloat
        let backingWidth: CGFloat?
        let emphasis: Double
    }

    /// The line being sung, in the middle of the block, and its backing vocal.
    private static let centerRow = Row(width: 0.96, backingWidth: 0.44, emphasis: 1.0)

    /// Fixed rows around the middle, nearest first: long and short lines and two backing vocals.
    /// The block grows outward from the centre to fill a tall surface, and never reshuffles.
    private static let nearRows: [Row] = [
        Row(width: 0.84, backingWidth: nil, emphasis: 0.72),
        Row(width: 0.66, backingWidth: nil, emphasis: 0.72),
        Row(width: 0.58, backingWidth: nil, emphasis: 0.56),
        Row(width: 0.88, backingWidth: 0.32, emphasis: 0.56),
        Row(width: 0.92, backingWidth: 0.36, emphasis: 0.44),
        Row(width: 0.54, backingWidth: nil, emphasis: 0.44),
        Row(width: 0.74, backingWidth: nil, emphasis: 0.34),
        Row(width: 0.78, backingWidth: nil, emphasis: 0.34),
    ]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Seconds for the highlight to sweep the rows once.
    private static let sweepPeriod: TimeInterval = 1.6

    private var fontSize: CGFloat { self.lineFontSize ?? self.palette.lineFontSize }
    private var rowHeight: CGFloat { self.fontSize * 1.2 + self.palette.rowVerticalPadding * 2 }
    private var rowSpacing: CGFloat { max(self.palette.rowSpacing, self.palette.stackingSpacing) }
    private var leadBarHeight: CGFloat { max(6, self.fontSize * 0.72) }
    private var backingBarHeight: CGFloat {
        max(4, self.leadBarHeight * self.palette.backgroundFontScale + self.palette.backgroundFontInset)
    }

    var body: some View {
        VStack(spacing: 0) {
            self.rowsArea
            if !self.compact, let title = self.statusTitle {
                self.statusCaption(title: title, message: self.statusMessage)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(self.statusTitle ?? String(localized: "Loading lyrics..."))
        .accessibilityValue(self.statusMessage ?? "")
    }

    private var rowsArea: some View {
        GeometryReader { proxy in
            let contentWidth = max(0, proxy.size.width - self.palette.horizontalPadding - self.palette.trailingPadding)
            let rows = self.rows(fittingHeight: proxy.size.height)
            Group {
                if self.reduceMotion {
                    self.rowsView(rows, contentWidth: contentWidth, progress: nil)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                        self.rowsView(rows, contentWidth: contentWidth, progress: self.progress(at: timeline.date))
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
            .clipped()
        }
    }

    /// Enough rows to fill the surface, always odd so one row sits in the middle and carries the
    /// emphasis. A short preview keeps the nine-row block; a tall page fills its whole height so the
    /// skeleton looks like the sheet that will replace it.
    private func rows(fittingHeight: CGFloat) -> [Row] {
        let pitch = max(self.rowHeight + self.rowSpacing, 1)
        let fitting = max(9, Int(ceil(fittingHeight / pitch)))
        let count = fitting.isMultiple(of: 2) ? fitting + 1 : fitting
        let half = count / 2
        return (-half ... half).map { offset in
            guard offset != 0 else { return Self.centerRow }
            let step = (abs(offset) - 1) % 4
            let slot = step * 2 + (offset < 0 ? 0 : 1)
            return Self.nearRows[slot]
        }
    }

    private func rowsView(_ rows: [Row], contentWidth: CGFloat, progress: Double?) -> some View {
        VStack(alignment: .leading, spacing: self.rowSpacing) {
            ForEach(rows.indices, id: \.self) { index in
                self.row(rows[index], contentWidth: contentWidth, progress: progress)
            }
        }
        .frame(width: contentWidth, alignment: .leading)
    }

    private func row(_ row: Row, contentWidth: CGFloat, progress: Double?) -> some View {
        VStack(alignment: .leading, spacing: self.palette.stackingSpacing) {
            self.bar(width: contentWidth * row.width, height: self.leadBarHeight, emphasis: row.emphasis, progress: progress)
            if let backing = row.backingWidth {
                self.bar(
                    width: contentWidth * backing,
                    height: self.backingBarHeight,
                    emphasis: row.emphasis * 0.65,
                    progress: progress
                )
            }
        }
        .frame(width: contentWidth, height: self.rowHeight, alignment: .leading)
    }

    private func bar(width: CGFloat, height: CGFloat, emphasis: Double, progress: Double?) -> some View {
        Capsule(style: .continuous)
            .fill(self.palette.leadColor.opacity(0.08 + 0.07 * emphasis))
            .overlay {
                if let progress {
                    Capsule(style: .continuous)
                        .fill(self.sweep(progress: progress, emphasis: emphasis))
                }
            }
            .frame(width: max(0, width), height: height)
    }

    private func sweep(progress: Double, emphasis: Double) -> LinearGradient {
        let startX = -1.0 + progress * 3.0
        return LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: self.palette.leadColor.opacity(0.16 + 0.10 * emphasis), location: 0.5),
                .init(color: .clear, location: 1.0),
            ],
            startPoint: UnitPoint(x: startX, y: 0.5),
            endPoint: UnitPoint(x: startX + 1.0, y: 0.5)
        )
    }

    private func progress(at date: Date) -> Double {
        let elapsed = date.timeIntervalSinceReferenceDate
        return elapsed.truncatingRemainder(dividingBy: Self.sweepPeriod) / Self.sweepPeriod
    }

    private func statusCaption(title: String, message: String?) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(self.palette.leadColor.opacity(0.65))
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(self.palette.leadColor.opacity(0.45))
            }
        }
        .multilineTextAlignment(.center)
    }
}

// MARK: - LyricsSurfaceMotion

/// One set of timings for a lyric surface swapping its skeleton for its sheet, so the classic panel,
/// the Now Playing column and the fullscreen player arrive the same way.
@available(macOS 26.0, *)
enum LyricsSurfaceMotion {
    /// How long the sheet takes to arrive and the skeleton to leave.
    static let reveal = Animation.smooth(duration: 0.35)

    /// The sheet arriving in place of its skeleton: it rises a few points and fades in. Reduced
    /// motion keeps the fade and drops the move.
    static func contentReveal(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: 0, y: 8)),
            removal: .opacity
        )
    }

    /// The skeleton arriving while a song loads (and leaving when its sheet arrives): a fade with a
    /// small settle, timed like ``contentReveal`` so the two crossfade in one transaction.
    static func skeletonSwap(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: 0, y: 4)),
            removal: .opacity
        )
    }

    /// The searching caption entering or leaving. The caller puts this on the stack that holds the
    /// caption and its sheet (never on a transparent `Group`), so the sheet below moves with it.
    static let searchingCaption = Animation.smooth(duration: 0.4)
}

// MARK: - SidebarSpinner

/// Indeterminate spinner drawn with pure SwiftUI shapes (no `NSProgressIndicator`).
struct SidebarSpinner: View {
    var side: CGFloat = 20
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.72)
            .stroke(.tertiary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: self.side, height: self.side)
            .rotationEffect(.degrees(self.spinning ? 360 : 0))
            .animation(
                .linear(duration: 0.9).repeatForever(autoreverses: false),
                value: self.spinning
            )
            .onAppear { self.spinning = true }
            .accessibilityLabel(String(localized: "Loading"))
    }
}

// MARK: - LyricsSearchingCaption

/// The caption a lyric surface shows while a lower-fidelity result is on screen and a better one may
/// still arrive from another provider.
///
/// The animation belongs on the stack that holds the caption and its sheet, keyed on the caption's
/// visibility, with the sheet exempted from it so a lyrics swap in the same update is not animated
/// along with the caption. A `Group` is transparent: an animation attached to it leaves with the
/// caption, so its removal runs unanimated.
@available(macOS 26.0, *)
struct LyricsSearchingCaption: View {
    var onDark = false
    var horizontalPadding: CGFloat = 16
    var verticalPadding: CGFloat = 10

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ShimmerLine(text: String(localized: "Still searching for lyrics"), onDark: self.onDark)
            .padding(.horizontal, self.horizontalPadding)
            .padding(.vertical, self.verticalPadding)
            .transition(self.reduceMotion ? .opacity : .lyricsSearchingCaption)
    }
}

// MARK: - LyricsSourceFooter

/// The sticky footer under a lyric sheet: which provider supplied the lyrics, the picker when it
/// offers more than one community version, and — for a surface that has no header of its own — the
/// control that re-runs the search.
///
/// Shared by the classic panel and the sidebar's expanded lyric page. The classic panel passes no
/// refresh action: its own header already carries one, and it is drawn by the panel it is in.
@available(macOS 26.0, *)
struct LyricsSourceFooter: View {
    @Environment(SyncedLyricsService.self) private var syncedLyricsService
    @Environment(\.openURL) private var openURL

    /// Whether the pointer is over the source line, which underlines the provider's name when it
    /// has a page to open. The line keeps its caption colour: the underline is the only change.
    @State private var isHoveringSource = false

    let source: String?
    /// Horizontal inset of the row. The classic panel sits inside a 280pt card; the sidebar is wider.
    var horizontalPadding: CGFloat = 16
    /// Re-runs the search that produced this sheet, or `nil` for a surface that keeps the control
    /// somewhere else. It sits at the trailing edge of the source row — the sheet's own bottom-right
    /// corner — rather than beside a title: refreshing means "search again for this song", which is
    /// what the source line already says about.
    var onRefresh: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            Divider()
                .opacity(0.3)

            HStack(spacing: 8) {
                if let source {
                    Group {
                        if let url = self.songPageURL(for: source) {
                            Button {
                                self.openURL(url)
                            } label: {
                                Self.sourceLabel(source, underliningName: self.isHoveringSource)
                            }
                            .buttonStyle(.plain)
                            .onHover { self.isHoveringSource = $0 }
                            .help(String(localized: "Open this song on Unison"))
                            .accessibilityLabel(String(localized: "Source: Unison, opens on Unison"))
                        } else {
                            Self.sourceLabel(source, underliningName: false)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                self.variantPicker

                if let onRefresh {
                    Button(action: onRefresh) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Refresh lyrics"))
                    .accessibilityLabel(String(localized: "Refresh lyrics"))
                    .accessibilityIdentifier(AccessibilityID.NowPlayingSidebar.lyricsRefreshButton)
                }
            }
            .padding(.horizontal, self.horizontalPadding)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Source line

    /// The source line as one run of text, `Source:` and the provider's name, so it draws exactly
    /// as it did before the name could be a link. Only the name can be underlined.
    private static func sourceLabel(_ source: String, underliningName: Bool) -> Text {
        Text(verbatim: "Source: ") + Text(verbatim: self.sourceName(source))
            .underline(underliningName)
    }

    /// The provider's name on its own. Providers hand the footer their name, but the plain-text
    /// path spells the label into the string.
    private static func sourceName(_ source: String) -> String {
        let label = "Source:"
        guard source.hasPrefix(label) else { return source }
        return String(source.dropFirst(label.count)).trimmingCharacters(in: .whitespaces)
    }

    /// The page for the song on screen, when the provider that supplied the lyrics publishes one.
    /// Unison keys its song pages on the video id, which the service already holds for the sheet
    /// on display — including one served from the cache.
    private func songPageURL(for source: String) -> URL? {
        guard Self.sourceName(source) == UnisonProvider.displayName,
              let videoId = self.syncedLyricsService.currentLyricsVideoId,
              !videoId.isEmpty
        else { return nil }
        return UnisonProvider.songURL(videoId: videoId)
    }

    /// Menu for switching between the community versions the current provider offers, each with the
    /// community's verdict on it. Hidden unless there is more than one.
    @ViewBuilder
    private var variantPicker: some View {
        let variants = self.syncedLyricsService.availableLyricsVariants
        if variants.count > 1 {
            Menu {
                ForEach(variants) { variant in
                    Button {
                        self.syncedLyricsService.selectLyricsVariant(id: variant.id)
                    } label: {
                        if variant.id == self.syncedLyricsService.selectedLyricsVariantID {
                            Label(Self.variantTitle(variant), systemImage: "checkmark")
                        } else {
                            Text(Self.variantTitle(variant))
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "square.stack.3d.up")
                    Text(String(localized: "\(variants.count) versions"))
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(.caption)
            .foregroundStyle(.secondary)
            .help(String(localized: "Switch between community lyric versions"))
            .accessibilityLabel(String(localized: "Lyric versions"))
        }
    }

    /// A version's menu row: its fidelity and submitter, then the community's
    /// vote count when the provider reports one.
    private static func variantTitle(_ variant: LyricsVariant) -> String {
        guard let count = variant.voteCount else { return variant.label }
        return "\(variant.label) · \(String(localized: "\(count) votes"))"
    }
}
