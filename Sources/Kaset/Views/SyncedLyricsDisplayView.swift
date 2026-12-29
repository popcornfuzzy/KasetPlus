import AppKit
import SwiftUI

// MARK: - LyricsSheetPalette

/// The colours and metrics a lyric sheet is drawn with.
///
/// The panel, the Now Playing column and the fullscreen player draw *the same sheet* over different
/// surfaces: the panel in the app's text colours at reading size, the player in white over artwork at
/// twice the size. Everything else about the sheet — the display clock, the scroll and its resume, the
/// emphasis falloff, the karaoke fill, the pause dots' timing — is one implementation, and before this
/// the player had a second copy of all of it that differed only in these numbers.
///
/// So the numbers are the parameter. A palette cannot change when a row changes, only how it looks.
struct LyricsSheetPalette: Equatable {
    /// The line being read, and its backing vocal.
    var leadColor: Color = .primary
    var backgroundVocalColor: Color = .secondary
    /// The pause dots.
    var dotColor: Color = .primary
    /// The submitter credit at the foot of the sheet.
    var creditColor: Color = .secondary

    /// The size a line is drawn at, when the surface does not override it. The panel draws at reading
    /// size and the player at twice that; the Now Playing column's lyric page passes its own
    /// (`SettingsManager.nowPlayingSidebarLyricsFontSize`), which is a size rather than a look.
    var lineFontSize: CGFloat = SyncedLyricsDisplayView.defaultLineFontSize
    /// The size the backing vocal is drawn at, from its line's own size: the panel keeps a fixed
    /// couple of points under it (`scale` 1, `inset` -2), the player draws it at a fraction so a large
    /// line's backing reads as accompaniment rather than as a second line (0.62, 0).
    var backgroundFontScale: CGFloat = 1
    var backgroundFontInset: CGFloat = -2
    /// Wrapped text inside one line, and the gap between a line and its backing vocal.
    var lineSpacing: CGFloat = 2
    var stackingSpacing: CGFloat = 2
    /// The gap between two lines of the sheet, and the air above and below one row.
    var rowSpacing: CGFloat = 0
    var rowVerticalPadding: CGFloat = 5
    /// The space the sheet keeps above its first line and below its last, so the first and last line
    /// of a song can both reach the middle.
    var topSpacer: CGFloat = 60
    var bottomSpacer: CGFloat = 120
    /// The inset inside the sheet, on the leading edge and — for a duet, whose other singer is drawn
    /// against the trailing one — on the trailing edge.
    var horizontalPadding: CGFloat = 16
    var trailingPadding: CGFloat = 0
    /// The gap line's `♪`, for a silence too short to earn any pause dots.
    var gapLineSpacing: CGFloat = 2

    /// The pause dots: their size, the gap between them, how far a bouncing dot lifts, and the air
    /// above and below the row.
    var dotSize: CGFloat = 7
    var dotSpacing: CGFloat = 5
    var dotLift: CGFloat = 2.8
    var dotsVerticalPadding: CGFloat = 7

    /// How a row's content is aligned inside its own row: whether the backing vocal line sits on the
    /// singer's edge with the lead (the player), or always starts at the leading edge (the panel, which
    /// has done so since before the two sheets shared a row).
    var alignsContentToSingerEdge: Bool = false
    /// Whether a line is fixed to its measured height. The panel's sheet fixes it so a wrapped line
    /// cannot be vertically squeezed; the player never did, and its rows are free to compress.
    var fixesLineSize: Bool = true

    /// Whether pointing at a row lifts it a step back towards the highlight. The player has the room
    /// and the pointer for it; the panel's sheet is read, not browsed.
    var highlightsHoveredRows: Bool = false
    /// Whether this sheet is the one that starts the lyrics poll when it appears. The panel is; the
    /// fullscreen player manages the poll with the rest of its surfaces.
    var startsLyricsPollOnAppear: Bool = true
    /// Whether the karaoke glow is hidden when the system appearance is light. The Now Playing
    /// sidebar draws on a light surface, where the sheet's text-coloured glow is black and reads
    /// as a smudge around every sung word.
    var hidesGlowInLightMode: Bool = false

    /// Whether the karaoke glow shows in an appearance.
    func showsKaraokeGlow(in scheme: ColorScheme) -> Bool {
        !(self.hidesGlowInLightMode && scheme == .light)
    }

    /// The app's own sheet: the panel.
    static let panel = LyricsSheetPalette()

    /// The Now Playing column's lyric preview: the panel's look with no glow in light mode, and a
    /// slightly larger line (18pt) so the three-line card reads at a glance.
    static let sidebarPreview = LyricsSheetPalette(lineFontSize: 18, hidesGlowInLightMode: true)

    /// The Now Playing column's lyric page: the panel's look, with no inset of its own and no glow
    /// in light mode. The page insets the sheet itself (`NowPlayingSidebarLayout.lyricsPagePadding`),
    /// and a second inset here padded every line twice.
    static let lyricsPage = LyricsSheetPalette(horizontalPadding: 0, hidesGlowInLightMode: true)

    /// The fullscreen player's sheet: white over artwork, at twice the size, with the rows stepping
    /// back away from the line being sung.
    static let fullscreen = LyricsSheetPalette(
        leadColor: .white,
        backgroundVocalColor: .white.opacity(0.55),
        dotColor: .white,
        creditColor: .white.opacity(0.55),
        lineFontSize: 36,
        backgroundFontScale: 0.62,
        backgroundFontInset: 0,
        lineSpacing: 2,
        stackingSpacing: 6,
        rowSpacing: 18,
        rowVerticalPadding: 0,
        topSpacer: 28,
        bottomSpacer: 84,
        horizontalPadding: 0,
        trailingPadding: 16,
        gapLineSpacing: 18,
        dotSize: 13,
        dotSpacing: 9,
        dotLift: 5.2,
        dotsVerticalPadding: 13,
        alignsContentToSingerEdge: true,
        fixesLineSize: false,
        highlightsHoveredRows: true,
        startsLyricsPollOnAppear: false
    )
}

// MARK: - LyricsSeekAction

/// The sheet's seek action, held by identity instead of by closure value.
///
/// A row carries a tap handler. A fresh closure on every sheet re-render makes every row a new
/// value even when nothing it draws changed, so SwiftUI reevaluated each settled row's paused
/// timeline on every 10 Hz playback sample — nine rows redrawing their settled frame ten times a
/// second for no visible change. One box lives for the sheet's lifetime and only its handler is
/// kept current, so an unchanged row compares equal and SwiftUI skips it.
@MainActor
final class LyricsSeekAction {
    private var handler: (Int) -> Void

    init(_ handler: @escaping (Int) -> Void) {
        self.handler = handler
    }

    func update(_ handler: @escaping (Int) -> Void) {
        self.handler = handler
    }

    func callAsFunction(_ timeMs: Int) {
        self.handler(timeMs)
    }
}

// MARK: - SyncedLyricsDisplayView

struct SyncedLyricsDisplayView: View {
    let lyrics: SyncedLyrics
    let currentTimeMs: Int
    /// Whether playback is running, so the display clock can freeze and slew.
    let isPlaying: Bool
    /// Strength of the karaoke glow and lift. The narrow panel carries less of it
    /// than the fullscreen view does.
    var emphasis: Double = 0.55
    /// Whether something is drawn over this sheet — the fullscreen player covers it.
    ///
    /// A covered sheet draws nothing at all: every row of it is settled, so no timeline of its is
    /// unpaused (`KaraokeFrameBudget.plan`). Its highlight still has to stay correct, which is done
    /// from the playback samples instead (`receiveClockSample`), so the sheet is already showing the
    /// right line when it is revealed rather than slewing to it in front of the reader.
    var isCovered: Bool = false
    /// Whether the window showing this sheet is visible to the reader. `nil` tracks the hosting
    /// window (`WindowVisibilityReader`): a hidden, minimized or fully covered window settles every
    /// row and pauses its timelines, the same as a covered sheet. Tests and offscreen probes state a
    /// value because their windows are never on screen.
    var statedWindowVisible: Bool? = nil
    /// The word animation to draw with, overriding the reader's setting, which is what `nil` uses —
    /// and what the panel and the sidebar leave it at. A caller that is tracing the rows rather than
    /// the words pins one.
    var animationStyle: LyricsAnimationStyle?
    /// Forces the SwiftUI renderer for styles that also have a Core Animation scene. Used only by
    /// the offscreen lyrics probe to compare the two renderers on the same style.
    var forcesSwiftUIRenderer: Bool = false
    /// Whether the sheet may be scrolled by hand.
    ///
    /// The Now Playing sidebar shows this same sheet in a window three lines tall, where the
    /// highlight is always the middle line: a stray two-finger scroll there would push the line being
    /// sung out of the window and stop the sheet following playback for the next four seconds. The
    /// sheet is still driven programmatically (it keeps centering the current line), it just cannot
    /// be dragged by the reader.
    var allowsScrolling: Bool = true
    /// A line size this surface draws at instead of its palette's.
    ///
    /// The palette carries the size for the panel (reading size) and the player (twice that). The Now
    /// Playing column's lyric page draws them a little larger than the panel: the column is the only
    /// thing on screen while it is open, and its lines have the width for it.
    var lineFontSize: CGFloat?
    /// The colours and metrics every part of the sheet is drawn with (see ``LyricsSheetPalette``).
    var palette: LyricsSheetPalette = .panel
    let onSeek: (Int) -> Void

    private var reduceMotion: Bool {
        self.statedReduceMotion ?? self.environmentReduceMotion
    }

    /// A lyric line at the size the panel and the fullscreen player draw it.
    nonisolated static let defaultLineFontSize: CGFloat = 16

    @Environment(\.accessibilityReduceMotion) private var environmentReduceMotion
    /// What the sheet answers to, when the caller states it; `nil` reads the environment.
    ///
    /// `\.accessibilityReduceMotion` is read-only in SwiftUI, and a test process cannot change the
    /// system setting, so tests state it instead of inheriting the machine's setting. GitHub's
    /// macOS runners have Reduce Motion on; every app call site leaves this `nil`.
    private let statedReduceMotion: Bool?
    @Environment(\.colorScheme) private var colorScheme
    /// The word animation the reader chose, read here so a change of style reaches every row.
    @State private var settings = SettingsManager.shared
    /// Interpolated playback clock. Only the line being sung reads it, and it lives
    /// here so the highlight survives line changes and view re-renders.
    @State private var clock = LyricsPlaybackClock()
    /// Measured line layouts, kept across the sheet's re-renders.
    @State private var layoutCache = KaraokeLayoutCache()
    /// Every moment this sheet's line state changes, built from its lines once
    /// (`KaraokeFillModel.lineChanges`): which line takes the baton when, and when the sheet starts
    /// travelling to it. Playback only ever searches this, so no sample derives anything.
    @State private var changes: [KaraokeLineChange]
    /// The pending wake-up at the next change, so a line change lands on its own moment instead of
    /// on the next 10 Hz sample.
    @State private var wakeUp = KaraokeChangeWakeUp()
    /// The change the wake-up is currently armed for, so re-arming for the same moment is skipped.
    @State private var armedChangeMs: Double?
    /// The line being sung: what the rows' emphasis, the pause dots and the rows' liveness are keyed
    /// to, and the **only** row drawn bright. It moves when a line's own content opens
    /// (`KaraokeFillModel.lineChanges`), so the baton passes on the frame its first word starts
    /// filling.
    @State private var currentLineIndex: Int?
    /// Every row being sung at the current position: usually just the highlight, and more when a
    /// provider overlaps two lines in time, so both are drawn bright and filling at once
    /// (`KaraokeFillModel.activeLineIndices`).
    @State private var activeLineIndices: [Int]
    /// The line the sheet is travelling to: the line being sung, or the line after it once its first
    /// word is `KaraokeTiming.scrollLeadMs` away (`KaraokeFillModel.scrollIndex`). Kept apart from the
    /// highlight because they are two different times — the sheet has to be in place *before* the
    /// line is sung, and only then does that line take the emphasis.
    @State private var scrollLineId: UUID?
    /// The index behind `scrollLineId`, so the rows can anchor their emphasis on the line the sheet
    /// has travelled to without resolving an id per row (`LyricLineEmphasis`).
    @State private var scrollLineIndex: Int?
    /// Whether the panel is still putting itself in position: its first paint (a whole lyric
    /// sheet) is the most expensive frame of its life, and the sidebar is sliding in at the
    /// same time, so during that window the sheet *jumps* instead of scrolling. This is about
    /// where the sheet is, never about how a line changes — it must not be allowed to gate the
    /// rows' emphasis (see the initializer for why).
    @State private var isSettling = true
    /// Whether the user has manually scrolled (pauses auto-scroll).
    @State private var userIsScrolling = false
    /// Timer task to resume auto-scroll after user interaction.
    @State private var scrollResumeTask: Task<Void, Never>?
    @State private var resumeScrollGeneration = 0
    /// The row the pointer is over, on a sheet whose palette highlights one.
    @State private var hoveredLineId: UUID?
    /// One stable seek box for every row's tap, so rows compare equal across samples.
    @State private var seekAction: LyricsSeekAction
    /// The hosting window's visibility, tracked by `WindowVisibilityReader` when the caller did not
    /// state it.
    @State private var trackedWindowVisible = true

    /// Whether this sheet's window is visible to the reader.
    private var isWindowVisible: Bool {
        self.statedWindowVisible ?? self.trackedWindowVisible
    }

    /// Horizontal room the karaoke glow needs outside a line's text box. The layer renderer blurs
    /// each word into a bitmap padded by `ceil(fontSize * 0.8 + 4)` points, so the scroll view is
    /// widened by that much on both sides while the text keeps its original column and wrap width.
    /// Without this, the scroll view (and any sheet mask) cut the glow at the sheet's edges, which
    /// shows up as a straight vertical cut on the first and last word of a line.
    static func glowHorizontalBleed(forLineFontSize fontSize: CGFloat) -> CGFloat {
        ceil(fontSize * 0.8 + 4)
    }

    private var glowHorizontalBleed: CGFloat {
        Self.glowHorizontalBleed(forLineFontSize: self.lineFontSize ?? self.palette.lineFontSize)
    }

    /// Whether nothing on this sheet is visible to the reader: the fullscreen player covers it, or
    /// its window is hidden, minimized or occluded. Such a sheet draws no frames and keeps its clock
    /// from the playback samples instead.
    private var isHiddenFromViewer: Bool {
        self.isCovered || !self.isWindowVisible
    }

    /// How this row draws this frame: whether it runs on the display clock at all, and how often it
    /// may redraw. One decision, taken in one place (`KaraokeFrameBudget.plan`), because the two
    /// answers are the same decision — a row whose timeline is paused is handed its settled frame
    /// once and then draws nothing.
    private func plan(forLineAt index: Int) -> KaraokeRowPlan {
        KaraokeFrameBudget.plan(
            isLive: self.isLive(lineIndex: index),
            isCurrent: index == self.currentLineIndex || self.activeLineIndices.contains(index),
            isCovered: self.isCovered,
            reduceMotion: self.reduceMotion,
            isPlaying: self.isPlaying,
            isWindowVisible: self.isWindowVisible
        )
    }

    /// The word animation the reader chose, or the caller's pinned one.
    private var resolvedStyle: LyricsAnimationStyle {
        self.animationStyle ?? self.settings.lyricsAnimationStyle
    }

    /// The Better Lyrics timing the rows draw with: the same animation, with the word's sideways
    /// slide put back if the reader asked for it, and Braccato's own timing for its style.
    private func richTiming(for style: LyricsAnimationStyle) -> RichLyricsTiming {
        style == .braccato ? .braccato : self.settings.richLyricsTiming
    }

    private var karaokeEmphasis: Double {
        self.reduceMotion ? 0 : self.emphasis
    }

    /// Whether the karaoke glow is drawn for this sheet and appearance.
    private var showsKaraokeGlow: Bool {
        self.palette.showsKaraokeGlow(in: self.colorScheme)
    }

    /// Seeds the sheet's highlight from the playback position, so its very first frame is
    /// already the right one.
    ///
    /// The highlight used to be applied a frame after the sheet appeared, and that pop-in was
    /// papered over by suppressing the rows' emphasis animation for as long as the panel's
    /// settling task ran (`isSettling`). That window is long-lived — it restarts whenever the
    /// lyric sheet is replaced and stretches while the main thread is busy, which is exactly
    /// when a line changes — so a line change inside it had no animation at all. The departing
    /// line's scale, opacity and drift were applied instantly while its words kept animating,
    /// because the word fill is driven by the display clock rather than by an implicit
    /// animation. Seeding the highlight removes the pop-in itself, so the emphasis animation
    /// never has to be switched off and a line change always animates.
    init(
        lyrics: SyncedLyrics,
        currentTimeMs: Int,
        isPlaying: Bool,
        emphasis: Double = 0.55,
        isCovered: Bool = false,
        statedWindowVisible: Bool? = nil,
        reduceMotion: Bool? = nil,
        allowsScrolling: Bool = true,
        animationStyle: LyricsAnimationStyle? = nil,
        forcesSwiftUIRenderer: Bool = false,
        lineFontSize: CGFloat? = nil,
        palette: LyricsSheetPalette = .panel,
        onSeek: @escaping (Int) -> Void
    ) {
        self.lyrics = lyrics
        self.currentTimeMs = currentTimeMs
        self.isPlaying = isPlaying
        self.emphasis = emphasis
        self.animationStyle = animationStyle
        self.forcesSwiftUIRenderer = forcesSwiftUIRenderer
        self.isCovered = isCovered
        self.statedWindowVisible = statedWindowVisible
        self.statedReduceMotion = reduceMotion
        self.allowsScrolling = allowsScrolling
        self.lineFontSize = lineFontSize
        self.palette = palette
        self.onSeek = onSeek
        _seekAction = State(initialValue: LyricsSeekAction(onSeek))

        let resolvedStyle = animationStyle ?? SettingsManager.shared.lyricsAnimationStyle
        let changes = KaraokeFillModel.lineChanges(in: lyrics, timing: resolvedStyle.karaokeTiming)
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
        let _ = self.seekAction.update(self.onSeek)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: self.palette.rowSpacing) {
                    Spacer().frame(height: self.palette.topSpacer)

                    ForEach(Array(self.lyrics.lines.enumerated()), id: \.element.id) { index, line in
                        self.row(at: index, line: line)
                    }

                    // The submitter credit belongs to the lyrics, not to the panel:
                    // it sits at the end of the sheet, out of the way until read to
                    // the bottom.
                    if let attribution = self.lyrics.attribution, attribution.hasSubmitter {
                        LyricsSubmitterCredit(attribution: attribution, color: self.palette.creditColor)
                            .padding(.top, 28)
                    }

                    Spacer().frame(height: self.palette.bottomSpacer)
                }
                .padding(.horizontal, self.palette.horizontalPadding + self.glowHorizontalBleed)
                // A margin on the trailing edge only, because that is the edge a duet's other singer
                // is drawn against: the sheet runs to the surface's right edge, so a right-aligned
                // line would otherwise end exactly on it.
                .padding(.trailing, self.palette.trailingPadding)
                // A pointed-at row lifts into place rather than snapping there.
                .animation(.easeOut(duration: 0.16), value: self.hoveredLineId)
            }
            .scrollIndicators(.hidden)
            .scrollDisabled(!self.allowsScrolling)
            // Widen the scroll view past the sheet by the glow's reach on both sides while the
            // content padding above keeps the text where it was. The scroll view clips to its own
            // bounds, so without this the glow of a line-edge word ends in a hard vertical cut.
            .padding(.horizontal, -self.glowHorizontalBleed)
            // Attach scrolling state to the actual ScrollView rather than relying
            // on a competing gesture recognizer over its content.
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
                        self.scrollToCurrentLine(using: proxy, animated: true)
                    }
                default:
                    break
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { _ in
                        self.userIsScrolling = true
                        self.resumeScrollGeneration += 1
                        self.scrollResumeTask?.cancel()
                    }
                    .onEnded { _ in
                        let generation = self.resumeScrollGeneration
                        self.scrollResumeTask = Task {
                            try? await Task.sleep(for: .seconds(4))
                            guard !Task.isCancelled, generation == self.resumeScrollGeneration else { return }
                            self.userIsScrolling = false
                            self.scrollToCurrentLine(using: proxy, animated: true)
                        }
                    }
            )
            .onChange(of: self.currentTimeMs) { _, newTimeMs in
                self.receiveClockSample(timeMs: newTimeMs, isPlaying: self.isPlaying)
                self.syncCurrentLine(at: Double(newTimeMs), proxy: proxy, animate: !self.userIsScrolling)
                self.armNextChange(using: proxy)
            }
            .onChange(of: self.isPlaying) { _, newIsPlaying in
                // The poll keeps reporting the same position while paused, so it takes
                // the play state to freeze the clock instead of extrapolating past it.
                self.receiveClockSample(timeMs: self.currentTimeMs, isPlaying: newIsPlaying)
                self.armNextChange(using: proxy)
            }
            .onChange(of: self.isWindowVisible) { _, isVisible in
                guard isVisible else { return }
                // Back on screen after a hidden or occluded stretch: put the highlight where the
                // clock is, arm the next wake-up, and ask the page for a fresh playback sample so
                // the sheet resumes on the right line without waiting for the next poll tick.
                self.receiveClockSample(timeMs: self.currentTimeMs, isPlaying: self.isPlaying)
                self.syncCurrentLine(at: self.clock.displayPositionMs, proxy: proxy, animate: false)
                self.armNextChange(using: proxy)
                SingletonPlayerWebView.shared.sendCurrentLyricsTime()
            }
            .onChange(of: self.lyrics) { _, newLyrics in
                // A new track's lyrics start at zero: without this the old clock
                // position would flash the new first line as already sung.
                self.changes = KaraokeFillModel.lineChanges(in: newLyrics, timing: self.resolvedStyle.karaokeTiming)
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
                if self.palette.startsLyricsPollOnAppear {
                    SingletonPlayerWebView.shared.startLyricsPoll()
                    SingletonPlayerWebView.shared.sendCurrentLyricsTime()
                }
            }
            .task {
                await self.settleScroll(using: proxy)
            }
            .onChange(of: self.resolvedStyle) { _, style in
                self.changes = KaraokeFillModel.lineChanges(in: self.lyrics, timing: style.karaokeTiming)
                self.syncCurrentLine(at: self.clock.displayPositionMs, proxy: proxy, animate: false)
                self.armNextChange(using: proxy)
            }
            .onDisappear {
                self.scrollResumeTask?.cancel()
                self.wakeUp.cancel()
                self.hoveredLineId = nil
            }
        }
        .background {
            if self.statedWindowVisible == nil {
                WindowVisibilityReader { visible in
                    if self.trackedWindowVisible != visible {
                        DiagnosticsLogger.ui.debug("Lyrics sheet window visible=\(visible, privacy: .public)")
                        self.trackedWindowVisible = visible
                    }
                }
            }
        }
    }

    /// One line of the sheet. A method rather than a closure so the type checker has a body
    /// small enough to solve; it reads the same values either way.
    @ViewBuilder
    private func row(at index: Int, line: SyncedLyricLine) -> some View {
    let status = self.currentStatus(for: index)
    let plan = self.plan(forLineAt: index)
    let style = self.resolvedStyle
    // A line is drawn against the edge its singer has; a row with nothing to
    // sing follows the line above it (`SyncedLyrics.isTrailingAligned(at:)`).
    let isTrailingAligned = self.lyrics.isTrailingAligned(at: index)
    let alignment: Alignment = isTrailingAligned ? .trailing : .leading
    // Anchored on the line the sheet has travelled to, not the one still being
    // sung: the scale-in belongs to the scroll, the brightness waits for the
    // first word, and the row being sung loses the full look as soon as the sheet
    // travels past it — its scale-back is the scroll's, not a second animation
    // arriving after the page has already moved (`LyricLineEmphasis.emphasis`).
    let resolvedEmphasis = LyricLineEmphasis.emphasis(
        forLineAt: index,
        status: status,
        focusIndex: self.scrollLineIndex ?? self.currentLineIndex,
        isHovered: self.hoveredLineId == line.id
    )
    // Reduce Motion keeps the brightness and drops the travel.
    let lineEmphasis = self.reduceMotion ? resolvedEmphasis.settled : resolvedEmphasis
    // A line with nothing to sing is a pause, and a pause is the dots. The
    // test is the same one the dots themselves use, so the row that draws
    // them and the state they are drawn from cannot disagree.
    if self.lyrics.isPauseLine(at: index) {
        // When this silence began — asked of the line *above* it, and measured from
        // that line's own words — is settled once for the row, not once per frame:
        // only the dots' state is a function of the display position.
        SyncedPauseRowView(
            line: line,
            status: status,
            interlude: self.lyrics.pauseInterlude(forLineAt: index),
            isLive: plan.isLive,
            clock: self.clock,
            minimumFrameInterval: plan.minimumInterval,
            lineEmphasis: lineEmphasis,
            isTrailingAligned: isTrailingAligned,
            palette: self.palette,
            seekAction: self.seekAction
        )
        .equatable()
        .frame(maxWidth: .infinity, alignment: alignment)
        .onHover { isHovered in self.hover(line.id, isHovered: isHovered, status: status) }
        .id(line.id)
    } else {
        SyncedLineView(
            line: line,
            lineIndex: index,
            isTrailingAligned: isTrailingAligned,
            status: status,
            lineEmphasis: lineEmphasis,
            isLive: plan.isLive,
            clock: self.clock,
            layoutCache: self.layoutCache,
            minimumFrameInterval: plan.minimumInterval,
            emphasis: self.karaokeEmphasis,
            showsGlow: self.showsKaraokeGlow,
            style: style,
            richTiming: self.richTiming(for: style),
            fontSize: self.lineFontSize ?? self.palette.lineFontSize,
            palette: self.palette,
            seekAction: self.seekAction,
            forcesSwiftUIRenderer: self.forcesSwiftUIRenderer
        )
        .equatable()
        .frame(maxWidth: .infinity, alignment: alignment)
        .onHover { isHovered in self.hover(line.id, isHovered: isHovered, status: status) }
        .id(line.id)
    }
    }

    /// The pointer entering or leaving a row. Only a palette that highlights hovered rows records it,
    /// and never for the row being sung, which already has the full look.
    private func hover(_ lineId: UUID, isHovered: Bool, status: SyncedLyrics.LineStatus) {
        guard self.palette.highlightsHoveredRows, status != .current else { return }
        self.hoveredLineId = isHovered ? lineId : nil
    }

    private func receiveClockSample(timeMs: Int, isPlaying: Bool) {
        self.clock.receive(LyricsClockSample(hostTime: Date(), timeMs: timeMs, isPlaying: isPlaying))
        // While the fullscreen player covers this sheet, or its window is hidden or occluded, no row
        // runs on the display clock, so nothing else advances it: it is advanced here instead, once
        // per playback sample.
        //
        // The clock has to keep moving for two reasons. `KaraokeFillModel.isLiveRow` reads its
        // position, so a sheet revealed over a stale clock would put the wrong rows on the clock
        // for a frame. And the reveal itself draws from the clock, so a sheet whose clock had been
        // left at the position it was covered on would slew to the right one — or snap to it — in
        // front of the reader, instead of already being there.
        if self.isHiddenFromViewer {
            self.clock.advance(to: Date())
        }
    }

    /// Puts the sheet in position after it appears or after it is replaced, and turns the
    /// panel's transitions back on once it has.
    ///
    /// The lazy stack has usually not materialized the scroll target yet, and scrolling to a
    /// row that does not exist does nothing — which left the panel opening at the wrong
    /// position, after which the first line change animated a scroll from there. A jump is
    /// repeated instead: it never animates, so repeating it is invisible, and it always reads
    /// the target from state rather than from the playback time the caller captured (that
    /// value is frozen for the life of this task, and writing the highlight from it dragged
    /// the highlight back to wherever playback was when the panel opened).
    private func settleScroll(using proxy: ScrollViewProxy) async {
        self.isSettling = true
        defer { self.isSettling = false }

        // Bounded by wall clock, not by iteration count: a busy main thread (which is what
        // this window exists for) stretches `Task.sleep`, so counting sleeps left the sheet
        // jumping instead of scrolling for far longer than the frame it was meant to cover.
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

    /// Whether this row draws from the live display clock. See
    /// `KaraokeFillModel.isLiveRow` for why the line that has just finished is included:
    /// a row that switches between the live and settled frames *while* its status changes
    /// has its subtree replaced mid-transition, and SwiftUI does not animate that.
    private func isLive(lineIndex: Int) -> Bool {
        let line = self.lyrics.lines.indices.contains(lineIndex) ? self.lyrics.lines[lineIndex] : nil
        return KaraokeFillModel.isLiveRow(
            lineIndex: lineIndex,
            currentLineIndex: self.currentLineIndex,
            line: line,
            clockMs: self.clock.displayPositionMs,
            timing: self.resolvedStyle.karaokeTiming,
            activeIndices: self.activeLineIndices
        )
    }

    /// Moves the highlight and the scroll together, from one playback sample.
    ///
    /// The two ask different questions of the same position. The **highlight** is the line being
    /// sung right now, so the baton passes when its first word starts filling and the line above
    /// keeps it until then: one row is bright at a time. The **scroll** has to arrive before that,
    /// which is why it follows `scrollIndex` — the line after the current one, `scrollLeadMs`
    /// before its first word — and takes that whole lead to travel, landing on the frame the word
    /// opens. Neither decision can make the other late: the sheet is already there when the baton
    /// passes.
    private func syncCurrentLine(at positionMs: Double, proxy: ScrollViewProxy, animate: Bool) {
        self.updateHighlight(at: positionMs)

        guard let scrollIndex = KaraokeFillModel.scrollIndex(in: self.changes, at: positionMs) else { return }
        let id = self.lyrics.lines[scrollIndex].id
        let targetChanged = id != self.scrollLineId
        self.scrollLineId = id
        self.scrollLineIndex = scrollIndex
        guard targetChanged, !self.userIsScrolling else { return }
        // While the panel is still opening, jump: an animated scroll competing with the
        // open animation and the sheet's first paint is what made it stutter.
        if animate, !self.isSettling {
            Self.travel(using: proxy, to: id)
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    /// Wakes the sheet at the next moment its state changes, so a line change is not left waiting for
    /// the next playback sample (the poll reports at 10 Hz, which on a fast line is long enough for a
    /// word to be sung by a row that is not the current one yet).
    ///
    /// One wake-up at a time, and none at all while paused or covered: the clock is not moving then,
    /// so there is no moment to wake at.
    private func armNextChange(using proxy: ScrollViewProxy) {
        guard self.isPlaying, !self.isHiddenFromViewer, !self.changes.isEmpty else {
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

    private func scrollToCurrentLine(using proxy: ScrollViewProxy, animated: Bool) {
        guard let id = self.scrollLineId else { return }
        if animated {
            Self.travel(using: proxy, to: id)
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    private func currentStatus(for lineIndex: Int) -> SyncedLyrics.LineStatus {
        KaraokeFillModel.status(
            forLineAt: lineIndex,
            highlightIndex: self.currentLineIndex,
            activeIndices: self.activeLineIndices
        )
    }

}

// MARK: - KaraokeChangeWakeUp

/// One pending look at the display clock, at a moment the clock has not reached yet.
///
/// The lyrics poll reports at 10 Hz. A line change is a moment *inside* one of those windows — the
/// sheet starting to travel for the next line, and that line taking the baton on its first word —
/// so read from the samples alone the change lands up to 100 ms late. On a fast line that is a word
/// already part-filled on a row that has not been made the current one yet, and the sheet arriving
/// after the first word has been sung.
///
/// Only one wake-up exists at a time and it is replaced rather than added to, so a seek, a pause or
/// a fresh sample that re-arms it can never leave two behind. What it does is recomputed from the
/// clock when it fires, so a wake-up that does outlive the reason it was armed for can only apply the
/// state the sheet is already in.
@MainActor
final class KaraokeChangeWakeUp {
    private var task: Task<Void, Never>?

    /// Arms the single wake-up, replacing whatever was pending.
    func arm(afterMs delayMs: Double, fire: @escaping @MainActor () -> Void) {
        self.cancel()
        self.task = Task {
            try? await Task.sleep(for: .milliseconds(max(1, Int(delayMs.rounded()))))
            guard !Task.isCancelled else { return }
            fire()
        }
    }

    func cancel() {
        self.task?.cancel()
        self.task = nil
    }
}

// MARK: - KaraokeFrameBudget

/// What a lyric row may spend on a frame.
@available(macOS 26.0, *)
enum KaraokeFrameBudget {
    /// The line being sung redraws 60 times a second.
    ///
    /// A karaoke wipe is a slow fill — a few pixels a frame — so 60 is already smoother
    /// than the eye can follow, while a 120 Hz display would pay twice as much for frames
    /// nobody can see. Halving the rate is the single cheapest thing to do about the
    /// animation's cost, and it changes nothing about the animation itself.
    static let live = 1.0 / 60.0

    /// A row that is on the clock but is not the one being sung redraws at half that: the line
    /// after the current one once it is close enough to its own first ramp to take the clock
    /// (`KaraokeFillModel.isLiveRow`), and the line that has just finished until its content is
    /// settled. They are filled by the same clock so they arrive without a jump, and the rate
    /// costs nothing because what is on them is Core Animation's, not a redraw of ours.
    static let armed = 1.0 / 30.0

    /// While playback is paused the fill is frozen, so a row's frames only exist to take up
    /// a sample correction or a seek — 20 a second is prompt enough for both, and it stops
    /// a paused lyric sheet from repainting an unchanging line 60 times a second.
    static let paused = 1.0 / 20.0

    /// Reduce Motion keeps the fill — it is the information — but drops the decorative
    /// motion and the display-rate redraw that goes with it.
    static let reducedMotion = 1.0 / 20.0

    /// Whether a row runs on the display clock this frame, and how often it may redraw.
    ///
    /// The two answers are one decision — `KaraokeTimeSource` pauses a row's timeline exactly when
    /// it is not live, so an interval only exists for a row that draws — which is why they are
    /// answered together, by the same rule, for both lyric surfaces.
    ///
    /// **An invisible row never draws.** A sheet the fullscreen player is drawn over, or one whose
    /// window is hidden, minimized or covered by another window, is out of sight for as long as it
    /// stays that way, so every one of its rows is settled and it costs no frames at all. Nothing is
    /// lost: its clock is still advanced, from the playback samples rather than from a display link
    /// (`SyncedLyricsDisplayView.receiveClockSample`), so the sheet is already showing the right line
    /// when the reader comes back to it. The window half is tracked by `WindowVisibilityReader`;
    /// callers that host the sheet offscreen (probes and window tests) state the visibility instead
    /// through `statedWindowVisible`, because their windows are never on screen.
    ///
    /// It was previously given a tenth of the live rate, which is still a whole row redrawn ten
    /// times a second — a line being sung under an opaque cover, for nobody.
    static func plan(
        isLive: Bool,
        isCurrent: Bool,
        isCovered: Bool,
        reduceMotion: Bool,
        isPlaying: Bool,
        isWindowVisible: Bool = true
    ) -> KaraokeRowPlan {
        guard isLive, !isCovered, isWindowVisible else { return .settled }
        if reduceMotion { return KaraokeRowPlan(isLive: true, minimumInterval: Self.reducedMotion) }
        if !isPlaying { return KaraokeRowPlan(isLive: true, minimumInterval: Self.paused) }
        return KaraokeRowPlan(isLive: true, minimumInterval: isCurrent ? Self.live : Self.armed)
    }
}

// MARK: - KaraokeRowPlan

/// What one lyric row draws this frame.
///
/// A settled row is not merely throttled: its timeline is paused (`KaraokeTimeSource`), so it is
/// handed its settled position once and then draws nothing at all until the highlight comes back
/// for it. That is what makes a sheet mostly free — a sheet is mostly lines that have been sung —
/// and it is why "may this row draw" and "how often" are one value rather than two.
@available(macOS 26.0, *)
struct KaraokeRowPlan: Equatable {
    /// Whether the row runs on the display clock.
    let isLive: Bool
    /// The fastest the row may redraw, or `nil` when it is settled and draws nothing.
    let minimumInterval: Double?

    /// A row that is not drawing: its timeline is paused and it has no rate.
    static let settled = KaraokeRowPlan(isLive: false, minimumInterval: nil)
}

// MARK: - KaraokeTimeSource

/// Feeds a lyric row the live display clock while it is being animated, and a
/// settled position otherwise.
///
/// This is what keeps the karaoke animation affordable: past and far-off lines
/// render a single static frame, so only the line being sung and the one after it
/// redraw per display frame.
///
/// It is **one** `TimelineView` in both states, paused when the row is settled, and
/// the two states differ only in which position that timeline hands the content.
/// That is deliberate, and it is the whole point of the type: an `if isLive { … }
/// else { … }` builds `_ConditionalContent`, and switching branches therefore
/// *replaces* the subtree — SwiftUI does not animate a subtree it replaces. The
/// hand-off happens in the same update that changes the row's status, in the middle
/// of the line's departure, so a replacement there is what made the line that had
/// just been sung look like it snapped instead of animating out. A value change
/// inside an unchanged view cannot do that, whatever frame it lands on.
///
/// Pausing, rather than removing, the timeline is also what stops a settled row from
/// redrawing: a line that has finished is a line nothing is happening to, and its
/// departure (scale, opacity, drift, blur) is Core Animation's animation of a frozen
/// raster rather than a per-frame redraw of scaled text.
@available(macOS 26.0, *)
struct KaraokeTimeSource<Content: View>: View {
    let line: SyncedLyricLine
    /// The line's own words, when the caller already has them, so a settled row does
    /// not have to derive them again and again.
    var words: [KaraokeWord] = []
    let status: SyncedLyrics.LineStatus
    /// Whether this row runs on the display clock. The line being sung *and the
    /// line after it* are live, so by the time the highlight moves on, the next
    /// line's fill and swell are already running from their own start — a line can
    /// never first be seen part-way through its first word.
    let isLive: Bool
    let clock: LyricsPlaybackClock
    let minimumFrameInterval: Double?
    @ViewBuilder let content: (Double) -> Content

    var body: some View {
        TimelineView(.animation(minimumInterval: self.minimumFrameInterval, paused: !self.isLive)) { timeline in
            self.content(self.position(at: timeline.date))
        }
    }

    /// The playback position to render at: the clock while the row is live, and the
    /// settled frame — fully sung for a line that has finished, untouched for one that has
    /// not started — once it is not.
    private func position(at date: Date) -> Double {
        #if DEBUG
        KaraokeDrawProbe.record(isLive: self.isLive)
        #endif
        guard self.isLive else {
            return KaraokeFillModel.staticTimeMs(for: self.status, words: self.words, line: self.line)
        }
        return self.clock.advance(to: date)
    }
}

// MARK: - WindowVisibilityReader

/// Reports whether the window hosting this view is visible to the reader — shown, not minimized, not
/// hidden with the app, and not covered by other windows — and reports it again whenever that
/// changes.
///
/// The lyric sheet puts this behind itself so a sheet nobody can see draws no frames: a hidden or
/// occluded window settles every row and pauses its timelines, the same as a sheet the fullscreen
/// player covers (`KaraokeFrameBudget.plan`).
@available(macOS 26.0, *)
struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> WindowVisibilityProbeView {
        let view = WindowVisibilityProbeView()
        view.onChange = self.onChange
        return view
    }

    func updateNSView(_ view: WindowVisibilityProbeView, context: Context) {
        view.onChange = self.onChange
    }

    @MainActor
    final class WindowVisibilityProbeView: NSView {
        var onChange: ((Bool) -> Void)?
        private var lastReported: Bool?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            self.observeWindow()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== self.window {
                NotificationCenter.default.removeObserver(self)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        private func observeWindow() {
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window = self.window else {
                self.windowVisibilityMayHaveChanged()
                return
            }
            let app = NSApplication.shared
            center.addObserver(
                self,
                selector: #selector(self.windowVisibilityMayHaveChanged),
                name: NSWindow.didChangeOcclusionStateNotification,
                object: window
            )
            center.addObserver(
                self,
                selector: #selector(self.windowVisibilityMayHaveChanged),
                name: NSWindow.didMiniaturizeNotification,
                object: window
            )
            center.addObserver(
                self,
                selector: #selector(self.windowVisibilityMayHaveChanged),
                name: NSWindow.didDeminiaturizeNotification,
                object: window
            )
            center.addObserver(
                self,
                selector: #selector(self.windowVisibilityMayHaveChanged),
                name: NSApplication.didHideNotification,
                object: app
            )
            center.addObserver(
                self,
                selector: #selector(self.windowVisibilityMayHaveChanged),
                name: NSApplication.didUnhideNotification,
                object: app
            )
            self.windowVisibilityMayHaveChanged()
        }

        @objc private func windowVisibilityMayHaveChanged() {
            // Deliver on the next main-actor turn, not inside the AppKit callback that may be part
            // of a SwiftUI layout pass: the handler updates SwiftUI state.
            Task { @MainActor [weak self] in
                guard let self else { return }
                let visible = self.isWindowVisibleNow
                guard visible != self.lastReported else { return }
                self.lastReported = visible
                self.onChange?(visible)
            }
        }

        private var isWindowVisibleNow: Bool {
            guard let window = self.window,
                  window.isVisible,
                  window.occlusionState.contains(.visible)
            else {
                return false
            }
            return !NSApplication.shared.isHidden
        }
    }
}

// MARK: - LyricLineEmphasis

/// How a lyric row looks, as a continuous falloff by its distance from the line the sheet is anchored
/// on: the line it has travelled to, or the one being sung when nothing is travelling.
///
/// There are **two active looks**. The line the sheet has travelled to is full size, in its slot and
/// dimmer than a sung line (`focusedOpacity`) — the scale-in belongs to the scroll, the brightness to
/// the first word. Past and future rows share the falloff and differ only in the **sign** of the
/// drift, since the fill already says which side of the song a row is on.
///
/// The anchor is the **scroll**, so a row leaves with the page rather than after it. The bright look
/// belongs to the row in the anchor: a row being sung is `current` only while the sheet is still
/// anchored on it, and the moment the sheet starts travelling to the line below
/// (`KaraokeTiming.scrollLeadMs` before that line's first word) it is the anchor's neighbour and takes
/// the falloff like any other neighbour. So its scale-back, fade and drift *are* the scroll's motion.
/// It used to keep the bright look until the next line's baton, half a second after the page had
/// already arrived: the sheet moved, the old line still sat at full size, and then shrank on its own.
///
/// See [ADR-0018](../../docs/adr/0018-karaoke-lyrics-animation.md) for why the sheet steps as a body
/// and why the falloff is spent as an offset.
@available(macOS 26.0, *)
struct LyricLineEmphasis: Equatable {
    /// The row being sung: full size, full brightness, in its slot.
    static let current = LyricLineEmphasis(scale: 1, opacity: 1, drift: 0)

    /// How many steps the falloff counts before it stops: a long sheet must not become a funnel.
    private static let depthLimit = 4
    /// How far the falloff opens the column around the line in focus, in points. Spent as an
    /// **offset**, never as padding: a row whose height animates re-lays the sheet out under its own
    /// scroll.
    private static let driftReach: CGFloat = 12
    /// Scale lost per step away from the highlight.
    private static let scaleStep: CGFloat = 0.02
    /// Brightness of the first row away from the highlight, and what each further step takes off.
    private static let neighbourOpacity: Double = 0.60
    private static let opacityStep: Double = 0.11
    private static let minimumOpacity: Double = 0.16
    /// Brightness of the line the sheet has travelled to but has not started singing: it is in
    /// place at full size, waiting for its first word, and dimmer than a sung line so the reader can
    /// still tell when the singing starts.
    private static let focusedOpacity: Double = 0.82

    var scale: CGFloat
    var opacity: Double
    /// Vertical offset from the row's slot: the falloff's air, widest next to the line in focus.
    var drift: CGFloat

    /// The row with every movement dropped, for Reduce Motion: brightness stays, motion goes.
    var settled: LyricLineEmphasis {
        LyricLineEmphasis(scale: 1, opacity: self.opacity, drift: 0)
    }

    /// The look for a row, which is `values(distance:)` except for the one row that is both being sung
    /// and in the anchor: that one is `current`. A sung row the sheet has travelled past is a neighbour
    /// like any other, which is what keeps its departure the scroll's own move (see the type's doc).
    /// Both sheets resolve their rows through this, so the two cannot disagree about the rule.
    static func emphasis(
        forLineAt index: Int,
        status: SyncedLyrics.LineStatus,
        focusIndex: Int?,
        isHovered: Bool = false
    ) -> LyricLineEmphasis {
        let distance = index - (focusIndex ?? -1)
        if status == .current, distance == 0 { return .current }
        return self.values(distance: distance, isHovered: isHovered)
    }

    /// - Parameters:
    ///   - distance: signed distance from the line the sheet is anchored on, in lines — negative
    ///     above it, positive below, `0` for the line it has travelled to.
    ///   - isHovered: the reader is pointing at the row, which lifts it a step back towards the
    ///     highlight.
    ///
    /// Reduce Motion is applied by the caller (`settled`), because it has to flatten the row the
    /// model calls current as well, and that one does not come through here.
    static func values(
        distance: Int,
        isHovered: Bool = false
    ) -> LyricLineEmphasis {
        guard distance != 0 else {
            let opacity = isHovered ? min(0.92, Self.focusedOpacity + 0.08) : Self.focusedOpacity
            return LyricLineEmphasis(scale: 1, opacity: opacity, drift: 0)
        }

        let depth = CGFloat(min(abs(distance), Self.depthLimit))
        let direction: CGFloat = distance < 0 ? -1 : 1

        var values = LyricLineEmphasis(
            scale: 1 - (Self.scaleStep * depth),
            opacity: max(Self.minimumOpacity, Self.neighbourOpacity - (Self.opacityStep * (depth - 1))),
            // Concave on purpose: the air is spent fastest on the row next to the focus, so that gap
            // opens widest and the ones beyond it taper. A linear step moves every gap by the same
            // amount and reads as a rigid shift, which is why the old `1.5 pt` parallax never showed.
            drift: direction * Self.driftReach * (1 - (1 / (depth + 1)))
        )

        if isHovered {
            // A step back towards the highlight on the same properties, so pointing at a row moves
            // it through the falloff instead of giving it a look of its own.
            values.scale = min(0.995, values.scale + Self.scaleStep)
            values.opacity = min(0.88, values.opacity + 0.2)
            values.drift *= 0.5
        }

        return values
    }
}

// MARK: - SyncedPauseDotsLineView

@available(macOS 26.0, *)
struct SyncedPauseDotsLineView: View {
    let dots: SyncedLyrics.PauseDots
    let status: SyncedLyrics.LineStatus
    /// This row's place in the column's emphasis falloff, resolved by the sheet. A row drawn on its
    /// own is the row being sung.
    var lineEmphasis: LyricLineEmphasis = .current
    /// Whether the dots belong against the trailing edge, which is the edge of the line above
    /// them (`SyncedLyrics.isTrailingAligned(at:)`): an interlude inside the other singer's
    /// section is a pause in *their* part, and the dots are drawn where their lines are.
    var isTrailingAligned: Bool = false
    /// The surface's colours and dot metrics (see ``LyricsSheetPalette``).
    var palette: LyricsSheetPalette = .panel
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: self.dotRowSpacing) {
            ForEach(0 ..< 3, id: \.self) { dotIndex in
                self.dotView(for: self.status(of: dotIndex))
            }
        }
        .frame(maxWidth: .infinity, alignment: self.isTrailingAligned ? .trailing : .leading)
        .padding(.vertical, self.palette.dotsVerticalPadding)
        .scaleEffect(
            self.lineEmphasis.scale,
            anchor: self.isTrailingAligned ? .trailing : .leading
        )
        .offset(y: self.lineEmphasis.drift)
        .animation(.easeInOut(duration: 0.35), value: self.dots.statuses)
        .animation(AppAnimation.lyricEmphasis, value: self.lineEmphasis)
        .contentShape(Rectangle())
        .onTapGesture {
            self.onTap()
        }
    }

    @ViewBuilder
    private func dotView(for dotStatus: SyncedLyrics.PauseDotStatus) -> some View {
        // The bounce is a value off the row's own display clock, not a timeline of its
        // own: the row is already redrawing per frame while it is the one being sung, and
        // two clocks on one row are two chances to disagree about when that is.
        // A glyph, not a `Circle().fill`: inside the Now Playing sidebar's glass the foreground
        // treatment resolves a shape filled with `Color.primary` to a faint grey, while text keeps
        // the full label colour. The font and frame are sized so the glyph's ink is the palette's
        // dot size, and the frame is wider than the ink so the glyph never sticks out past the
        // sheet's leading edge (which the inset-free lyric page clips).
        Text("●")
            .font(.system(size: self.palette.dotSize * 1.29))
            .foregroundStyle(self.dotColor(for: dotStatus))
            .fixedSize()
            .frame(width: self.dotFrameWidth, height: self.palette.dotSize)
            .opacity(self.dotOpacity(for: dotStatus))
            .offset(y: dotStatus == .active ? -self.palette.dotLift * self.dots.lift : 0)
    }

    /// Wide enough for the full advance of the dot glyph (about 0.95 em at 1.29× the dot size).
    private var dotFrameWidth: CGFloat {
        self.palette.dotSize * 1.22
    }

    /// The extra frame width sits around the ink, so the visual gap between the dots stays the
    /// palette's dot spacing.
    private var dotRowSpacing: CGFloat {
        max(0, self.palette.dotSpacing - (self.dotFrameWidth - self.palette.dotSize))
    }

    private func status(of index: Int) -> SyncedLyrics.PauseDotStatus {
        guard self.dots.statuses.indices.contains(index) else { return .notSung }
        return self.dots.statuses[index]
    }

    /// The active dot matches the active line: the line's own colour at full opacity, never
    /// dimmed by the row's focus falloff. The other dots follow the row's emphasis.
    func dotColor(for status: SyncedLyrics.PauseDotStatus) -> Color {
        status == .active ? self.palette.leadColor : self.palette.dotColor
    }

    func dotOpacity(for status: SyncedLyrics.PauseDotStatus) -> Double {
        switch status {
        case .notSung:
            0.28 * self.lineEmphasis.opacity
        case .active:
            1.0
        case .sung:
            0.65 * self.lineEmphasis.opacity
        }
    }
}

// MARK: - SyncedPauseRowView

/// A pause row: the three dots, driven by the row's timeline while the silence is playing.
///
/// Equatable so the sheet's 10 Hz playback samples do not re-evaluate the row's content when
/// nothing on it changed (see `LyricsSeekAction`).
@available(macOS 26.0, *)
struct SyncedPauseRowView: View, @MainActor Equatable {
    let line: SyncedLyricLine
    let status: SyncedLyrics.LineStatus
    let interlude: SyncedLyrics.PauseInterlude?
    let isLive: Bool
    let clock: LyricsPlaybackClock
    let minimumFrameInterval: Double?
    let lineEmphasis: LyricLineEmphasis
    let isTrailingAligned: Bool
    let palette: LyricsSheetPalette
    let seekAction: LyricsSeekAction

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line
            && lhs.status == rhs.status
            && lhs.interlude == rhs.interlude
            && lhs.isLive == rhs.isLive
            && lhs.clock === rhs.clock
            && lhs.minimumFrameInterval == rhs.minimumFrameInterval
            && lhs.lineEmphasis == rhs.lineEmphasis
            && lhs.isTrailingAligned == rhs.isTrailingAligned
            && lhs.palette == rhs.palette
            && lhs.seekAction === rhs.seekAction
    }

    var body: some View {
        KaraokeTimeSource(
            line: self.line,
            status: self.status,
            isLive: self.isLive,
            clock: self.clock,
            minimumFrameInterval: self.minimumFrameInterval
        ) { displayTimeMs in
            SyncedPauseDotsLineView(
                dots: SyncedLyrics.PauseDots(interlude: self.interlude, at: Int(displayTimeMs)),
                status: self.status,
                lineEmphasis: self.lineEmphasis,
                isTrailingAligned: self.isTrailingAligned,
                palette: self.palette,
                onTap: { self.seekAction(self.line.timeInMs) }
            )
        }
    }
}

/// The row's emphasis look.
///
/// SwiftUI rows animate their own opacity, scale and drift with the line-change animation. A row
/// drawn by the Core Animation layer renderer leaves all three to its `KaraokeLayerLineView`s:
/// SwiftUI re-evaluates an animated row containing an `NSViewRepresentable` every frame, and at a
/// line change that made the whole visible column's SwiftUI layout cost more than the song.
private struct SyncedLineEmphasisModifier: ViewModifier {
    let emphasis: LyricLineEmphasis
    let alignment: Alignment
    let usesLayerRenderer: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if self.usesLayerRenderer {
            content
        } else {
            content
                .opacity(self.emphasis.opacity)
                // Anchored to the edge the row sits on, so an other-singer line grows and shrinks
                // from its own side rather than sliding across the panel.
                .scaleEffect(self.emphasis.scale, anchor: self.alignment == .trailing ? .trailing : .leading)
                .offset(y: self.emphasis.drift)
                // Keyed to the resolved emphasis rather than to the status, so the row moves both
                // when it takes or gives the baton and when the highlight moves anywhere else in
                // the column. Never conditional: a line change is the panel's most visible motion.
                .animation(AppAnimation.lyricEmphasis, value: self.emphasis)
        }
    }
}

// MARK: - SyncedLineView

struct SyncedLineView: View, @MainActor Equatable {
    let line: SyncedLyricLine
    /// Index of this line, so the pause-dot lookup never scans the whole lyric sheet.
    let lineIndex: Int
    /// The edge this row is drawn against, which the sheet resolves — a line from its own
    /// singer, a row with nothing to sing from the line above it
    /// (`SyncedLyrics.isTrailingAligned(at:)`).
    let isTrailingAligned: Bool
    let status: SyncedLyrics.LineStatus
    /// This row's place on the column's emphasis falloff, resolved by the sheet. A row drawn on its
    /// own is the row being sung.
    var lineEmphasis: LyricLineEmphasis = .current
    let isLive: Bool
    let clock: LyricsPlaybackClock
    /// Measured line layouts, so a re-render of the sheet never measures a line again.
    let layoutCache: KaraokeLayoutCache
    let minimumFrameInterval: Double?
    let emphasis: Double
    /// Whether the karaoke glow is drawn (off for the Now Playing sidebar in light mode).
    var showsGlow: Bool = true
    /// How the line's words animate as they are sung.
    let style: LyricsAnimationStyle
    /// The Better Lyrics timing to draw with, when that is the style.
    var richTiming: RichLyricsTiming = .standard
    /// The size this row draws at; the sheet passes the size its caller asked for. The layout cache is
    /// keyed by it, so a row measured at one size is never drawn at another.
    var fontSize: CGFloat = SyncedLyricsDisplayView.defaultLineFontSize
    /// The surface's colours and metrics (see ``LyricsSheetPalette``).
    var palette: LyricsSheetPalette = .panel
    let seekAction: LyricsSeekAction
    /// Forces the SwiftUI renderer for A/B measurements (`KaraokeLayerScene` is skipped).
    var forcesSwiftUIRenderer: Bool = false

    /// Equality of everything a row draws, so SwiftUI skips a row whose inputs did not change.
    /// The clock and layout cache are compared by identity; the seek box too, so its handler can
    /// change without making every row a new value.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.line == rhs.line
            && lhs.lineIndex == rhs.lineIndex
            && lhs.isTrailingAligned == rhs.isTrailingAligned
            && lhs.status == rhs.status
            && lhs.lineEmphasis == rhs.lineEmphasis
            && lhs.isLive == rhs.isLive
            && lhs.clock === rhs.clock
            && lhs.layoutCache === rhs.layoutCache
            && lhs.minimumFrameInterval == rhs.minimumFrameInterval
            && lhs.emphasis == rhs.emphasis
            && lhs.showsGlow == rhs.showsGlow
            && lhs.style == rhs.style
            && lhs.richTiming == rhs.richTiming
            && lhs.fontSize == rhs.fontSize
            && lhs.palette == rhs.palette
            && lhs.seekAction === rhs.seekAction
            && lhs.forcesSwiftUIRenderer == rhs.forcesSwiftUIRenderer
    }

    var body: some View {
        // Measured once per line, not once per frame or per sheet re-render: a frame of
        // the wipe of this line is then arithmetic and drawing only. The backing vocal is
        // measured at its own smaller size and cached under its own key, so the two
        // layouts of one row never evict each other.
        let layout = self.layoutCache.layout(for: self.line, fontSize: self.fontSize, style: self.style)
        let backgroundLayout = self.layoutCache.backgroundLayout(
            for: self.line,
            fontSize: (self.fontSize * self.palette.backgroundFontScale) + self.palette.backgroundFontInset,
            style: self.style
        )

        let usesLayerRenderer = self.usesLayerRenderer(layout: layout, backgroundLayout: backgroundLayout)

        return Group {
            if usesLayerRenderer {
                self.layerContent(layout: layout, backgroundLayout: backgroundLayout)
            } else {
                KaraokeTimeSource(
                    line: self.line,
                    words: layout.words,
                    status: self.status,
                    isLive: self.isLive,
                    clock: self.clock,
                    minimumFrameInterval: self.minimumFrameInterval
                ) { displayTimeMs in
                    self.content(at: displayTimeMs, layout: layout, backgroundLayout: backgroundLayout)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: self.alignment)
        // A layer row animates its own emphasis on the hosted view's Core Animation layer. Letting
        // SwiftUI animate scale, offset and opacity over an `NSViewRepresentable` re-ran its
        // attribute graph and AppKit layout for every visible row on every frame of the line
        // change; the transition cost more CPU per second than the karaoke fill itself.
        .modifier(
            SyncedLineEmphasisModifier(
                emphasis: self.lineEmphasis,
                alignment: self.alignment,
                usesLayerRenderer: usesLayerRenderer
            )
        )
        .padding(.vertical, self.palette.rowVerticalPadding)
        .contentShape(Rectangle())
        .onTapGesture {
            self.seekAction(self.line.timeInMs)
        }
    }

    /// The edge this row is drawn against: a duet's second singer gets the trailing one.
    private var alignment: Alignment {
        self.isTrailingAligned ? .trailing : .leading
    }

    /// Whether this row is drawn by the Core Animation renderer.
    ///
    /// Braccato (word-timed and its staggered line-synced words), Better Lyrics word-timed and the
    /// classic word-timed wipe all use `KaraokeLayerScene`. A line timed only as a whole (either
    /// part of the row) for the non-Braccato styles stays on SwiftUI: it is one text layer revealed
    /// once, which the view already draws without per-word layers.
    private func usesLayerRenderer(layout: KaraokeLineLayout, backgroundLayout: KaraokeLineLayout?) -> Bool {
        guard !self.forcesSwiftUIRenderer else { return false }
        let hasLead = !self.line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasLead else { return false }
        // Braccato (word-timed and its staggered line-synced words) is ported to the layer scene.
        if self.style == .braccato { return true }
        guard self.style == .appleMusic || self.style == .betterLyrics else { return false }
        guard !layout.isLineSynced else { return false }
        if let backgroundLayout, backgroundLayout.isLineSynced { return false }
        return true
    }

    /// The classic word-timed wipe as two layer scenes (lead and backing vocal), each advanced by
    /// its own display link. Nothing here ticks with SwiftUI while the row is live.
    private func layerContent(layout: KaraokeLineLayout, backgroundLayout: KaraokeLineLayout?) -> some View {
        let hasLead = !self.line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(
            alignment: self.palette.alignsContentToSingerEdge && self.isTrailingAligned ? .trailing : .leading,
            spacing: self.palette.stackingSpacing
        ) {
            if hasLead {
                KaraokeLayerLineView(
                    layout: layout,
                    line: self.line,
                    status: self.status,
                    isLive: self.isLive,
                    clock: self.clock,
                    minimumFrameInterval: self.minimumFrameInterval,
                    color: self.palette.leadColor,
                    emphasis: self.emphasis,
                    showsGlow: self.showsGlow,
                    lineSpacing: self.palette.lineSpacing,
                    style: self.style,
                    richTiming: self.richTiming,
                    isTrailingAligned: self.isTrailingAligned,
                    lineEmphasis: self.lineEmphasis
                )
                .fixedSize(horizontal: false, vertical: self.palette.fixesLineSize)
            }
            if let backgroundLayout {
                KaraokeLayerLineView(
                    layout: backgroundLayout,
                    line: self.line.backingVocalLine,
                    status: self.status,
                    isLive: self.isLive,
                    clock: self.clock,
                    minimumFrameInterval: self.minimumFrameInterval,
                    color: self.palette.backgroundVocalColor,
                    emphasis: self.emphasis,
                    showsGlow: self.showsGlow,
                    lineSpacing: self.palette.lineSpacing,
                    style: self.style,
                    richTiming: self.richTiming,
                    isTrailingAligned: self.isTrailingAligned,
                    lineEmphasis: self.lineEmphasis
                )
                .fixedSize(horizontal: false, vertical: self.palette.fixesLineSize)
            }
        }
    }

    @ViewBuilder
    private func content(at displayTimeMs: Double, layout: KaraokeLineLayout, backgroundLayout: KaraokeLineLayout?) -> some View {
        let hasLead = !self.line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if !hasLead, backgroundLayout == nil {
            // A short instrumental gap that is not long enough for the pause dots.
            Text("♪")
                .font(.system(size: self.fontSize, weight: .bold))
                .lineSpacing(self.palette.gapLineSpacing)
                .foregroundStyle(self.palette.leadColor)
                .fixedSize(horizontal: false, vertical: self.palette.fixesLineSize)
        } else {
            VStack(
                alignment: self.palette.alignsContentToSingerEdge && self.isTrailingAligned ? .trailing : .leading,
                spacing: self.palette.stackingSpacing
            ) {
                if hasLead {
                    KaraokeLyricsLineView(
                        layout: layout,
                        displayTimeMs: displayTimeMs,
                        color: self.palette.leadColor,
                        emphasis: self.emphasis,
                        showsGlow: self.showsGlow,
                        lineSpacing: self.palette.lineSpacing,
                        style: self.style,
                        isSettled: self.status == .previous,
                        richTiming: self.richTiming,
                        isTrailingAligned: self.isTrailingAligned
                    )
                    .fixedSize(horizontal: false, vertical: self.palette.fixesLineSize)
                }
                if let backgroundLayout {
                    // The backing vocal is driven by the same display clock position as the
                    // lead: a word-timed one runs the same per-character wipe, and a phrase
                    // the source never timed is drawn as a line-synced row — revealed whole at
                    // the line's start, with no invented word boundaries. It is dimmer and
                    // smaller so it reads as accompaniment.
                    KaraokeLyricsLineView(
                        layout: backgroundLayout,
                        displayTimeMs: displayTimeMs,
                        color: self.palette.backgroundVocalColor,
                        emphasis: self.emphasis,
                        showsGlow: self.showsGlow,
                        lineSpacing: self.palette.lineSpacing,
                        style: self.style,
                        isSettled: self.status == .previous,
                        richTiming: self.richTiming,
                        isTrailingAligned: self.isTrailingAligned
                    )
                    .fixedSize(horizontal: false, vertical: self.palette.fixesLineSize)
                }
            }
        }
    }
}
