import SwiftUI

// MARK: - QueueSidePanelView

@available(macOS 26.0, *)
struct QueueSidePanelView: View {
    @Environment(PlayerService.self) private var playerService
    @Environment(SongLikeStatusManager.self) private var likeStatusManager: SongLikeStatusManager?
    @Environment(LibraryViewModel.self) private var libraryViewModel: LibraryViewModel?

    /// Fixed panel width, or `nil` for a panel that fills whatever width it is given.
    ///
    /// The classic overlay uses the default. The embedded Now Playing sidebar passes `nil`: its column
    /// is resized by dragging a divider, and a width the app *states* here can only ever be the width of
    /// a previous layout pass — which is what left the queue's rows and their trailing controls a frame
    /// behind the column edge during a drag. Filling the width it is inside has no such copy to be stale.
    var width: CGFloat? = 400

    /// Whether the panel draws its own "Up Next" header. The Now Playing sidebar turns it off
    /// because that panel already has a header (with its own back button) above it.
    var showsHeader: Bool = true

    /// Whether the panel draws its own card: the material background and the rounded corners. The
    /// Now Playing sidebar turns it off, because there the queue's rows sit directly on the sidebar
    /// rather than on a panel floating over the window.
    var usesMaterialBackground: Bool = true

    /// Opens a page a row's menu names — Go to Artist, Go to Album.
    ///
    /// The rows are an AppKit table, and the panel is not inside a page's `NavigationStack`, so a
    /// `NavigationLink` here has nothing to resolve against: the route goes to the window, the way the
    /// Now Playing column's credits do.
    var onOpen: (DetailNavigationRoute) -> Void = { _ in }

    /// The row Add to Playlist is open for, if any. The popover is SwiftUI's, anchored to that row's own
    /// rect — a row's menu hands back where it sits, because the menu itself is AppKit's.
    @State private var addToPlaylistRequest: QueueAddToPlaylistRequest?

    var body: some View {
        // Use regular material: GlassEffectContainer breaks NSTableView drag-and-drop
        // (drop target gap and acceptDrop never fire when the table is inside glass).
        VStack(spacing: 0) {
            if self.showsHeader {
                QueueSidePanelHeader()

                Divider()
                    .opacity(0.3)
            }

            // Automix tuning row, when the server offers tunings for the playing queue
            if !self.playerService.queueTunerChips.isEmpty {
                QueueTunerChipsView(
                    chips: self.playerService.queueTunerChips,
                    isLoading: self.playerService.isApplyingQueueTuner,
                    onSelect: { chip in
                        Task {
                            await self.playerService.applyQueueTunerChip(chip)
                        }
                    }
                )

                Divider()
                    .opacity(0.3)
            }

            if self.playerService.queue.isEmpty {
                self.emptyQueueView
            } else {
                QueueListControllerRepresentable(
                    panelWidth: self.width,
                    queue: self.playerService.queue,
                    currentIndex: self.playerService.queueHighlightIndex ?? -1,
                    manualQueueCount: self.playerService.manualQueueCount,
                    isPlaying: self.playerService.isPlaying,
                    onSelect: { index in
                        Task {
                            await self.playerService.playFromQueue(at: index)
                        }
                    },
                    onReorder: { source, destination in
                        self.playerService.reorderQueue(
                            from: IndexSet(integer: source),
                            to: destination
                        )
                        // Handed back so the table can show the new order inside the drop itself.
                        return QueueTableState(
                            queue: self.playerService.queue,
                            currentIndex: self.playerService.queueHighlightIndex ?? -1,
                            manualQueueCount: self.playerService.manualQueueCount
                        )
                    },
                    onRemove: { videoId in
                        Task {
                            self.playerService.removeFromQueue(videoIds: Set([videoId]))
                        }
                    },
                    onClearHandQueued: {
                        self.playerService.clearManualQueue()
                    },
                    onStartRadio: { song in
                        Task {
                            await self.playerService.playWithRadio(song: song)
                        }
                    },
                    playerService: self.playerService,
                    client: self.libraryViewModel?.client ?? self.playerService.ytMusicClient,
                    likeStatusManager: self.likeStatusManager,
                    libraryViewModel: self.libraryViewModel,
                    onOpen: self.onOpen,
                    popoverIsOpen: self.addToPlaylistRequest != nil,
                    onAddToPlaylist: { song, anchor in
                        self.addToPlaylistRequest = QueueAddToPlaylistRequest(song: song, anchor: anchor)
                    }
                )
                // The same content every other song's Add to Playlist opens — the library's playlists,
                // the ones already holding the song, and the composer — anchored to the row the menu
                // was opened on rather than to the list.
                .popover(
                    item: self.$addToPlaylistRequest,
                    attachmentAnchor: .rect(.rect(self.addToPlaylistRequest?.anchor ?? .zero)),
                    arrowEdge: .trailing
                ) { request in
                    if let client = self.libraryViewModel?.client ?? self.playerService.ytMusicClient {
                        AddToPlaylistPopoverContent(
                            song: request.song,
                            client: client,
                            libraryViewModel: self.libraryViewModel
                        )
                    }
                }
                .accessibilityIdentifier(AccessibilityID.Queue.scrollView)
            }

            Divider()
                .opacity(0.3)

            QueueFooterActions()
        }
        // `nil` here is a real value: the modifier leaves the panel free to fill its container.
        .frame(width: self.width)
        .modifier(QueuePanelChrome(usesMaterial: self.usesMaterialBackground))
        .accessibilityIdentifier(AccessibilityID.Queue.container)
    }

    private var emptyQueueView: some View {
        VStack(spacing: 12) {
            Image(systemName: "list.bullet")
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)

            Text("No Queue")
                .font(.headline)
                .foregroundStyle(.secondary)

            Text("Play songs from a playlist or album to build your queue.")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier(AccessibilityID.Queue.emptyState)
    }
}

// MARK: - QueueTableState

/// What the queue table must show after a reorder: the queue, its playhead and the hand-queued run.
///
/// A drop runs the reorder on the model, and the table needs the result **before `acceptDrop`
/// returns**: that is the moment AppKit settles the session against the data source, so a table still
/// holding the old order draws every row where it was for a frame and then jumps to the new order.
/// Handing the result back lets the table install it in the same turn.
@available(macOS 26.0, *)
struct QueueTableState {
    let queue: [Song]
    let currentIndex: Int
    let manualQueueCount: Int
}

/// What a queue row's Add to Playlist opens, and where.
///
/// The anchor is the clicked row's rect in the panel's own space, so the popover opens beside that row
/// instead of wherever the list happens to be.
@available(macOS 26.0, *)
struct QueueAddToPlaylistRequest: Identifiable {
    var id: String { self.song.videoId }
    let song: Song
    let anchor: CGRect
}

// MARK: - QueueListControllerRepresentable

@available(macOS 26.0, *)
struct QueueListControllerRepresentable: NSViewControllerRepresentable {
    /// Fixed width of the panel the table is inside, or `nil` when the panel fills its container.
    ///
    /// The classic overlay states its width; the embedded Now Playing sidebar passes `nil` and the column
    /// follows the scroll view's *actual* width in `viewDidLayout`, so a divider drag needs no round trip
    /// through SwiftUI state to be reflected in the rows.
    var panelWidth: CGFloat?
    let queue: [Song]
    let currentIndex: Int
    /// How many rows under `currentIndex` the reader queued by hand (see `PlayerService.manualQueueCount`).
    let manualQueueCount: Int
    let isPlaying: Bool
    let onSelect: (Int) -> Void
    /// Reorders the queue and returns what the table must show afterwards, or `nil` when the model
    /// refused the move.
    let onReorder: (Int, Int) -> QueueTableState?
    let onRemove: (String) -> Void
    let onClearHandQueued: () -> Void
    let onStartRadio: (Song) -> Void
    /// The services the row's menu acts through. `nil` leaves the items that need them out of the menu.
    let playerService: PlayerService?
    let client: (any YTMusicClientProtocol)?
    let likeStatusManager: SongLikeStatusManager?
    let libraryViewModel: LibraryViewModel?
    /// Opens a page the row's menu names.
    let onOpen: (DetailNavigationRoute) -> Void
    /// Whether the panel's Add to Playlist popover is on screen, so the queue holds still while it is.
    let popoverIsOpen: Bool
    /// Opens that popover for a row: the row's song, and the row's rect to anchor to.
    let onAddToPlaylist: (Song, CGRect) -> Void

    func makeNSViewController(context: Context) -> QueueListViewController {
        let viewController = QueueListViewController()
        viewController.coordinator = context.coordinator
        context.coordinator.viewController = viewController
        return viewController
    }

    func updateNSViewController(_ viewController: QueueListViewController, context: Context) {
        viewController.applyPanelWidth(self.panelWidth)
        let coordinator = context.coordinator
        // One apply, so the rows are rebuilt once for a queue, its playhead and its run together, and
        // a state that changes none of them asks for no reload at all — the update that follows a
        // drop the table already applied is exactly that case.
        coordinator.apply(
            queue: self.queue,
            currentIndex: self.currentIndex,
            manualQueueCount: self.manualQueueCount
        )
        coordinator.isPlaying = self.isPlaying
        coordinator.setAddToPlaylistPopoverOpen(self.popoverIsOpen)
        coordinator.reloadIfNeeded(in: viewController.tableView)
        // Update current track highlighting and waveform animation
        if let tableView = viewController.tableView {
            for index in 0 ..< self.queue.count {
                guard let tableRow = context.coordinator.tableRow(forQueueIndex: index),
                      let cellView = tableView.view(atColumn: 0, row: tableRow, makeIfNecessary: false) as? QueueTableCellView
                else { continue }
                cellView.updateAppearance(
                    isCurrentTrack: index == self.currentIndex,
                    isPlaying: self.isPlaying,
                    index: index
                )
            }

            context.coordinator.syncAutoScroll(in: tableView)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            queue: self.queue,
            currentIndex: self.currentIndex,
            manualQueueCount: self.manualQueueCount,
            isPlaying: self.isPlaying,
            onSelect: self.onSelect,
            onReorder: self.onReorder,
            onRemove: self.onRemove,
            onClearHandQueued: self.onClearHandQueued,
            onStartRadio: self.onStartRadio,
            playerService: self.playerService,
            client: self.client,
            likeStatusManager: self.likeStatusManager,
            libraryViewModel: self.libraryViewModel,
            onOpen: self.onOpen,
            onAddToPlaylist: self.onAddToPlaylist
        )
    }

    // MARK: - View Controller

    class QueueListViewController: NSViewController {
        var tableView: DraggableTableView?
        weak var coordinator: Coordinator?

        override func loadView() {
            let scrollView = NSScrollView()
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = true
            scrollView.borderType = .noBorder
            scrollView.backgroundColor = .clear
            scrollView.drawsBackground = false
            scrollView.hasHorizontalScroller = false // Disable horizontal scrolling
            scrollView.horizontalScrollElasticity = .none // No horizontal bounce

            let tableView = DraggableTableView()
            tableView.headerView = nil
            tableView.selectionHighlightStyle = .none
            tableView.backgroundColor = .clear
            tableView.allowsEmptySelection = true
            tableView.allowsColumnResizing = false
            tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            tableView.intercellSpacing = NSSize(width: 0, height: 0)
            tableView.rowHeight = 56

            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("QueueColumn"))
            column.title = ""
            column.minWidth = 350
            column.maxWidth = 400
            column.width = 350 // Matches container width minus scroll bar space
            tableView.addTableColumn(column)

            let dragType = NSPasteboard.PasteboardType("com.kaset.queueitem")
            tableView.registerForDraggedTypes([dragType, .string])
            tableView.verticalMotionCanBeginDrag = true
            tableView.draggingDestinationFeedbackStyle = .gap // Show gap where item will be dropped
            // The section captions never float. A floating group row is drawn by the table above the
            // list, and while a drag opens a gap it is carried along with the rows making room — which
            // is why the caption under the pointer slid around with the song being dragged. A caption
            // that scrolls with its own section has nothing to follow.
            tableView.floatsGroupRows = false

            scrollView.documentView = tableView
            self.tableView = tableView
            self.view = scrollView
        }

        /// Fixed width of the panel this table is inside, remembered so it can be applied the moment the
        /// table exists — `updateNSViewController` can run before the view is loaded.
        var panelWidth: CGFloat?

        /// States the panel's width. `nil` means "follow the panel you are inside".
        func applyPanelWidth(_ width: CGFloat?) {
            self.panelWidth = width
            self.sizeColumnToPanel()
        }

        /// Sizes the queue column to the panel it is inside. The rows keep a small gutter for the
        /// scroll indicator, which is what the classic 400pt panel's 350pt column already did.
        ///
        /// The panel's *own* width is read from the view rather than only from the stated number: a
        /// divider drag changes the view's width immediately, while the stated number arrives with the
        /// next SwiftUI update, and reading the view is what makes the rows track the column edge.
        private func sizeColumnToPanel() {
            guard let column = self.tableView?.tableColumns.first else { return }
            let availableWidth = self.view.bounds.width > 0 ? self.view.bounds.width : nil
            let panelWidth = availableWidth ?? self.panelWidth
            guard let panelWidth, panelWidth > 0 else { return }
            let target = max(220, panelWidth - 50)
            guard column.width != target else { return }
            // Keep `minWidth <= maxWidth` at every step. Raising the minimum past the maximum is an
            // invalid table-column configuration, and the embedded sidebar can be dragged wider than
            // the classic panel's fixed 400pt maximum. No `reloadData` here: a column-width change
            // relayouts the visible rows on its own, and reloading mid SwiftUI layout is what could
            // re-enter the layout pass.
            if column.maxWidth < target {
                column.maxWidth = target
            }
            column.minWidth = target
            column.width = target
            column.maxWidth = target
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            if let tableView {
                tableView.delegate = self.coordinator
                tableView.dataSource = self.coordinator
                tableView.coordinator = self.coordinator
                tableView.onUserScroll = { [weak coordinator = self.coordinator] in
                    coordinator?.registerUserScrollInteraction()
                }
                self.sizeColumnToPanel()
                self.coordinator?.reloadIfNeeded(in: tableView)
            }
        }

        /// The column follows the view's width on every layout pass. This is what makes the queue keep
        /// up with a divider drag: AppKit lays the scroll view out at its new width and this reads that
        /// width in the same pass, where a width handed down from SwiftUI state would be one pass old.
        ///
        /// It is also where a deferred initial scroll is resumed: the queue's first update can arrive
        /// before the page is given its height, and this is the pass that supplies one.
        override func viewDidLayout() {
            super.viewDidLayout()
            self.sizeColumnToPanel()
            if let tableView {
                self.coordinator?.syncAutoScroll(in: tableView)
            }
        }
    }

    // MARK: - Coordinator

    @MainActor
    class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        /// One table row: a section caption, or the song at a queue index.
        ///
        /// The table lists captions as rows of their own, so they cannot be dragged, selected or end up
        /// in a drag image. Every table row that is not a caption maps back to its queue index.
        enum Row {
            case section(title: String, clearsHandQueuedSongs: Bool)
            case song(index: Int)
        }

        var queue: [Song] {
            didSet { self.rebuildRowsUnlessInstallingState() }
        }

        var currentIndex: Int {
            didSet { self.rebuildRowsUnlessInstallingState() }
        }

        var manualQueueCount: Int {
            didSet { self.rebuildRowsUnlessInstallingState() }
        }

        var isPlaying: Bool
        let onSelect: (Int) -> Void
        let onReorder: (Int, Int) -> QueueTableState?
        let onRemove: (String) -> Void
        let onClearHandQueued: () -> Void
        let onStartRadio: (Song) -> Void
        /// The services the row's menu acts through; a menu never offers an action it cannot run.
        let playerService: PlayerService?
        let client: (any YTMusicClientProtocol)?
        let likeStatusManager: SongLikeStatusManager?
        let libraryViewModel: LibraryViewModel?
        /// Opens a page the row's menu names — the panel has no navigation stack of its own.
        let onOpen: (DetailNavigationRoute) -> Void
        /// Opens the panel's Add to Playlist popover for a row: that row's song, and its rect.
        let onAddToPlaylist: (Song, CGRect) -> Void
        /// Whether that popover is on screen. While it is, the queue holds still.
        private var isAddToPlaylistPopoverOpen = false
        /// The table row the menu was opened on, which the popover anchors to.
        private var addToPlaylistRow: Int?
        weak var viewController: QueueListViewController?
        /// The table's rows, captions included.
        private(set) var rows: [Row] = []
        /// The table row that shows each queue index, so a row lookup is not a walk of the list.
        private var rowByQueueIndex: [Int] = []
        /// Whether a whole state is being installed at once; its single rebuild comes at the end.
        private var isInstallingState = false
        var isDragging = false
        /// Whether the rows above are out of date with the queue the view last handed down.
        private(set) var needsReload = false
        /// Table rows whose content changed while the list stayed the same, so only they are redrawn.
        private(set) var pendingRowReloads = IndexSet()
        private var hasPerformedInitialScroll = false
        private var previousCurrentIndex: Int?
        private var isUserScrolling = false
        private var resumeAutoScrollTimer: Timer?
        private let dragType = NSPasteboard.PasteboardType("com.kaset.queueitem")

        init(queue: [Song], currentIndex: Int, manualQueueCount: Int = 0, isPlaying: Bool,
             onSelect: @escaping (Int) -> Void, onReorder: @escaping (Int, Int) -> QueueTableState?, onRemove: @escaping (String) -> Void,
             onClearHandQueued: @escaping () -> Void = {}, onStartRadio: @escaping (Song) -> Void,
             playerService: PlayerService? = nil, client: (any YTMusicClientProtocol)? = nil,
             likeStatusManager: SongLikeStatusManager? = nil, libraryViewModel: LibraryViewModel? = nil,
             onOpen: @escaping (DetailNavigationRoute) -> Void = { _ in },
             onAddToPlaylist: @escaping (Song, CGRect) -> Void = { _, _ in })
        {
            self.queue = queue
            self.currentIndex = currentIndex
            self.manualQueueCount = manualQueueCount
            self.isPlaying = isPlaying
            self.onSelect = onSelect
            self.onReorder = onReorder
            self.onRemove = onRemove
            self.onClearHandQueued = onClearHandQueued
            self.onStartRadio = onStartRadio
            self.playerService = playerService
            self.client = client
            self.likeStatusManager = likeStatusManager
            self.libraryViewModel = libraryViewModel
            self.onOpen = onOpen
            self.onAddToPlaylist = onAddToPlaylist
            super.init()
            self.rebuildRows()
        }

        func registerUserScrollInteraction() {
            self.isUserScrolling = true
            self.resumeAutoScrollTimer?.invalidate()

            self.resumeAutoScrollTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isUserScrolling = false
                    if let tableView = self.viewController?.tableView {
                        self.scrollToCurrentSong(in: tableView, animated: true)
                    }
                }
            }
        }

        func syncAutoScroll(in tableView: NSTableView) {
            guard let tableView = tableView as? DraggableTableView else { return }

            // A viewport shorter than a row has no centre to scroll to: the arithmetic below would pin
            // the playing row's midpoint to the viewport's top edge and cut the top off the row — the
            // reader opening the queue from the sidebar saw the current song's opening above the
            // visible area. The page's first update can run before the column gives it its height, so
            // this waits for a viewport a row fits in; `viewDidLayout` asks again once there is one.
            guard let clipView = tableView.enclosingScrollView?.contentView,
                  clipView.bounds.height >= tableView.rowHeight
            else { return }

            let currentChanged = self.previousCurrentIndex != self.currentIndex

            // The queue holds still while the Add to Playlist popover is open, and the change is left
            // unrecorded so it catches up when the popover closes.
            guard !self.isAddToPlaylistPopoverOpen else { return }

            self.previousCurrentIndex = self.currentIndex

            if !self.hasPerformedInitialScroll {
                self.hasPerformedInitialScroll = true
                self.scrollToCurrentSong(in: tableView, animated: false)
                return
            }

            guard currentChanged, !self.isUserScrolling else { return }
            self.scrollToCurrentSong(in: tableView, animated: true)
        }

        @MainActor
        private func scrollToCurrentSong(in tableView: DraggableTableView, animated: Bool) {
            guard self.queue.indices.contains(self.currentIndex),
                  let tableRow = self.tableRow(forQueueIndex: self.currentIndex)
            else { return }
            guard let scrollView = tableView.enclosingScrollView else {
                tableView.scrollRowToVisible(tableRow)
                return
            }

            let rowRect = tableView.rect(ofRow: tableRow)
            guard rowRect != .zero else {
                tableView.scrollRowToVisible(tableRow)
                return
            }

            let clipView = scrollView.contentView
            let maxOffsetY = max(0, tableView.bounds.height - clipView.bounds.height)
            let centeredOffsetY = min(max(0, rowRect.midY - clipView.bounds.height / 2), maxOffsetY)
            let targetPoint = NSPoint(x: clipView.bounds.origin.x, y: centeredOffsetY)

            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.35
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    clipView.animator().setBoundsOrigin(targetPoint)
                }
            } else {
                clipView.setBoundsOrigin(targetPoint)
            }

            scrollView.reflectScrolledClipView(clipView)
        }

        /// Removes the row with slide-out animation, then calls onRemove.
        /// - Parameter slideDirection: -1 = slide left, +1 = slide right (matches swipe direction).
        func removeRowWithAnimation(row: Int, song: Song, slideDirection: CGFloat) {
            guard let tableView = viewController?.tableView else {
                self.onRemove(song.videoId)
                return
            }
            guard let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) else {
                self.onRemove(song.videoId)
                return
            }
            let videoId = song.videoId
            let offsetX = slideDirection * rowView.bounds.width
            let originalFrame = rowView.frame
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                rowView.animator().alphaValue = 0
                rowView.animator().frame.origin.x += offsetX
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    // Reset row view so it can be reused without a stuck frame/alpha (fixes misaligned rows).
                    rowView.alphaValue = 1
                    rowView.frame = originalFrame
                    self?.onRemove(videoId)
                }
            }
        }

        func numberOfRows(in _: NSTableView) -> Int {
            self.rows.count
        }

        /// Takes the queue state the view was given, noting whether the table's rows changed with it.
        ///
        /// A reorder the table applied itself (`performDrop`) arrives here unchanged a beat later, and
        /// reloading for it would rebuild every visible row right after the drop — the whole-queue
        /// flicker a drop ended with. So a state that matches what is already shown is a no-op.
        func apply(queue: [Song], currentIndex: Int, manualQueueCount: Int) {
            let previousQueue = self.queue
            let previousCurrentIndex = self.currentIndex
            let previousManualQueueCount = self.manualQueueCount

            // Which songs differ, position by position. Positions only line up while the queue keeps
            // its length, and that is the common case: a track change, a title filling in on one row,
            // a like landing on another.
            var changedSongs = IndexSet()
            let sameShape = queue.count == previousQueue.count
                && manualQueueCount == previousManualQueueCount
            if sameShape {
                for index in queue.indices where queue[index] != previousQueue[index]
                    || Self.showsDifferentContent(queue[index], previousQueue[index])
                {
                    changedSongs.insert(index)
                }
            }

            guard !changedSongs.isEmpty
                || queue.count != previousQueue.count
                || currentIndex != previousCurrentIndex
                || manualQueueCount != previousManualQueueCount
            else { return }

            // One rebuild for the three properties: each `didSet` would otherwise rebuild the rows for
            // itself, which is three walks of the queue on every update.
            self.isInstallingState = true
            self.queue = queue
            self.currentIndex = currentIndex
            self.manualQueueCount = manualQueueCount
            self.isInstallingState = false
            let previousRows = self.rows
            self.rebuildRows()

            // A row whose song changed, and the two the playhead moved between, are the only rows
            // whose content is now wrong. Redrawing just those leaves the rest of the table — its row
            // views, its selection and a scroll the reader is in the middle of — alone. A caption
            // appearing or the queue changing length is a different list, and is reloaded whole.
            guard sameShape, previousRows.count == self.rows.count else {
                self.needsReload = true
                return
            }

            var rowIndexes = IndexSet()
            for index in changedSongs {
                if let row = self.tableRow(forQueueIndex: index) {
                    rowIndexes.insert(row)
                }
            }
            if currentIndex != previousCurrentIndex {
                for index in [previousCurrentIndex, currentIndex] {
                    if let row = self.tableRow(forQueueIndex: index) {
                        rowIndexes.insert(row)
                    }
                }
            }
            self.pendingRowReloads.formUnion(rowIndexes)
        }

        /// Rebuilds the table when its rows are out of date, unless a row is being dragged.
        ///
        /// Mid-drag the table owns its row views: reloading recreates them under the pointer and drops
        /// the drag feedback the session is drawing. A change that arrives then is kept and applied
        /// once the session ends (`draggingSession(_:endedAt:operation:)`).
        func reloadIfNeeded(in tableView: NSTableView?) {
            guard let tableView, !self.isDragging else { return }
            // The count check is the first display: the table starts empty whatever state it is given.
            if self.needsReload || tableView.numberOfRows != self.rows.count {
                self.needsReload = false
                self.pendingRowReloads.removeAll()
                tableView.reloadData()
                return
            }

            guard !self.pendingRowReloads.isEmpty else { return }
            let rows = self.pendingRowReloads
            self.pendingRowReloads.removeAll()
            tableView.reloadData(
                forRowIndexes: rows,
                columnIndexes: IndexSet(integersIn: 0 ..< max(tableView.numberOfColumns, 1))
            )
        }

        /// The hand-queued rows the reader added, directly below the playing row.
        ///
        /// The list shows them as their own section, the way Spotify shows "Next in queue": the songs
        /// added by hand first, then the rest of the playlist once it resumes.
        var manualRun: Range<Int> {
            let start = max(0, self.currentIndex + 1)
            let end = min(self.queue.count, start + max(0, self.manualQueueCount))
            return start ..< max(start, end)
        }

        /// Rebuilds the rows unless a whole state is being installed at once (see `apply`).
        private func rebuildRowsUnlessInstallingState() {
            guard !self.isInstallingState else { return }
            self.rebuildRows()
        }

        /// Rebuilds the table rows: a caption opens each section, and every song keeps its queue index.
        ///
        /// The sections only exist while the reader has songs queued by hand, so a queue nothing was
        /// added to is a plain list of songs.
        private func rebuildRows() {
            let run = self.manualRun
            var rows: [Row] = []
            rows.reserveCapacity(self.queue.count + 2)
            for index in self.queue.indices {
                if !run.isEmpty, index == run.lowerBound {
                    rows.append(.section(
                        title: String(localized: "Next in queue"),
                        clearsHandQueuedSongs: true
                    ))
                }
                if !run.isEmpty, index == run.upperBound {
                    rows.append(.section(
                        title: String(localized: "Rest of the queue"),
                        clearsHandQueuedSongs: false
                    ))
                }
                rows.append(.song(index: index))
            }
            var lookup = [Int](repeating: 0, count: self.queue.count)
            for (row, entry) in rows.enumerated() {
                if case let .song(index) = entry { lookup[index] = row }
            }
            self.rowByQueueIndex = lookup
            self.rows = rows
        }

        /// Whether the two are the same track drawn differently: a title that arrived after the queue
        /// was built, an artist list that filled in, a duration or artwork that replaced a placeholder.
        ///
        /// `Song`'s own equality is identity — the video ID — because that is what selection, drags and
        /// deduplication are about, and it makes a row that was enriched look unchanged. A row that has
        /// to show the new text needs the fields the cell draws compared as well.
        private static func showsDifferentContent(_ lhs: Song, _ rhs: Song) -> Bool {
            lhs.title != rhs.title
                || lhs.artists.map(\.name) != rhs.artists.map(\.name)
                || lhs.duration != rhs.duration
                || lhs.thumbnailURL != rhs.thumbnailURL
        }

        /// The queue index of a table row, or `nil` for a caption row.
        func queueIndex(forTableRow row: Int) -> Int? {
            guard let entry = self.rows[safe: row], case let .song(index) = entry else { return nil }
            return index
        }

        /// The table row that shows the song at `index`.
        func tableRow(forQueueIndex index: Int) -> Int? {
            self.rowByQueueIndex[safe: index]
        }

        /// Whether `row` is a section caption.
        func isSectionHeaderRow(_ row: Int) -> Bool {
            guard let entry = self.rows[safe: row] else { return false }
            if case .section = entry { return true }
            return false
        }

        /// The queue index an insertion at table row `row` lands on: the number of songs above it,
        /// because captions take no place in the queue.
        func queueDestination(forTableRow row: Int) -> Int {
            self.rows.prefix(max(0, min(row, self.rows.count))).reduce(0) { count, entry in
                if case .song = entry { return count + 1 }
                return count
            }
        }

        func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
            guard let entry = self.rows[safe: row] else { return nil }

            switch entry {
            case let .section(title, clearsHandQueuedSongs):
                let headerView = QueueSectionHeaderCellView()
                headerView.configure(
                    title: title,
                    clearsHandQueuedSongs: clearsHandQueuedSongs,
                    onClear: self.onClearHandQueued
                )
                return headerView

            case let .song(index):
                let cellView = QueueTableCellView()
                self.configureSongCell(cellView, index: index)
                return cellView
            }
        }

        /// Points a song row's view at the song at `index`.
        ///
        /// The one place a row's content is set, so a row the table builds and a row it keeps across a
        /// drop are configured the same way.
        private func configureSongCell(_ cellView: QueueTableCellView, index: Int) {
            cellView.configure(
                song: self.queue[index],
                index: index,
                isCurrentTrack: index == self.currentIndex,
                isPlaying: self.isPlaying,
                actions: QueueCellActions(
                    onPlay: { [weak self] in self?.onSelect(index) }
                )
            )
            // The row that is playing cannot be reordered, and a row that looks like the others but
            // refuses to land anywhere reads as broken: hovering it says why.
            cellView.toolTip = index == self.currentIndex
                ? String(localized: "Playing — this row stays where it is")
                : nil
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            self.isSectionHeaderRow(row)
                ? QueueSectionHeaderCellView.rowHeight
                : QueueTableCellView.rowHeight
        }

        /// Captions are group rows: full width, not selectable, not draggable.
        func tableView(_: NSTableView, isGroupRow row: Int) -> Bool {
            self.isSectionHeaderRow(row)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let tableView = notification.object as? NSTableView else { return }
            let selectedRow = tableView.selectedRow
            if selectedRow >= 0 {
                tableView.deselectAll(nil)
            }
        }

        /// Drag Source
        ///
        /// Every row offers a drag, the playing one included. A row silenced here is a row that
        /// **disappears**: the table hides the pressed row as it prepares the drag and the drag session
        /// is what shows it again, so a `nil` writer — a drag that never begins — leaves the row hidden
        /// for good (see `DraggableTableView.restoreRowsAfterFailedDrag`).
        ///
        /// The playing row is locked at the *drop*, not at the drag: `dropIsAllowed` refuses every
        /// position for it, so it can be lifted but has nowhere to land, and the model refuses the same
        /// moves (`PlayerService.reorderMovesPlayingRow`).
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            // A caption is a group row and offers no drag; its pasteboard carries a queue index, not a
            // table row, so the drop side never has to know where the captions are.
            guard let queueIndex = self.queueIndex(forTableRow: row) else { return nil }
            let item = NSPasteboardItem()
            item.setString(String(queueIndex), forType: self.dragType)
            self.isDragging = true
            return item
        }

        func tableView(_: NSTableView, draggingSession _: NSDraggingSession, willBeginAt _: NSPoint, forRowIndexes _: IndexSet) {
            // Dragging session began
        }

        func tableView(_: NSTableView, draggingSession _: NSDraggingSession, endedAt _: NSPoint, operation _: NSDragOperation) {
            self.isDragging = false
            // Anything the drag kept waiting is applied now that the table has its rows back.
            self.reloadIfNeeded(in: self.viewController?.tableView)
        }

        /// Drop Destination
        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            if let draggableTableView = tableView as? DraggableTableView {
                draggableTableView.handleDragAutoScroll(draggingLocationInWindow: info.draggingLocation)
            }
            // Above a row is an insertion; on a caption is one too (the caption marks where its
            // section begins), while dropping *on* a song means "after it" and is not offered.
            guard dropOperation == .above || self.isSectionHeaderRow(row) else { return [] }
            guard let str = info.draggingPasteboard.string(forType: dragType),
                  let srcRow = Int(str) else { return [] }
            // `row` is a table row; the model thinks in queue indices, and a caption row occupies none.
            let destination = self.queueDestination(forTableRow: row)
            // Refused here as well as in `acceptDrop`, so a refused drop shows no gap either — the
            // reader never sees the queue make room for something that is not going to happen.
            guard self.dropIsAllowed(from: srcRow, to: destination) else { return [] }
            return .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation _: NSTableView.DropOperation) -> Bool {
            guard let str = info.draggingPasteboard.string(forType: dragType),
                  let source = Int(str) else { return false }
            return self.performDrop(
                from: source, to: self.queueDestination(forTableRow: row), in: tableView
            )
        }

        /// Drops a dragged row: the model reorders, and the table takes the result **now**.
        ///
        /// AppKit settles the session against the data source as `acceptDrop` returns, so a table that
        /// waits for the next SwiftUI update shows the queue in its old order while the gap closes and
        /// then jumps to the new one — a flicker of the whole list on every drop. Installing the result
        /// here means the order the session settles onto is already the final one.
        ///
        /// The rows are rebuilt rather than re-pointed at their new songs in place: AppKit is still
        /// easing the row views out of the gap it opened for the drag as this runs, and setting a new
        /// song on a view it is moving is a list that slides one way while its songs change the other.
        /// A reload ends that motion instead of dragging it along — and it costs no artwork, because a
        /// row now starts with the picture already decoded in memory (`QueueTableCellView.configure`).
        func performDrop(from source: Int, to destination: Int, in tableView: NSTableView) -> Bool {
            guard self.dropIsAllowed(from: source, to: destination) else { return false }
            self.isDragging = false
            guard let state = self.onReorder(source, destination) else {
                self.reloadIfNeeded(in: tableView)
                return true
            }
            self.apply(
                queue: state.queue,
                currentIndex: state.currentIndex,
                manualQueueCount: state.manualQueueCount
            )
            self.reloadIfNeeded(in: tableView)
            return true
        }

        /// Whether a dragged row may be dropped where the pointer is.
        ///
        /// The row that is playing is locked: it can be neither the row dragged — every position under
        /// it is refused, so a lifted playing row has nowhere to land — nor a row that moves as a
        /// result. The second half is the rule the model states, so the table's feedback and the model
        /// can never disagree (see `PlayerService.reorderMovesPlayingRow`).
        /// Internal rather than private so the rule can be read off the coordinator itself, which is
        /// where the table's feedback comes from (see `QueueRowDragStrandTests`).
        func dropIsAllowed(from source: Int, to destination: Int) -> Bool {
            guard source != self.currentIndex else { return false }
            // A row dropped where it already stands is no move at all: the drop is refused so the drag
            // springs back instead of animating a move that never happened.
            guard destination != source else { return false }
            return !PlayerService.reorderMovesPlayingRow(
                from: source, to: destination, currentIndex: self.currentIndex
            )
        }

        // MARK: - Context Menu

        /// The menu for the row under a right click, built by the table (`DraggableTableView.menu(for:)`).
        ///
        /// A plain method, not an `NSTableViewDelegate` hook: **there is no `menuForRow` in AppKit**, so
        /// the delegate method this used to be was never called and a right click on a queue row opened
        /// nothing at all — which is why the queue's context menu had to be brought back to the Now
        /// Playing sidebar by hand.
        func menu(forRow row: Int) -> NSMenu? {
            guard let index = self.queueIndex(forTableRow: row), let song = queue[safe: index] else { return nil }
            self.addToPlaylistRow = row

            // One entry per group of items, the way every other song menu in the app is arranged. A
            // group with nothing to show is dropped, so the menu never opens with a rule or draws two
            // of them in a row; the groups are joined by one separator each below.
            var sections: [[NSMenuItem]] = []

            sections.append([
                self.makeMenuItem(
                    String(localized: "Play"),
                    systemImage: "play.fill",
                    action: #selector(Coordinator.contextMenuPlay(_:)),
                    representedObject: index
                ),
            ])

            var rating: [NSMenuItem] = []
            if let likeStatusManager = self.likeStatusManager {
                if likeStatusManager.isLiked(song) {
                    rating.append(self.makeMenuItem(
                        String(localized: "Unlike"),
                        systemImage: "hand.thumbsup.fill",
                        action: #selector(Coordinator.contextMenuUnlike(_:)),
                        representedObject: song
                    ))
                } else {
                    rating.append(self.makeMenuItem(
                        String(localized: "Like"),
                        systemImage: "hand.thumbsup",
                        action: #selector(Coordinator.contextMenuLike(_:)),
                        representedObject: song
                    ))
                    if likeStatusManager.isDisliked(song) {
                        rating.append(self.makeMenuItem(
                            String(localized: "Remove Dislike"),
                            systemImage: "hand.thumbsdown.fill",
                            action: #selector(Coordinator.contextMenuUndislike(_:)),
                            representedObject: song
                        ))
                    } else {
                        rating.append(self.makeMenuItem(
                            String(localized: "Dislike"),
                            systemImage: "hand.thumbsdown",
                            action: #selector(Coordinator.contextMenuDislike(_:)),
                            representedObject: song
                        ))
                    }
                }
            }
            sections.append(rating)

            sections.append([
                self.makeMenuItem(
                    String(localized: "Start Radio"),
                    systemImage: StartRadioContextMenu.systemImage,
                    action: #selector(Coordinator.contextMenuStartRadio(_:)),
                    representedObject: song
                ),
            ])

            // An item whose service the panel was never given is left out rather than shown dead.
            sections.append(self.client == nil ? [] : [
                self.makeMenuItem(
                    String(localized: "Add to Library"),
                    systemImage: "plus.circle",
                    action: #selector(Coordinator.contextMenuAddToLibrary(_:)),
                    representedObject: song
                ),
            ])

            sections.append(song.shareURL == nil ? [] : [
                self.makeMenuItem(
                    String(localized: "Share"),
                    systemImage: "square.and.arrow.up",
                    action: #selector(Coordinator.contextMenuShare(_:)),
                    representedObject: song
                ),
            ])

            sections.append(self.playerService == nil ? [] : [
                self.makeMenuItem(
                    String(localized: "Play Next"),
                    systemImage: "text.insert",
                    action: #selector(Coordinator.contextMenuPlayNext(_:)),
                    representedObject: song
                ),
                self.makeMenuItem(
                    String(localized: "Add to Queue"),
                    systemImage: "text.append",
                    action: #selector(Coordinator.contextMenuAddToQueue(_:)),
                    representedObject: song
                ),
            ])

            // Add to Playlist opens the popover every other song's menu opens, rather than a submenu
            // built here: a menu is assembled before the library has answered, so the submenu could
            // only ever offer the playlists this panel happened to hold — on a fresh launch, none.
            sections.append(self.client == nil ? [] : [
                self.makeMenuItem(
                    String(localized: "Add to Playlist"),
                    systemImage: "text.badge.plus",
                    action: #selector(Coordinator.contextMenuAddToPlaylist(_:)),
                    representedObject: song
                ),
            ])

            // The playing row cannot leave the queue, so its menu offers no removal.
            sections.append(index == self.currentIndex ? [] : [
                self.makeMenuItem(
                    String(localized: "Remove from Queue"),
                    systemImage: "minus.circle",
                    action: #selector(Coordinator.contextMenuRemove(_:)),
                    representedObject: song
                ),
            ])

            var pages: [NSMenuItem] = []
            if let artist = song.artists.first(where: { $0.hasNavigableId }) {
                pages.append(self.makeMenuItem(
                    String(localized: "Go to Artist"),
                    systemImage: "person",
                    action: #selector(Coordinator.contextMenuGoToArtist(_:)),
                    representedObject: artist
                ))
            }
            if let album = song.album, album.hasNavigableId {
                let playlist = Playlist(album: album, thumbnailFallback: song.thumbnailURL)
                pages.append(self.makeMenuItem(
                    String(localized: "Go to Album"),
                    systemImage: "square.stack",
                    action: #selector(Coordinator.contextMenuGoToAlbum(_:)),
                    representedObject: playlist
                ))
            }
            sections.append(pages)

            let menu = NSMenu()
            for section in sections where !section.isEmpty {
                if !menu.items.isEmpty {
                    menu.addItem(.separator())
                }
                section.forEach(menu.addItem)
            }
            return menu
        }

        /// An item for this coordinator, with the song (or the target it names) carried on it.
        private func makeMenuItem(
            _ title: String,
            systemImage: String,
            action: Selector?,
            representedObject: Any? = nil
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = representedObject
            item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
            return item
        }

        @objc private func contextMenuPlay(_ sender: NSMenuItem) {
            guard let index = sender.representedObject as? Int, self.queue.indices.contains(index) else { return }
            self.onSelect(index)
        }

        @objc private func contextMenuLike(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song, let likeStatusManager = self.likeStatusManager else { return }
            SongActionsHelper.likeSong(song, likeStatusManager: likeStatusManager)
        }

        @objc private func contextMenuUnlike(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song, let likeStatusManager = self.likeStatusManager else { return }
            SongActionsHelper.unlikeSong(song, likeStatusManager: likeStatusManager)
        }

        @objc private func contextMenuDislike(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song, let likeStatusManager = self.likeStatusManager else { return }
            SongActionsHelper.dislikeSong(song, likeStatusManager: likeStatusManager)
        }

        @objc private func contextMenuUndislike(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song, let likeStatusManager = self.likeStatusManager else { return }
            SongActionsHelper.undislikeSong(song, likeStatusManager: likeStatusManager)
        }

        @objc private func contextMenuStartRadio(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song else { return }
            self.onStartRadio(song)
        }

        @objc private func contextMenuAddToLibrary(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song, let client = self.client else { return }
            // Never `SongActionsHelper.addToLibrary`: that plays the song first, and a library write
            // from a queue row must leave the playhead where it is.
            SongActionsHelper.addSongToLibrary(
                song,
                client: client,
                libraryViewModel: self.libraryViewModel
            )
        }

        @objc private func contextMenuShare(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song, let url = song.shareURL else { return }
            MainActor.assumeIsolated {
                ShareContextMenu.showSharePicker(for: url)
            }
        }

        @objc private func contextMenuPlayNext(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song, let playerService = self.playerService else { return }
            SongActionsHelper.addToQueueNext(song, playerService: playerService)
        }

        @objc private func contextMenuAddToQueue(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song, let playerService = self.playerService else { return }
            SongActionsHelper.addToQueueLast(song, playerService: playerService)
        }

        @objc private func contextMenuAddToPlaylist(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song else { return }
            // The row's own song, and the row's own rect: the popover is that row's, not the playing one's.
            self.onAddToPlaylist(song, self.addToPlaylistAnchor(forRow: self.addToPlaylistRow))
        }

        /// The clicked row's rect in the panel's own space, which is the frame the popover attaches to.
        private func addToPlaylistAnchor(forRow row: Int?) -> CGRect {
            guard let row,
                  let tableView = self.viewController?.tableView,
                  row < tableView.numberOfRows,
                  let visible = tableView.enclosingScrollView?.contentView.bounds
            else { return .zero }

            // `NSTableView` is flipped, so a row's rect already counts down from the document's top; the
            // list can be taller than the panel, so it is measured against the part that is on screen.
            let rect = tableView.rect(ofRow: row)
            guard !rect.isEmpty else { return .zero }
            return CGRect(
                x: rect.minX - visible.minX,
                y: rect.minY - visible.minY,
                width: rect.width,
                height: rect.height
            )
        }

        /// The panel tells the queue when its Add to Playlist popover opens and closes.
        ///
        /// The countdown that slides the playing row back is stopped rather than left running — it would
        /// move the row the popover was opened on — and it starts again from the close.
        func setAddToPlaylistPopoverOpen(_ isOpen: Bool) {
            guard isOpen != self.isAddToPlaylistPopoverOpen else { return }
            self.isAddToPlaylistPopoverOpen = isOpen

            if isOpen {
                self.resumeAutoScrollTimer?.invalidate()
                self.resumeAutoScrollTimer = nil
                return
            }

            if let tableView = self.viewController?.tableView {
                self.syncAutoScroll(in: tableView)
            }
            if self.isUserScrolling {
                self.registerUserScrollInteraction()
            }
        }

        @objc private func contextMenuRemove(_ sender: NSMenuItem) {
            guard let song = sender.representedObject as? Song else { return }
            self.onRemove(song.videoId)
        }

        @objc private func contextMenuGoToArtist(_ sender: NSMenuItem) {
            guard let artist = sender.representedObject as? Artist else { return }
            self.onOpen(.artist(artist))
        }

        @objc private func contextMenuGoToAlbum(_ sender: NSMenuItem) {
            guard let playlist = sender.representedObject as? Playlist else { return }
            self.onOpen(.album(playlist))
        }
    }
}

// MARK: - DraggableTableView

@available(macOS 26.0, *)
class DraggableTableView: NSTableView {
    weak var coordinator: QueueListControllerRepresentable.Coordinator?
    var onUserScroll: (() -> Void)?

    /// Accumulated scroll deltas during the current gesture (used to detect swipe-to-remove).
    private var horizontalSwipeAccumulator: CGFloat = 0
    private var verticalSwipeAccumulator: CGFloat = 0
    /// Row index under the cursor when the gesture *started* (.began), so we remove that row even if content scrolls by .ended.
    private var swipeRemoveTargetRow: Int = -1
    /// When non-nil, we're showing real-time slide feedback; value is the row view's initial origin.x to restore on cancel.
    private var swipeTrackedInitialOriginX: CGFloat?
    /// Cooldown after a remove so we don't trigger again from leftover events.
    private var swipeRemoveCooldownUntil: CFAbsoluteTime = 0
    /// Minimum horizontal delta to "commit" and start moving the row (avoids vertical scroll moving a row).
    private static let swipeCommitThreshold: CGFloat = 10
    /// Horizontal swipe distance (pt) beyond which release counts as delete. Increase for a more deliberate confirm, decrease for quicker remove.
    private static let swipeRemoveDeltaThreshold: CGFloat = 100
    private static let swipeRemoveCooldown: CFAbsoluteTime = 0.5
    /// Max horizontal drag (multiple of row width) for real-time feedback.
    private static let swipeMaxDragFactor: CGFloat = 1.2
    /// Width of the revealed delete action area.
    private static let swipeRevealWidth: CGFloat = 92
    /// Edge zone used for auto-scroll while dragging rows.
    private static let dragAutoScrollEdgeZone: CGFloat = 120
    /// Minimum and maximum drag autoscroll speed in points per second.
    private static let dragAutoScrollMinSpeed: CGFloat = 14
    private static let dragAutoScrollMaxSpeed: CGFloat = 72

    /// Currently revealed delete action state.
    private var revealedDeleteRow: Int = -1
    private var revealedDeleteDirection: CGFloat = 0
    private var revealedDeleteInitialOriginX: CGFloat = 0
    private weak var revealedDeleteBackgroundView: NSView?
    /// Set while the remove animation is playing. Its own row is hidden and slides out, so the repair in
    /// `restoreRowsAfterFailedDrag` must leave it alone (see `handleRevealedDeleteButtonClick`).
    private var isRemovingRow = false
    private var lastDragAutoScrollTimestamp: CFAbsoluteTime?

    /// Disable built-in autoscroll during drag (it is too aggressive and causes jump-to-end behavior).
    override func autoscroll(with _: NSEvent) -> Bool {
        false
    }

    /// The right-click menu for the row under the pointer.
    ///
    /// This is the only place AppKit asks a table for a row's menu: `NSTableViewDelegate` has no
    /// `menuForRow` hook, so the menu the rows carry has to be resolved here from the event's own
    /// location. Returning `nil` for a click that lands below the last row leaves the table's own
    /// (empty) menu in place rather than opening an unrelated one.
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = self.convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        guard row >= 0 else { return nil }
        return self.coordinator?.menu(forRow: row)
    }

    /// Smooth drag autoscroll based on the live drag location from `validateDrop`.
    func handleDragAutoScroll(draggingLocationInWindow: NSPoint) {
        guard let scrollView = self.enclosingScrollView else { return }

        let now = CFAbsoluteTimeGetCurrent()
        let deltaTime: CFTimeInterval
        if let last = self.lastDragAutoScrollTimestamp {
            // Clamp dt so variable callback frequency cannot cause sudden jump speeds.
            deltaTime = min(max(now - last, 1.0 / 240.0), 1.0 / 30.0)
        } else {
            deltaTime = 1.0 / 120.0
        }
        self.lastDragAutoScrollTimestamp = now

        let local = self.convert(draggingLocationInWindow, from: nil)
        let visibleRect = self.visibleRect
        let edgeZone = Self.dragAutoScrollEdgeZone
        let topThreshold = visibleRect.maxY - edgeZone
        let bottomThreshold = visibleRect.minY + edgeZone

        let direction: CGFloat
        let distanceToEdge: CGFloat

        if local.y >= topThreshold {
            direction = 1
            distanceToEdge = max(0, visibleRect.maxY - local.y)
        } else if local.y <= bottomThreshold {
            direction = -1
            distanceToEdge = max(0, local.y - visibleRect.minY)
        } else {
            self.lastDragAutoScrollTimestamp = nil
            return
        }

        let clamped = min(max(distanceToEdge, 0), edgeZone)
        let proximity = 1 - (clamped / edgeZone) // 0 = far from edge, 1 = at edge
        let speed = Self.dragAutoScrollMinSpeed + (Self.dragAutoScrollMaxSpeed - Self.dragAutoScrollMinSpeed) * proximity
        let step = speed * CGFloat(deltaTime)

        let clipView = scrollView.contentView
        let maxOriginY = max(0, self.bounds.height - clipView.bounds.height)
        let targetY = min(max(0, clipView.bounds.origin.y + direction * step), maxOriginY)

        guard abs(targetY - clipView.bounds.origin.y) > 0.01 else { return }

        clipView.setBoundsOrigin(NSPoint(x: clipView.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clipView)
    }

    /// The song a table row shows, or `nil` for a section caption.
    private func song(atTableRow row: Int) -> Song? {
        guard let index = self.coordinator?.queueIndex(forTableRow: row) else { return nil }
        return self.coordinator?.queue[safe: index]
    }

    /// Whether a table row shows the playing song (captions never do).
    private func isPlayingTableRow(_ row: Int) -> Bool {
        guard let coordinator = self.coordinator else { return false }
        return coordinator.queueIndex(forTableRow: row) == coordinator.currentIndex
    }

    func revealDeleteActionForRow(_ row: Int) {
        guard row >= 0, !self.isPlayingTableRow(row), let song = self.song(atTableRow: row) else { return }
        if self.revealedDeleteRow == row { return }
        self.revealDeleteAction(for: row, direction: -1, initialX: 0, song: song)
    }

    func isDeleteActionRevealed(for row: Int) -> Bool {
        self.revealedDeleteRow == row
    }

    override func awakeFromNib() {
        super.awakeFromNib()
        self.setupTable()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.setupTable()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        self.setupTable()
    }

    private func setupTable() {
        // Enable gap feedback style for drag-and-drop
        self.draggingDestinationFeedbackStyle = .gap
    }

    /// Two-finger horizontal trackpad swipe: row follows finger in real time; release past threshold to remove, or return to cancel.
    override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        if event.phase == .began, self.revealedDeleteRow >= 0 {
            self.clearRevealedDeleteAction(animated: true)
        }

        if abs(dx) > 0 || abs(dy) > 0 {
            self.onUserScroll?()
        }

        switch event.phase {
        case .began:
            self.handleSwipeBegan(dx: dx, dy: dy, event: event)
        case .changed:
            self.handleSwipeChanged(dx: dx, dy: dy)
        case .ended, .cancelled:
            if self.handleSwipeEnded(event: event) { return }
        default:
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                self.horizontalSwipeAccumulator = 0
                self.verticalSwipeAccumulator = 0
                self.swipeRemoveTargetRow = -1
                self.swipeTrackedInitialOriginX = nil
            }
        }

        super.scrollWheel(with: event)
    }

    /// Handles the `.began` phase of a trackpad swipe gesture.
    private func handleSwipeBegan(dx: CGFloat, dy: CGFloat, event: NSEvent) {
        self.horizontalSwipeAccumulator = dx
        self.verticalSwipeAccumulator = dy
        self.swipeRemoveTargetRow = -1
        self.swipeTrackedInitialOriginX = nil
        if self.coordinator != nil {
            let point = event.locationInWindow
            let localPoint = self.convert(point, from: nil)
            let rowAtStart = self.row(at: localPoint)
            // A section caption is not a song row; a swipe that starts on one removes nothing.
            self.swipeRemoveTargetRow = self.song(atTableRow: rowAtStart) == nil ? -1 : rowAtStart
        }
    }

    /// Handles the `.changed` phase of a trackpad swipe gesture, sliding the row in real time.
    private func handleSwipeChanged(dx: CGFloat, dy: CGFloat) {
        guard self.revealedDeleteRow < 0 else { return }

        self.horizontalSwipeAccumulator += dx
        self.verticalSwipeAccumulator += dy
        // Real-time row slide: once horizontal movement passes commit threshold, move the row with the finger.
        if swipeRemoveTargetRow >= 0,
           !self.isPlayingTableRow(swipeRemoveTargetRow),
           self.song(atTableRow: swipeRemoveTargetRow) != nil,
           abs(horizontalSwipeAccumulator) > Self.swipeCommitThreshold,
           abs(horizontalSwipeAccumulator) > abs(verticalSwipeAccumulator)
        {
            guard let rowView = self.rowView(atRow: swipeRemoveTargetRow, makeIfNecessary: false) else {
                return
            }
            let rowSlotFrame = self.rect(ofRow: swipeRemoveTargetRow)
            if self.swipeTrackedInitialOriginX == nil {
                self.swipeTrackedInitialOriginX = rowSlotFrame.origin.x
            }
            let initialX = self.swipeTrackedInitialOriginX!
            let maxDrag = rowView.bounds.width * Self.swipeMaxDragFactor
            // Left-swipe only: never move row to the right.
            let clamped = max(-maxDrag, min(0, self.horizontalSwipeAccumulator))
            var f = rowView.frame
            f.origin.x = initialX + clamped
            rowView.frame = f
        }
    }

    /// Handles the `.ended` / `.cancelled` phase of a trackpad swipe gesture. Returns `true` if the event was fully consumed.
    private func handleSwipeEnded(event: NSEvent) -> Bool {
        let accH = self.horizontalSwipeAccumulator
        let accV = self.verticalSwipeAccumulator
        let rowAtEnd = self.row(at: self.convert(event.locationInWindow, from: nil))
        self.horizontalSwipeAccumulator = 0
        self.verticalSwipeAccumulator = 0

        if let initialX = swipeTrackedInitialOriginX {
            self.swipeTrackedInitialOriginX = nil
            guard swipeRemoveTargetRow >= 0,
                  let song = self.song(atTableRow: swipeRemoveTargetRow)
            else {
                self.swipeRemoveTargetRow = -1
                return false
            }
            let row = self.swipeRemoveTargetRow
            self.swipeRemoveTargetRow = -1
            guard let rowView = self.rowView(atRow: row, makeIfNecessary: false) else {
                return false
            }

            let passed = CFAbsoluteTimeGetCurrent() >= self.swipeRemoveCooldownUntil
                && abs(accH) >= Self.swipeRemoveDeltaThreshold
                && abs(accH) > abs(accV)
                && accH < 0
                && !self.isPlayingTableRow(row)

            if passed {
                self.revealDeleteAction(for: row, direction: -1, initialX: initialX, song: song)
                return true
            } else {
                // Cancel: animate row back to initial position.
                let rowSlotFrame = self.rect(ofRow: row)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    var f = rowView.frame
                    f.origin.x = rowSlotFrame.origin.x
                    rowView.animator().frame = f
                } completionHandler: {}
                return true
            }
        }

        if CFAbsoluteTimeGetCurrent() < self.swipeRemoveCooldownUntil { return false }
        guard abs(accH) >= Self.swipeRemoveDeltaThreshold,
              abs(accH) > abs(accV),
              accH < 0
        else { return false }
        guard self.coordinator != nil else { return false }
        let row = self.swipeRemoveTargetRow >= 0 ? self.swipeRemoveTargetRow : rowAtEnd
        self.swipeRemoveTargetRow = -1
        if row < 0 { return false }
        if self.isPlayingTableRow(row) { return false }
        guard let song = self.song(atTableRow: row) else { return false }
        self.revealDeleteAction(for: row, direction: -1, initialX: 0, song: song)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if self.revealedDeleteRow >= 0 {
            self.clearRevealedDeleteAction(animated: true)
            return
        }
        super.mouseDown(with: event)
    }

    /// Puts back any row a press left hidden or shifted.
    ///
    /// A press hides the row under the pointer while the table prepares a drag — the drag session shows
    /// it again when it ends. A press that never became a drag (no drag source, or a drag that was
    /// abandoned before it began) therefore strands that row **invisible until relaunch**, since a
    /// recycled row view keeps the hidden flag. The release is the one moment that can tell the press
    /// apart from the drag: a live drag has the mouse, and this event is for the press that stayed a
    /// press. A swipe's revealed action and the remove animation are the two states that hide or move a
    /// row on purpose, and neither is touched.
    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        self.restoreRowsAfterFailedDrag()
    }

    /// Shows the rows a press left hidden, and slides back the ones it left out of their slot.
    private func restoreRowsAfterFailedDrag() {
        guard self.revealedDeleteRow < 0, !self.isRemovingRow else { return }
        for row in 0 ..< self.numberOfRows {
            guard let rowView = self.rowView(atRow: row, makeIfNecessary: false) else { continue }
            if rowView.isHidden { rowView.isHidden = false }
            if rowView.alphaValue < 1 { rowView.alphaValue = 1 }
            let slotX = self.rect(ofRow: row).origin.x
            if rowView.frame.origin.x != slotX {
                var frame = rowView.frame
                frame.origin.x = slotX
                rowView.frame = frame
            }
        }
    }

    private func revealDeleteAction(for row: Int, direction: CGFloat, initialX _: CGFloat, song _: Song) {
        guard let rowView = self.rowView(atRow: row, makeIfNecessary: false),
              self.song(atTableRow: row) != nil
        else { return }

        if self.revealedDeleteRow >= 0 {
            self.clearRevealedDeleteAction(animated: false)
        }

        let deleteButton = NSButton(title: "Remove", target: self, action: #selector(self.handleRevealedDeleteButtonClick(_:)))
        deleteButton.bezelStyle = .regularSquare
        deleteButton.isBordered = false
        deleteButton.setButtonType(.momentaryPushIn)
        deleteButton.title = ""
        deleteButton.tag = row
        deleteButton.wantsLayer = true
        deleteButton.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.9).cgColor
        deleteButton.layer?.cornerRadius = 8
        deleteButton.layer?.masksToBounds = true
        deleteButton.alphaValue = 0

        let buttonContent = NSStackView()
        buttonContent.orientation = .horizontal
        buttonContent.alignment = .centerY
        buttonContent.spacing = 6
        buttonContent.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Remove from Queue")
        iconView.contentTintColor = .white
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 12).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 12).isActive = true

        let label = NSTextField(labelWithString: "Remove")
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white

        buttonContent.addArrangedSubview(iconView)
        buttonContent.addArrangedSubview(label)
        deleteButton.addSubview(buttonContent)
        NSLayoutConstraint.activate([
            buttonContent.centerXAnchor.constraint(equalTo: deleteButton.centerXAnchor),
            buttonContent.centerYAnchor.constraint(equalTo: deleteButton.centerYAnchor),
        ])

        let revealWidth = Self.swipeRevealWidth
        let rowSlotFrame = self.rect(ofRow: row)
        let actionX = direction < 0
            ? rowSlotFrame.maxX - revealWidth
            : rowSlotFrame.minX
        deleteButton.frame = NSRect(x: actionX, y: rowSlotFrame.minY + 4, width: revealWidth, height: max(0, rowSlotFrame.height - 8))

        self.addSubview(deleteButton, positioned: .below, relativeTo: rowView)

        self.revealedDeleteRow = row
        self.revealedDeleteDirection = direction
        self.revealedDeleteInitialOriginX = rowSlotFrame.origin.x
        self.revealedDeleteBackgroundView = deleteButton

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            var frame = rowView.frame
            frame.origin.x = rowSlotFrame.origin.x + (direction < 0 ? -revealWidth : revealWidth)
            rowView.animator().frame = frame
            deleteButton.animator().alphaValue = 1
        }
    }

    @objc private func handleRevealedDeleteButtonClick(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0,
              !self.isPlayingTableRow(row),
              let song = self.song(atTableRow: row),
              let rowView = self.rowView(atRow: row, makeIfNecessary: false)
        else {
            self.clearRevealedDeleteAction(animated: true)
            return
        }

        guard let swipeSnapshot = self.makeSwipeSnapshot(for: rowView) else {
            self.clearRevealedDeleteAction(animated: true)
            return
        }

        let direction = self.revealedDeleteDirection == 0 ? -1 : self.revealedDeleteDirection
        let rowSlotFrame = self.rect(ofRow: row)
        let initialX = rowSlotFrame.origin.x
        let targetX = initialX + direction * (rowView.bounds.width + 56)
        let actionView = self.revealedDeleteBackgroundView

        var rowsToShift: [(NSView, CGFloat)] = []
        if row + 1 < self.numberOfRows,
           let nextRowView = self.rowView(atRow: row + 1, makeIfNecessary: false)
        {
            let verticalShift = rowView.frame.minY - nextRowView.frame.minY
            for belowRow in (row + 1) ..< self.numberOfRows {
                if let belowRowView = self.rowView(atRow: belowRow, makeIfNecessary: false) {
                    rowsToShift.append((belowRowView, verticalShift))
                }
            }
        }

        // Hide the real row during animation so text never overlaps with adjacent rows.
        rowView.isHidden = true
        self.isRemovingRow = true
        self.addSubview(swipeSnapshot, positioned: .above, relativeTo: rowView)

        self.swipeRemoveCooldownUntil = CFAbsoluteTimeGetCurrent() + Self.swipeRemoveCooldown

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            var frame = swipeSnapshot.frame
            frame.origin.x = targetX
            swipeSnapshot.animator().frame = frame
            actionView?.animator().alphaValue = 0
            for (belowRowView, verticalShift) in rowsToShift {
                var belowFrame = belowRowView.frame
                belowFrame.origin.y += verticalShift
                belowRowView.animator().frame = belowFrame
            }
        } completionHandler: {
            Task { @MainActor in
                var frame = rowView.frame
                frame.origin.x = initialX
                rowView.frame = frame
                rowView.isHidden = false
                self.isRemovingRow = false
                swipeSnapshot.removeFromSuperview()
                actionView?.removeFromSuperview()
                self.revealedDeleteBackgroundView = nil
                self.revealedDeleteRow = -1
                self.revealedDeleteDirection = 0
                self.revealedDeleteInitialOriginX = 0
                self.coordinator?.onRemove(song.videoId)
            }
        }
    }

    private func makeSwipeSnapshot(for rowView: NSView) -> NSImageView? {
        let bounds = rowView.bounds
        guard !bounds.isEmpty,
              let rep = rowView.bitmapImageRepForCachingDisplay(in: bounds)
        else { return nil }

        rowView.cacheDisplay(in: bounds, to: rep)

        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)

        let imageView = NSImageView(frame: rowView.frame)
        imageView.image = image
        imageView.imageScaling = .scaleAxesIndependently
        imageView.wantsLayer = true
        imageView.layer?.masksToBounds = true
        return imageView
    }

    private func clearRevealedDeleteAction(animated: Bool) {
        guard self.revealedDeleteRow >= 0,
              let rowView = self.rowView(atRow: self.revealedDeleteRow, makeIfNecessary: false)
        else {
            self.revealedDeleteBackgroundView?.removeFromSuperview()
            self.revealedDeleteBackgroundView = nil
            self.revealedDeleteRow = -1
            self.revealedDeleteDirection = 0
            self.revealedDeleteInitialOriginX = 0
            return
        }

        let rowSlotFrame = self.rect(ofRow: self.revealedDeleteRow)
        let initialX = rowSlotFrame.origin.x
        let actionView = self.revealedDeleteBackgroundView

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                var frame = rowView.frame
                frame.origin.x = initialX
                rowView.animator().frame = frame
                actionView?.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    self.resetRevealedDeleteState(actionView: actionView)
                }
            }
        } else {
            var frame = rowView.frame
            frame.origin.x = initialX
            rowView.frame = frame
            self.resetRevealedDeleteState(actionView: actionView)
        }
    }

    private func resetRevealedDeleteState(actionView: NSView?) {
        actionView?.removeFromSuperview()
        self.revealedDeleteBackgroundView = nil
        self.revealedDeleteRow = -1
        self.revealedDeleteDirection = 0
        self.revealedDeleteInitialOriginX = 0
    }
}

// MARK: - QueuePanelChrome

/// The panel's chrome: the material card the classic overlay is, or nothing at all when the queue is
/// embedded in the Now Playing sidebar.
@available(macOS 26.0, *)
private struct QueuePanelChrome: ViewModifier {
    let usesMaterial: Bool

    func body(content: Content) -> some View {
        if self.usesMaterial {
            content
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 20))
        } else {
            content
        }
    }
}

// MARK: - QueueSidePanelHeader

@available(macOS 26.0, *)
private struct QueueSidePanelHeader: View {
    @Environment(PlayerService.self) private var playerService

    var body: some View {
        HStack {
            Text("Up Next")
                .font(.headline)
                .foregroundStyle(.primary)

            Spacer()

            Text("\(self.playerService.queue.count) songs", comment: "Queue song count")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                self.playerService.toggleQueueDisplayMode()
            } label: {
                Label("Done", systemImage: "checkmark")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .buttonBorderShape(.capsule)
            .help(String(localized: "Close side panel"))
            .accessibilityLabel(String(localized: "Close side panel"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

// MARK: - QueueFooterActions

/// The queue's own footer controls: undo, redo, shuffle and clear.
///
/// Internal rather than file-private so its layout can be measured offscreen at the widths the Now
/// Playing column can be dragged to (see `QueueFooterLayoutTests`).
@available(macOS 26.0, *)
struct QueueFooterActions: View {
    @Environment(PlayerService.self) private var playerService

    /// The actions, with or without their names.
    ///
    /// The names are what the reader wants, but this row is in the Now Playing column, which can be
    /// dragged down to 300pt: with four titled controls in a row that narrow, SwiftUI keeps the labels
    /// and *wraps* them — "Undo" over two lines, "Shuffle" cut in half, the row twice as tall as its
    /// buttons. So the row states two versions of itself and `ViewThatFits` picks the first that fits:
    /// names while there is room for them, glyphs (each with a tooltip and a VoiceOver label) when there
    /// is not. A narrower row is read as one line of icons rather than four broken words.
    ///
    /// The two versions measure 257pt and 94pt, so a row that holds all four names needs about 289pt of
    /// panel width (the row's own 16pt insets included). The column's floor is 300pt, and the queue is the
    /// one page the column does not inset (its rows are their own bands — see `NowPlayingSidebarQueuePage`),
    /// so the
    /// narrowest column has the 300pt the names need and shows them; the glyph version is the row's answer
    /// to being squeezed below that, which the column itself cannot do. Nothing in between can wrap:
    /// `fixedSize` is on each button, so an over-long candidate overflows its row instead of breaking a
    /// word, and `ViewThatFits` never picks it in the first place (`QueueFooterLayoutTests` measures
    /// both versions and the switch).
    var body: some View {
        HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                self.actions(showsTitles: true)
                self.actions(showsTitles: false)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func actions(showsTitles: Bool) -> some View {
        HStack(spacing: 12) {
            self.button(
                title: String(localized: "Undo"),
                systemImage: "arrow.uturn.backward",
                showsTitle: showsTitles,
                isEnabled: self.playerService.canUndoQueue
            ) {
                self.playerService.undoQueue()
            }

            self.button(
                title: String(localized: "Redo"),
                systemImage: "arrow.uturn.forward",
                showsTitle: showsTitles,
                isEnabled: self.playerService.canRedoQueue
            ) {
                self.playerService.redoQueue()
            }

            self.button(
                title: String(localized: "Shuffle"),
                systemImage: "shuffle",
                showsTitle: showsTitles,
                isEnabled: !self.playerService.queue.isEmpty
            ) {
                self.playerService.shuffleQueue()
            }

            self.button(
                title: String(localized: "Clear"),
                systemImage: "trash",
                showsTitle: showsTitles,
                isEnabled: !self.playerService.queue.isEmpty,
                tint: .red
            ) {
                Task {
                    if self.playerService.isPlaying {
                        await self.playerService.stop()
                    }
                    self.playerService.clearQueueEntirely()
                }
            }
        }
    }

    private func button(
        title: String,
        systemImage: String,
        showsTitle: Bool,
        isEnabled: Bool,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            self.label(title: title, systemImage: systemImage, showsTitle: showsTitle)
                .foregroundStyle(tint ?? .primary)
                // No wrapping in either version, and no ambiguity about which one fits: an unwrapped
                // label is what makes the titled row's width the sum of its words, so `ViewThatFits`
                // compares real widths instead of two candidates that both "fit" by wrapping.
                .fixedSize(horizontal: true, vertical: false)
                .font(.system(size: 12))
        }
        .disabled(!isEnabled)
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    /// The glyph, and the name when there is room for it.
    ///
    /// The glyph is in both versions so the row reads as the same four controls either way. Dropping
    /// the name leaves the `Label`'s accessibility value alone — `.help` states it for the pointer — and
    /// the button's own `accessibilityLabel` states it for VoiceOver.
    @ViewBuilder
    private func label(title: String, systemImage: String, showsTitle: Bool) -> some View {
        if showsTitle {
            Label(title, systemImage: systemImage)
                .labelStyle(.titleAndIcon)
                // One line, never two. `fixedSize` is what keeps the row from being *squeezed* at all,
                // and this is the belt to its braces: even if the row were compressed by a future
                // edit, the worst a name can do is truncate rather than break mid-word.
                .lineLimit(1)
        } else {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
        }
    }
}

// MARK: - Preview

@available(macOS 26.0, *)
#Preview("Queue Side Panel") {
    let playerService = PlayerService()
    QueueSidePanelView()
        .environment(playerService)
        .frame(height: 600)
}
