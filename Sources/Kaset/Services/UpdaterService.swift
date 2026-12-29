import Foundation
import Observation
import Sparkle

// MARK: - UpdaterService

/// Manages application updates via Sparkle framework.
///
/// This service wraps Sparkle's `SPUStandardUpdaterController` to provide
/// a SwiftUI-friendly interface for checking and installing updates.
///
/// The workflow a reader gets without touching anything:
/// - **Checks**: `SUEnableAutomaticChecks` and `SUScheduledCheckInterval` in `Info.plist` run a
///   background check every day, and are on by default.
/// - **Downloads**: `SUAutomaticallyUpdate` lets an update Sparkle finds download silently in the
///   background instead of waiting for the reader to accept it.
/// - **Applying**: Sparkle installs the downloaded update when Kaset quits, so the next launch runs
///   the new build. A reader who never quits is offered the update by Sparkle's own ready-to-install
///   window at the next check instead, `SUScheduledImpatientCheckInterval` after the download.
@available(macOS 26.0, *)
@MainActor
@Observable
final class UpdaterService {
    /// Sparkle's delegate, which only reports a background download in the log.
    private let updateCycleLogger: UpdateCycleLogger

    /// The Sparkle updater controller that manages the update lifecycle.
    private let updaterController: SPUStandardUpdaterController

    /// Initializes the updater service and starts the Sparkle updater.
    ///
    /// The first check follows from `SUEnableAutomaticChecks` in `Info.plist`, and every check after
    /// it from `SUScheduledCheckInterval`. Xcode's preview host passes `false` so a preview starts
    /// no updater.
    init(startingUpdater: Bool = true) {
        // Sparkle only accepts its delegate when the controller is created, so the delegate is a
        // small object of its own rather than this service. Sparkle holds its delegate weakly,
        // which is why this service keeps that object alive.
        let updateCycleLogger = UpdateCycleLogger()
        self.updateCycleLogger = updateCycleLogger
        self.updaterController = SPUStandardUpdaterController(
            startingUpdater: startingUpdater,
            updaterDelegate: updateCycleLogger,
            userDriverDelegate: nil
        )

        DiagnosticsLogger.updater.info(
            "UpdaterService initialized (version: \(self.runningVersion, privacy: .public), automatic checks: \(self.automaticChecksEnabled, privacy: .public), automatic downloads: \(self.updaterController.updater.automaticallyDownloadsUpdates, privacy: .public))"
        )
    }

    // MARK: - Update state

    /// Whether automatic update checks are enabled.
    ///
    /// When enabled, the app checks for updates on launch and periodically thereafter
    /// (default: every 24 hours, configurable via `SUScheduledCheckInterval` in Info.plist).
    var automaticChecksEnabled: Bool {
        get { self.updaterController.updater.automaticallyChecksForUpdates }
        set { self.updaterController.updater.automaticallyChecksForUpdates = newValue }
    }

    /// Whether the updater can currently check for updates.
    ///
    /// This is `false` while an update check is already in progress or during installation
    var canCheckForUpdates: Bool {
        self.updaterController.updater.canCheckForUpdates
    }

    /// The date of the last update check, or `nil` if never checked.
    var lastUpdateCheckDate: Date? {
        self.updaterController.updater.lastUpdateCheckDate
    }

    /// The running build's version, so a log can tell the relaunched app from the one it replaced.
    private var runningVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    // MARK: - Update actions

    /// Manually triggers an update check.
    ///
    /// This shows Sparkle's standard update UI, including:
    /// - "Checking for updates..." progress indicator
    /// - "A new version is available" dialog if an update exists
    /// - "You're up to date" message if no update is available
    func checkForUpdates() {
        DiagnosticsLogger.updater.info("Manually checking for updates")
        self.updaterController.checkForUpdates(nil)
    }
}

// MARK: - UpdateCycleLogger

/// Reports the update Sparkle downloads on its own.
///
/// The automatic update driver shows no UI for a background download, so this line is the app's
/// only trace of it, and what `Scripts/test-update-flow.sh` waits for. Nothing here decides
/// anything: the update installs when Kaset quits, and a reader who never quits gets Sparkle's own
/// window at the next check.
@available(macOS 26.0, *)
@MainActor
private final class UpdateCycleLogger: NSObject, SPUUpdaterDelegate {
    func updater(_: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        DiagnosticsLogger.updater.info(
            "Update \(item.displayVersionString, privacy: .public) extracted; it installs when Kaset quits"
        )
    }
}
