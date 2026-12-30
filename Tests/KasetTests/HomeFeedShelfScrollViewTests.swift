#if DEBUG
import AppKit
import SwiftUI
import Testing

@testable import Kaset

/// Coverage for the shelf scroll views a feed's orthogonal sections recycle while the page scrolls.
@Suite(.serialized)
@MainActor
struct HomeFeedShelfScrollViewTests {
    @Test("Recycled shelf scroll views stay clear and draw no horizontal scroller after fast scrolling")
    func shelfScrollViewsConfiguredAfterScroll() throws {
        let controller = HomeFeedCollectionViewController(
            client: MockUITestYTMusicClient(),
            playerService: PlayerService(),
            likeStatusManager: SongLikeStatusManager.shared,
            libraryViewModel: nil
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let view = controller.view
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        let sections: [HomeSection] = (0 ..< 14).map { sectionIndex in
            HomeSection(
                id: "section-\(sectionIndex)",
                title: "Shelf \(sectionIndex)",
                items: (0 ..< 8).map { itemIndex in
                    .song(Song(
                        id: "song-\(sectionIndex)-\(itemIndex)",
                        title: "Song \(sectionIndex)-\(itemIndex)",
                        artists: [Artist(id: "artist-\(itemIndex)", name: "Artist \(itemIndex)")],
                        videoId: "video-\(sectionIndex)-\(itemIndex)"
                    ))
                }
            )
        }
        controller.update(
            sections: sections,
            onSelect: { _ in },
            onOpenPlaylist: { _ in },
            onOpenArtist: { _ in }
        )
        window.layoutIfNeeded()
        let settle = Date().addingTimeInterval(0.3)
        while Date() < settle {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        let collection = try #require(self.findCollectionView(in: window.contentView))
        let scrollView = try #require(collection.enclosingScrollView)
        let clip = scrollView.contentView
        let maxY = max(0, collection.frame.height - clip.bounds.height)
        #expect(maxY > 0)

        // Jump through the whole feed the way a fast scroll does: the layout recycles shelf scroll
        // views, and each recycled one must be clear and scroller-free again.
        for y in stride(from: 0.0, through: maxY, by: 450) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(clip)
            collection.layoutSubtreeIfNeeded()

            let shelfScrollViews = self.shelfScrollViews(in: collection)
            #expect(!shelfScrollViews.isEmpty, "no shelf scroll views at y=\(y)")
            for shelfScrollView in shelfScrollViews {
                #expect(!shelfScrollView.drawsBackground, "opaque shelf background at y=\(y)")
                #expect(!shelfScrollView.contentView.drawsBackground, "opaque shelf clip background at y=\(y)")
                #expect(!shelfScrollView.hasHorizontalScroller, "horizontal scroller track at y=\(y)")
            }

            for item in collection.visibleItems() {
                guard let card = item.view as? HomeCardView else { continue }
                #expect(card.layer?.contents != nil, "unpainted visible card at y=\(y)")
            }
        }
    }

    @Test("The feed fills the page under the player bar and reserves its band as a content inset")
    func feedFillsPageUnderPlayerBar() throws {
        struct PageProbe: View {
            let sections: [HomeSection]
            let client: any YTMusicClientProtocol
            let playerService: PlayerService

            var body: some View {
                HomeFeedCollectionView(
                    sections: self.sections,
                    client: self.client,
                    playerService: self.playerService,
                    likeStatusManager: SongLikeStatusManager.shared,
                    libraryViewModel: nil,
                    onSelect: { _ in },
                    onOpenPlaylist: { _ in },
                    onOpenArtist: { _ in }
                )
                // The pages' contract: the feed ignores the page's safe area so it runs under the
                // toolbar and the player bar, and reserves the bar's band as a scroll inset.
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    PlayerBar.reservedBand
                }
            }
        }
        let client = MockUITestYTMusicClient()
        let sections: [HomeSection] = (0 ..< 3).map { sectionIndex in
            HomeSection(
                id: "section-\(sectionIndex)",
                title: "Shelf \(sectionIndex)",
                items: (0 ..< 6).map { itemIndex in
                    .song(Song(
                        id: "song-\(sectionIndex)-\(itemIndex)",
                        title: "Song \(sectionIndex)-\(itemIndex)",
                        artists: [Artist(id: "artist", name: "Artist")],
                        videoId: "video-\(sectionIndex)-\(itemIndex)"
                    ))
                }
            )
        }
        let hosting = NSHostingView(
            rootView: PageProbe(sections: sections, client: client, playerService: PlayerService())
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        window.layoutIfNeeded()
        let settle = Date().addingTimeInterval(0.4)
        while Date() < settle {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        let scrollView = try #require(self.findShelfScrollView(in: hosting))
        // Full pane height: not shrunk into the band above the player bar.
        #expect(scrollView.frame.height == hosting.bounds.height)
        #expect(scrollView.frame.minY == 0)
        // The bar's band is reserved inside the scroll view so the last shelf can scroll clear of
        // the bar while the content still draws under it.
        #expect(scrollView.additionalSafeAreaInsets.bottom == PlayerBar.bandHeight)
        #expect(scrollView.contentInsets.bottom == PlayerBar.bandHeight)
    }

    @Test("A feed shorter than the page has no scroll range into empty space")
    func shortFeedDoesNotScroll() throws {
        struct PageProbe: View {
            let sections: [HomeSection]
            let client: any YTMusicClientProtocol
            let playerService: PlayerService

            var body: some View {
                HomeFeedCollectionView(
                    sections: self.sections,
                    client: self.client,
                    playerService: self.playerService,
                    likeStatusManager: SongLikeStatusManager.shared,
                    libraryViewModel: nil,
                    onSelect: { _ in },
                    onOpenPlaylist: { _ in },
                    onOpenArtist: { _ in }
                )
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    PlayerBar.reservedBand
                }
            }
        }
        let client = MockUITestYTMusicClient()
        // Two shelves: shorter than the 820 pt page, as the Radios page is.
        let sections: [HomeSection] = (0 ..< 2).map { sectionIndex in
            HomeSection(
                id: "section-\(sectionIndex)",
                title: "Shelf \(sectionIndex)",
                items: (0 ..< 6).map { itemIndex in
                    .song(Song(
                        id: "song-\(sectionIndex)-\(itemIndex)",
                        title: "Song \(sectionIndex)-\(itemIndex)",
                        artists: [Artist(id: "artist", name: "Artist")],
                        videoId: "video-\(sectionIndex)-\(itemIndex)"
                    ))
                }
            )
        }
        let hosting = NSHostingView(
            rootView: PageProbe(sections: sections, client: client, playerService: PlayerService())
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 820)
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        window.layoutIfNeeded()
        let settle = Date().addingTimeInterval(0.4)
        while Date() < settle {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        let scrollView = try #require(self.findShelfScrollView(in: hosting))
        let clip = scrollView.contentView
        let document = try #require(scrollView.documentView)
        let insets = scrollView.contentInsets
        let visibleHeight = clip.bounds.height - insets.top - insets.bottom
        // The document is only as tall as the visible feed area, so there is nothing to scroll to.
        #expect(document.frame.height == visibleHeight)
        let minOrigin = clip.bounds.origin.y
        let maxOrigin = document.frame.height + insets.bottom - clip.bounds.height
        #expect(abs(maxOrigin - minOrigin) < 0.5)
    }

    private func findShelfScrollView(in view: NSView) -> ShelfFeedScrollView? {
        if let scrollView = view as? ShelfFeedScrollView { return scrollView }
        for subview in view.subviews {
            if let found = self.findShelfScrollView(in: subview) { return found }
        }
        return nil
    }

    private func shelfScrollViews(in view: NSView) -> [NSScrollView] {
        var scrollViews: [NSScrollView] = []
        for subview in view.subviews {
            if let scrollView = subview as? NSScrollView {
                scrollViews.append(scrollView)
            }
            scrollViews.append(contentsOf: self.shelfScrollViews(in: subview))
        }
        return scrollViews
    }

    private func findCollectionView(in view: NSView?) -> ShelfFeedCollectionView? {
        guard let view else { return nil }
        if let collection = view as? ShelfFeedCollectionView { return collection }
        for subview in view.subviews {
            if let found = self.findCollectionView(in: subview) { return found }
        }
        return nil
    }
}
#endif
