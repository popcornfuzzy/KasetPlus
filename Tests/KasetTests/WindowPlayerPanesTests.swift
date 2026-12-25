import AppKit
import SwiftUI
import Testing

@testable import Kaset

/// The fullscreen player is a view in the app window's **theme frame**: above the panes and the player bar,
/// below the titlebar (ADR-0072).
///
/// That arrangement is the whole point. The titlebar keeps its size and its three window buttons, and the
/// toolbar's **view** is hidden while the player is up so the row draws nothing over it — the toolbar
/// itself is not hidden, because that moves the buttons. Nothing else in the window is hidden, disabled or
/// re-laid out to make room. These tests state all of it, because every other arrangement tried (a window
/// of the player's own, a hidden toolbar, a hidden page) broke one of them.
@MainActor
@Suite(.enabled(if: WindowTestGate.isEnabled, WindowTestGate.requirement))
struct WindowPlayerPanesTests {
    private struct Harness {
        let controller: WindowShellController
        let window: NSWindow
        let toolbar: WindowToolbarItems
        let layout: WindowShellLayout
        let sidebar: AnyView
        let content: AnyView
        let inspector: AnyView
    }

    private func host(width: CGFloat = 1280) -> Harness {
        let layout = WindowShellLayout(
            minSidebarWidth: 200,
            maxSidebarWidth: 300,
            minContentWidth: 765,
            contentSqueezeWidth: 500,
            minWindowWidth: 900,
            minInspectorWidth: 300,
            maxInspectorWidth: 560,
            autosaveName: "KasetTests.WindowPlayerPanes"
        )
        let toolbar = WindowToolbarItems(
            tracksColumn: true,
            showsAI: false,
            showsNowPlayingToggle: true,
            canGoBack: false,
            pageTitle: "Test",
            pageControls: nil,
            sidebarHeader: nil,
            onBack: {},
            onAI: {}
        )
        let sidebar = AnyView(ShellPane { size, _ in Color.red.frame(width: size.width, height: size.height) })
        let content = AnyView(ShellPane { size, _ in Color.green.frame(width: size.width, height: size.height) })
        let inspector = AnyView(ShellPane { size, _ in Color.blue.frame(width: size.width, height: size.height) })
        let shell = WindowShell(
            sidebar: sidebar,
            content: content,
            inspector: inspector,
            layout: layout,
            showsInspector: true,
            seedInspectorWidth: 380,
            onInspectorCollapsedChange: { _ in },
            toolbar: toolbar,
            windowTitle: "Test"
        )
        let hosting = NSHostingController(rootView: AnyView(shell.frame(minHeight: 600)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 820),
            styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0
        // A bar the window owns, like the app's: the player must not touch it, so there has to be one to
        // read before and after. This window has no app root to install the shell's own items.
        window.toolbar = NSToolbar(identifier: "KasetTests.WindowPlayerPanes")
        window.toolbar?.isVisible = true
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.contentViewController = hosting
        window.orderBack(nil)
        window.layoutIfNeeded()
        Self.pump(0.4)

        guard let controller = Self.splitController(inView: hosting.view) else {
            Issue.record("the shell did not install a split view controller")
            return Harness(
                controller: WindowShellController(),
                window: window,
                toolbar: toolbar,
                layout: layout,
                sidebar: sidebar,
                content: content,
                inspector: inspector
            )
        }
        return Harness(
            controller: controller,
            window: window,
            toolbar: toolbar,
            layout: layout,
            sidebar: sidebar,
            content: content,
            inspector: inspector
        )
    }

    @Test("The player is one view in the window's theme frame, below the titlebar and over the panes")
    func thePlayerLivesInTheThemeFrame() throws {
        let harness = self.host()
        defer { harness.window.orderOut(nil) }
        let themeFrame = try #require(harness.window.contentView?.superview, "the window has no theme frame")
        // One pass with the player down first: a window that grows or re-lays out for the first state would
        // be measured against the wrong frame.
        self.apply(presented: false, to: harness)
        self.apply(presented: true, to: harness)

        let host = try #require(
            Self.playerHost(in: themeFrame),
            "the player is not in the window's theme frame"
        )
        #expect(host.frame == themeFrame.bounds, "the player does not cover the window")
        #expect(
            host.frame.width > 1000, "the player was laid out at \(host.frame) in a \(themeFrame.bounds) window"
        )
        if let titlebar = Self.titlebar(in: themeFrame),
           let hostIndex = themeFrame.subviews.firstIndex(of: host),
           let titlebarIndex = themeFrame.subviews.firstIndex(of: titlebar)
        {
            #expect(hostIndex < titlebarIndex, "the player is above the titlebar, so it covers the window buttons")
        }
        #expect(
            (harness.window.childWindows ?? []).isEmpty,
            "the player has a window of its own: \(harness.window.childWindows ?? [])"
        )
    }

    @Test("The app's toolbar, its items and the window buttons do not move when the player opens")
    func theChromeStaysWhereItIs() throws {
        let harness = self.host()
        defer { harness.window.orderOut(nil) }
        let themeFrame = try #require(harness.window.contentView?.superview, "the window has no theme frame")
        self.apply(presented: false, to: harness)
        Self.pump(0.2)

        let titlebar = Self.titlebar(in: themeFrame)
        let titlebarFrame = titlebar?.convert(titlebar?.bounds ?? .zero, to: nil)
        let buttons = (titlebar.map(Self.buttons) ?? []).map { $0.convert($0.bounds, to: nil) }
        let panes = harness.controller.splitViewItems.map(\.viewController.view)
        let paneFrames = panes.map(\.frame)
        let windowFrame = harness.window.frame
        let toolbarVisible = harness.window.toolbar?.isVisible ?? false
        let toolbarItems = harness.window.toolbar?.itemIdentifiers ?? []
        let toolbarView = try #require(Self.toolbarView(in: themeFrame), "the window has no toolbar view")
        #expect(!toolbarView.isHidden, "the toolbar's view was hidden before the player opened")

        self.apply(presented: true, to: harness)

        #expect(toolbarView.isHidden, "the toolbar's view still draws over the player")
        #expect((harness.window.toolbar?.isVisible ?? false) == toolbarVisible, "the app's toolbar was hidden")
        #expect(toolbarVisible, "the window had no toolbar to keep")
        #expect(harness.window.toolbar?.itemIdentifiers == toolbarItems, "the toolbar's items were changed")
        let movedTitlebar = titlebar.map { $0.convert($0.bounds, to: nil) }
        #expect(movedTitlebar == titlebarFrame, "the titlebar row moved: \(String(describing: movedTitlebar))")
        #expect((titlebar.map(Self.buttons) ?? []).map { $0.convert($0.bounds, to: nil) } == buttons,
                "the three window buttons moved")
        #expect(panes.map(\.frame) == paneFrames, "a pane moved under the player")
        #expect(harness.window.frame == windowFrame, "the window itself moved or resized")

        self.apply(presented: false, to: harness)
        #expect(!toolbarView.isHidden, "the toolbar's view was not put back when the player closed")
    }

    @Test("The page is not hidden, disabled or taken out of the accessibility tree")
    func thePageIsLeftAlone() throws {
        let harness = self.host()
        defer { harness.window.orderOut(nil) }
        self.apply(presented: false, to: harness)
        Self.pump(0.2)
        let panes = harness.controller.splitViewItems.map(\.viewController.view)
        self.apply(presented: true, to: harness)

        #expect(panes.allSatisfy { !$0.isHidden }, "a pane is hidden under the player")
        #expect(panes.allSatisfy { $0.alphaValue == 1 }, "a pane is drawn away under the player")
        let content = try #require(harness.window.contentView, "the window has no content view")
        #expect(content.alphaValue == 1, "the window's content is drawn away under the player")
    }

    @Test("The bar comes off the podcast player too")
    func theBarComesOffThePodcastPlayer() throws {
        let harness = self.host()
        defer { harness.window.orderOut(nil) }
        let themeFrame = try #require(harness.window.contentView?.superview, "the window has no theme frame")
        self.apply(presented: false, to: harness)
        let toolbarView = try #require(Self.toolbarView(in: themeFrame), "the window has no toolbar view")
        #expect(!toolbarView.isHidden, "the toolbar's view was hidden before the podcast player opened")

        // The podcast player is drawn in the page tree, so the window's bar is the app's to take away.
        self.apply(presented: false, podcastPresented: true, to: harness)
        #expect(toolbarView.isHidden, "the toolbar's view still draws over the podcast player")

        self.apply(presented: false, podcastPresented: false, to: harness)
        #expect(!toolbarView.isHidden, "the toolbar's view was not put back when the podcast player closed")
    }

    @Test("The window stays closed while the player is up")
    func theWindowStaysClosedWhileThePlayerIsUp() throws {
        let harness = self.host()
        defer { harness.window.orderOut(nil) }
        let themeFrame = try #require(harness.window.contentView?.superview, "the window has no theme frame")
        self.apply(presented: true, to: harness)
        let host = try #require(Self.playerHost(in: themeFrame), "the player is not in the window's theme frame")

        // The red button: `AppDelegate.windowShouldClose` orders the window out and answers `false`.
        harness.window.orderOut(nil)
        harness.window.layoutIfNeeded()
        Self.pump(0.5)

        // Taking the player out with the window tore the presentation down and put it back on the hidden
        // window's next layout, and the appear that followed claimed the window — which ordered the window
        // the reader had just closed back in (ADR-0073).
        #expect(host.superview === themeFrame, "the player was taken out of the window when it was closed")
        Self.pump(0.5)
        #expect(!harness.window.isVisible, "the window came back after the reader closed it")
    }

    /// The player covers the page's drag band, so it brings its own strip for the window's top band. The
    /// strip sits above the player and below the titlebar, takes the band's presses, and leaves when the
    /// player closes (ADR-0078).
    @Test("The presented player has its own drag strip over the top band")
    func thePlayerHasATitlebarDragStrip() throws {
        let harness = self.host()
        defer { harness.window.orderOut(nil) }
        let themeFrame = try #require(harness.window.contentView?.superview, "the window has no theme frame")
        self.apply(presented: false, to: harness)
        let host = try #require(Self.playerHost(in: themeFrame), "the player is not in the window's theme frame")
        self.apply(presented: true, to: harness)

        let strip = try #require(
            themeFrame.subviews.compactMap { $0 as? PlayerTitlebarDragStripView }.first,
            "the player has no titlebar drag strip"
        )
        let bandHeight = WindowBarBackdropView.height
        #expect(strip.frame == NSRect(
            x: 0,
            y: themeFrame.bounds.height - bandHeight,
            width: themeFrame.bounds.width,
            height: bandHeight
        ))
        let stripIndex = try #require(themeFrame.subviews.firstIndex(of: strip))
        let hostIndex = try #require(themeFrame.subviews.firstIndex(of: host))
        #expect(stripIndex > hostIndex, "the strip is below the player, so its presses land on the player")
        if let titlebar = Self.titlebar(in: themeFrame),
           let titlebarIndex = themeFrame.subviews.firstIndex(of: titlebar)
        {
            #expect(stripIndex < titlebarIndex, "the strip is above the titlebar, so it covers the window buttons")
        }
        let bandPoint = NSPoint(x: themeFrame.bounds.midX, y: themeFrame.bounds.maxY - bandHeight / 2)
        let hit = themeFrame.hitTest(bandPoint)
        #expect(hit === strip, "the band's press lands on \(String(describing: hit)) instead of the drag strip")

        self.apply(presented: false, to: harness)
        #expect(strip.superview == nil, "the drag strip stayed after the player closed")
    }

    @Test("The host takes clicks only while the player is presented, and is kept between opens")
    func theHostOnlyTakesClicksWhilePresented() throws {
        let harness = self.host()
        defer { harness.window.orderOut(nil) }
        let themeFrame = try #require(harness.window.contentView?.superview, "the window has no theme frame")
        self.apply(presented: false, to: harness)
        let host = try #require(Self.playerHost(in: themeFrame), "the player is not in the window's theme frame")
        #expect(host.hitTest(NSPoint(x: 10, y: 10)) == nil, "the player takes clicks while it is down")

        self.apply(presented: true, to: harness)
        let presented = try #require(
            Self.playerHost(in: themeFrame),
            "the player left the window when it was presented"
        )
        #expect(presented === host, "the player's view was rebuilt for the presentation")
        #expect(presented.hitTest(NSPoint(x: 10, y: 10)) != nil, "the presented player takes no clicks")

        self.apply(presented: false, to: harness)
        let dismissed = try #require(Self.playerHost(in: themeFrame), "the player was removed from the window")
        #expect(dismissed === host, "the player's view was rebuilt for the dismissal")
        #expect(dismissed.hitTest(NSPoint(x: 10, y: 10)) == nil, "the player still takes clicks after it closed")
    }

    /// The shell is handed the flag the way `MainWindow` hands it over.
    private func apply(presented: Bool, podcastPresented: Bool = false, to harness: Harness) {
        harness.controller.apply(
            sidebar: harness.sidebar,
            content: harness.content,
            inspector: harness.inspector,
            layout: harness.layout,
            state: WindowShellState(showsInspector: true, seedInspectorWidth: 380, playerPresented: presented),
            playerOverlay: AnyView(Color.orange),
            podcastPlayerPresented: podcastPresented,
            toolbar: harness.toolbar,
            windowTitle: "Test",
            onInspectorCollapsedChange: { _ in }
        )
        harness.window.layoutIfNeeded()
        Self.pump(0.2)
    }

    private static func playerHost(in root: NSView) -> PlayerOverlayHost? {
        var pending = [root]
        while let view = pending.popLast() {
            if let host = view as? PlayerOverlayHost { return host }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// The toolbar's own view: the row the shell hides while the player is up.
    private static func toolbarView(in root: NSView) -> NSView? {
        var pending = [root]
        while let view = pending.popLast() {
            if String(describing: type(of: view)).contains("ToolbarView") { return view }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// The titlebar's own container: the view the three window buttons and the toolbar belong to.
    private static func titlebar(in root: NSView) -> NSView? {
        var pending = [root]
        while let view = pending.popLast() {
            if String(describing: type(of: view)).contains("Titlebar") { return view }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }

    private static func buttons(in titlebar: NSView) -> [NSView] {
        var found: [NSView] = []
        var pending = titlebar.subviews
        while let view = pending.popLast() {
            if view is NSButton {
                found.append(view)
                continue
            }
            pending.append(contentsOf: view.subviews)
        }
        return found.sorted { $0.frame.minX < $1.frame.minX }
    }

    private static func splitController(inView view: NSView) -> WindowShellController? {
        var stack = [view]
        while let candidate = stack.popLast() {
            if candidate is NSSplitView {
                var responder: NSResponder? = candidate
                while let current = responder {
                    if let shell = current as? WindowShellController { return shell }
                    responder = current.nextResponder
                }
            }
            stack.append(contentsOf: candidate.subviews)
        }
        return nil
    }

    private static func pump(_ seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
    }
}
