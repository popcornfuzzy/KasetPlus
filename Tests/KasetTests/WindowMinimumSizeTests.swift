import AppKit
import SwiftUI
import Testing

@testable import Kaset

/// The main window's minimum size is enforced by the window itself, because the root hosting
/// controller's empty sizing options reset `NSWindow.contentMinSize` to zero on every layout pass.
@MainActor
@Suite(.enabled(if: WindowTestGate.isEnabled, WindowTestGate.requirement))
struct WindowMinimumSizeTests {
    private func settle(_ window: NSWindow, _ milliseconds: Int = 300) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(milliseconds))
        window.layoutIfNeeded()
    }

    @Test func windowKeepsItsMinimum() async throws {
        let services = KasetHarness().services
        let root = KasetRootView(services: services, windowState: AppWindowState())
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        let window = KasetMainWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let delegate = AppDelegate()
        window.titleVisibility = .hidden
        window.minimumContentSize = NSSize(width: 900, height: 600)
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1280, height: 820))
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.orderFrontRegardless()
        await self.settle(window, 500)
        defer { window.orderOut(nil) }

        let player = services.playerService
        player.setNowPlayingSidebarPage(.overview)
        await self.settle(window)
        #expect(window.minimumContentSize == NSSize(width: 1267, height: 600))

        // A proposed drag smaller than the minimum is clamped to the minimum plus the window chrome.
        let chrome = NSSize(
            width: window.frame.width - window.contentLayoutRect.width,
            height: window.frame.height - window.contentLayoutRect.height
        )
        let clamped = delegate.windowWillResize(window, to: NSSize(width: 500, height: 300))
        #expect(clamped.width == 1267 + chrome.width)
        #expect(clamped.height == 600 + chrome.height)
        #expect(delegate.windowWillResize(window, to: NSSize(width: 1400, height: 900)) == NSSize(width: 1400, height: 900))

        // A programmatic size below the minimum is grown back on the next layout pass.
        window.setContentSize(NSSize(width: 700, height: 400))
        await self.settle(window)
        #expect(window.contentLayoutRect.width >= 1267 - 0.5)
        #expect(window.contentLayoutRect.height >= 600 - 0.5)

        // Closing the Now Playing column brings the width minimum down, not the height.
        player.closeNowPlayingSidebar()
        await self.settle(window)
        #expect(window.minimumContentSize == NSSize(width: 967, height: 600))
    }
}
