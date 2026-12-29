import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var searchFocusTrigger: Binding<Bool> = .constant(false)
}

extension EnvironmentValues {
    @Entry var navigationSelection: Binding<SidebarSelection?> = .constant(nil)
}

extension EnvironmentValues {
    @Entry var showCommandBar: Binding<Bool> = .constant(false)
}

extension EnvironmentValues {
    @Entry var showWhatsNew: Binding<Bool> = .constant(false)
}

// MARK: - AppWindowState

/// The window's own UI state: the navigation selection, and the one-shot triggers the menus set.
///
/// An `@Observable` object rather than `@State`, because the app's main window is AppKit's
/// (`AppDelegate.installMainWindow`) and its root view is therefore built in `KasetApp.init` — the one
/// place SwiftUI cannot hand out state. There a `@State` read produces a **constant** binding (the
/// navigation sidebar's selection stopped responding) and a **new instance on every read** for a value.
/// The menu commands write these properties directly; the window's views read them through bindings built
/// from this object (`KasetApp.binding(_:)`), which observe it the same way any other observed property is
/// observed.
@available(macOS 26.0, *)
@MainActor
@Observable
final class AppWindowState {
    /// Current navigation selection for keyboard navigation.
    var navigationSelection: SidebarSelection? = .navigation(SettingsManager.shared.launchNavigationItem)

    /// Triggers search field focus when set to true.
    var searchFocusTrigger = false

    /// Whether the command bar is visible.
    var showCommandBar = false

    /// Whether the "What's New" sheet should be shown.
    var showWhatsNew = false
}

// MARK: - KasetApp

/// Main entry point for the Kaset macOS application.
@available(macOS 26.0, *)
struct KasetApp: App {
    /// App delegate for lifecycle management (background playback).
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    /// The app's services.
    ///
    /// Plain stored properties rather than `@State`, because the app's main window is AppKit's
    /// (`AppDelegate.installMainWindow`): its root view is built in `init`, and a `@State` read there is
    /// not a read. SwiftUI reports
    /// *"Accessing State's value outside of being installed on a View"*, hands back a **constant binding**
    /// from the projection — which is why the navigation sidebar's selection stopped responding — and
    /// creates a **new instance each time** for a value, which is why the window was driven by services
    /// that were not the app's. None of these are ever replaced after `init`, which is what makes `let`
    /// the honest declaration for them as well.
    let authService: AuthService
    let webKitManager: WebKitManager
    let playerService: PlayerService
    let sharedClient: any YTMusicClientProtocol
    let notificationService: NotificationService
    let updaterService: UpdaterService
    let likeStatusManager = SongLikeStatusManager.shared
    let accountService: AccountService
    let scrobblingCoordinator: ScrobblingCoordinator
    let discordPresenceService: DiscordPresenceService
    let discordPresenceCoordinator: DiscordPresenceCoordinator
    let syncedLyricsService = SyncedLyricsService(cacheStore: LyricsCacheStore())
    let podcastTranscriptService: PodcastTranscriptService
    let commentsService: CommentsService
    let canvasService = CanvasService()
    let castService = CastService()
    let vocalSeparationService: VocalSeparationService

    /// The window's own UI state — the navigation selection and the one-shot triggers the menus set —
    /// as an `@Observable` object, for the same reason the services above are not `@State`: the root view
    /// is built in `init`, so its bindings have to be real bindings built from something that exists
    /// before SwiftUI installs a view.
    let ui = AppWindowState()

    init() {
        // The Canvas runs this real app to draw a preview. Skip the blocking startup work — the
        // Last.fm Keychain read, the main window, background services — or the preview agent's
        // 3 second connection timeout expires. See `PreviewEnvironment`.
        let previewing = PreviewEnvironment.isActive

        let auth = AuthService()
        let webkit = WebKitManager.shared
        let player = PlayerService()

        // Use mock client in UI test mode, real client otherwise
        let realClient = YTMusicClient(authService: auth, webKitManager: webkit)
        #if DEBUG
        // The UI suites launch the Debug product, which is the only build that carries the fake.
        let client: YTMusicClientProtocol = UITestConfig.isUITestMode ? MockUITestYTMusicClient() : realClient
        #else
        let client: YTMusicClientProtocol = realClient
        #endif

        // Wire up dependencies
        player.setYTMusicClient(client)
        SongLikeStatusManager.shared.setClient(client)
        let vocalSeparation = VocalSeparationService(playerService: player, client: client)

        // Set shared instance for AppleScript access
        PlayerService.shared = player

        // The queue the listener left is part of the app's state, so it is restored while that state is
        // being built rather than from a lifecycle callback: the main window below is created from the
        // restored track (`pendingPlayVideoId`) and its preload starts from the saved position, so both
        // have to see it before the root view exists.
        if !previewing {
            player.restoreQueueFromPersistence()
        }

        // Create account service
        let account = AccountService(ytMusicClient: client, authService: auth)

        // Wire up brand account provider so API requests use the correct account
        realClient.brandIdProvider = { [weak account] in
            account?.currentBrandId
        }

        // Create scrobbling coordinator
        let lastFMService = LastFMService(credentialStore: KeychainCredentialStore())
        let scrobblingCoordinator = ScrobblingCoordinator(
            playerService: player,
            services: [lastFMService]
        )
        // Both read the Keychain (Last.fm credentials). In a preview host that read can park the
        // main thread behind a password prompt for longer than the Canvas waits.
        if !previewing {
            scrobblingCoordinator.restoreAuthState()
            scrobblingCoordinator.startMonitoring()
        }

        // Create the Discord Rich Presence coordinator. It needs no credentials: the card is set on
        // the Discord client running on this Mac, and the coordinator simply polls the player.
        let discordPresence = DiscordPresenceService()
        let discordPresenceCoordinator = DiscordPresenceCoordinator(
            playerService: player,
            presence: discordPresence
        )
        if !previewing {
            discordPresenceCoordinator.startMonitoring()
        }

        self.authService = auth
        self.webKitManager = webkit
        self.playerService = player
        self.sharedClient = client
        self.notificationService = NotificationService(playerService: player, startsAutomatically: !previewing)
        self.updaterService = UpdaterService(startingUpdater: !previewing)
        self.accountService = account
        self.scrobblingCoordinator = scrobblingCoordinator
        self.discordPresenceService = discordPresence
        self.discordPresenceCoordinator = discordPresenceCoordinator
        self.podcastTranscriptService = PodcastTranscriptService(client: client)
        self.vocalSeparationService = vocalSeparation
        #if DEBUG
        // Comments are read from the web host, which a UI-test run must never reach.
        self.commentsService = UITestConfig.isUITestMode
            ? CommentsService(client: CommentsClientStub())
            : CommentsService(client: YouTubeCommentsClient(webKitManager: webkit))
        #else
        self.commentsService = CommentsService(client: YouTubeCommentsClient(webKitManager: webkit))
        #endif

        // Wire up PlayerService to AppDelegate immediately (not in onAppear)
        // This ensures playerService is available for lifecycle events like queue restoration
        self.appDelegate.playerService = player
        self.appDelegate.authService = auth
        // The main window is AppKit's (`AppDelegate.installMainWindow`), so what the `Window` scene used
        // to host is built here and handed over. Everything it needs is a plain stored property by now,
        // so nothing here is a `@State` read. A preview host draws its own view and needs no window.
        if !previewing {
            self.appDelegate.rootView = AnyView(self.makeRootView())
        }

        if UITestConfig.isUITestMode {
            // Leaves a trace the UI test script checks, since the log's info-level entries are not
            // flushed in time to be read back at the end of a run (see `UITestConfig`).
            UITestConfig.markUITestModeSeen()
            DiagnosticsLogger.ui.info("App launched in UI Test mode")
        }
    }

    /// The app's services, gathered into the one type the window's view tree is built from.
    ///
    /// The offscreen harness builds the same type from fixtures, so the window's environment has one
    /// definition rather than one for the app and one for the tests.
    private var services: KasetServices {
        KasetServices(
            authService: self.authService,
            webKitManager: self.webKitManager,
            playerService: self.playerService,
            client: self.sharedClient,
            accountService: self.accountService,
            likeStatusManager: self.likeStatusManager,
            scrobblingCoordinator: self.scrobblingCoordinator,
            discordPresenceService: self.discordPresenceService,
            syncedLyricsService: self.syncedLyricsService,
            podcastTranscriptService: self.podcastTranscriptService,
            commentsService: self.commentsService,
            canvasService: self.canvasService,
            castService: self.castService,
            updaterService: self.updaterService,
            vocalSeparationService: self.vocalSeparationService
        )
    }

    /// The view the app's main window hosts.
    ///
    /// This is what the `Window` scene used to declare. The window is AppKit's now
    /// (`AppDelegate.installMainWindow`), because a SwiftUI-owned window cannot give its toolbar to the
    /// app, so the view is built here and handed to the delegate in `init`.
    @MainActor
    private func makeRootView() -> some View {
        KasetRootView(services: self.services, windowState: self.ui)
            .onAppear {
                // Wire up PlayerService to AppDelegate for dock menu and AppleScript actions
                // This runs synchronously so AppleScript commands can access playerService immediately
                self.appDelegate.playerService = self.playerService
                // Reference notificationService to keep SwiftUI from deallocating it
                _ = self.notificationService
            }
            .task {
                // Split any legacy single-file lyrics cache into per-song files.
                // Kicked off without awaiting so it never delays first paint or auth.
                Task {
                    await self.syncedLyricsService.migrateLegacyCacheIfNeeded()
                }

                // Check if user is already logged in from previous session
                await self.authService.checkLoginStatus()
                // ...and that the session those cookies describe still works: a stale archive used to
                // open the main window with an empty account row and nothing that would play.
                await self.authService.validateSession(using: self.sharedClient)

                // Fetch accounts after login check (for account switcher)
                await self.accountService.fetchAccounts()

                // Warm up Foundation Models in background, only when AI is enabled.
                if !FoundationModelsService.shared.isDisabledByUser {
                    await FoundationModelsService.shared.warmup()
                }
            }
    }

    var body: some Scene {
        // The app's main window is deliberately **not** a scene: it is an `NSWindow` the delegate creates
        // (`AppDelegate.installMainWindow`), because a SwiftUI-owned window cannot hand its toolbar to the
        // app — SwiftUI's window controller owns that toolbar, rewrites its items from its own content, and
        // keeps key-value observations on it. With no `Window` scene there is no such controller, so the
        // window's toolbar belongs to the app outright and the tracking separators that bound the page's
        // controls to the Now Playing column can be the app's own.
        Settings {
            SettingsView()
                .environment(self.authService)
                .environment(self.updaterService)
                .environment(self.scrobblingCoordinator)
                .environment(self.discordPresenceService)
                .environment(self.syncedLyricsService)
                .environment(self.podcastTranscriptService)
                .environment(self.canvasService)
        }
        .commands {
            // Check for Updates command in app menu
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    self.updaterService.checkForUpdates()
                }
                .disabled(!self.updaterService.canCheckForUpdates)
            }

            // Playback commands
            CommandMenu("Playback") {
                // Play/Pause - Space
                Button(self.playerService.isPlaying ? "Pause" : "Play") {
                    Task {
                        await self.playerService.playPause()
                    }
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(self.playerService.currentTrack == nil && self.playerService.pendingPlayVideoId == nil)

                Divider()

                // Next Track - ⌘→
                Button("Next") {
                    Task {
                        await self.playerService.next()
                    }
                }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(self.playerService.currentEpisode != nil)

                // Previous Track - ⌘←
                Button("Previous") {
                    Task {
                        await self.playerService.previous()
                    }
                }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(self.playerService.currentEpisode != nil)

                Divider()

                // Volume Up - ⌘↑
                Button("Volume Up") {
                    Task {
                        await self.playerService.setVolume(min(1.0, self.playerService.volume + 0.1))
                    }
                }
                .keyboardShortcut(.upArrow, modifiers: .command)

                // Volume Down - ⌘↓
                Button("Volume Down") {
                    Task {
                        await self.playerService.setVolume(max(0.0, self.playerService.volume - 0.1))
                    }
                }
                .keyboardShortcut(.downArrow, modifiers: .command)

                // Mute
                Button(self.playerService.isMuted ? "Unmute" : "Mute") {
                    Task {
                        await self.playerService.toggleMute()
                    }
                }

                Divider()

                // Shuffle - ⌘S
                Button(self.playerService.shuffleEnabled ? "Shuffle Off" : "Shuffle On") {
                    self.playerService.toggleShuffle()
                }
                .keyboardShortcut("s", modifiers: .command)

                // Repeat - ⌘R
                Button(self.repeatModeLabel) {
                    self.playerService.cycleRepeatMode()
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                // Sleep Timer - set-and-forget, so it lives here rather than in the player bar.
                Menu("Sleep Timer") {
                    ForEach(SleepTimerManager.options, id: \.self) { minutes in
                        Button(String(localized: "\(minutes) Minutes")) {
                            SleepTimerManager.shared.start(minutes: minutes, player: self.playerService)
                        }
                    }

                    Divider()

                    Button(String(localized: "Off")) {
                        SleepTimerManager.shared.cancel()
                    }
                    .disabled(!SleepTimerManager.shared.isActive)
                }

                Divider()

                // Lyrics - ⌘L
                Button(self.lyricsCommandTitle) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if self.playerService.isNowPlayingSidebarEnabled {
                            self.playerService.toggleNowPlayingSidebar(page: .lyrics)
                        } else {
                            self.playerService.showLyrics.toggle()
                        }
                    }
                }
                .keyboardShortcut("l", modifiers: .command)
            }

            // Navigation commands - replace default sidebar toggle
            CommandGroup(replacing: .sidebar) {
                // Home - ⌘1
                Button("Home") {
                    self.ui.navigationSelection = .navigation(.home)
                }
                .keyboardShortcut("1", modifiers: .command)

                // Explore - ⌘2
                Button("Explore") {
                    self.ui.navigationSelection = .navigation(.explore)
                }
                .keyboardShortcut("2", modifiers: .command)

                // Library - ⌘3
                Button("Library") {
                    self.ui.navigationSelection = .navigation(.library)
                }
                .keyboardShortcut("3", modifiers: .command)

                Divider()

                // Search - ⌘F
                Button("Search") {
                    self.ui.navigationSelection = .navigation(.search)
                    // Trigger focus after a brief delay to allow view to appear
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(100))
                        self.ui.searchFocusTrigger = true
                    }
                }
                .keyboardShortcut("f", modifiers: .command)

                // Command Bar (⌘K) is disabled while AI is off by default.
            }

            // Window menu - show main window
            CommandGroup(after: .windowArrangement) {
                Button("Kaset") {
                    self.showMainWindow()
                }
                .keyboardShortcut("0", modifiers: .command)
            }

            // Help menu - What's New
            CommandGroup(after: .appInfo) {
                Divider()
                Button("What's New in Kaset") {
                    self.ui.showWhatsNew = true
                }
            }
        }
    }

    /// Shows the main window.
    private func showMainWindow() {
        // Find and show the main window
        for window in NSApplication.shared.windows where window.frameAutosaveName == AppDelegate.mainWindowAutosaveName {
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }

        // Fallback: find any main-capable window
        for window in NSApplication.shared.windows where window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }
    }

    /// Label for repeat mode menu item.
    private var repeatModeLabel: String {
        switch self.playerService.repeatMode {
        case .off:
            "Repeat All"
        case .all:
            "Repeat One"
        case .one:
            "Repeat Off"
        }
    }

    /// Title of the ⌘L command. The key opens the lyrics either way; with the Now Playing sidebar
    /// enabled it drives that panel's lyric page instead of the classic lyrics panel.
    private var lyricsCommandTitle: String {
        let isShowing = self.playerService.isLyricsPanelActive
        return isShowing ? String(localized: "Hide Lyrics") : String(localized: "Show Lyrics")
    }

}

// MARK: - SettingsView

/// Main settings view with tabbed navigation.
@available(macOS 26.0, *)
struct SettingsView: View {
    @Environment(UpdaterService.self) private var updaterService
    @Environment(ScrobblingCoordinator.self) private var scrobblingCoordinator

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            LyricsSettingsView()
                .tabItem {
                    Label("Lyrics", systemImage: "music.note")
                }

            // The Intelligence tab is hidden while AI is off by default.
            // Add `IntelligenceSettingsView()` back here to show it again.

            ScrobblingSettingsView()
                .environment(self.scrobblingCoordinator)
                .tabItem {
                    Label {
                        Text("Scrobbling")
                    } icon: {
                        Image("LastFM", bundle: PackageResourceLookup.bundle(forImageNamed: "LastFM"))
                            .resizable()
                            .scaledToFit()
                            .frame(height: 12)
                            .accessibilityHidden(true)
                    }
                }

            DiscordSettingsView()
                .tabItem {
                    Label("Discord", systemImage: "gamecontroller")
                }

            AboutSettingsView(updaterService: self.updaterService)
                .tabItem {
                    Label("About", systemImage: "info.circle")
                }
        }
        .frame(width: 450, height: 400)
    }
}
