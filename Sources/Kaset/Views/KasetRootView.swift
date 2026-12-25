import SwiftUI

// MARK: - KasetServices

/// Everything the main window's view tree needs, in one place.
///
/// `KasetApp` builds this from the real services; `KasetHarness` builds it from fixtures. There is one
/// list, so a service the window reads cannot be present for the reader and missing for a test — which
/// is what a hand-copied `.environment` chain in a test would eventually become.
@MainActor
struct KasetServices {
    let authService: AuthService
    let webKitManager: WebKitManager
    let playerService: PlayerService
    let client: any YTMusicClientProtocol
    let accountService: AccountService
    let likeStatusManager: SongLikeStatusManager
    let scrobblingCoordinator: ScrobblingCoordinator
    let discordPresenceService: DiscordPresenceService
    let syncedLyricsService: SyncedLyricsService
    let podcastTranscriptService: PodcastTranscriptService
    let commentsService: CommentsService
    let canvasService: CanvasService
    let castService: CastService?
    let updaterService: UpdaterService?
    /// Vocal separation for the fullscreen player's vocal balance control.
    let vocalSeparationService: VocalSeparationService
    /// Whether the real player WebView may be mounted. See `EnvironmentValues.playerSurfaceEnabled`.
    var playerSurfaceEnabled: Bool = true
}

// MARK: - KasetRootView

/// The view the app's main window hosts.
///
/// This is what the `Window` scene used to declare. The window is AppKit's
/// (`AppDelegate.installMainWindow`), because a SwiftUI-owned window cannot give its toolbar to the
/// app, so the view is built by the app and handed to the delegate in `init` — and, since it takes no
/// `@State` from a scene, the offscreen harness can build the same one.
struct KasetRootView: View {
    let services: KasetServices
    let windowState: AppWindowState

    var body: some View {
        MainWindow(
            navigationSelection: self.windowState.binding(\.navigationSelection),
            client: self.services.client
        )
        .environment(self.services.authService)
        .environment(self.services.webKitManager)
        .environment(self.services.playerService)
        .environment(self.services.likeStatusManager)
        .environment(self.services.accountService)
        .environment(self.services.scrobblingCoordinator)
        .environment(self.services.discordPresenceService)
        .environment(self.services.syncedLyricsService)
        .environment(self.services.podcastTranscriptService)
        .environment(self.services.commentsService)
        .environment(self.services.canvasService)
        .environment(self.services.castService)
        .environment(self.services.updaterService)
        .environment(self.services.vocalSeparationService)
        .environment(\.searchFocusTrigger, self.windowState.binding(\.searchFocusTrigger))
        .environment(\.navigationSelection, self.windowState.binding(\.navigationSelection))
        .environment(\.showCommandBar, self.windowState.binding(\.showCommandBar))
        .environment(\.showWhatsNew, self.windowState.binding(\.showWhatsNew))
        .environment(\.playerSurfaceEnabled, self.services.playerSurfaceEnabled)
    }
}

// MARK: - AppWindowState Binding

extension AppWindowState {
    /// A real binding to one of the window's UI-state properties.
    ///
    /// `AppWindowState` is an `@Observable` class, so a binding built here observes it like any other:
    /// the views that read through it re-render when the property changes, and writes reach the menus.
    func binding<T>(_ keyPath: ReferenceWritableKeyPath<AppWindowState, T>) -> Binding<T> {
        Binding(
            get: { self[keyPath: keyPath] },
            set: { self[keyPath: keyPath] = $0 }
        )
    }
}
