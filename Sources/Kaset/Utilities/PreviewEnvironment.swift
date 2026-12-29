import Foundation

/// Whether this process is Xcode's Canvas preview host.
///
/// App previews run the real app executable, so `KasetApp.init` and the app delegate run before a
/// preview draws. The Canvas connects to that process within 3 seconds. Startup work that blocks —
/// a Keychain read behind a password prompt (the preview build's ad-hoc signature differs from the
/// one that wrote the entry), the player WebView, the main window — makes the connection time out
/// with `Bootstrap timeout ... Agent control service`.
///
/// In this mode the app builds no main window and starts no service that has a side effect. The
/// preview draws the view on its own.
///
/// This is false in every other launch: `swift run`, Xcode's Run button, a probe, the tests and a
/// release build. A normal launch restores the session, the queue, Last.fm, notifications, the
/// updater and Discord presence as usual.
enum PreviewEnvironment {
    /// Xcode sets `XCODE_RUNNING_FOR_PREVIEWS` for preview hosts; the macOS preview agent also
    /// carries `XCODE_RUNNING_FOR_PLAYGROUNDS`. Only debug builds can be preview hosts, so a release
    /// build always returns false even if something in the environment sets the variable.
    static var isActive: Bool {
        #if DEBUG
            let environment = ProcessInfo.processInfo.environment
            return environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
                || environment["XCODE_RUNNING_FOR_PLAYGROUNDS"] == "1"
        #else
            return false
        #endif
    }
}
