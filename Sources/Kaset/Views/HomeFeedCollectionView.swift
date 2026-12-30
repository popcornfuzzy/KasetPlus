import AppKit
import Observation
import SwiftUI

// MARK: - HomeFeedCollectionView

/// Home's feed, as one AppKit collection view.
///
/// The page is a single `NSCollectionView` whose shelves scroll orthogonally the AppKit way:
/// `orthogonalScrollingBehavior = .continuous`. One scroll view owns the page, one layout owns
/// every shelf, and every card is its own recycled `HomeCardItem` — a single layer-backed
/// `HomeCardView` that draws the card in one pass. No SwiftUI view tree, no `NSHostingView`, and
/// no SwiftUI scroll view lives inside the scrolling content.
///
/// The page-edge fade is two fixed gradient layers above the content, not a mask on the document
/// view: a mask forces Core Animation to re-render the whole visible feed into an offscreen
/// surface on every scroll frame.
///
/// Cards keep their hover, play badge, rank, context menu and share anchor. Hover tracking is
/// removed from every visible card while the page or a shelf is scrolling.
@available(macOS 26.0, *)
struct HomeFeedCollectionView: NSViewControllerRepresentable {
    let sections: [HomeSection]
    let client: any YTMusicClientProtocol
    let playerService: PlayerService
    let likeStatusManager: SongLikeStatusManager
    let libraryViewModel: LibraryViewModel?
    let onSelect: (HomeSectionItem) -> Void
    let onOpenPlaylist: (Playlist) -> Void
    let onOpenArtist: (Artist) -> Void

    func makeNSViewController(context: Context) -> HomeFeedCollectionViewController {
        HomeFeedCollectionViewController(
            client: self.client,
            playerService: self.playerService,
            likeStatusManager: self.likeStatusManager,
            libraryViewModel: self.libraryViewModel
        )
    }

    func updateNSViewController(_ controller: HomeFeedCollectionViewController, context: Context) {
        controller.update(
            sections: self.sections,
            onSelect: self.onSelect,
            onOpenPlaylist: self.onOpenPlaylist,
            onOpenArtist: self.onOpenArtist
        )
    }
}

// MARK: - Identifiers

/// A shelf is two sections in the layout: its title, then its row of cards.
///
/// The title is its own section rather than a boundary supplementary item because a supplementary
/// item belongs to the shelf's *orthogonal* container — it would scroll away sideways with the cards.
/// As a section it sits in the page's vertical stack, exactly where a title belongs.
enum HomeFeedSection: Hashable {
    case header(String)
    case items(String)
}

/// What a collection-view item draws.
enum HomeFeedItem: Hashable {
    case title(id: String, text: String)
    /// One card: its slot is recycled per card, not per shelf.
    case card(id: String, item: HomeSectionItem, rank: Int?)
}

// MARK: - HomeFeedSnapshot

/// Builds the diffable snapshot Home's collection view applies.
///
/// Pure, so the identifier rules are testable without a window: every identifier is unique even when
/// the same song appears in two shelves, which a diffable snapshot requires, and a chart shelf ranks
/// its cards.
enum HomeFeedSnapshot {
    static func make(sections: [HomeSection]) -> NSDiffableDataSourceSnapshot<HomeFeedSection, HomeFeedItem> {
        var snapshot = NSDiffableDataSourceSnapshot<HomeFeedSection, HomeFeedItem>()

        for section in sections {
            let header = HomeFeedSection.header(section.id)
            let shelf = HomeFeedSection.items(section.id)
            snapshot.appendSections([header, shelf])

            snapshot.appendItems(
                [.title(id: "\(section.id)#title", text: section.title)],
                toSection: header
            )

            let cards = section.items.enumerated().map { index, item in
                HomeFeedItem.card(
                    // The section, position and item id together: one feed can show the same song in
                    // two shelves, and duplicate item identifiers are a diffable-snapshot crash.
                    id: "\(section.id)#\(index)#\(item.id)",
                    item: item,
                    rank: section.isChart ? index + 1 : nil
                )
            }
            snapshot.appendItems(cards, toSection: shelf)
        }

        return snapshot
    }
}

// MARK: - HomeCardEnvironment

/// The services a card's context menu reads.
@available(macOS 26.0, *)
@MainActor
struct HomeCardEnvironment {
    let client: any YTMusicClientProtocol
    let playerService: PlayerService
    let likeStatusManager: SongLikeStatusManager
    let libraryViewModel: LibraryViewModel?
}

// MARK: - HomeFeedScrollActivity

/// Whether a scroll is in flight in the feed: the page's own, or any shelf's.
///
/// The feed removes every visible card's tracking areas while this is true, so cards travelling
/// under a stationary pointer never enter or leave hover during a scroll. A scroll is a phase, not a
/// delay: hover is off from the moment a scroll begins until it ends, momentum included.
@available(macOS 26.0, *)
@MainActor
@Observable
final class HomeFeedScrollActivity {
    private(set) var isScrolling = false
    private var liveScrolls: Set<ObjectIdentifier> = []

    func begin(_ scrollView: NSScrollView) {
        self.liveScrolls.insert(ObjectIdentifier(scrollView))
        self.update()
    }

    func end(_ scrollView: NSScrollView) {
        self.liveScrolls.remove(ObjectIdentifier(scrollView))
        self.update()
    }

    /// Writes `isScrolling` only when it changes, so observers see a transition, not an event.
    private func update() {
        let scrolling = !self.liveScrolls.isEmpty
        if scrolling != self.isScrolling {
            self.isScrolling = scrolling
        }
    }
}

// MARK: - ShelfFeedScrollView

/// A feed's scroll view with the page-edge fade above its content and below its scrollers.
///
/// The fade is two gradient layers in an overlay subview — never a mask on the scrolling content.
/// The overlay ignores hit testing, so clicks and wheel events fall through to the collection view.
@available(macOS 26.0, *)
final class ShelfFeedScrollView: NSScrollView {
    private let fadeOverlay = ShelfFeedFadeOverlayView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // The page lets the feed fill the whole pane, under the toolbar and the player bar. The
        // player bar's band is not part of the page's safe area once that inset is ignored, so it is
        // added here: content draws under the bar while scrolling, and the last shelf can scroll
        // clear of it.
        self.additionalSafeAreaInsets = NSEdgeInsets(
            top: 0,
            left: 0,
            bottom: PlayerBar.bandHeight,
            right: 0
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ShelfFeedScrollView is not loaded from a nib")
    }

    override func layout() {
        super.layout()
        if self.fadeOverlay.superview !== self {
            self.addSubview(self.fadeOverlay, positioned: .above, relativeTo: self.contentView)
        }
        let visibleFrame = self.contentView.frame
        if !self.fadeOverlay.frame.equalTo(visibleFrame) {
            self.fadeOverlay.frame = visibleFrame
        }
        // AppKit's scrollers must stay above the fade.
        if let overlayIndex = self.subviews.firstIndex(of: self.fadeOverlay) {
            for case let scroller as NSScroller in self.subviews {
                if let scrollerIndex = self.subviews.firstIndex(of: scroller), scrollerIndex < overlayIndex {
                    self.addSubview(scroller, positioned: .above, relativeTo: self.fadeOverlay)
                }
            }
        }
    }
}

/// The page-edge fade: opaque page background at each edge dissolving to clear inside.
@available(macOS 26.0, *)
final class ShelfFeedFadeOverlayView: NSView {
    private let leadingLayer = CAGradientLayer()
    private let trailingLayer = CAGradientLayer()
    private static let fadeWidth: CGFloat = 24
    /// The old mask ramp, inverted: the overlay covers the content where the mask was clear.
    private static let leadingRamp: [(position: CGFloat, alpha: CGFloat)] = [
        (0, 1), (0.1, 0.68), (0.28, 0.34), (0.5, 0.12), (0.75, 0.03), (1, 0),
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        for layer in [self.leadingLayer, self.trailingLayer] {
            layer.startPoint = CGPoint(x: 0, y: 0.5)
            layer.endPoint = CGPoint(x: 1, y: 0.5)
            self.layer?.addSublayer(layer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ShelfFeedFadeOverlayView is not loaded from a nib")
    }

    /// The fade is decoration: the collection view underneath must keep receiving every event.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        let width = max(self.bounds.width, 1)
        let band = min(Self.fadeWidth, width / 2)
        let height = self.bounds.height

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        self.leadingLayer.frame = CGRect(x: 0, y: 0, width: band, height: height)
        self.trailingLayer.frame = CGRect(x: width - band, y: 0, width: band, height: height)
        self.updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.needsLayout = true
    }

    private func updateColors() {
        let leading = Self.leadingRamp
        let trailing = Self.leadingRamp.reversed().map { (position: 1 - $0.position, alpha: $0.alpha) }
        self.effectiveAppearance.performAsCurrentDrawingAppearance {
            let background = NSColor.windowBackgroundColor
            self.leadingLayer.colors = leading.map { background.withAlphaComponent($0.alpha).cgColor }
            self.leadingLayer.locations = leading.map { NSNumber(value: $0.position) }
            self.trailingLayer.colors = trailing.map { background.withAlphaComponent($0.alpha).cgColor }
            self.trailingLayer.locations = trailing.map { NSNumber(value: $0.position) }
        }
    }
}

// MARK: - ShelfFeedCollectionView

/// A shelf feed's collection view: keeps the scroll view's document as tall as its layout.
///
/// Shared by the shelf feeds — Home's and the podcasts page's — so the document sizing is one
/// implementation.
///
/// As a representable's document view the collection view is framed to the *visible* area and AppKit
/// never grows it: the page scrolled one screen and stopped, with the rest of the feed below an edge it
/// could not reach. A collection view's own layout knows its content size, so the height is taken from
/// it here, once per layout pass, with the clip view's height as the floor.
@available(macOS 26.0, *)
final class ShelfFeedCollectionView: NSCollectionView {
    /// The height this feed's sections need, computed from the layout constants.
    ///
    /// `collectionViewContentSize` is only correct once the layout has been prepared for the current
    /// width, and the document was being sized before that: the page then scrolled as far as the
    /// height it had been given and stopped. The arithmetic is the floor, so the document is never
    /// shorter than the sections it holds, whatever the layout reports at that moment.
    var declaredContentHeight: CGFloat = 0

    override func layout() {
        super.layout()
        self.fitDocumentToLayout()
        self.configureShelfScrollViews()
    }

    /// Grows the document to the layout's content height (AppKit never does this for a representable's
    /// document view).
    ///
    /// The floor is the visible height *inside* the scroll view's content insets, not the whole clip:
    /// a document as tall as the clip still gives the scroll view the insets' worth of travel, so a
    /// short feed (two shelves in a tall pane) scrolls into empty space and drags its content around.
    /// Sizing the document to the visible height leaves a short feed with no scroll range at all.
    func fitDocumentToLayout() {
        guard let scrollView = self.enclosingScrollView else { return }
        let clip = scrollView.contentView

        // The width the layout measures against must be the visible width first: the header sections
        // are fractional, so the content size depends on it.
        if abs(self.frame.width - clip.bounds.width) > 0.5 {
            var frame = self.frame
            frame.size.width = clip.bounds.width
            super.setFrameSize(frame.size)
            self.collectionViewLayout?.invalidateLayout()
            return
        }

        let measured = self.collectionViewLayout?.collectionViewContentSize.height ?? 0
        let insets = scrollView.contentInsets
        let visibleHeight = max(0, clip.bounds.height - insets.top - insets.bottom)
        let height = max(measured, self.declaredContentHeight, visibleHeight)
        guard abs(self.frame.height - height) > 0.5 else { return }

        var frame = self.frame
        frame.size.height = height
        super.setFrameSize(frame.size)
    }

    /// A feed with orthogonal shelves gives every shelf its own AppKit scroll view, and those are
    /// not the page's: they arrive with an opaque window-background fill — a rectangle a shade off
    /// the page behind each row — and their own horizontal scroller, which drew a track along the
    /// bottom of every shelf. The layout recycles those scroll views while the page scrolls, and a
    /// recycled one comes back with the defaults again, so every pass configures the current views
    /// rather than only the first time a row appears.
    private func configureShelfScrollViews() {
        self.configureShelfScrollViews(in: self)
    }

    private func configureShelfScrollViews(in view: NSView) {
        for subview in view.subviews {
            if let scrollView = subview as? NSScrollView {
                if scrollView.drawsBackground {
                    scrollView.drawsBackground = false
                }
                scrollView.backgroundColor = .clear
                if scrollView.contentView.drawsBackground {
                    scrollView.contentView.drawsBackground = false
                }
                // A shelf scrolls with the trackpad and the wheel; a drawn track under every row is
                // noise, and the page's own vertical scroller already says where the reader is.
                if scrollView.hasHorizontalScroller {
                    scrollView.hasHorizontalScroller = false
                }
                scrollView.autohidesScrollers = true
                scrollView.scrollerStyle = .overlay
            }
            self.configureShelfScrollViews(in: subview)
        }
    }
}

// MARK: - HomeFeedCollectionViewController

@available(macOS 26.0, *)
@MainActor
final class HomeFeedCollectionViewController: NSViewController {
    private let environment: HomeCardEnvironment
    private let menuBuilder: HomeCardMenuBuilder
    private let collectionView = ShelfFeedCollectionView()
    private var dataSource: NSCollectionViewDiffableDataSource<HomeFeedSection, HomeFeedItem>?
    /// The sections the layout must answer for, in order. The layout provider is handed an index, not
    /// an identifier, so the order the snapshot applied is kept here.
    private var sectionKinds: [HomeFeedSection] = []
    private var sections: [HomeSection] = []
    private var onSelect: ((HomeSectionItem) -> Void)?
    private var hasAppliedSnapshot = false
    /// What the cards read to remove their hover tracking while the feed scrolls.
    let scrollActivity = HomeFeedScrollActivity()

    /// Wheel scrolling is not bracketed by live-scroll notifications, so it ends on a short timer.
    private var wheelScrollView: NSScrollView?
    private var wheelScrollTimer: Timer?
    /// Artwork URLs already handed to `ImageCache` for prefetching, so scroll events request each once.
    private var prefetchedArtworkURLs: Set<String> = []

    init(
        client: any YTMusicClientProtocol,
        playerService: PlayerService,
        likeStatusManager: SongLikeStatusManager,
        libraryViewModel: LibraryViewModel?
    ) {
        let environment = HomeCardEnvironment(
            client: client,
            playerService: playerService,
            likeStatusManager: likeStatusManager,
            libraryViewModel: libraryViewModel
        )
        self.environment = environment
        self.menuBuilder = HomeCardMenuBuilder(environment: environment)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("HomeFeedCollectionViewController is not loaded from a nib")
    }

    override func loadView() {
        let scrollView = ShelfFeedScrollView()
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        self.collectionView.autoresizingMask = [.width]
        self.collectionView.backgroundColors = [.clear]
        self.collectionView.isSelectable = false
        self.collectionView.collectionViewLayout = self.makeLayout()
        self.collectionView.delegate = self
        self.collectionView.register(
            HomeFeedHeaderItem.self,
            forItemWithIdentifier: HomeFeedHeaderItem.reuseIdentifier
        )
        self.collectionView.register(
            HomeCardItem.self,
            forItemWithIdentifier: HomeCardItem.reuseIdentifier
        )

        scrollView.documentView = self.collectionView
        self.view = scrollView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.makeDataSource()
        self.observeFeedScrolling()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        self.endWheelScroll()
    }

    /// Tells the cards when the feed — the page or a shelf — is scrolling.
    ///
    /// `willStartLiveScroll`/`didEndLiveScroll` bracket a trackpad gesture and its momentum; the
    /// notifications come from the page's scroll view (this controller's ancestor) and from every
    /// shelf's scroll view (a descendant of the collection view). A legacy mouse wheel is not
    /// bracketed by that pair, so `didLiveScroll` starts a short timer that ends the scroll once
    /// the wheel stops.
    private func observeFeedScrolling() {
        let center = NotificationCenter.default
        // Selector observers are unregistered by NotificationCenter when this controller goes away.
        center.addObserver(
            self,
            selector: #selector(self.feedScrollPhaseChanged(_:)),
            name: NSScrollView.willStartLiveScrollNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(self.feedScrollPhaseChanged(_:)),
            name: NSScrollView.didEndLiveScrollNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(self.feedScrollPhaseChanged(_:)),
            name: NSScrollView.didLiveScrollNotification,
            object: nil
        )
    }

    @objc private func feedScrollPhaseChanged(_ notification: Notification) {
        guard let scrollView = notification.object as? NSScrollView, self.owns(scrollView) else { return }

        switch notification.name {
        case NSScrollView.willStartLiveScrollNotification:
            if self.wheelScrollView === scrollView {
                self.wheelScrollTimer?.invalidate()
                self.wheelScrollTimer = nil
                self.wheelScrollView = nil
            }
            self.scrollActivity.begin(scrollView)
            self.updateHoverTracking()
            self.prefetchShelvesNearVisible()

        case NSScrollView.didEndLiveScrollNotification:
            if self.wheelScrollView === scrollView {
                self.endWheelScroll()
                return
            }
            self.scrollActivity.end(scrollView)
            self.updateHoverTracking()

        case NSScrollView.didLiveScrollNotification:
            self.handleDidLiveScroll(scrollView)
            self.prefetchShelvesNearVisible()

        default:
            break
        }
    }

    /// A wheel scroll is a sequence of `didLiveScroll` notifications with no end notification.
    private func handleDidLiveScroll(_ scrollView: NSScrollView) {
        if self.wheelScrollView === scrollView {
            self.scheduleWheelScrollEnd()
            return
        }
        // A live scroll already owns the state; its own end notification will clear it.
        guard self.wheelScrollView == nil, !self.scrollActivity.isScrolling else { return }
        self.wheelScrollView = scrollView
        self.scrollActivity.begin(scrollView)
        self.updateHoverTracking()
        self.scheduleWheelScrollEnd()
    }

    private func scheduleWheelScrollEnd() {
        self.wheelScrollTimer?.invalidate()
        self.wheelScrollTimer = Timer.scheduledTimer(
            timeInterval: 0.2,
            target: self,
            selector: #selector(self.wheelScrollTimerFired(_:)),
            userInfo: nil,
            repeats: false
        )
    }

    @objc private func wheelScrollTimerFired(_ timer: Timer) {
        self.endWheelScroll()
    }

    private func endWheelScroll() {
        self.wheelScrollTimer?.invalidate()
        self.wheelScrollTimer = nil
        guard let scrollView = self.wheelScrollView else { return }
        self.wheelScrollView = nil
        self.scrollActivity.end(scrollView)
        self.updateHoverTracking()
    }

    /// Removes or restores hover tracking on every visible card.
    private func updateHoverTracking() {
        let enabled = !self.scrollActivity.isScrolling
        for case let item as HomeCardItem in self.collectionView.visibleItems() {
            item.setHoverTrackingEnabled(enabled)
        }
    }

    /// Whether a scroll view is part of this feed: the page's own scroll view, or one of its shelves.
    private func owns(_ scrollView: NSScrollView) -> Bool {
        scrollView === self.collectionView.enclosingScrollView
            || scrollView.isDescendant(of: self.collectionView)
    }

    /// Applies `sections`. Called on every page render, so it does nothing unless the feed changed.
    func update(
        sections: [HomeSection],
        onSelect: @escaping (HomeSectionItem) -> Void,
        onOpenPlaylist: @escaping (Playlist) -> Void,
        onOpenArtist: @escaping (Artist) -> Void
    ) {
        // The first update can arrive before the view is loaded; the snapshot needs the data source,
        // which `viewDidLoad` builds.
        self.loadViewIfNeeded()

        self.onSelect = onSelect
        self.menuBuilder.onOpenPlaylist = onOpenPlaylist
        self.menuBuilder.onOpenArtist = onOpenArtist
        guard sections != self.sections else { return }
        self.sections = sections

        let snapshot = HomeFeedSnapshot.make(sections: sections)
        self.sectionKinds = snapshot.sectionIdentifiers
        self.collectionView.declaredContentHeight = Self.contentHeight(for: sections)
        self.dataSource?.apply(snapshot, animatingDifferences: self.hasAppliedSnapshot)
        self.hasAppliedSnapshot = true
        // The order can change without the collection view asking for a layout, and the provider
        // answers header-vs-shelf from that order.
        self.collectionView.collectionViewLayout?.invalidateLayout()
        self.collectionView.fitDocumentToLayout()
        self.collectionView.needsLayout = true
        self.prefetchInitialArtwork(for: sections)

        DiagnosticsLogger.ui.debug(
            "Home feed: \(sections.count) sections, declared content height \(Self.contentHeight(for: sections), privacy: .public), measured \(self.collectionView.collectionViewLayout?.collectionViewContentSize.height ?? 0, privacy: .public), document \(self.collectionView.frame.height, privacy: .public)"
        )
    }

    /// What the sections need vertically: a title row (30 pt + 16 above + 10 below) and a card slot,
    /// per shelf. Mirrors the layout constants in `section(at:)` and `shelfSection(itemCount:)`.
    private static func contentHeight(for sections: [HomeSection]) -> CGFloat {
        sections.reduce(0) { height, _ in
            height + 56 + HomeCardLayout.slotHeight
        }
    }

    private func makeDataSource() {
        self.dataSource = NSCollectionViewDiffableDataSource<HomeFeedSection, HomeFeedItem>(
            collectionView: self.collectionView
        ) { [weak self] collectionView, indexPath, item in
            guard let self else { return nil }

            switch item {
            case let .title(_, text):
                guard let header = collectionView.makeItem(
                    withIdentifier: HomeFeedHeaderItem.reuseIdentifier,
                    for: indexPath
                ) as? HomeFeedHeaderItem else { return nil }
                header.configure(text: text)
                return header

            case let .card(_, content, rank):
                guard let card = collectionView.makeItem(
                    withIdentifier: HomeCardItem.reuseIdentifier,
                    for: indexPath
                ) as? HomeCardItem else { return nil }
                card.configure(
                    item: content,
                    rank: rank,
                    hoverTrackingEnabled: !self.scrollActivity.isScrolling,
                    onSelect: { [weak self] selected in
                        self?.onSelect?(selected)
                    },
                    menuProvider: { [weak self] cardView in
                        self?.makeMenu(for: cardView)
                    }
                )
                return card
            }
        }
    }

    private func makeMenu(for cardView: HomeCardView) -> NSMenu? {
        self.menuBuilder.makeMenu(for: cardView)
    }

    // MARK: - Layout

    private func makeLayout() -> NSCollectionViewCompositionalLayout {
        let configuration = NSCollectionViewCompositionalLayoutConfiguration()
        configuration.scrollDirection = .vertical
        // Zero: each title's own insets are the only space between shelves, so the gap above a
        // title is one number rather than two stacked ones.
        configuration.interSectionSpacing = 0

        return NSCollectionViewCompositionalLayout(sectionProvider: { [weak self] index, _ in
            guard let self else { return Self.emptyShelfSection() }
            return self.section(at: index)
        }, configuration: configuration)
    }

    private func section(at index: Int) -> NSCollectionLayoutSection {
        guard index < self.sectionKinds.count else { return Self.emptyShelfSection() }

        switch self.sectionKinds[index] {
        case .header:
            let size = NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1),
                heightDimension: .absolute(30)
            )
            let item = NSCollectionLayoutItem(layoutSize: size)
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            // The page's own top padding lives on the first title, since the collection view
            // insets its sections rather than its content.
            section.contentInsets = NSDirectionalEdgeInsets(top: 16, leading: 24, bottom: 10, trailing: 24)
            return section

        case let .items(id):
            guard let shelf = self.sections.first(where: { $0.id == id }), !shelf.items.isEmpty else {
                return Self.emptyShelfSection()
            }
            return Self.shelfSection(itemCount: shelf.items.count)
        }
    }

    /// A shelf: its card slots laid out continuously along the horizontal axis, scrolling natively.
    ///
    /// The group is sized to exactly the slots it holds. The section insets are the page's 24 pt
    /// inset minus the slot's own 10 pt bleed, so the first and last card sit on the page inset
    /// while their hover scale and shadow still have room inside their slots.
    private static func shelfSection(itemCount: Int) -> NSCollectionLayoutSection {
        let slotWidth = HomeCardLayout.slotWidth
        let slotHeight = HomeCardLayout.slotHeight
        let groupSize = NSCollectionLayoutSize(
            widthDimension: .absolute(slotWidth * CGFloat(itemCount)),
            heightDimension: .absolute(slotHeight)
        )
        let group = NSCollectionLayoutGroup.custom(layoutSize: groupSize) { _ in
            (0..<itemCount).map { index in
                NSCollectionLayoutGroupCustomItem(
                    frame: CGRect(x: CGFloat(index) * slotWidth, y: 0, width: slotWidth, height: slotHeight)
                )
            }
        }

        let section = NSCollectionLayoutSection(group: group)
        section.orthogonalScrollingBehavior = .continuous
        let side = HomeCardLayout.contentInset - HomeCardLayout.bleed
        section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: side, bottom: 0, trailing: side)
        return section
    }

    /// A section with nothing in it: a shelf whose cards all went away still needs a layout answer.
    private static func emptyShelfSection() -> NSCollectionLayoutSection {
        let size = NSCollectionLayoutSize(
            widthDimension: .absolute(1),
            heightDimension: .absolute(1)
        )
        let item = NSCollectionLayoutItem(layoutSize: size)
        let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitems: [item])
        return NSCollectionLayoutSection(group: group)
    }

    // MARK: - Prefetching

    /// Warms the first two shelves so the opening view does not decode on its first frames.
    private func prefetchInitialArtwork(for sections: [HomeSection]) {
        let urls = sections.prefix(2)
            .flatMap(\.items)
            .compactMap { $0.thumbnailURL?.highQualityThumbnailCandidates.first }
        self.prefetch(urls: urls)
    }

    /// Prefetches the shelves on screen and the shelf just below them.
    ///
    /// AppKit has no collection-view prefetch protocol, so the feed asks for the artwork its visible
    /// items need and for the next shelf whenever the page or a shelf scrolls. The URLs of the next
    /// shelf down are requested before that shelf enters the window, so its cards paint from memory
    /// instead of decoding on the scroll path.
    private func prefetchShelvesNearVisible() {
        let visible = self.collectionView.indexPathsForVisibleItems()
        guard !visible.isEmpty else { return }

        var shelfIDs: Set<String> = []
        for indexPath in visible {
            // The visible shelf's section plus the two sections after it (its next title and row).
            for offset in 0 ... 2 {
                let sectionIndex = indexPath.section + offset
                guard sectionIndex < self.sectionKinds.count else { continue }
                switch self.sectionKinds[sectionIndex] {
                case let .header(id), let .items(id):
                    shelfIDs.insert(id)
                }
            }
        }

        let urls = self.sections
            .filter { shelfIDs.contains($0.id) }
            .flatMap(\.items)
            .compactMap { $0.thumbnailURL?.highQualityThumbnailCandidates.first }
        self.prefetch(urls: urls)
    }

    private func prefetch(urls rawURLs: [URL]) {
        let urls = rawURLs.filter { self.prefetchedArtworkURLs.insert($0.absoluteString).inserted }
        guard !urls.isEmpty else { return }
        Task(priority: .utility) {
            await ImageCache.shared.prefetch(
                urls: urls,
                targetSize: HomeCardLayout.artworkSize,
                maxConcurrent: 4
            )
        }
    }
}

// MARK: - NSCollectionViewDelegate

@available(macOS 26.0, *)
extension HomeFeedCollectionViewController: NSCollectionViewDelegate {
    /// Paints a card as it enters the window, so a fast scroll never composites an empty slot while
    /// the card's first draw waits for a later display pass.
    func collectionView(
        _ collectionView: NSCollectionView,
        willDisplay item: NSCollectionViewItem,
        forRepresentedObjectAt indexPath: IndexPath
    ) {
        (item as? HomeCardItem)?.displayImmediately()
    }
}

// MARK: - HomeCardLayout

/// The slot the feed gives each card: the card itself, and the room around it for the hover scale
/// and shadow.
@available(macOS 26.0, *)
enum HomeCardLayout {
    static let cardWidth: CGFloat = 160
    static let cardHeight: CGFloat = 224
    static let artworkSide: CGFloat = 160
    /// Size artwork is decoded at. `ImageCache` doubles it for Retina, so this asks for a 320 px
    /// bitmap for a 160 pt slot.
    static let artworkSize = CGSize(width: 160, height: 160)
    static let bleed: CGFloat = 10
    static var slotWidth: CGFloat { self.cardWidth + (2 * self.bleed) }
    static var slotHeight: CGFloat { self.cardHeight + (2 * self.bleed) }
    static let contentInset: CGFloat = 24
    static let cornerRadius: CGFloat = 8
    static let titleSpacing: CGFloat = 8
    static let titleSubtitleSpacing: CGFloat = 4
}

// MARK: - HomeFeedHeaderItem

/// A shelf's title, drawn by AppKit: a label has no reason to be a hosted SwiftUI tree.
@available(macOS 26.0, *)
@MainActor
final class HomeFeedHeaderItem: NSCollectionViewItem {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("HomeFeedHeaderItem")

    private let titleField = NSTextField(labelWithString: "")

    override func loadView() {
        let container = NSView()
        self.titleField.translatesAutoresizingMaskIntoConstraints = false
        self.titleField.font = .systemFont(ofSize: 22, weight: .semibold)
        self.titleField.textColor = .labelColor
        self.titleField.lineBreakMode = .byTruncatingTail
        container.addSubview(self.titleField)
        NSLayoutConstraint.activate([
            self.titleField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            self.titleField.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor),
            self.titleField.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        self.view = container
    }

    func configure(text: String) {
        self.titleField.stringValue = text
    }
}
