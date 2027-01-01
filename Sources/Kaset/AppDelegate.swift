import AppKit
import SwiftUI
import UserNotifications

// MARK: - KasetMainWindow

/// The app's main window.
///
/// The minimum content size is stored here rather than left to `NSWindow.contentMinSize`. The root
/// hosting controller opts out of content sizing (`sizingOptions = []`, ADR-0049), and AppKit writes
/// that view's zero minimum back over `contentMinSize` on every layout pass — so the property the app
/// used to rely on was always zero and the window could be dragged smaller than its content. The shell
/// states the minimum in `minimumContentSize`, and the window delegate enforces it during a resize
/// (ADR-0086).
@MainActor
final class KasetMainWindow: NSWindow {
    /// Smallest content size (the `contentLayoutRect`, excluding the titlebar) the window may have.
    var minimumContentSize = NSSize(width: 900, height: 600)

    /// Clamps a proposed frame size to the minimum content size plus the window's chrome.
    ///
    /// The minimum is narrowed to the visible screen, so a display smaller than the app's stated
    /// minimum can still hold the window. The origin is not changed: AppKit carries it through the
    /// resize, and the shell's growth corrects a window that sits off the screen.
    func constrainedFrameSize(_ frameSize: NSSize) -> NSSize {
        var minimumFrame = self.minimumContentSize
        let content = self.contentLayoutRect.size
        if self.frame.width > 0, self.frame.height > 0, content.width > 0, content.height > 0 {
            minimumFrame.width += self.frame.width - content.width
            minimumFrame.height += self.frame.height - content.height
        }
        if let visible = (self.screen ?? NSScreen.main)?.visibleFrame.size {
            minimumFrame.width = min(minimumFrame.width, visible.width)
            minimumFrame.height = min(minimumFrame.height, visible.height)
        }
        return NSSize(
            width: max(frameSize.width, minimumFrame.width),
            height: max(frameSize.height, minimumFrame.height)
        )
    }
}

// MARK: - AppDelegate

/// App delegate to control application lifecycle behavior.
/// Keeps the app running when windows are closed so audio playback continues.
///
/// It also owns the app's main window (see `installMainWindow()`): the window is AppKit's so that the
/// window toolbar's item list can be the app's, which it cannot be while SwiftUI owns the window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Reference to the PlayerService for dock menu actions.
    /// Set by KasetApp after initialization.
    weak var playerService: PlayerService?

    /// What the app's main window hosts: `MainWindow` with its whole environment, built by `KasetApp`.
    ///
    /// The window is AppKit's, so the view that used to be the `Window` scene's content is handed here
    /// instead of being declared in a scene.
    var rootView: AnyView?

    /// The `AuthService` the URL handler needs. `KasetApp` is the owner; this is a back reference only.
    weak var authService: AuthService?

    /// Reference to the main window for reliable reopen behavior.
    /// Using strong reference to prevent deallocation when window is hidden.
    private var mainWindow: NSWindow?

    /// The monitor that gives the play/pause key to Kaset rather than to the player page (see
    /// `PlaybackKeyRouting`).
    private var playbackKeyMonitor: Any?



    func applicationDidFinishLaunching(_: Notification) {
        // Xcode's Canvas runs the real app executable in a preview host. It draws its own view, so
        // build no window, start no WebView and install no monitors there; the startup work would
        // also hold the main thread past the preview agent's connection timeout.
        guard !PreviewEnvironment.isActive else { return }

        // Set up notification center delegate to show notifications in foreground
        UNUserNotificationCenter.current().delegate = self

        // Apply the reader's appearance choice before the window is built.
        NSApp.appearance = SettingsManager.shared.appearance.nsAppearance

        // The main window is the app's, so it is created here rather than by a SwiftUI scene.
        self.installMainWindow()
        self.installPlaybackKeyMonitor()

        // In UI test mode, activate the app to bring window to foreground
        if UITestConfig.isUITestMode {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }

        // Set up window delegate to intercept close and hide instead
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            self.setupWindowDelegate()
        }

        // Register for system sleep/wake notifications
        self.registerForSleepWakeNotifications()

        // Focus and click tracing. A control that does nothing and a sidebar that looks inactive have
        // one shared set of causes — whether the window is actually key, and whether the click reaches
        // the app at all — and neither is visible from a view's own state.
        #if DEBUG
        self.installUITrace()
        #endif

        // Measures a main thread that stops answering, from a thread that is still running — the one
        // thing the app cannot log about itself. See `MainThreadStallReporter`.
        MainThreadStallReporter.shared.start()

        // The saved session is restored as the service graph is built (`KasetApp.init`), before the root
        // view that reads it exists: this callback runs after the window has already been created from
        // the restored track. Quitting writes the session back (`applicationWillTerminate`).
    }

    // MARK: - Playback key

    /// Gives `Space` to Kaset's transport, ahead of the page in the player WebView.
    ///
    /// The shared player WebView is a view in this window, and AppKit makes it the first responder when
    /// the window appears. `Space` is one of YouTube Music's own shortcuts, so the page answered the key
    /// first: its own player started or stopped music while the app — which never heard the press — kept
    /// saying paused, over a song the bar could not name. A local monitor runs ahead of the responder
    /// chain, so the key reaches the transport that owns the state, whichever page or control holds focus.
    /// Text fields keep their space; see `PlaybackKeyRouting`.
    private func installPlaybackKeyMonitor() {
        guard self.playbackKeyMonitor == nil else { return }

        self.playbackKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            // The event itself stays out of the isolated block: AppKit's event is not `Sendable`, so the
            // monitor decides here and the app's own work happens on the main actor.
            var isPlayPause = false
            MainActor.assumeIsolated {
                guard let self,
                      event.window === self.mainWindow,
                      event.window?.sheetParent == nil,
                      PlaybackKeyRouting.answersPlaybackKey(
                          keyCode: event.keyCode,
                          modifierFlags: event.modifierFlags,
                          isRepeat: event.isARepeat,
                          firstResponder: event.window?.firstResponder
                      )
                else { return }

                guard let playerService = self.playerService else { return }
                isPlayPause = true
                DiagnosticsLogger.player.debug("Space reached the app's transport")
                Task { @MainActor in
                    await playerService.playPause()
                }
            }
            return isPlayPause ? nil : event
        }
    }

    #if DEBUG
    // MARK: - Focus & click tracing

    /// The monitor that reports every click the app receives, so a control that "does nothing" can be
    /// told apart from a click that never arrived.
    private var clickMonitor: Any?
    private var isUITraceInstalled = false

    /// Reports focus changes and every left click, with where the click landed.
    ///
    /// This is deliberately at the application level rather than on a view: a SwiftUI control's action
    /// only runs if the event was delivered *and* the control was enabled, so when a button is inert the
    /// two things to rule out are an event that never reached the app (a non-key window swallows the
    /// first click) and an event that landed on something else entirely (an overlay above the control).
    /// AppKit can answer both; the view cannot.
    private func installUITrace() {
        guard !self.isUITraceInstalled else { return }
        self.isUITraceInstalled = true

        let center = NotificationCenter.default
        let focusEvents: [(Notification.Name, String)] = [
            (NSApplication.didBecomeActiveNotification, "app became active"),
            (NSApplication.didResignActiveNotification, "app resigned active"),
            (NSWindow.didBecomeKeyNotification, "window became key"),
            (NSWindow.didResignKeyNotification, "window resigned key"),
        ]
        for (name, description) in focusEvents {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.logFocus(description) }
            }
        }

        self.clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.logClick(event) }
            return event
        }

        self.logFocus("trace installed")
    }

    private func logFocus(_ what: String) {
        let keyWindow = NSApp.keyWindow
        let message = "Focus: \(what) appActive=\(NSApp.isActive) "
            + "keyWindow=\(keyWindow.map { String(describing: type(of: $0)) } ?? "nil") "
            + "keyTitle=\(keyWindow?.title ?? "-") "
            + "mainIsKey=\(self.mainWindow?.isKeyWindow ?? false) "
            + "mainIsMain=\(self.mainWindow?.isMainWindow ?? false) "
            + "windows=\(NSApp.windows.count)"
        DiagnosticsLogger.ui.info("\(message, privacy: .public)")
    }

    private func logClick(_ event: NSEvent) {
        let window = event.window
        let location = event.locationInWindow
        let hitView = window?.contentView?.hitTest(location)
        // A click on a window mid-transition can carry a non-finite location (seen as NaN),
        // and converting that to Int traps the Debug build.
        let point = location.x.isFinite && location.y.isFinite
            ? "\(Int(location.x)),\(Int(location.y))"
            : "\(location.x),\(location.y)"
        let message = "Click: window=\(window.map { String(describing: type(of: $0)) } ?? "nil") "
            + "title=\(window?.title ?? "-") "
            + "at=\(point) "
            + "hit=\(hitView.map { String(describing: type(of: $0)) } ?? "nil") "
            + "appActive=\(NSApp.isActive) windowIsKey=\(window?.isKeyWindow ?? false)"
        DiagnosticsLogger.ui.info("\(message, privacy: .public)")
    }

    #endif

    // MARK: - Main Window

    /// Creates the app's main window: an AppKit `NSWindow` hosting `MainWindow`, with the app's toolbar.
    ///
    /// ## Why the window is AppKit's
    ///
    /// The window's toolbar carries what a macOS window's toolbar has to carry here: the sidebar toggle,
    /// the Now Playing toggle, the page's own search/sort/refresh, and AppKit's two **tracking
    /// separators** — the items that sit on a split view's dividers and bound the region to their left,
    /// which is what keeps the page's controls off the Now Playing column
    /// ([ADR-0030](../../docs/adr/0030-appkit-window-shell.md)).
    ///
    /// That item list can only be the app's if the toolbar *object* is the app's too, and SwiftUI's window
    /// controller will not allow it: it owns the toolbar it installs for the window, rewrites that
    /// toolbar's items from its own content on every constraint pass, and — worse — keeps key-value
    /// observations on the object, so replacing it makes its next `AppKitWindowController
    /// .updateToolbarIfNeeded` (which runs from `NSHostingView.updateConstraints`, inside a display-cycle
    /// constraint pass) remove an observer that is not registered on the toolbar it now finds. That raises
    /// `NSRangeException`, and AppKit turns an exception escaping a constraint pass into
    /// `+[NSApplication _crashOnException:]` — the `SIGTRAP` crash this replaces.
    ///
    /// An `NSWindow` the app makes itself has no SwiftUI window controller at all. Nothing re-writes the
    /// toolbar, nothing observes it, and the shell's `WindowToolbarController` owns it outright.
    private func installMainWindow() {
        guard let rootView = self.rootView else {
            DiagnosticsLogger.app.error("No root view was handed to AppDelegate; the main window was not created")
            return
        }

        // An ordinary opaque macOS window, with the content running under a transparent titlebar.
        //
        // That combination is what macOS 26 builds its chrome from: the system draws the toolbar's
        // floating items and its scroll-edge effect over the panes, instead of a solid bar above them.
        // It is also what lets the sidebar and the inspector be full height, so the sidebar's material
        // and the Now Playing column's artwork reach the window's top edge — the layout Settings uses.
        // The window itself stays opaque: a transparent window was tried and made AppKit's glass and
        // materials composite against nothing, which is what produced the stray rectangle.
        let window = KasetMainWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Kaset"
        // Title inline with the toolbar, over the content: one row of floating items, traffic lights at
        // its leading edge — the layout Finder, Music and the rest of the system use.
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Hidden from the start, before the window is ever shown.
        //
        // The page's name is a toolbar item beside its back control, and the window's own title is drawn
        // as a view at the toolbar row's leading edge with every item laid out after it — so a title view
        // that survives here shifts the whole bar off the content it belongs over. Stating the visibility
        // while the window is still being built means AppKit never has a displayed window to build one for;
        // the shell re-states it on every install in case something else puts a title back
        // ([ADR-0053](../../docs/adr/0053-toolbar-row-placement.md)).
        window.titleVisibility = .hidden
        // The minimum is the app's, not the content's: `KasetMainWindow.minimumContentSize` is stated here
        // and kept in step with the panes by `WindowShellController.applyWindowMinimumSize()`. Left to
        // itself, the hosting view derives a minimum (and a maximum) by measuring the whole page on every
        // constraint pass; on the reported podcast page that walked the page and the sidebar and left the
        // main thread in `NSHostingView.minSize` for the length of a 17.9 s hang (2026-11-11). A hosting
        // view with no sizing options still fills the window, and nothing asks it for a size the app has
        // already decided. `NSWindow.contentMinSize` is not usable for it: the hosting controller's empty
        // sizing options reset it to zero on every layout pass (ADR-0086).
        window.minimumContentSize = NSSize(width: 900, height: 600)
        // The delegate hides the window on close instead of closing it; a programmatically created
        // window is released on close by default, which would leave the shell's controller without a view.
        window.isReleasedWhenClosed = false
        window.delegate = self
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = []
        window.contentViewController = hostingController
        window.setContentSize(NSSize(width: 1280, height: 820))
        // Restores the reader's frame and position when there is one to restore; otherwise the window
        // opens centred.
        if !window.setFrameAutosaveName(Self.mainWindowAutosaveName) {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)

        self.mainWindow = window
    }

    /// The name the main window's frame is persisted under. Also what `AppDelegate` and `KasetApp`
    /// identify it by when they need to find it.
    static let mainWindowAutosaveName = "KasetMainWindow"

    // MARK: - URL Handling

    /// Handles a URL the app was opened with (its custom scheme).
    ///
    /// This used to be the `Window` scene's `.onOpenURL`; with the window AppKit's, the delegate is the
    /// app's URL entry point.
    func application(_: NSApplication, open urls: [URL]) {
        for url in urls {
            self.handleIncomingURL(url)
        }
    }

    private func handleIncomingURL(_ url: URL) {
        DiagnosticsLogger.app.info("Received URL: \(url.absoluteString)")

        guard let content = URLHandler.parse(url) else {
            DiagnosticsLogger.app.warning("Unrecognized URL format: \(url.absoluteString)")
            return
        }

        guard self.authService?.state.isLoggedIn == true else {
            DiagnosticsLogger.app.info("Not logged in, ignoring URL")
            return
        }

        switch content {
        case let .song(videoId):
            DiagnosticsLogger.app.info("Playing song from URL: \(videoId)")
            let song = Song(id: videoId, title: "Loading...", artists: [], videoId: videoId)
            Task {
                await self.playerService?.play(song: song)
            }

        case .playlist, .album, .artist:
            // Only song playback is supported via URL scheme
            DiagnosticsLogger.app.info("URL scheme only supports song playback")
        }
    }

    func applicationWillTerminate(_: Notification) {
        // Save queue for persistence on next launch
        self.playerService?.saveQueueForPersistence()
        DiagnosticsLogger.player.info("Application will terminate - saved queue for persistence")
    }

    /// Registers for system sleep and wake notifications to handle playback appropriately.
    private func registerForSleepWakeNotifications() {
        let notificationCenter = NSWorkspace.shared.notificationCenter

        notificationCenter.addObserver(
            self,
            selector: #selector(self.systemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )

        notificationCenter.addObserver(
            self,
            selector: #selector(self.systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    /// Tracks whether audio was playing before system sleep (for resume on wake).
    private var wasPlayingBeforeSleep: Bool = false

    @objc private func systemWillSleep(_: Notification) {
        // Remember playback state and pause before sleep
        self.wasPlayingBeforeSleep = self.playerService?.isPlaying ?? false
        if self.wasPlayingBeforeSleep {
            DiagnosticsLogger.player.info("System going to sleep, pausing playback")
            SingletonPlayerWebView.shared.pause()
            return
        }
        // A paused transport is not the page's to resume: the WebView sleeps with the machine and is
        // handed back to a page that may restart its own player (see `holdPauseAcrossSleep`).
        self.playerService?.holdPauseAcrossSleep()
    }

    @objc private func systemDidWake(_: Notification) {
        // We don't auto-resume after sleep, because a wake is not a press of play. What must not
        // happen either is the page starting the paused track by itself, so the pause is stated
        // again for the page that came back (see `holdPauseAcrossSleep`).
        DiagnosticsLogger.player.info("System woke from sleep, wasPlayingBeforeSleep: \(self.wasPlayingBeforeSleep)")
        guard !self.wasPlayingBeforeSleep else { return }
        self.playerService?.holdPauseAcrossSleep()
    }

    func applicationDidBecomeActive(_: Notification) {
        // When app becomes active (e.g., dock icon clicked), ensure main window is visible.
        self.showMainWindowIfNeeded()
    }

    private func setupWindowDelegate() {
        for window in NSApplication.shared.windows where window.canBecomeMain {
            window.delegate = self
            // Enable automatic window frame persistence using autosave name
            //
            // Only this window may wear it. The name is how the app finds its main window —
            // `AppDelegate.showMainWindowIfNeeded`, `KasetApp.showMainWindow`,
            // `MainWindow.updateWindowTitleVisibility`, the fullscreen player's host lookup and the
            // mini player panel's placement all resolve it by name — so a second window carrying it is
            // not merely remembered with the wrong frame: it makes *every* one of those lookups a
            // coin-flip between two windows. A window that is not the app's main window keeps its own
            // name (or none).
            if window === self.mainWindow, window.frameAutosaveName.isEmpty {
                window.setFrameAutosaveName(Self.mainWindowAutosaveName)
            }
            // The app creates the main window itself now, so this only fills the gap for a window that
            // appeared another way (a `Settings` window, say) — it never replaces the app's own reference.
            if self.mainWindow == nil {
                self.mainWindow = window
            }
        }
    }

    // MARK: - Dock Menu

    func applicationDockMenu(_: NSApplication) -> NSMenu? {
        let menu = NSMenu()

        let playPauseItem = NSMenuItem(
            title: "Play/Pause",
            action: #selector(dockMenuPlayPause),
            keyEquivalent: ""
        )
        playPauseItem.target = self
        menu.addItem(playPauseItem)

        let nextItem = NSMenuItem(
            title: "Next Track",
            action: #selector(dockMenuNext),
            keyEquivalent: ""
        )
        nextItem.target = self
        menu.addItem(nextItem)

        let previousItem = NSMenuItem(
            title: "Previous Track",
            action: #selector(dockMenuPrevious),
            keyEquivalent: ""
        )
        previousItem.target = self
        menu.addItem(previousItem)

        return menu
    }

    @objc private func dockMenuPlayPause() {
        guard let playerService else {
            // Fallback to direct WebView control if PlayerService not available
            SingletonPlayerWebView.shared.playPause()
            return
        }
        Task {
            await playerService.playPause()
        }
    }

    @objc private func dockMenuNext() {
        guard let playerService else {
            // Fallback to direct WebView control if PlayerService not available
            SingletonPlayerWebView.shared.next()
            return
        }
        Task {
            await playerService.nextFromRemoteControl()
        }
    }

    @objc private func dockMenuPrevious() {
        guard let playerService else {
            // Fallback to direct WebView control if PlayerService not available
            SingletonPlayerWebView.shared.previous()
            return
        }
        Task {
            await playerService.previousFromRemoteControl()
        }
    }

    /// Keep app running when the window is closed (for background audio).
    /// Use Cmd+Q to fully quit.
    /// In UI test mode, terminate normally to avoid process conflicts.
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        UITestConfig.isUITestMode
    }

    /// Handle reopen (clicking dock icon) when all windows are closed.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        // Show main window when dock icon is clicked
        self.showMainWindowIfNeeded()
        return true
    }

    /// Shows the main window if it's not visible.
    private func showMainWindowIfNeeded() {
        // Try stored reference first
        if let mainWindow {
            if !mainWindow.isVisible {
                mainWindow.makeKeyAndOrderFront(nil)
            }
            return
        }

        // Fallback: find main window by frameAutosaveName
        for window in NSApplication.shared.windows where window.frameAutosaveName == Self.mainWindowAutosaveName {
            self.mainWindow = window
            if !window.isVisible {
                window.makeKeyAndOrderFront(nil)
            }
            return
        }

        // Last resort: find any main-capable window
        for window in NSApplication.shared.windows where window.canBecomeMain {
            self.mainWindow = window
            if !window.isVisible {
                window.makeKeyAndOrderFront(nil)
            }
            return
        }
    }
}

// MARK: NSWindowDelegate

extension AppDelegate: NSWindowDelegate {
    /// Holds the main window at the app's minimum content size during a live resize.
    ///
    /// `NSWindow.contentMinSize` cannot carry the minimum while the root hosting controller opts out of
    /// sizing (ADR-0086); the shell states it on the window and this clamps every resize to it.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let mainWindow = sender as? KasetMainWindow else { return frameSize }
        return mainWindow.constrainedFrameSize(frameSize)
    }

    /// Intercept window close and hide instead, keeping WebView alive for background audio.
    /// In UI test mode, close normally to avoid process conflicts.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // In UI test mode, allow normal close behavior
        if UITestConfig.isUITestMode {
            return true
        }

        // Hide the window instead of closing it
        sender.orderOut(nil)
        return false // Don't actually close
    }
}

// MARK: UNUserNotificationCenterDelegate

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// Show notifications even when the app is in the foreground.
    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show banner and play sound (if any) even when app is in foreground
        completionHandler([.banner])
    }
}
