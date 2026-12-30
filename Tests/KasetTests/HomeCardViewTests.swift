import AppKit
import Testing
@testable import Kaset

/// Coverage for the AppKit card Home's feed recycles.
@Suite(.serialized)
@MainActor
struct HomeCardViewTests {
    private func makeCard() -> HomeCardView {
        HomeCardView(
            frame: NSRect(x: 0, y: 0, width: HomeCardLayout.slotWidth, height: HomeCardLayout.slotHeight)
        )
    }

    @Test("A card is one layer-backed view with no subviews")
    func cardIsSingleLayerBackedView() {
        let card = self.makeCard()
        card.configure(
            item: .song(TestFixtures.makeSong()),
            rank: nil,
            hoverTrackingEnabled: true,
            onClick: {},
            menuProvider: { _ in nil }
        )
        #expect(card.wantsLayer)
        #expect(card.subviews.isEmpty)

        let item = HomeCardItem()
        _ = item.view
        #expect(item.view is HomeCardView)
        #expect((item.view as? HomeCardView)?.subviews.isEmpty == true)
    }

    @Test("Hover tracking is removed while the feed scrolls and restored after")
    func hoverTrackingIsRemovedDuringScroll() {
        let card = self.makeCard()
        card.configure(
            item: .song(TestFixtures.makeSong()),
            rank: nil,
            hoverTrackingEnabled: true,
            onClick: {},
            menuProvider: { _ in nil }
        )
        #expect(!card.trackingAreas.isEmpty)

        card.setHoverTrackingEnabled(false)
        #expect(card.trackingAreas.isEmpty)

        card.setHoverTrackingEnabled(true)
        #expect(!card.trackingAreas.isEmpty)
    }

    @Test("A hovered song card shows its glass badge with a spring animation, and scrolling removes it")
    func hoverShowsBadgeAndSpringAnimation() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 280),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let card = self.makeCard()
        card.frame = NSRect(x: 0, y: 0, width: HomeCardLayout.slotWidth, height: HomeCardLayout.slotHeight)
        window.contentView?.addSubview(card)
        card.configure(
            item: .song(TestFixtures.makeSong()),
            rank: nil,
            hoverTrackingEnabled: true,
            onClick: {},
            menuProvider: { _ in nil }
        )

        let event = try #require(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            trackingNumber: 0,
            userData: nil
        ))
        card.mouseEntered(with: event)

        // The frosted play badge is the only subview, and the hover scale is a spring animation.
        #expect(card.subviews.count == 1)
        #expect(card.layer?.animation(forKey: "homeCard.scale") is CASpringAnimation)

        // The badge's scale animation must keep its centre fixed, not shrink toward a corner.
        let badge = try #require(card.subviews.first)
        let group = try #require(
            badge.layer?.animation(forKey: "homeCard.badge") as? CAAnimationGroup
        )
        let scaleAnimation = try #require(
            group.animations?.compactMap { $0 as? CABasicAnimation }.first { $0.keyPath == "transform" }
        )
        let fromValue = try #require(scaleAnimation.fromValue as? NSValue)
        var transform = CATransform3DIdentity
        fromValue.getValue(&transform, size: MemoryLayout<CATransform3D>.size)
        let center = CGPoint(x: badge.bounds.midX, y: badge.bounds.midY)
        let mappedCenter = CGPoint(
            x: transform.m11 * center.x + transform.m21 * center.y + transform.m41,
            y: transform.m12 * center.x + transform.m22 * center.y + transform.m42
        )
        #expect(abs(mappedCenter.x - center.x) < 0.01, "badge scales from the left edge")
        #expect(abs(mappedCenter.y - center.y) < 0.01, "badge scales from the top or bottom edge")

        card.setHoverTrackingEnabled(false)
        #expect(card.subviews.isEmpty)
    }

    @Test("A configured card paints its layer contents immediately")
    func cardDrawsOnConfigure() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 280),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let card = self.makeCard()
        card.frame = NSRect(x: 0, y: 0, width: HomeCardLayout.slotWidth, height: HomeCardLayout.slotHeight)
        window.contentView?.addSubview(card)
        card.configure(
            item: .song(TestFixtures.makeSong()),
            rank: nil,
            hoverTrackingEnabled: true,
            onClick: {},
            menuProvider: { _ in nil }
        )
        #expect(card.layer?.contents != nil, "a card must already be painted when configure returns")
    }

    @Test("Reuse clears the card's item and stops hover tracking")
    func reuseClearsCard() {
        let card = self.makeCard()
        card.configure(
            item: .song(TestFixtures.makeSong()),
            rank: 1,
            hoverTrackingEnabled: true,
            onClick: {},
            menuProvider: { _ in nil }
        )
        card.prepareForReuse()
        #expect(card.item == nil)
        #expect(card.trackingAreas.isEmpty)
    }
}
