import AppKit
import Testing
@testable import Kaset

/// Tests for the view a share popover aligns to.
///
/// The popover must open at the row or card that owns the share action, not at the pointer. These
/// tests state the two pieces of that: a `ShareAnchor` resolves the bounds of a view in a window,
/// and a queue row answers with itself as its anchor.
@MainActor
struct ShareAnchorTests {
    @Test("ShareAnchor resolves a window-hosted view's bounds")
    func shareAnchorResolvesHostedViewBounds() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let view = NSView(frame: NSRect(x: 20, y: 30, width: 160, height: 70))
        window.contentView?.addSubview(view)

        let target = try #require(ShareAnchor(view: view).resolve(), "a view in a window must resolve")

        #expect(target.view === view)
        #expect(target.rect == view.bounds)
        #expect(target.rect == NSRect(x: 0, y: 0, width: 160, height: 70))
        window.orderOut(nil)
    }

    @Test("A queue cell returns itself as its share anchor")
    func queueCellIsItsOwnShareAnchor() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let cell = QueueTableCellView(frame: NSRect(x: 0, y: 0, width: 320, height: 56))
        window.contentView?.addSubview(cell)

        let target = try #require(cell.shareAnchor.resolve(), "a queue row in a window must resolve")

        #expect(target.view === cell)
        #expect(target.rect == cell.bounds)
        window.orderOut(nil)
    }
}
