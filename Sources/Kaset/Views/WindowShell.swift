import AppKit
import os
import SwiftUI

// MARK: - WindowShellLayout

/// The window's column arithmetic: the bounds AppKit's split view items enforce, and the name its
/// autosave is written under.
///
/// A value type so the numbers the app says it wants and the numbers AppKit enforces are one statement
/// — the split items take their minimum and maximum thickness straight from here.
@available(macOS 26.0, *)
struct WindowShellLayout: Equatable {
    /// Bounds of the navigation sidebar. These are the numbers the sidebar used to state with
    /// `.navigationSplitViewColumnWidth(min:ideal:max:)`, and `minContentWidth` still counts the old ideal
    /// so the window's minimum total is the number it always was.
    var minSidebarWidth: CGFloat = 200
    var maxSidebarWidth: CGFloat = 300

    /// Minimum width of the page itself.
    ///
    /// The navigation sidebar is laid out *beside* this now, so this is the page's own width — not
    /// `detailMinWidth`, which counted the sidebar as part of the detail area. It is a floor the page is
    /// held to at every window width: a page squeezed below this is the page's controls cropped, which is
    /// what the window used to do to it (see `minimumWindowWidth(tracksColumn:)`).
    var minContentWidth: CGFloat = 680

    /// The narrowest the page is squeezed to by a *divider drag*, as opposed to a window resize.
    ///
    /// `minContentWidth` is what the **window's** minimum is computed from, so a window never opens with a
    /// page narrower than it. The split item, though, has to allow the page to give way: the side panes'
    /// ranges are stated as their own bounds, and with the page's floor enforced as a hard minimum those
    /// bounds had no room left at the window's own opening width (at 1280 the Now Playing column's cap was
    /// 313 at best and 293 with the navigation sidebar at its usual 220 — under the column's own minimum, so
    /// its divider could not move and a drag inward collapsed it, leaving the reader to toggle the column
    /// back open). A reader dragging a sidebar wider is asking for exactly that trade, so they get it, and
    /// the pane bounds stop depending on the window.
    ///
    /// It stays well above zero, so the page is still a page while the column is dragged out to its
    /// maximum, and the two panes can never squeeze it to nothing.
    var contentSqueezeWidth: CGFloat = 500

    /// The width the window's owner states for it, independent of which panes are open.
    ///
    /// The window's minimum is this or the panes' own sum, whichever is larger: `MainWindow` states it as
    /// the window's old `detailMinWidth`, so the floor the app has always had is kept, and the panes only
    /// raise it when they genuinely need the room.
    var minWindowWidth: CGFloat = 900

    /// Minimum content height of the window, in `contentLayoutRect` points (the titlebar excluded).
    ///
    /// 600 is the floor the app has always stated and every short-window layout is measured against:
    /// the fullscreen podcast's media column fits at 600 exactly, the Now Playing column's artwork
    /// floor plus its reserved rows is 466, and the page's player bar band is 64. The window used to
    /// rely on `NSWindow.contentMinSize` for this, which the root hosting controller's empty sizing
    /// options reset to zero on every layout pass (ADR-0086), so the window had no floor at all.
    var minimumContentHeight: CGFloat = 600

    /// The width AppKit's split view puts between two panes.
    ///
    /// `dividerStyle = .thin` is one point. Stated here so the window's minimum and the panes' limits are
    /// one piece of arithmetic rather than one number that reads the split view and another that cannot.
    static let dividerThickness: CGFloat = 1

    /// The window's minimum **content** width for a given column state.
    ///
    /// The panes' own minimums plus the dividers, with the page at `minContentWidth`: the window is never
    /// smaller than a page wide enough for its content, and the window used to satisfy a small window by
    /// shrinking the page instead — down to a stated `squeezedContentWidth` of 320 — and a split view cannot
    /// satisfy a requirement larger than its own width, so what AppKit did with the leftover was break a
    /// constraint and draw the page past the window's edge. Opening the column therefore asks for a window
    /// wide enough to hold it rather than making the page give way. `contentSqueezeWidth` is not part of
    /// this: it is what a *divider drag* may trade, never what a window resize may.
    func minimumWindowWidth(tracksColumn: Bool) -> CGFloat {
        let column = tracksColumn ? self.minInspectorWidth : 0
        let panes = self.minSidebarWidth + self.minContentWidth + column + (2 * Self.dividerThickness)
        return max(self.minWindowWidth, panes)
    }

    /// The window's minimum **content** size: the panes' width sum at this column state and the
    /// height floor. This is what `KasetMainWindow` enforces and what the shell grows to.
    func minimumWindowSize(tracksColumn: Bool) -> NSSize {
        NSSize(
            width: self.minimumWindowWidth(tracksColumn: tracksColumn),
            height: self.minimumContentHeight
        )
    }

    /// How wide the navigation sidebar may be at a given split width.
    ///
    /// What is left once the page's squeeze floor and the Now Playing column have been given theirs, so the
    /// three panes always add up and AppKit is never handed a requirement it cannot satisfy. Never below the
    /// sidebar's own minimum, which is what makes it a limit rather than a squeeze. The other panes' own
    /// **current** widths are the inputs, which is what keeps the two maxima consistent with each other:
    /// stated against their minimums instead, two panes could each sit inside their own cap and still not
    /// fit together.
    func sidebarMaximum(splitWidth: CGFloat, inspectorWidth: CGFloat, columnOpen: Bool) -> CGFloat {
        let column = columnOpen ? inspectorWidth : 0
        let room = splitWidth - self.contentSqueezeWidth - column - (2 * Self.dividerThickness)
        return max(self.minSidebarWidth, min(self.maxSidebarWidth, room))
    }

    /// How wide the Now Playing column may be at a given split width (see `sidebarMaximum`).
    func inspectorMaximum(splitWidth: CGFloat, sidebarWidth: CGFloat) -> CGFloat {
        let room = splitWidth - self.contentSqueezeWidth - sidebarWidth - (2 * Self.dividerThickness)
        return max(self.minInspectorWidth, min(self.maxInspectorWidth, room))
    }

    /// Bounds of the Now Playing sidebar.
    var minInspectorWidth: CGFloat = 300
    var maxInspectorWidth: CGFloat = 560

    /// AppKit persists the divider positions — and whether the panes are collapsed — under this name,
    /// so the window comes back the way the reader left it without the app tracking any of it.
    var autosaveName: String = "Kaset.MainSplitView"
}

// MARK: - WindowShell

/// The window's own layout: **one** `NSSplitViewController` with three panes — the navigation sidebar,
/// the page, and the Now Playing sidebar — each hosting SwiftUI.
///
/// ## Why the window is AppKit's
///
/// A macOS window has one toolbar, and a view's `ToolbarItem` is positioned against the *window*: with a
/// sidebar in the middle of the window there is no placement, spacer or order that keeps the page's own
/// controls off it. The platform's mechanism is a **tracking separator** — a separator that sits on a
/// split view's divider and moves with it, so the items before it are laid out against the region to its
/// left. That is how Finder and Mail keep their content clear of the inspector, and it needs a real
/// `NSSplitView` with a real divider to track.
///
/// SwiftUI only ever inserts one tracking separator, for the navigation sidebar, and exposes no
/// `ToolbarItemPlacement` for a second. So the shell is AppKit, and the toolbar is the app's own
/// `NSToolbar` (see `WindowToolbarController`) — installed by this controller because it is the object
/// that owns the split view the separators track.
///
/// ## What AppKit now provides
///
/// - `sidebarWithViewController:` / `inspectorWithViewController:` items, which *are* the sidebar and the
///   inspector AppKit's standard `NSToolbarSidebarTrackingSeparatorItemIdentifier` /
///   `NSToolbarInspectorTrackingSeparatorItemIdentifier` discover and align to.
/// - Collapse: `NSSplitViewController.toggleSidebar(_:)` / `toggleInspector(_:)` and the items' own
///   `canCollapse`, with the animation. The Now Playing column's item does not accept a *user* collapse, so
///   a divider drag stops at the column's minimum rather than collapsing the column; the toolbar toggle
///   turns the flag back on for the length of its own call (`toggleNowPlayingColumn`).
/// - The divider drag, its cursor, and the clamping to each item's minimum and maximum thickness — which
///   is why the app no longer has a resize handle, a divider observer or any width arithmetic.
/// - Persistence: `splitView.autosaveName`.
///
/// The app keeps only what is genuinely *its* decision: whether the Now Playing sidebar is open (that is
/// app state, and the pane's content is a function of it) and the width it opens at the first time.
@available(macOS 26.0, *)
struct WindowShell: NSViewControllerRepresentable {
    /// The three panes, already built where the SwiftUI environment they need is in scope.
    let sidebar: AnyView
    let content: AnyView
    let inspector: AnyView

    /// The player bar, hosted **beside** the page rather than by it (see `PagePaneController`), so a
    /// page's push/pop slide cannot move it. Built where the environment it needs is in scope.
    var bar: AnyView = AnyView(EmptyView())

    let layout: WindowShellLayout

    /// Whether the Now Playing sidebar is open. The app's page state is the source of truth, so the pane
    /// is collapsed or expanded from here; a collapse the reader performs — the toolbar toggle — is
    /// observed on the item and comes back through `onInspectorCollapsedChange`.
    let showsInspector: Bool
    /// Width the Now Playing sidebar opens at the first time the app runs; AppKit's autosave owns it from
    /// then on.
    let seedInspectorWidth: CGFloat
    let onInspectorCollapsedChange: (Bool) -> Void

    /// What the window's toolbar shows.
    let toolbar: WindowToolbarItems

    /// What the window's titlebar says: the title the page on screen published (`PageTitleModel`).
    /// Stated by the shell rather than by the pages' `.navigationTitle`, which is toolbar-managed
    /// content SwiftUI's window controller would answer by replacing the window's toolbar.
    let windowTitle: String

    /// The fullscreen player, hosted in the window's theme frame (see `PlayerOverlayHost` and ADR-0072).
    /// Defaulted for the harnesses that build the shell without it.
    var playerOverlay: AnyView = AnyView(EmptyView())

    /// Whether the player is presented: what lets it take clicks while it is up, and nothing while it is
    /// not. The view is mounted either way and shows itself from its own presentation state.
    var playerPresented: Bool = false

    /// Whether the podcast player is presented. It is drawn in the page tree, so it asks the window for
    /// one thing only: the bar taken off it (ADR-0074).
    var podcastPlayerPresented: Bool = false

    func makeNSViewController(context _: Context) -> WindowShellController {
        let controller = WindowShellController()
        controller.apply(
            sidebar: self.sidebar,
            content: self.content,
            bar: self.bar,
            inspector: self.inspector,
            layout: self.layout,
            state: WindowShellState(
                showsInspector: self.showsInspector,
                seedInspectorWidth: self.seedInspectorWidth,
                playerPresented: self.playerPresented
            ),
            playerOverlay: self.playerOverlay,
            podcastPlayerPresented: self.podcastPlayerPresented,
            toolbar: self.toolbar,
            windowTitle: self.windowTitle,
            onInspectorCollapsedChange: self.onInspectorCollapsedChange
        )
        return controller
    }

    func updateNSViewController(_ controller: WindowShellController, context _: Context) {
        controller.apply(
            sidebar: self.sidebar,
            content: self.content,
            bar: self.bar,
            inspector: self.inspector,
            layout: self.layout,
            state: WindowShellState(
                showsInspector: self.showsInspector,
                seedInspectorWidth: self.seedInspectorWidth,
                playerPresented: self.playerPresented
            ),
            playerOverlay: self.playerOverlay,
            podcastPlayerPresented: self.podcastPlayerPresented,
            toolbar: self.toolbar,
            windowTitle: self.windowTitle,
            onInspectorCollapsedChange: self.onInspectorCollapsedChange
        )
    }
}

// MARK: - WindowShellState

/// The parts of the shell that are the app's decision rather than AppKit's.
@available(macOS 26.0, *)
struct WindowShellState: Equatable {
    var showsInspector: Bool
    var seedInspectorWidth: CGFloat
    /// Whether the fullscreen player is presented. Part of the state so a change of it is an input like
    /// any other rather than an update the shell has to derive.
    var playerPresented: Bool = false
}

// MARK: - ShellPane

/// Hosts a pane's SwiftUI and hands its size to it **in the same layout pass**.
///
/// The Now Playing sidebar sizes its artwork and its embedded queue table to the column, and the divider
/// moves that column continuously. A size measured out of the layout (`.onGeometryChange` into `@State`)
/// arrives on the *next* pass, so every frame of a drag drew stale content: the artwork and the queue
/// column lagged the divider they belonged to, which is what made the drag look like the contents were
/// tearing away from their own width.
///
/// A `GeometryReader` is a layout container, so its child is built with the size being resolved rather
/// than a value remembered from the previous pass. The reader fills whatever the split view hands it, so
/// it never becomes an intrinsic size the divider would have to negotiate with.
///
/// The pane's top safe area comes from the same reader: it is AppKit's toolbar inset for the pane, the
/// band the column's backdrop is drawn under and its content is inset by, and reading it here keeps a
/// pane's whole geometry one statement from one pass.
@available(macOS 26.0, *)
struct ShellPane<Content: View>: View {
    @ViewBuilder var content: (_ size: CGSize, _ topInset: CGFloat) -> Content

    var body: some View {
        GeometryReader { proxy in
            self.content(proxy.size, proxy.safeAreaInsets.top)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
    }
}

// MARK: - PlayerOverlayHost

/// The fullscreen player's view, in the theme frame of the app's window.
///
/// It sits **below the titlebar and above everything else the window draws**: the panes, the player bar,
/// the bar's own surface. So the player's area is the song's art, the app's background cannot show through
/// it, and the titlebar's three buttons and the toolbar's items are above it and keep their clicks. No alpha
/// or visibility trick is needed on the toolbar for that, and none is done.
///
/// It refuses clicks until the player is presented, so a window with no player in front of it behaves
/// exactly as it did before the host existed.
@available(macOS 26.0, *)
@MainActor
final class PlayerOverlayHost: NSHostingView<AnyView> {
    /// Whether the player is on. When it is not, every click goes to the window's own views.
    var presented = false

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        self.presented ? super.hitTest(point) : nil
    }
}

// MARK: - PagePaneController

/// The content pane: the page, with the player bar fixed under it.
///
/// The bar is a **sibling** of the page's hosting view, not a part of it, and that is what keeps it still:
/// a `CATransition` moves the layer it is added to, so a bar drawn by the page slid away with it on every
/// push and pop (`PageSlideTransition`). The page is drawn behind the bar's band, so its own background is
/// still what the bar's glass sits on, and each page reserves that band with `PlayerBar.reservedBand`.
@available(macOS 26.0, *)
@MainActor
final class PagePaneController: NSViewController {
    private let page: NSViewController
    private let bar: NSViewController

    init(page: NSViewController, bar: NSViewController) {
        self.page = page
        self.bar = bar
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func loadView() {
        let container = NSView()
        self.view = container
        self.addChild(self.page)
        self.addChild(self.bar)

        let pageView = self.page.view
        let barView = self.bar.view
        for view in [pageView, barView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        NSLayoutConstraint.activate([
            pageView.topAnchor.constraint(equalTo: container.topAnchor),
            pageView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pageView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pageView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            barView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            barView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            barView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            barView.heightAnchor.constraint(equalToConstant: PlayerBar.bandHeight),
        ])
    }
}

// MARK: - WindowShellController

/// The three-pane split controller behind `WindowShell`, and the owner of the window's toolbar.
///
/// Note what it does *not* do: it never sets the managed split view's delegate or subviews, and it
/// touches only `vertical`, `dividerStyle` and `autosaveName` on it — anywhere else and
/// `NSSplitViewController` throws.
@available(macOS 26.0, *)
@MainActor
final class WindowShellController: NSSplitViewController {
    let sidebarController = WindowShellController.makePaneController()
    let contentController = WindowShellController.makePaneController()
    let inspectorController = WindowShellController.makePaneController()

    /// The player bar, hosted outside the page (see `PagePaneController`). Never measured for an intrinsic
    /// size: its band is the fixed one the page reserves, not whatever its contents would like.
    private let barController: NSHostingController<AnyView> = {
        let controller = NSHostingController(rootView: AnyView(EmptyView()))
        controller.sizingOptions = []
        return controller
    }()

    /// A pane's width is the split view item's (`minimumThickness`/`maximumThickness`, the autosaved
    /// divider), never its content's. Left to itself a pane's hosting controller derives a minimum and an
    /// intrinsic size by measuring the whole SwiftUI tree it hosts — a page's episode list included — on
    /// every constraint pass, which is the same walk the window's own hosting controller opts out of (see
    /// `AppDelegate.installMainWindow`).
    private static func makePaneController() -> NSHostingController<AnyView> {
        let controller = NSHostingController(rootView: AnyView(EmptyView()))
        controller.sizingOptions = []
        return controller
    }

    var onInspectorCollapsedChange: ((Bool) -> Void)?

    private let toolbarController = WindowToolbarController()
    /// The bar's surface, which AppKit draws only in fullscreen (see `WindowBarBackdropView`).
    private let barBackdrop = WindowBarBackdropController()
    /// The fullscreen player's titlebar strip: takes the top band's presses while the player covers the
    /// window, so dragging moves the window through the app's own drag (see `PlayerTitlebarDragStripView`).
    private let playerDragStrip = PlayerTitlebarDragStripView(frame: .zero)

    /// The fullscreen player's host: one view in the window's theme frame, installed once (see
    /// ``PlayerOverlayHost`` and ADR-0072).
    private let playerHost = PlayerOverlayHost(rootView: AnyView(EmptyView()))
    /// Whether the player's own root has been given to the host. It is given **once**: replacing it from a
    /// layout pass crashed the app inside observation tracking (ADR-0072).
    private var hasInstalledPlayerRoot = false
    private weak var playerHostWindow: NSWindow?
    /// The player's own root, held until a window exists to adopt it.
    private var playerOverlay = AnyView(EmptyView())
    private var playerPresented = false
    /// The podcast player: drawn in the page tree, but it covers the bar the same way (ADR-0074).
    private var podcastPlayerPresented = false

    private let logger = DiagnosticsLogger.ui

    /// The content item's view: the page, with the bar's band under it.
    private lazy var contentPane = PagePaneController(page: self.contentController, bar: self.barController)

    private var sidebarItem: NSSplitViewItem?
    private var contentItem: NSSplitViewItem?
    private var inspectorItem: NSSplitViewItem?

    private var layout = WindowShellLayout()
    private var state = WindowShellState(showsInspector: false, seedInspectorWidth: 380)
    /// What the window's toolbar was last told to show (see `applyTitleVisibility`).
    private var toolbarItems = WindowToolbarItems(
        tracksColumn: false,
        showsAI: false,
        showsNowPlayingToggle: false,
        canGoBack: false,
        pageTitle: "Kaset",
        pageControls: nil,
        sidebarHeader: nil,
        onBack: {},
        onAI: {}
    )
    /// Set while this controller writes the panes' own state, so the resulting KVO notification is not
    /// read back as a reader's action.
    private var isApplyingState = false
    /// The app's last visibility value the Now Playing pane was told, so a repeat of it is not applied
    /// over a reader's click (see `applyInspectorVisibility`).
    private var appliedShowsInspector: Bool?
    /// How many reader presses the column has had, and which of them the app's current state was stated
    /// after. A state from an earlier press is behind the pane and must not move it.
    private var readerToggleCount = 0
    private var stateReaderToggleCount = 0
    private var needsStateApply = true
    private var hasSeededDivider = false
    private var pendingToolbarInstall: Task<Void, Never>?
    /// A column visibility the app asked for, waiting for the update that asked to finish.
    private var pendingInspectorVisibility: Task<Void, Never>?
    private var inspectorCollapseObservation: NSKeyValueObservation?
    /// Watches for anything putting its own toolbar in the window (see `observeToolbarTakeover`).
    private var toolbarObservation: NSKeyValueObservation?
    /// A title view AppKit left in the row is being worked around (see `checkTitleSlot`).
    private var pendingTitleSlotRepair: Task<Void, Never>?
    /// The detached fullscreen titlebar window hidden while a player covers a fullscreen window, and
    /// the state that reveals it again when the pointer reaches the top edge.
    private weak var playerHiddenTitlebarWindow: NSWindow?
    private var hiddenTitlebarAlphaObservation: NSKeyValueObservation?
    private var titlebarPointerMonitor: Any?
    private var isTitlebarRevealed = false
    private weak var observedFullscreenWindow: NSWindow?
    private var fullscreenObservers: [any NSObjectProtocol] = []

    #if DEBUG
    // MARK: - Diagnostics state

    /// Throttling for the layout log: one entry per meaningful width change, not one per layout pass.
    private var lastLoggedSplitWidth: CGFloat = .nan
    private var lastLoggedInspectorCollapsed = false
    private var hasLoggedLayout = false
    private var wasInLiveResize = false
    private var hasLoggedSidebarSurface = false
    private var sidebarSurfaceProbeAttempts = 0
    private var sidebarSurfaceSettledProbe: Task<Void, Never>?
    #endif

    /// Whether the app has already placed the Now Playing divider at its first-run width. After that
    /// AppKit's autosave owns the position, so the app must never touch it again.
    private static let dividerSeededKey = "Kaset.MainSplitView.seeded"

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        // The toolbar's Now Playing toggle runs AppKit's own inspector toggle, so the column opens and
        // closes with AppKit's animation and AppKit's bookkeeping — the app only says which object the
        // item's action is addressed to. A collapse the reader performs is read back off the item and fed
        // into the app's state by `inspectorCollapseDidChange`.
        self.toolbarController.onToggleNowPlaying = { [weak self] in
            self?.toggleNowPlayingColumn()
        }
        self.configureSplitView()
        // The toolbar's two tracking separators are stated against this controller's split view rather than
        // discovered by AppKit (see `WindowToolbarController.trackedSplitView`).
        self.toolbarController.trackedSplitView = self.splitView
    }

    /// Collapses or expands the Now Playing column with AppKit's own animation.
    ///
    /// `NSSplitViewController.toggleInspector(_:)` is where the animation comes from, and it is a no-op
    /// while the item's `canCollapse` is off — which it is, because that flag is what makes a divider drag
    /// stop at the column's minimum instead of collapsing the column (`configureSplitView`). So the flag is
    /// turned on for the length of this call and put straight back: the collapse decision AppKit takes here
    /// is never a drag's, and no drag can begin inside a button's action.
    private func animateInspectorToggle() {
        guard let inspectorItem = self.inspectorItem else { return }
        let canCollapse = inspectorItem.canCollapse
        inspectorItem.canCollapse = true
        self.toggleInspector(nil)
        inspectorItem.canCollapse = canCollapse
    }

    /// The toolbar's Now Playing toggle: AppKit's own animated inspector toggle.
    func toggleNowPlayingColumn() {
        self.animateInspectorToggle()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if self.needsStateApply, self.isViewLoaded {
            self.needsStateApply = false
            self.applyStateToItems()
        }
        // The seed needs a real split view width, so it waits for the first layout that has one.
        if self.state.showsInspector, self.splitView.bounds.width > 0 {
            self.seedDividerIfNeeded()
        }
        self.applyWindowChrome()
        // The panes' limits depend on the width the split view actually has, so they are decided here and
        // re-asserted every pass, alongside the minimum the window itself is held to.
        self.applyPaneLimits()
        self.applyWindowMinimumSize()
        #if DEBUG
        self.logLayoutIfNeeded()
        self.logSidebarSurfaceIfNeeded()
        #endif
        self.installToolbar()
        if let window = self.view.window {
            self.barBackdrop.install(in: window, contentPane: self.contentController.view)
        }
        self.installPlayerOverlayIfNeeded()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        self.installToolbar()
        if let window = self.view.window {
            self.barBackdrop.install(in: window, contentPane: self.contentController.view)
        }
        self.installPlayerOverlayIfNeeded()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        self.pendingTitleSlotRepair?.cancel()
        self.pendingTitleSlotRepair = nil
        for observer in self.fullscreenObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        self.fullscreenObservers = []
        self.observedFullscreenWindow = nil
        self.restorePlayerHiddenTitlebar()
        self.barBackdrop.remove()
        // The player's host stays in the theme frame. Closing the window only hides it
        // (`AppDelegate.windowShouldClose` orders it out), and taking the player out here tore the
        // presentation down and put it back on the hidden window's next layout — whose appear took the
        // window, so the window the reader had just closed ordered itself back in (ADR-0073). A window
        // that is hidden is not a player that has been left; it is the same presentation, off screen.
    }

    // MARK: - The fullscreen player

    /// Puts the player in the window and keeps it there. Idempotent: called from every layout pass.
    private func installPlayerOverlayIfNeeded() {
        guard let window = self.view.window, let themeFrame = window.contentView?.superview else { return }
        self.observeFullscreenIfNeeded(of: window)
        if self.playerHostWindow !== window || self.playerHost.superview !== themeFrame {
            self.adoptPlayerOverlay(in: window, themeFrame: themeFrame)
        }
        self.playerHost.frame = themeFrame.bounds
        self.playerHost.presented = self.playerPresented
        self.raisePlayerOverlayAboveBarSurface(in: themeFrame, window: window)
        self.applyPlayerToolbarVisibility(in: themeFrame, window: window)
        // The app's own glass under the toolbar goes with the row: the music player covers it, the podcast
        // player is drawn below it and would show it across its top band.
        self.barBackdrop.setCovered(self.isBarCovered)
        self.updatePlayerTitlebarVisibility(for: window)
        self.installPlayerDragStrip(in: themeFrame, window: window)
    }

    /// Keeps the player's titlebar strip in the window's top band while the player is presented, above the
    /// player's host and below the titlebar container, and takes it out when the player closes or the
    /// window is in a fullscreen Space (where the window is not moved by its titlebar).
    private func installPlayerDragStrip(in themeFrame: NSView, window: NSWindow) {
        guard self.playerPresented, !window.styleMask.contains(.fullScreen) else {
            self.playerDragStrip.removeFromSuperview()
            return
        }
        let height = WindowBarBackdropView.height
        self.playerDragStrip.frame = NSRect(
            x: 0,
            y: themeFrame.bounds.height - height,
            width: themeFrame.bounds.width,
            height: height
        )
        let stripIndex = themeFrame.subviews.firstIndex(of: self.playerDragStrip) ?? -1
        let hostIndex = themeFrame.subviews.firstIndex(of: self.playerHost) ?? -1
        if let titlebar = themeFrame.subviews.first(where: Self.isTitlebarContainer) {
            let titlebarIndex = themeFrame.subviews.firstIndex(of: titlebar) ?? themeFrame.subviews.count
            if stripIndex <= hostIndex || stripIndex >= titlebarIndex {
                themeFrame.addSubview(self.playerDragStrip, positioned: .below, relativeTo: titlebar)
            }
        } else if stripIndex <= hostIndex, self.playerHost.superview === themeFrame {
            themeFrame.addSubview(self.playerDragStrip, positioned: .above, relativeTo: self.playerHost)
        }
    }

    /// Watches real fullscreen transitions while a player is up, so the detached fullscreen titlebar is
    /// hidden for the player only and comes back as soon as the player closes or the window leaves the
    /// Space. Normal fullscreen browsing keeps AppKit's always-visible bar.
    private func observeFullscreenIfNeeded(of window: NSWindow) {
        guard self.observedFullscreenWindow !== window else { return }
        for observer in self.fullscreenObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        self.observedFullscreenWindow = window
        let center = NotificationCenter.default
        self.fullscreenObservers = [
            center.addObserver(
                forName: NSWindow.didEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.installPlayerOverlayIfNeeded()
                }
            },
            center.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.installPlayerOverlayIfNeeded()
                }
            },
        ]
    }

    /// In a native fullscreen Space AppKit hosts the titlebar bar in a detached window of its own, above
    /// the app's window, and keeps it visible. While a player covers the fullscreen window that window is
    /// hidden (alpha 0), and shown again only when the pointer reaches the top edge — the same reveal the
    /// system's own auto-hide toolbar gives, but scoped to the player. Normal fullscreen browsing never
    /// touches it.
    private func updatePlayerTitlebarVisibility(for window: NSWindow) {
        let titlebarWindow = self.isBarCovered && window.styleMask.contains(.fullScreen)
            ? Self.detachedFullscreenTitlebarWindow(of: window)
            : nil
        guard self.playerHiddenTitlebarWindow !== titlebarWindow else { return }
        self.restorePlayerHiddenTitlebar()
        guard let titlebarWindow else { return }
        self.playerHiddenTitlebarWindow = titlebarWindow
        self.isTitlebarRevealed = false
        if let screen = window.screen ?? NSScreen.main {
            self.isTitlebarRevealed = NSEvent.mouseLocation.y >= screen.frame.maxY - Self.titlebarRevealEdge
        }
        self.applyPlayerTitlebarVisibility()
        // AppKit sets the detached titlebar's alpha back to 1 when the pointer reaches the top edge (and,
        // with auto-hide off, leaves it visible). Re-state our own decision whenever it does that.
        self.hiddenTitlebarAlphaObservation = titlebarWindow.observe(\.alphaValue, options: [.new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, self.playerHiddenTitlebarWindow === window else { return }
                self.applyPlayerTitlebarVisibility()
            }
        }
        self.titlebarPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.pointerMovedForTitlebarReveal()
            }
            return event
        }
        DiagnosticsLogger.ui.notice("Fullscreen player: titlebar under player control")
    }

    /// How close to the top edge the pointer must get to reveal the hidden titlebar, and how far down the
    /// revealed bar it may travel before it hides again.
    private static let titlebarRevealEdge: CGFloat = 4
    private static let titlebarRevealStay: CGFloat = 90

    private func pointerMovedForTitlebarReveal() {
        guard let window = self.view.window,
              let screen = window.screen ?? NSScreen.main else { return }
        let top = screen.frame.maxY
        let y = NSEvent.mouseLocation.y
        let revealed = self.isTitlebarRevealed
            ? y >= top - Self.titlebarRevealStay
            : y >= top - Self.titlebarRevealEdge
        guard revealed != self.isTitlebarRevealed else { return }
        self.isTitlebarRevealed = revealed
        self.applyPlayerTitlebarVisibility()
    }

    private func applyPlayerTitlebarVisibility() {
        guard let titlebarWindow = self.playerHiddenTitlebarWindow else { return }
        let alpha: CGFloat = self.isTitlebarRevealed ? 1 : 0
        if titlebarWindow.alphaValue != alpha {
            titlebarWindow.alphaValue = alpha
        }
        if titlebarWindow.ignoresMouseEvents == self.isTitlebarRevealed {
            titlebarWindow.ignoresMouseEvents = !self.isTitlebarRevealed
        }
    }

    /// Stops controlling the titlebar and gives it back to AppKit, fully visible and clickable.
    private func restorePlayerHiddenTitlebar() {
        self.hiddenTitlebarAlphaObservation = nil
        if let monitor = self.titlebarPointerMonitor {
            NSEvent.removeMonitor(monitor)
        }
        self.titlebarPointerMonitor = nil
        self.isTitlebarRevealed = false
        guard let titlebarWindow = self.playerHiddenTitlebarWindow else { return }
        self.playerHiddenTitlebarWindow = nil
        titlebarWindow.alphaValue = 1
        titlebarWindow.ignoresMouseEvents = false
    }

    /// The fullscreen titlebar window, when AppKit has detached it from the app's window.
    private static func detachedFullscreenTitlebarWindow(of window: NSWindow) -> NSWindow? {
        guard let titlebarWindow = window.standardWindowButton(.closeButton)?.window,
              titlebarWindow !== window
        else { return nil }
        return titlebarWindow
    }

    /// Whether a fullscreen player is covering the bar's region.
    private var isBarCovered: Bool {
        self.playerPresented || self.podcastPlayerPresented
    }

    /// Takes the window's bar off the player without touching the window.
    ///
    /// The bar's **view** is hidden, not the toolbar. Hiding the toolbar changes the titlebar's height and
    /// moves the three window buttons with it (measured: the row goes from 1280×52 to nothing). Hiding the
    /// view leaves the row and the buttons exactly where they are, and the row draws nothing over the
    /// player. Measured in the probe: the toolbar row, the three buttons, the split view and the page's
    /// scroll position are identical with the view hidden.
    private func applyPlayerToolbarVisibility(in themeFrame: NSView, window: NSWindow) {
        let covered = self.isBarCovered
        // In a fullscreen Space AppKit moves the toolbar's view into the detached titlebar window, so
        // a view hidden before entering fullscreen has to be found there to be put back.
        var roots = [themeFrame]
        if let titlebarContent = Self.detachedFullscreenTitlebarWindow(of: window)?.contentView {
            roots.append(titlebarContent)
        }
        for root in roots {
            for toolbarView in Self.toolbarViews(in: root) where toolbarView.isHidden != covered {
                toolbarView.isHidden = covered
                let message = "Fullscreen player: toolbar view hidden=\(covered)"
                DiagnosticsLogger.ui.notice("\(message, privacy: .public)")
            }
        }
    }

    /// The toolbar's own views, wherever AppKit put them (the theme frame or the detached fullscreen
    /// titlebar window).
    private static func toolbarViews(in root: NSView) -> [NSView] {
        var found: [NSView] = []
        var pending = [root]
        while let view = pending.popLast() {
            if String(describing: type(of: view)).contains("ToolbarView") { found.append(view) }
            pending.append(contentsOf: view.subviews)
        }
        return found
    }

    /// Adopts the window's theme frame. The host is added last below the titlebar, so it covers the panes,
    /// the player bar and the app's bar surface, and never the traffic lights or the toolbar.
    private func adoptPlayerOverlay(in window: NSWindow, themeFrame: NSView) {
        self.playerHostWindow = window
        if !self.hasInstalledPlayerRoot {
            self.playerHost.rootView = self.playerOverlay
            self.hasInstalledPlayerRoot = true
        }
        self.playerHost.sizingOptions = []
        self.playerHost.autoresizingMask = [.width, .height]
        self.playerHost.frame = themeFrame.bounds
        self.insertPlayerOverlay(in: themeFrame, window: window)
        let message = "Fullscreen player host installed: \(Int(themeFrame.bounds.width))x"
            + "\(Int(themeFrame.bounds.height))"
        DiagnosticsLogger.ui.notice("\(message, privacy: .public)")
    }

    /// The titlebar's own container, found by its name: it is the one view the player must stay below,
    /// because the three window buttons and the toolbar's items are its subviews.
    private static func isTitlebarContainer(_ view: NSView) -> Bool {
        String(describing: type(of: view)).contains("Titlebar")
    }

    private func insertPlayerOverlay(in themeFrame: NSView, window: NSWindow) {
        if let titlebar = themeFrame.subviews.first(where: Self.isTitlebarContainer) {
            themeFrame.addSubview(self.playerHost, positioned: .below, relativeTo: titlebar)
            if self.playerDragStrip.superview === themeFrame {
                themeFrame.addSubview(self.playerDragStrip, positioned: .below, relativeTo: titlebar)
            }
        } else {
            themeFrame.addSubview(self.playerHost, positioned: .above, relativeTo: window.contentView)
            if self.playerDragStrip.superview === themeFrame {
                themeFrame.addSubview(self.playerDragStrip, positioned: .above, relativeTo: self.playerHost)
            }
        }
    }

    /// The bar's surface is installed by the layout pass too, and one added after the player would draw the
    /// page's blur over the player's top band. The player goes back above it.
    private func raisePlayerOverlayAboveBarSurface(in themeFrame: NSView, window: NSWindow) {
        guard let surface = themeFrame.subviews.first(where: { $0 is WindowBarBackdropView }),
              let hostIndex = themeFrame.subviews.firstIndex(of: self.playerHost),
              let surfaceIndex = themeFrame.subviews.firstIndex(of: surface),
              surfaceIndex > hostIndex
        else { return }
        self.insertPlayerOverlay(in: themeFrame, window: window)
    }

    // MARK: - Inputs

    func apply(
        sidebar: AnyView,
        content: AnyView,
        // Defaulted for the harnesses that build the shell without a bar: the bar is the app's page
        // chrome, not part of the shell's own layout.
        bar: AnyView = AnyView(EmptyView()),
        inspector: AnyView,
        layout: WindowShellLayout,
        state: WindowShellState,
        // Defaulted for the harnesses that never present the player.
        playerOverlay: AnyView = AnyView(EmptyView()),
        // The podcast player is drawn in the page tree, not in the player's host: it declares where the
        // shared WebView's video belongs and `MainWindow` places it there (ADR-0017). What it needs from
        // the window is the same thing the music player needs — the bar taken off it.
        podcastPlayerPresented: Bool = false,
        toolbar: WindowToolbarItems,
        windowTitle: String,
        onInspectorCollapsedChange: @escaping (Bool) -> Void
    ) {
        // The panes are replaced every pass; SwiftUI diffs them.
        self.sidebarController.rootView = sidebar
        self.contentController.rootView = content
        self.barController.rootView = bar
        self.inspectorController.rootView = inspector

        self.onInspectorCollapsedChange = onInspectorCollapsedChange
        self.toolbarItems = toolbar
        // The player's root is kept rather than installed here: the host has one root for the window's life.
        self.playerOverlay = playerOverlay
        self.playerPresented = state.playerPresented
        self.podcastPlayerPresented = podcastPlayerPresented
        self.installPlayerOverlayIfNeeded()
        // The title yields the page region's leading slot to the back control, so its visibility is
        // decided *before* the toolbar's items are: swapping the items first left one frame in which
        // the new back control was laid out after the still-visible title — the control flashing over
        // with the page's other controls on the right.
        self.applyTitleVisibility()
        self.applyWindowTitle(windowTitle)
        self.toolbarController.apply(items: toolbar, onAI: toolbar.onAI)
        // Every state this shell is handed is also a chance to notice that the window's toolbar is no
        // longer the app's. Repairing it here rather than only from a layout or appearance pass is what
        // keeps a toolbar something else put in the window from standing — empty — until the next time
        // AppKit happens to lay the window out.
        self.installToolbar()

        guard layout != self.layout || state != self.state else { return }
        let layoutChanged = layout != self.layout
        self.layout = layout
        self.state = state
        // Which press this visibility belongs to: a state stated before the reader's last one is stale.
        self.stateReaderToggleCount = self.readerToggleCount

        guard self.isViewLoaded else { return }
        self.needsStateApply = true
        if layoutChanged {
            self.applyStateToItems()
        } else {
            // Opening or closing the Now Playing column is a *window* operation — AppKit collapses the
            // split item, the window's minimum is restated for it, and the window can be grown to hold
            // it — and it is asked for from inside a SwiftUI update. Opening the fullscreen player does
            // exactly that (`PlayerService.showFullscreenNowPlaying` hides the column), so the exit that
            // follows is asked for while AppKit is still finishing that collapse. Applying it one runloop
            // turn later is the same move the window's chrome change and the player's dismissal make
            // (`MainWindow.scheduleWindowChromeUpdate`), and for the same reason.
            self.scheduleInspectorVisibility()
        }
    }

    /// The column's visibility, one runloop turn after the update that asked for it (see `apply`).
    private func scheduleInspectorVisibility() {
        self.pendingInspectorVisibility?.cancel()
        self.pendingInspectorVisibility = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.applyInspectorVisibility(animated: true)
        }
    }

    // MARK: - Split view

    private func configureSplitView() {
        self.splitView.isVertical = true
        self.splitView.dividerStyle = .thin
        // Divider positions *and* collapse state are AppKit's to remember from here on.
        self.splitView.autosaveName = self.layout.autosaveName

        // A real sidebar and a real inspector, not two generic panes: these are the items AppKit's own
        // tracking separators discover and align to, and the ones `toggleSidebar:` / `toggleInspector:`
        // act on. Without that, the toolbar's items cannot be bounded by the columns at all.
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: self.sidebarController)
        sidebarItem.canCollapse = true
        sidebarItem.canCollapseFromWindowResize = false
        // Stated rather than defaulted: full height is what lets the sidebar's material run under the
        // transparent titlebar instead of starting below a bar, and it is what the user reported as
        // missing when the window was briefly made standard.
        sidebarItem.allowsFullHeightLayout = true

        let contentItem = NSSplitViewItem(viewController: self.contentPane)
        contentItem.canCollapse = false
        // The lowest holding priority: a window resize gives its space to the page, not to a sidebar.
        contentItem.holdingPriority = NSLayoutConstraint.Priority(249)

        let inspectorItem = NSSplitViewItem(inspectorWithViewController: self.inspectorController)
        // A divider drag **stops** at the column's minimum; it does not collapse it. AppKit's rule for a
        // collapsible item is that a drag past its minimum collapses it, which read as the column breaking
        // exactly where a narrow column is still useful. Collapsing is the toolbar toggle's job, which turns
        // this flag back on for its own call (`toggleNowPlayingColumn`), and `isCollapsed` can still be set
        // programmatically with it off — which is how the app's state hides the column.
        inspectorItem.canCollapse = false
        inspectorItem.canCollapseFromWindowResize = false
        // The column's artwork belongs to the top edge of the window, not to a strip below the toolbar.
        inspectorItem.allowsFullHeightLayout = true
        // Just above the page's, so the column keeps the width the reader gave it when the *window* is
        // resized: without a stated priority the two flexible panes trade width arbitrarily, and the
        // column visibly lost its divider position on every window resize.
        inspectorItem.holdingPriority = NSLayoutConstraint.Priority(251)

        self.addSplitViewItem(sidebarItem)
        self.addSplitViewItem(contentItem)
        self.addSplitViewItem(inspectorItem)

        self.sidebarItem = sidebarItem
        self.contentItem = contentItem
        self.inspectorItem = inspectorItem

        // KVO rather than a split view delegate: the controller *is* the split view's delegate, and
        // replacing it throws.
        self.inspectorCollapseObservation = inspectorItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
            MainActor.assumeIsolated {
                guard let self, let collapsed = change.newValue else { return }
                self.inspectorCollapseDidChange(collapsed)
            }
        }
    }

    /// Applies the thickness bounds and the app's visibility decision to the items.
    private func applyStateToItems() {
        guard let sidebarItem = self.sidebarItem,
              let inspectorItem = self.inspectorItem
        else { return }

        sidebarItem.minimumThickness = self.layout.minSidebarWidth
        sidebarItem.maximumThickness = self.layout.maxSidebarWidth
        // The page's minimum is stated in `applyPaneLimits` rather than here, and the side panes' *maxima*
        // are functions of the width the window has, so they live there too.
        inspectorItem.minimumThickness = self.layout.minInspectorWidth
        inspectorItem.maximumThickness = self.layout.maxInspectorWidth

        self.applyInspectorVisibility()
    }

    /// Collapses or expands the Now Playing pane from the app's own state.
    ///
    /// `animated` is for a change asked for from outside a layout pass (the transport's lyrics/queue
    /// buttons, ⌘L, the Settings switch): it runs AppKit's own toggle, which is where the column's open and
    /// close animation comes from. A change applied *inside* a layout pass states the item's `isCollapsed`
    /// directly instead — AppKit lays the panes out from that toggle, and doing that while it is laying the
    /// split view out is how a constraint pass is entered re-entrantly.
    private func applyInspectorVisibility(animated: Bool = false) {
        guard let inspectorItem = self.inspectorItem else { return }
        let showsInspector = self.state.showsInspector
        // Only a **new** app value is the shell's to state. The reader's press moves the pane first and
        // the app's state reaches the shell a turn later, so re-stating a value the shell has already
        // stated answers a press that opened the column with a closure: the app's log shows
        // `collapsed=false` followed by `collapsed=true` 33 ms later, on every press. A layout pass still
        // holding the previous value is exactly that repeat, and it must not undo a newer click.
        guard self.appliedShowsInspector != showsInspector else { return }
        // A state stated before the reader's last press is behind the pane, not a request to move it: the
        // app has not caught up with the click yet, and applying this value would undo it.
        guard self.stateReaderToggleCount == self.readerToggleCount else { return }

        let shouldCollapse = !showsInspector
        if inspectorItem.isCollapsed != shouldCollapse {
            MainThreadStallReporter.shared.note(
                shouldCollapse ? "the Now Playing column is being collapsed" : "the Now Playing column is being opened"
            )
            self.isApplyingState = true
            if animated {
                self.animateInspectorToggle()
            } else {
                inspectorItem.isCollapsed = shouldCollapse
            }
            self.isApplyingState = false
            MainThreadStallReporter.shared.note("the Now Playing column's collapse was applied")
        }
        // Recorded only once the pane is in the state asked for: an app-driven open that AppKit refused
        // (no room for the column at this window width) is left unrecorded, so it is tried again when
        // there is room rather than silently abandoned.
        if inspectorItem.isCollapsed == shouldCollapse {
            self.appliedShowsInspector = showsInspector
        }
        // All three follow every change to the column: the window's minimum is restated for the panes that
        // are now open, the window is made wide enough to hold them rather than left to squeeze the page,
        // and the side panes' limits are re-stated for the width that leaves.
        self.applyWindowMinimumSize()
        self.growWindowToMinimumIfNeeded()
        self.applyPaneLimits()
    }

    /// Grows the window to the minimum the panes need, when it is smaller than that.
    ///
    /// Opening the Now Playing column adds a 300pt pane, and a frame restored from a build whose arithmetic
    /// was different can be narrower or shorter than the panes need either way. The alternative to growing
    /// is a split view drawn past the window's edge (see `applyPaneLimits`) or content cut off at the
    /// bottom, so the window is resized to its own minimum, keeping its top-left corner. It only ever
    /// *grows*, and only to that minimum: a frame the reader chose that is big enough is left exactly as
    /// they left it, and a reader's divider drag never resizes the window under them.
    private func growWindowToMinimumIfNeeded() {
        guard let window = self.view.window else { return }
        let minimum = self.layout.minimumWindowSize(
            tracksColumn: self.inspectorItem?.isCollapsed == false
        )
        let content = window.contentLayoutRect.size
        guard content.width < minimum.width - 0.5 || content.height < minimum.height - 0.5 else { return }

        var frame = window.frame
        let chrome = NSSize(
            width: window.frame.width - content.width,
            height: window.frame.height - content.height
        )
        frame.size.width = max(frame.size.width, minimum.width + chrome.width)
        frame.size.height = max(frame.size.height, minimum.height + chrome.height)
        // Narrowed to the space the screen actually has, so a small display gets the size it can rather
        // than a window hanging off the edge.
        if let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            frame.origin.x -= max(0, frame.maxX - visible.maxX)
            frame.origin.y -= max(0, frame.maxY - visible.maxY)
            frame.size.width = min(frame.size.width, visible.width)
            frame.size.height = min(frame.size.height, visible.height)
        }
        // A minimum larger than the screen leaves the window alone: repeating the same resize would
        // only loop the layout pass.
        guard frame.size != window.frame.size else { return }
        MainThreadStallReporter.shared.note("the window is being grown to the panes' minimum")
        window.setFrame(frame, display: true, animate: false)
        let message = "Shell window grown to its minimum: content="
            + "\(Int(window.contentLayoutRect.width))x\(Int(window.contentLayoutRect.height)) "
            + "minimum=\(Int(minimum.width))x\(Int(minimum.height)) "
            + "columnOpen=\(self.inspectorItem?.isCollapsed == false)"
        self.logger.info("\(message, privacy: .public)")
    }

    /// The panes' limits: the page's squeeze floor, and how wide either side pane may be right now.
    ///
    /// The window's minimum is the page's stated width (`minContentWidth`), held at every window width — it
    /// is not a function of the room that is left, which is what it used to be. Shrinking it was how the
    /// window stayed small, and a page squeezed to the old `squeezedContentWidth` of 320 is a page whose
    /// controls are cut off.
    ///
    /// What gives way instead is the *page*, and only while a reader drags a divider: the item enforces
    /// `contentSqueezeWidth`, so the side panes keep their stated bounds at any window width and the page
    /// absorbs the difference. A window resize never does this — the window's minimum keeps the page at
    /// `minContentWidth` — so the page only gives way when the reader asks for a wider sidebar.
    ///
    /// The side panes are still capped at what is left once the squeeze floor and the other pane have
    /// been given theirs, so the three panes always add up to the split view and AppKit is never handed a
    /// requirement it cannot satisfy (its answer to one is to break a constraint and draw a pane past the
    /// window's edge). The caps are read from the panes' **current** widths, which is what keeps them
    /// consistent with each other — with the minimums of the other pane, two panes could each be within
    /// their own cap and still not fit together. Clamping only ever narrows a pane and never below its
    /// minimum, so the pass settles rather than oscillating.
    private func applyPaneLimits() {
        guard let contentItem = self.contentItem,
              let sidebarItem = self.sidebarItem,
              let inspectorItem = self.inspectorItem
        else { return }

        // The page's *own* floor is the window's (`minContentWidth`); what the split item enforces is the
        // squeeze floor, so a divider drag can trade page width for a side pane's range. See
        // `WindowShellLayout.contentSqueezeWidth`.
        contentItem.minimumThickness = self.layout.contentSqueezeWidth

        let splitWidth = self.splitView.bounds.width
        guard splitWidth > 0 else { return }

        let panes = self.splitView.arrangedSubviews
        let sidebarWidth = panes.first?.frame.width ?? self.layout.minSidebarWidth
        let inspectorWidth = panes.count > 2 ? panes[2].frame.width : 0
        let columnOpen = !inspectorItem.isCollapsed

        let sidebarMaximum = self.layout.sidebarMaximum(
            splitWidth: splitWidth,
            inspectorWidth: inspectorWidth,
            columnOpen: columnOpen
        )
        let inspectorMaximum = self.layout.inspectorMaximum(
            splitWidth: splitWidth,
            sidebarWidth: sidebarWidth
        )

        // A pane drawn past the window is the whole symptom this arithmetic exists to prevent, and it is
        // invisible in the app's source: the split view is told one width and lays itself out at its own
        // minimum instead. So it is reported rather than left to be seen. Seeing it means the split view's
        // own minimum (`contentSqueezeWidth`) does not fit the window it is in.
        if let window = self.view.window {
            let contentWidth = window.contentLayoutRect.width
            if contentWidth > 0, splitWidth > contentWidth + 0.5 {
                let overflow = "Shell overflow: the split view is \(Int(splitWidth)) wide in a "
                    + "\(Int(contentWidth))pt window (page=\(Int(panes.count > 1 ? panes[1].frame.width : 0)) "
                    + "pageMin=\(Int(self.layout.minContentWidth)) "
                    + "pageSqueeze=\(Int(self.layout.contentSqueezeWidth)) columnOpen=\(columnOpen))"
                self.logger.warning("\(overflow, privacy: .public)")
            }
        }

        guard sidebarItem.maximumThickness != sidebarMaximum
            || inspectorItem.maximumThickness != inspectorMaximum
        else { return }

        sidebarItem.maximumThickness = sidebarMaximum
        inspectorItem.maximumThickness = inspectorMaximum
        let message = "Shell pane limits: split=\(Int(splitWidth)) "
            + "pageMin=\(Int(self.layout.minContentWidth)) "
            + "pageSqueeze=\(Int(self.layout.contentSqueezeWidth)) "
            + "sidebar=[\(Int(sidebarItem.minimumThickness)),\(Int(sidebarMaximum))] "
            + "inspector=[\(Int(inspectorItem.minimumThickness)),\(Int(inspectorMaximum))] "
            + "columnOpen=\(columnOpen) panes=\(Int(sidebarWidth))/\(Int(inspectorWidth))"
        self.logger.debug("\(message, privacy: .public)")
    }

    /// Keeps the window's own minimum at what the panes that are open need.
    ///
    /// `WindowShellLayout.minimumWindowSize(tracksColumn:)` is the one statement of it — the panes'
    /// minimums plus the dividers and the height floor — and `MainWindow` states the same rule on the
    /// content it hands the shell, so the two agree instead of fighting. The window can therefore never be
    /// dragged to a size at which a pane has to give up its minimum or the content is cut off.
    ///
    /// The main window stores it in `KasetMainWindow.minimumContentSize`, not in
    /// `NSWindow.contentMinSize`: the root hosting controller's empty sizing options reset AppKit's own
    /// property to zero on every layout pass, which is why the minimum used to have no effect at all
    /// (ADR-0086). Windows that are not the app's own (tests, the offscreen harness) still use
    /// `contentMinSize`.
    private func applyWindowMinimumSize() {
        guard let window = self.view.window else { return }

        let minimum = self.layout.minimumWindowSize(
            tracksColumn: self.inspectorItem?.isCollapsed == false
        )
        let changed: Bool
        if let mainWindow = window as? KasetMainWindow {
            changed = mainWindow.minimumContentSize != minimum
            mainWindow.minimumContentSize = minimum
        } else {
            changed = window.contentMinSize != minimum
            window.contentMinSize = minimum
        }
        if changed {
            let message = "Shell minimum window size: \(Int(minimum.width))x\(Int(minimum.height)) "
                + "(columnOpen=\(self.inspectorItem?.isCollapsed == false))"
            self.logger.info("\(message, privacy: .public)")
        }
        // A minimum the window is already below — a restored frame, or one from a build with different
        // arithmetic — is corrected here rather than left to the next resize.
        self.growWindowToMinimumIfNeeded()
    }

    /// Reports a collapse the reader performed, so the app's page state follows the pane.
    ///
    /// The toolbar toggle is the only gesture that can do this — a divider drag stops at the column's
    /// minimum, because the item does not accept a user collapse — and the app's own writes are flagged by
    /// `isApplyingState`, so what arrives here is always something the app did not ask for.
    private func inspectorCollapseDidChange(_ collapsed: Bool) {
        let source = self.isApplyingState ? "app" : "reader"
        // Notice, not debug: this is one of the steps the fullscreen player's exit is made of (opening it
        // hides the column, and AppKit collapses the split item while the player's own presentation is
        // still settling), and a `debug` line is not persisted, so it is invisible to `log show` exactly
        // when it is needed.
        self.logger.notice("Now Playing column collapsed=\(collapsed, privacy: .public) source=\(source, privacy: .public)")
        guard !self.isApplyingState else { return }
        self.readerToggleCount += 1
        self.onInspectorCollapsedChange?(collapsed)
    }

    #if DEBUG
    // MARK: - Diagnostics

    /// Writes the window's state on every meaningful resize, which is where a collapsing column is
    /// visible.
    ///
    /// `viewDidLayout` runs on every pass of a live resize, so this logs only when the split view's
    /// width actually moved, when the column's collapsed state changed, or when the drag ended — the
    /// shape of the evidence without the flood.
    private func logLayoutIfNeeded() {
        let splitWidth = self.splitView.bounds.width
        guard splitWidth > 0 else { return }

        let inspectorCollapsed = self.inspectorItem?.isCollapsed ?? true
        let isLiveResize = self.splitView.inLiveResize

        let widthChanged = !(self.lastLoggedSplitWidth.isFinite
            && abs(self.lastLoggedSplitWidth - splitWidth) < 4)
        let collapseChanged = !self.hasLoggedLayout
            || inspectorCollapsed != self.lastLoggedInspectorCollapsed
        let resizeEnded = self.wasInLiveResize && !isLiveResize
        guard widthChanged || collapseChanged || resizeEnded else { return }

        self.lastLoggedSplitWidth = splitWidth
        self.lastLoggedInspectorCollapsed = inspectorCollapsed
        self.hasLoggedLayout = true
        self.wasInLiveResize = isLiveResize

        let panes = self.splitView.arrangedSubviews
        let sidebarWidth = panes.first?.frame.width ?? 0
        let inspectorWidth = panes.count > 2 ? panes[2].frame.width : 0
        let minWidth = (self.view.window as? KasetMainWindow)?.minimumContentSize.width
            ?? self.view.window?.contentMinSize.width ?? 0

        let message = "Shell layout: split=\(Int(splitWidth)) "
            + "window=\(Int(self.view.window?.frame.width ?? 0)) "
            + "sidebar=\(Int(sidebarWidth)) inspector=\(Int(inspectorWidth)) "
            + "sidebarCollapsed=\(self.sidebarItem?.isCollapsed ?? false) "
            + "inspectorCollapsed=\(inspectorCollapsed) "
            + "liveResize=\(isLiveResize) resizeEnded=\(resizeEnded) "
            + "minWidth=\(Int(minWidth))"
        self.logger.debug("\(message, privacy: .public)")
    }

    /// Reports what the navigation sidebar's surface actually is, once per launch.
    ///
    /// A wrongly grey sidebar is a compositing question: which `NSVisualEffectView` is in the pane,
    /// what material it asks for, whether it blends behind the window or within it, and whether the
    /// window behind it is transparent at all. None of that is in the source, because AppKit's own
    /// sidebar item installs a background view the app never creates — so this reports the tree rather
    /// than leaving the answer to inspection by eye.
    private func logSidebarSurfaceIfNeeded() {
        guard !self.hasLoggedSidebarSurface, let window = self.view.window else { return }
        self.sidebarSurfaceProbeAttempts += 1

        let sidebarView = self.sidebarController.view
        var effectViews: [NSVisualEffectView] = []
        // From the *theme frame*, not the content view: the titlebar and the toolbar are the window's,
        // not the content's, so a glass background over the top of the sidebar is a sibling of the whole
        // content view and is invisible to a walk that starts inside it.
        if let themeRoot = window.contentView?.superview ?? window.contentView {
            Self.collectEffectViews(in: themeRoot, into: &effectViews)
        }

        // The sidebar's SwiftUI builds its view representables an arbitrary number of layout passes
        // after the shell is first laid out — the window is created, the shell is attached, and only
        // then does the hosting view reach the point of making `SidebarMaterialPane`'s effect view.
        // An empty tree on the first pass is therefore the probe asking too early, not an answer, so
        // an empty result keeps trying for a bounded number of passes before it is reported as one.
        guard !effectViews.isEmpty || self.sidebarSurfaceProbeAttempts >= 30 else { return }
        self.hasLoggedSidebarSurface = true

        self.logSidebarSurface(phase: "early", sidebarView: sidebarView, effectViews: effectViews, window: window)

        // The early pass is not the whole answer. On the pass that first finds the material, the `List`
        // may have built one row and no table at all — and the rows are exactly the region a grey
        // sidebar report is about — so the tree is read once more after the list has settled.
        self.sidebarSurfaceSettledProbe = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard let self, !Task.isCancelled else { return }
            self.logSidebarSurface(phase: "settled")
        }
    }

    /// Reports the sidebar's compositing: the material, and whatever is drawn over it.
    ///
    /// `phase` separates the tree read the moment the shell appears from the one read once the list has
    /// populated, because only the second is a statement about the rows the reader is looking at.
    private func logSidebarSurface(
        phase: String,
        sidebarView: NSView? = nil,
        effectViews: [NSVisualEffectView]? = nil,
        window: NSWindow? = nil
    ) {
        guard let window = window ?? self.view.window else { return }
        let sidebarView = sidebarView ?? self.sidebarController.view
        let contentView = window.contentView

        var effectViews = effectViews ?? []
        if effectViews.isEmpty {
            if let themeRoot = contentView?.superview ?? contentView {
                Self.collectEffectViews(in: themeRoot, into: &effectViews)
            }
        }

        let chrome = "phase=\(phase) probe=\(self.sidebarSurfaceProbeAttempts) "
            + "windowOpaque=\(window.isOpaque) "
            + "backgroundAlpha=\(String(format: "%.2f", window.backgroundColor.alphaComponent)) "
            + "fullSizeContent=\(window.styleMask.contains(.fullSizeContentView)) "
            + "titlebarTransparent=\(window.titlebarAppearsTransparent) "
            + "titlebarSeparator=\(window.titlebarSeparatorStyle.rawValue) "
            + "key=\(window.isKeyWindow) "
            + "appearance=\(window.effectiveAppearance.name.rawValue)"

        // The sidebar's own region in window coordinates, so an effect view's frame can be read against
        // the column it may be covering.
        let sidebarInWindow = sidebarView.convert(sidebarView.bounds, to: nil)

        var surface = "sidebarPane=\(type(of: sidebarView)) effectViews=\(effectViews.count) "
            + "sidebarFrame=\(Int(sidebarView.frame.width))x\(Int(sidebarView.frame.height)) "
            + "sidebarInWindow=\(Int(sidebarInWindow.minX)),\(Int(sidebarInWindow.minY)) "
            + "\(Int(sidebarInWindow.width))x\(Int(sidebarInWindow.height))"
        for (index, effectView) in effectViews.enumerated() {
            surface += " | effect#\(index) \(Self.describe(effectView))"
            surface += " inContent=\(contentView.map { Self.isAncestor($0, of: effectView) } ?? false)"
            surface += " wrapsSidebar=\(Self.isAncestor(effectView, of: sidebarView))"
            surface += " insideSidebar=\(Self.isAncestor(sidebarView, of: effectView))"
        }

        let message = "Sidebar surface: \(chrome) \(surface)"
        self.logger.info("\(message, privacy: .public)")

        // An effect view is not the only way to paint over the sidebar's material: an opaque
        // `backgroundColor` on a scroll view, clip view or table — or a layer background behind any of
        // them — covers it just as well, and none of those is visible in the effect-view list above.
        //
        // Reported as its own line, and so is the row report below: OSLog truncates a long message in
        // the *middle* (the reason the effect-view list ends in `\u2026`), which is exactly where the
        // answer to "why is this grey" would have been.
        for background in Self.opaqueBackgrounds(in: sidebarView) {
            let paint = "Sidebar surface paint: phase=\(phase) \(background)"
            self.logger.info("\(paint, privacy: .public)")
        }

        // The rows themselves, because "the sidebar's text is grey" is a statement about the table's
        // *rows*: `NSColor.labelColor` resolves to its low-contrast variant whenever the row view is
        // unemphasized, and that resolution happens inside AppKit, not in any view the app writes.
        let rows = "Sidebar surface rows: phase=\(phase) \(Self.sourceListReport(in: sidebarView))"
        self.logger.info("\(rows, privacy: .public)")

        // And what the sidebar actually *renders*: the resolved colours above are the mechanism, this is
        // the outcome.
        if phase == "settled" {
            self.logSidebarInk(phase: phase)
        }
    }

    /// The ink the sidebar's rows actually draw: how dark their darkest pixel is, and how red they are.
    ///
    /// The captured bitmap is the *layer tree* (`CALayer.render(in:)`), not `cacheDisplay`: the latter
    /// draws only what a view paints in `draw(_:)`, and SwiftUI draws into layers, so it came back with
    /// the rows' text missing entirely — a "darkest pixel" of 0.92 on a row whose label is black, which
    /// would have been read as "the text is faint" when it only meant "the capture is empty".
    ///
    /// The numbers are worth having because a label's contrast is exactly this: a full-contrast label
    /// measures ≈0.00, the dimmed rendering a `NavigationLink` with no navigation container gives its
    /// label measures ≈0.50, and the icons should show a red channel well above their green and blue.
    private func logSidebarInk(phase: String) {
        let pane = self.sidebarController.view
        let scale: CGFloat = 2
        let width = Int(pane.bounds.width * scale)
        let height = Int(pane.bounds.height * scale)
        guard width > 1, height > 1, let layer = pane.layer else { return }

        var data = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            context.scaleBy(x: scale, y: scale)
            layer.render(in: context)
            return true
        }
        guard rendered else { return }

        // A geometry-flipped layer (what AppKit gives a flipped view) counts its rows from the top, an
        // ordinary one from the bottom.
        let flippedLayer = layer.isGeometryFlipped

        // Whether the capture holds anything at all, and what the darkest ink in it is: a row report of
        // "no pixels" means the capture is empty, not that the rows are blank.
        var opaque = 0
        var darkestAnywhere = 1.0
        var darkestRow = -1
        for y in 0 ..< height {
            for x in 0 ..< width {
                let index = (y * width + x) * 4
                let alpha = Double(data[index + 3]) / 255
                guard alpha > 0.02 else { continue }
                opaque += 1
                let red = Double(data[index + 2]) / 255 / alpha
                let green = Double(data[index + 1]) / 255 / alpha
                let blue = Double(data[index]) / 255 / alpha
                let luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue
                if luminance < darkestAnywhere {
                    darkestAnywhere = luminance
                    darkestRow = y
                }
            }
        }
        let whole = "Sidebar ink: phase=\(phase) opaque=\(opaque)/\(width * height) "
            + "darkest=\(Self.format(darkestAnywhere)) atRow=\(darkestRow) "
            + "flippedLayer=\(flippedLayer) paneFlipped=\(pane.isFlipped)"
        self.logger.info("\(whole, privacy: .public)")

        // Bands rather than row rects: the layer counts from the pane's top (`flippedLayer` is true), so
        // the navigation rows are the bitmap's first few hundred rows and the profile section — which has
        // always drawn at full contrast, and is therefore the control — is at the bottom.
        let navigation = Self.ink(
            data: data, width: width, scale: scale, height: height,
            fromTop: 0, toTop: min(height, Int(260 * scale))
        )
        let profile = Self.ink(
            data: data, width: width, scale: scale, height: height,
            fromTop: max(0, height - Int(120 * scale)), toTop: height
        )
        let message = "Sidebar ink bands: phase=\(phase) rows="
            + "[ink=\(Self.format(navigation.darkest)) red=\(Self.format(navigation.redness)) "
            + "px=\(navigation.pixels)] profile="
            + "[ink=\(Self.format(profile.darkest)) red=\(Self.format(profile.redness)) "
            + "px=\(profile.pixels)]"
        self.logger.info("\(message, privacy: .public)")
    }

    /// The darkest pixel and the strongest red in a horizontal band of the captured bitmap.
    private static func ink(
        data: [UInt8],
        width: Int,
        scale: CGFloat,
        height: Int,
        fromTop: Int,
        toTop: Int
    ) -> (darkest: Double, redness: Double, pixels: Int) {
        var darkest = 1.0
        var redness = -1.0
        var pixels = 0
        for y in max(0, fromTop) ..< min(height, toTop) {
            for x in 0 ..< width {
                let index = (y * width + x) * 4
                let alpha = Double(data[index + 3]) / 255
                guard alpha > 0.02 else { continue }
                // Premultiplied: undo the alpha so a faint label is not read as a dark one.
                let red = Double(data[index + 2]) / 255 / alpha
                let green = Double(data[index + 1]) / 255 / alpha
                let blue = Double(data[index]) / 255 / alpha
                pixels += 1
                darkest = min(darkest, 0.2126 * red + 0.7152 * green + 0.0722 * blue)
                redness = max(redness, red - max(green, blue))
            }
        }
        return (darkest, redness, pixels)
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.3f", value)
    }



    /// Views inside the sidebar that paint an opaque background of their own, with the colour they use.
    ///
    /// This is the other half of "the sidebar looks grey": the material can be perfectly configured and
    /// still be invisible, because something opaque is drawn on top of it.
    private static func opaqueBackgrounds(in root: NSView) -> [String] {
        var found: [String] = []
        var stack: [NSView] = [root]

        while let view = stack.popLast() {
            let name = String(describing: type(of: view))
            let frame = "\(Int(view.frame.width))x\(Int(view.frame.height))"

            if let scrollView = view as? NSScrollView {
                found.append("scrollView \(name) \(frame) drawsBackground=\(scrollView.drawsBackground) "
                    + "color=\(Self.describe(scrollView.backgroundColor))")
            } else if let clipView = view as? NSClipView {
                found.append("clipView \(frame) draws=\(clipView.drawsBackground) "
                    + "color=\(Self.describe(clipView.backgroundColor))")
            } else if let table = view as? NSTableView {
                found.append("table \(frame) color=\(Self.describe(table.backgroundColor)) "
                    + "alternating=\(table.usesAlternatingRowBackgroundColors)")
            } else if view.wantsLayer, let layerColor = view.layer?.backgroundColor,
                      let color = NSColor(cgColor: layerColor), color.alphaComponent > 0.01
            {
                found.append("layer \(name) \(frame) color=\(Self.describe(color))")
            }

            stack.append(contentsOf: view.subviews)
        }

        return found
    }

    /// What the sidebar's `List` actually built: the table, its first row, and the colours its text is
    /// drawing with.
    ///
    /// A row's label is not the colour the SwiftUI source states. It is whatever AppKit resolves
    /// `labelColor` to for that row view — and an unemphasized row view draws the washed-out variant,
    /// which is exactly the grey a reader reports. None of that appears in the app's source, so it is
    /// reported from the tree.
    private static func sourceListReport(in root: NSView) -> String {
        var table: NSTableView?
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            if let candidate = view as? NSTableView {
                table = candidate
                break
            }
            stack.append(contentsOf: view.subviews)
        }
        guard let table else { return "sourceList table=nil" }

        var report = "sourceList style=\(table.style.rawValue) rows=\(table.numberOfRows)"

        if let row = (0 ..< table.numberOfRows)
            .compactMap({ table.rowView(atRow: $0, makeIfNecessary: false) })
            .first
        {
            report += " rowEmphasized=\(row.isEmphasized) rowSelected=\(row.isSelected) "
                + "rowAppearance=\(row.effectiveAppearance.name.rawValue)"
            report += " rowTexts=\(self.textFieldColors(in: row))"
        }

        // The hosting view is what draws the SwiftUI the reader sees, so the appearance *it* resolves
        // against is the other half of the answer — and the resolved `labelColor` is the whole answer:
        // the vibrant appearances resolve it to a lower-alpha colour (black @ 0.70 under `VibrantLight`
        // against 0.85 under `Aqua`), which over a light sidebar material *is* the grey label.
        if let host = Self.descendants(of: root).first(where: { $0 is NSHostingView<AnyView> }) {
            report += " hostAppearance=\(host.effectiveAppearance.name.rawValue)"
            host.effectiveAppearance.performAsCurrentDrawingAppearance {
                report += " hostLabelColor=\(Self.describe(NSColor.labelColor))"
            }
            // Which ancestor is responsible, since the answer is *not* the app's own material view.
            report += " vibrantAncestor=\(Self.explicitVibrantAncestor(above: host))"
        }

        return report
    }

    /// The first ancestor that states a vibrant appearance *itself*.
    ///
    /// `effectiveAppearance` says what a view resolves against; `appearance` says who asked for it. The
    /// difference is the whole question when the sidebar's colours are wrong: the app's own material is
    /// `VibrantLight` only for its subtree, but the pane came back vibrant too, which means something
    /// outside the app's representable set it.
    private static func explicitVibrantAncestor(above view: NSView) -> String {
        var current: NSView? = view
        while let candidate = current {
            switch candidate.appearance?.name {
            case .vibrantLight, .vibrantDark:
                return String(describing: type(of: candidate))
            default:
                break
            }
            current = candidate.superview
        }
        return "none"
    }

    private static func descendants(of root: NSView) -> [NSView] {
        var result: [NSView] = [root]
        for subview in root.subviews {
            result.append(contentsOf: self.descendants(of: subview))
        }
        return result
    }

    /// The text colours of the labels inside a row, with the appearance each one resolved against.
    private static func textFieldColors(in root: NSView) -> String {
        var colors: [String] = []
        for view in self.descendants(of: root) {
            guard let textField = view as? NSTextField else { continue }
            colors.append(
                "\(Self.describe(textField.textColor))@\(textField.effectiveAppearance.name.rawValue)"
            )
            if colors.count >= 3 { break }
        }
        return colors.isEmpty ? "none" : colors.joined(separator: ",")
    }

    private static func describe(_ color: NSColor?) -> String {
        guard let color else { return "nil" }
        let rgb = color.usingColorSpace(.sRGB) ?? color
        return String(
            format: "srgb(%.2f,%.2f,%.2f,a=%.2f)",
            rgb.redComponent,
            rgb.greenComponent,
            rgb.blueComponent,
            rgb.alphaComponent
        )
    }

    /// One effect view, named by both its Swift case and its raw value, with the view it hangs under.
    ///
    /// The superview is the identifying fact: an effect view whose superview is the scroll view is the
    /// `List`'s own sidebar material, while one wrapping the sidebar's hosting view is `SidebarMaterialPane`.
    private static func describe(_ effectView: NSVisualEffectView) -> String {
        let blending = switch effectView.blendingMode {
        case .behindWindow: "behindWindow"
        case .withinWindow: "withinWindow"
        default: "blending#\(effectView.blendingMode.rawValue)"
        }
        let state = switch effectView.state {
        case .followsWindowActiveState: "followsWindowActiveState"
        case .active: "active"
        case .inactive: "inactive"
        default: "state#\(effectView.state.rawValue)"
        }
        let superview = effectView.superview.map { String(describing: type(of: $0)) } ?? "nil"
        return "material=\(String(describing: effectView.material))/\(effectView.material.rawValue) "
            + "isSidebarMaterial=\(effectView.material == .sidebar) "
            + "blending=\(blending) state=\(state) "
            + "alpha=\(String(format: "%.2f", effectView.alphaValue)) "
            + "emphasized=\(effectView.isEmphasized) "
            + "hidden=\(effectView.isHidden) superview=\(superview) "
            + "frame=\(Int(effectView.frame.width))x\(Int(effectView.frame.height)) "
            + "inWindow=\(Int(Self.frameInWindow(effectView).origin.x)),\(Int(Self.frameInWindow(effectView).origin.y)) "
            + "\(Int(Self.frameInWindow(effectView).width))x\(Int(Self.frameInWindow(effectView).height))"
    }

    /// The same view's frame in window coordinates, independent of what it hangs under.
    private static func frameInWindow(_ view: NSView) -> NSRect {
        view.convert(view.bounds, to: nil)
    }

    private static func collectEffectViews(in root: NSView, into result: inout [NSVisualEffectView]) {
        if let effectView = root as? NSVisualEffectView {
            result.append(effectView)
        }
        for subview in root.subviews {
            self.collectEffectViews(in: subview, into: &result)
        }
    }

    private static func isAncestor(_ ancestor: NSView, of view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate === ancestor { return true }
            current = candidate.superview
        }
        return false
    }

    #endif

    /// Places the Now Playing divider at the width the app opens it at, once.
    ///
    /// The inspector item's factory width is the standard 270pt, and the app's own width is 380 — so
    /// without this the column would open narrower than the app asks for. It runs once ever: after that
    /// AppKit's autosave restores whatever the reader dragged it to, and touching the divider here would
    /// undo their choice.
    private func seedDividerIfNeeded() {
        guard !self.hasSeededDivider,
              self.state.showsInspector,
              let inspectorItem = self.inspectorItem,
              !inspectorItem.isCollapsed
        else { return }

        // The inspector has to have been laid out before its divider can be moved: an item that is only
        // now being expanded has no width yet, and `setPosition` on it would be dropped. So this waits for
        // a layout pass it can act on, rather than consuming its one shot on a pass where it cannot.
        let panes = self.splitView.arrangedSubviews
        guard panes.count > 2, panes[2].frame.width > 0 else { return }
        let total = self.splitView.bounds.width
        guard total > 0 else { return }

        self.hasSeededDivider = true
        guard UserDefaults.standard.object(forKey: Self.dividerSeededKey) == nil else { return }
        UserDefaults.standard.set(true, forKey: Self.dividerSeededKey)

        let target = min(
            max(self.state.seedInspectorWidth, self.layout.minInspectorWidth),
            self.layout.maxInspectorWidth
        )
        guard total > target + self.layout.minContentWidth else { return }
        self.splitView.setPosition(
            total - self.splitView.dividerThickness - target,
            ofDividerAt: 1
        )
    }

    // MARK: - Toolbar

    /// Keeps the window's chrome the system's.
    ///
    /// The content runs under a transparent titlebar, so AppKit owns the toolbar's floating background,
    /// the scroll-edge effect where content passes beneath it, and the full-height layout of the sidebar
    /// and inspector. The window is opaque: the panes and their materials need a surface to composite
    /// against, and a transparent window is what made the earlier chrome unreadable. Re-asserted from the
    /// layout pass so nothing that takes the window over later can remove the style mask the full-height
    /// panes depend on.
    private func applyWindowChrome() {
        guard let window = self.view.window else { return }
        self.applyTitleVisibility()
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.toolbarStyle != .unified {
            window.toolbarStyle = .unified
        }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        if !window.isOpaque {
            window.isOpaque = true
        }
        if window.backgroundColor.alphaComponent != 1 {
            window.backgroundColor = .windowBackgroundColor
        }
    }

    /// Writes the page's published title to the window.
    ///
    /// The pages state their title through `PageTitleModel` rather than `.navigationTitle`, which is
    /// toolbar-managed content SwiftUI's window controller would answer by replacing the window's
    /// toolbar. Only a changed title is written, so idle updates never touch the window.
    private func applyWindowTitle(_ title: String) {
        guard let window = self.view.window, window.title != title else { return }
        window.title = title
    }

    /// Keeps the window's title hidden in every state.
    ///
    /// The window's title is drawn as a flexible view at the **leading** edge of the region right of the
    /// sidebar's tracking separator, and AppKit lays every item of that region out after it — so the
    /// page's own items cannot lead their region while the title holds the slot, however they are ordered.
    /// Measured in a reproduction of this window (1240pt, the app's item order, the state the app installs):
    /// with the title visible the back control sat at x=740, immediately left of the Ask AI button and the
    /// page's controls, and with the title hidden the first of them moved to x=224 — the region's own
    /// leading edge. The page's name lives in the toolbar beside the back control instead
    /// (`WindowToolbarItem.pageTitle`), so hiding the title loses nothing the reader does not have in
    /// front of them — and there is no visible state left for a stale one to stick in, which is what
    /// stranded the back control on the right after leaving the fullscreen player.
    private func applyTitleVisibility() {
        guard let window = self.view.window else { return }
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
            self.logger.debug("Toolbar title hidden: the page's name lives in the toolbar beside its back control")
        }
    }

    private func installToolbar() {
        guard let window = self.view.window else { return }
        guard !self.toolbarController.ownsToolbar(of: window) else { return }
        guard self.pendingToolbarInstall == nil else { return }

        // Deferred by one main-actor turn: this runs from inside a layout or appearance pass, and a
        // toolbar is not something to reconfigure while AppKit is laying the window out.
        self.pendingToolbarInstall = Task { @MainActor [weak self] in
            self?.pendingToolbarInstall = nil
            guard let self, let window = self.view.window else { return }
            self.logger.debug("\(self.toolbarController.toolbarTakeoverReport(for: window), privacy: .public)")
            self.toolbarController.install(in: window)
            self.observeToolbarTakeover(of: window)
            // Taking the toolbar back also takes the title back, so the one rule about the region's leading
            // slot is re-stated here rather than left to the next layout pass.
            self.applyTitleVisibility()
            self.checkTitleSlot(in: window)
        }
    }

    /// Reads what AppKit laid the bar out as, and works the bar out of a title view still holding the row.
    ///
    /// Hiding the title is the whole of the placement rule ([ADR-0034](../../docs/adr/0034-shell-owned-window-title.md)):
    /// AppKit draws the window's title as a view at the row's **leading edge** and lays every item after
    /// it, so the title view's absence is what puts the back control and the page's name at the leading
    /// edge of the page's region. macOS 27 removes the view when the visibility is stated; a version that
    /// leaves it behind shifts the whole bar — the back control, the page's name and both tracking
    /// separators — which is the reported macOS 26 defect ([ADR-0053](../../docs/adr/0053-toolbar-row-placement.md)).
    ///
    /// The row is read once per install and the reading is logged: `titleView=none firstItemX=92` is a bar
    /// placed by the app's rule. A title view found holding the row is worked around in the only step that
    /// moves it — measured on macOS 27, in a window whose title is visible:
    ///
    /// | statement | title view | first item |
    /// |---|---|---|
    /// | (none) | 160pt | x=252 |
    /// | `titleView.isHidden = true` | 160pt | x=252 |
    /// | `titleView.removeFromSuperview()` | 160pt | x=252 |
    /// | `window.titleVisibility = .hidden` | none | x=92 |
    ///
    /// Hiding the view keeps the frame the row was laid out around, and AppKit reinstates a removed one, so
    /// the repair re-states the visibility and, if the view survives that, re-installs the toolbar with the
    /// title already hidden. On a version that removes the view, the read finds nothing and this is a
    /// measured no-op: no writes, no task, no layout.
    private func checkTitleSlot(in window: NSWindow) {
        guard let row = self.toolbarRow(in: window) else { return }
        let title = row.titleViewWidth.map { "\(Int($0))" } ?? "none"
        let first = row.firstItemX.map { "\(Int($0))" } ?? "none"
        let visibility = window.titleVisibility == .hidden ? "hidden" : "visible"
        let message = "Toolbar row: titleView=\(title) firstItemX=\(first) titleVisibility=\(visibility)"
        self.logger.debug("\(message, privacy: .public)")

        guard window.titleVisibility == .hidden, row.hasTitleView else { return }
        // One repair owns the row: an install during it must not start a second one.
        guard self.pendingTitleSlotRepair == nil else { return }
        self.logger.notice(
            "Toolbar row: a \(Int(row.titleViewWidth ?? 0))pt title view is holding the row while the title is hidden"
        )

        self.pendingTitleSlotRepair = Task { @MainActor [weak self, weak window] in
            guard let window else { return }
            // Step one, public API only: a real change of value, written and reverted in one turn so the
            // layout between them is never drawn.
            window.titleVisibility = .visible
            window.titleVisibility = .hidden
            try? await Task.sleep(for: .milliseconds(60))

            guard let self else { return }
            defer { self.pendingTitleSlotRepair = nil }
            guard !Task.isCancelled, let window = self.hostedWindow(window) else { return }
            if self.toolbarRow(in: window)?.hasTitleView != true {
                self.logger.notice("Toolbar row repaired: re-stating the hidden title dropped its view")
                return
            }

            // Step two: the window is given a toolbar built while the title is already hidden — AppKit
            // lays the row out when the toolbar arrives, so a version that decides the title slot then is
            // handed the state the app means.
            self.logger.notice("Toolbar row: re-installing the toolbar with the title hidden")
            window.toolbar = nil
            self.toolbarController.install(in: window)
            window.titleVisibility = .hidden
            try? await Task.sleep(for: .milliseconds(60))

            guard !Task.isCancelled, let window = self.hostedWindow(window) else { return }
            let after = self.toolbarRow(in: window)
            let title = after?.titleViewWidth.map { "\(Int($0))" } ?? "none"
            let first = after?.firstItemX.map { "\(Int($0))" } ?? "none"
            self.logger.notice("Toolbar row repaired: titleView=\(title) firstItemX=\(first)")
        }
    }

    /// The window this shell is still hosting the bar of, or `nil` when it is not.
    ///
    /// The repair acts a runloop turn after the install that asked for it, and in that turn the shell can be
    /// handed to another window, or have its toolbar replaced by something else. Acting then would strip the
    /// toolbar from a window the app no longer draws, or fight the toolbar that replaced it.
    func hostedWindow(_ window: NSWindow?) -> NSWindow? {
        guard let window, self.view.window === window, self.toolbarController.ownsToolbar(of: window) else {
            return nil
        }
        return window
    }

    /// The toolbar row of a window this shell hosts.
    private func toolbarRow(in window: NSWindow) -> ToolbarRowSnapshot.Reading? {
        guard let root = window.contentView?.superview else { return nil }
        return ToolbarRowSnapshot.read(root)
    }

    /// Re-takes the window's toolbar the moment anything else puts its own there.
    ///
    /// The app's toolbar is not the only thing that wants to be the window's. SwiftUI's window controller
    /// used to install its own as soon as a page's navigation content changed — a page stating a
    /// `navigationTitle` while the reader opened an album or a playlist — and that toolbar carried a
    /// single item and none of the app's. The pages state their title through `PageTitleModel` instead,
    /// so nothing in the shell gives SwiftUI a reason to manage a toolbar any more; this stays as the
    /// defence for anything else that still tries.
    ///
    /// KVO, because there is no notification for a replaced toolbar and the app has to win a race it
    /// otherwise does not know has started. Rewriting the window's toolbar is deferred to the next
    /// main-actor turn so it does not happen from inside AppKit's own change callback.
    private func observeToolbarTakeover(of window: NSWindow) {
        guard self.toolbarObservation == nil else { return }
        self.toolbarObservation = window.observe(\.toolbar, options: [.new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, !self.toolbarController.ownsToolbar(of: window) else { return }
                Task { @MainActor [weak self] in
                    guard let self, let window = self.view.window else { return }
                    guard !self.toolbarController.ownsToolbar(of: window) else { return }
                    self.logger.debug(
                        "Toolbar replaced, restoring the app's: \(self.toolbarController.toolbarTakeoverReport(for: window), privacy: .public)"
                    )
                    self.toolbarController.install(in: window)
                    // Taking the toolbar back also takes the title back — the toolbar that replaced it is
                    // SwiftUI's, and the window's title is what it manages (see `applyTitleVisibility`).
                    self.applyTitleVisibility()
                }
            }
        }
    }
}

// MARK: - SidebarMaterialPane

/// The navigation sidebar's surface: AppKit's sidebar material with the sidebar's SwiftUI hosted
/// **inside** it.
///
/// The effect view is what supplies the sidebar's *own* surface: AppKit's `sidebarWithViewController:`
/// item gives the pane the sidebar's behaviour, and this gives it the sidebar's material. The pane simply
/// fills the content area the window hands it, below the standard titlebar and toolbar.
///
/// ## The sidebar draws in a vibrant appearance, and cannot be talked out of it
///
/// The sidebar's content resolves its colours against a **vibrant** appearance (`VibrantLight` /
/// `VibrantDark`), where the system colours are *not* the full-contrast ones — see the table on
/// `EmphasizedMaterialView`. It is not this material's doing and it cannot be undone from here: hosting
/// the content *beside* the material was tried, and setting an explicit non-vibrant appearance on the
/// content was tried, and the hosting view came back
/// `hostAppearance=NSAppearanceNameVibrantLight hostLabelColor=srgb(0,0,0,a=0.70)` either way — the
/// appearance is applied to the pane from outside this representable. So the sidebar's own text states
/// **literal** colours rather than depending on `.primary` (`Sidebar.rowForeground(for:)`), which no
/// appearance can re-resolve, and the shell's `Sidebar surface rows:` line publishes the appearance and
/// the resolved label colour so this is never a guess again.
///
/// This appearance is *not* what made the rows grey — that was the rows being `NavigationLink`s with no
/// navigation container left to navigate (see `Sidebar.navigationRow(_:)`, measured 0.498 as a link
/// against 0.000 as a tagged row). The two are worth keeping apart: the appearance dims a *dynamic*
/// colour, the link dims the whole row whatever colour it is given. `Sidebar ink:` is the line that
/// measures the rendered result of both.
///
/// ## `.withinWindow`
///
/// The window is an ordinary opaque one, so the material blurs the window's own surface behind the pane.
/// `.behindWindow` was tried while the window was a clear sheet: it makes the sidebar sample the desktop,
/// but it also requires a transparent window — which is what made every other pane, the toolbar band and
/// the titlebar into rectangles the app then had to draw around. A standard window is worth more than a
/// desktop-blurred column.
///
/// ## Emphasis, and the rows' contrast
///
/// A sidebar's rows draw their selection through the *emphasis* of the effect views around them:
/// unemphasized, a row's highlight renders in the dimmed, washed-out style. `state =
/// .followsWindowActiveState` does not cover this: it changes how the material itself is drawn, while
/// `isEmphasized` is the separate switch AppKit's own sidebar background flips from the window's key
/// state. A material the app supplies has to flip it too, which is what `EmphasizedMaterialView` does for
/// the material itself and `SidebarBackingStyleConfigurator` does for each row view.
///
/// Emphasis does **not** fix the rows' *text*: a row's label colour is what the vibrant appearance
/// resolves the system colours to, and SwiftUI's content resolves them from the appearance alone — which
/// is why the labels state literal colours instead (`Sidebar.rowForeground(for:)`).
@available(macOS 26.0, *)
struct SidebarMaterialPane<Content: View>: NSViewRepresentable {
    @ViewBuilder var content: () -> Content

    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = EmphasizedMaterialView()
        view.material = .sidebar
        // Within the window: the window is an ordinary opaque one, so the material blurs the surface
        // behind the pane rather than the desktop.
        view.blendingMode = .withinWindow
        view.state = .followsWindowActiveState

        let host = NSHostingView(rootView: AnyView(self.content()))
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context _: Context) {
        for case let host as NSHostingView<AnyView> in view.subviews {
            host.rootView = AnyView(self.content())
        }
    }
}

// MARK: - EmphasizedMaterialView

/// The sidebar's material, with the emphasis AppKit's own sidebar background would have given it and the
/// content's colour resolution put back at full contrast.
///
/// `NSVisualEffectView.isEmphasized` defaults to `false`, and unemphasized vibrancy is the low-contrast
/// rendering — the washed-out selection a non-key window shows. AppKit's `sidebarWithViewController:`
/// background view keeps this in step with the window's key state; a material the app installs itself
/// gets no such treatment (see `SidebarMaterialPane`). This is half of the missing treatment.
///
/// ## The appearances, and what the system colours are worth in each
///
/// The sidebar's content draws in a **vibrant** appearance, and the system colours resolve differently
/// there. Measured on this Mac:
///
/// | appearance     | `NSColor.labelColor` | `secondaryLabelColor` |
/// |----------------|----------------------|-----------------------|
/// | `Aqua`         | black @ **0.85**     | black @ 0.50          |
/// | `VibrantLight` | black @ **0.70**     | vibrant (opaque)      |
/// | `DarkAqua`     | white @ 0.85         | white @ 0.55          |
/// | `VibrantDark`  | white @ 0.90         | vibrant (opaque)      |
///
/// 0.70 of a black label over a light sidebar is a dimmer label than the system draws, and `.primary`
/// cannot escape it because `.primary` *is* `labelColor` — which is why the sidebar's own text names
/// literal colours (`Sidebar.rowForeground(for:)`). It is a second-order effect next to the row's own
/// rendering, though: a `NavigationLink` with no navigation container dims its whole label to ≈0.50
/// regardless of colour, which is what a grey sidebar actually turned out to be.
///
/// AppKit's own sidebar rows are its own cells, which the row view's emphasis compensates for; SwiftUI
/// content resolves its colours from the appearance alone. The rows' emphasis is still kept in step, by
/// `SidebarBackingStyleConfigurator`, because that is what the row's own selection highlight draws with.
@available(macOS 26.0, *)
@MainActor
private final class EmphasizedMaterialView: NSVisualEffectView {
    private var keyObservers: [any NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Re-registered rather than kept: the coordinator's object changes with the window.
        self.removeKeyObservers()
        self.updateEmphasis()

        guard let window = self.window else { return }
        let center = NotificationCenter.default
        self.keyObservers = [
            center.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateEmphasis() }
            },
            center.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateEmphasis() }
            },
        ]
    }

    /// Emphasis follows the window, so an inactive window's sidebar still reads as inactive.
    private func updateEmphasis() {
        self.isEmphasized = self.window?.isKeyWindow ?? false
    }

    private func removeKeyObservers() {
        for observer in self.keyObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        self.keyObservers = []
    }
}
