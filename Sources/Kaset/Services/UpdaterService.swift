import Foundation
import Observation
import Sparkle

// MARK: - AvailableUpdate

/// What the sidebar's update card shows, when Sparkle has found or staged an update.
@available(macOS 26.0, *)
struct AvailableUpdate: Equatable {
    enum Stage: Equatable {
        /// A newer version was found. Sparkle is waiting for a manual check or to start the download.
        case available
        /// Sparkle is downloading the update in the background.
        case downloading
        /// The download finished and Sparkle is extracting the update.
        case preparing
        /// The update is staged; installing it now restarts Kaset.
        case ready
    }

    let version: String
    var stage: Stage

    var isReady: Bool {
        self.stage == .ready
    }

    var isDownloading: Bool {
        self.stage == .downloading || self.stage == .preparing
    }
}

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
///   background instead of waiting for the reader to accept it. The sidebar card shows that
///   download while it runs (ADR-0085).
/// - **Applying**: Sparkle installs the downloaded update when Kaset quits, so the next launch runs
///   the new build. While Kaset stays open, the sidebar card offers the reader a restart.
@available(macOS 26.0, *)
@MainActor
@Observable
final class UpdaterService {
    /// Sparkle's delegate, which reports the update lifecycle to this service.
    private let updateCycleLogger: UpdateCycleLogger

    /// The Sparkle updater controller that manages the update lifecycle.
    private let updaterController: SPUStandardUpdaterController

    /// The update the sidebar card is about, or `nil` when there is none to show.
    private(set) var availableUpdate: AvailableUpdate?

    /// Sparkle's handler that installs the staged update and relaunches at once.
    private var immediateInstallationHandler: (() -> Void)?

    /// Whether the card was forced on by `KASET_UPDATE_BANNER_PREVIEW` for checking the UI.
    private let isPreviewingBanner: Bool

    /// Initializes the updater service and starts the Sparkle updater.
    ///
    /// The first check follows from `SUEnableAutomaticChecks` in `Info.plist`, and every check after
    /// it from `SUScheduledCheckInterval`. Xcode's preview host passes `false` so a preview starts
    /// no updater.
    convenience init(startingUpdater: Bool = true) {
        self.init(startingUpdater: startingUpdater, previewUpdate: Self.previewUpdate())
    }

    /// Creates a service with a fixed update card state, for Xcode previews.
    convenience init(previewUpdate: AvailableUpdate) {
        self.init(startingUpdater: false, previewUpdate: previewUpdate)
    }

    private init(startingUpdater: Bool, previewUpdate: AvailableUpdate?) {
        self.isPreviewingBanner = previewUpdate != nil

        // Sparkle only accepts its delegate when the controller is created, so the delegate is a
        // small object of its own rather than this service. Sparkle holds its delegate weakly,
        // which is why this service keeps that object alive.
        let updateCycleLogger = UpdateCycleLogger()
        self.updateCycleLogger = updateCycleLogger
        self.updaterController = SPUStandardUpdaterController(
            startingUpdater: startingUpdater && previewUpdate == nil,
            updaterDelegate: updateCycleLogger,
            userDriverDelegate: nil
        )
        updateCycleLogger.onEvent = { [weak self] event in
            self?.handle(event)
        }
        self.availableUpdate = previewUpdate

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

    /// Installs the update the sidebar card offers, or checks again when it is not staged yet.
    func installAvailableUpdate() {
        if self.isPreviewingBanner {
            DiagnosticsLogger.updater.info(
                "Update banner preview: install requested for \(self.availableUpdate?.version ?? "?", privacy: .public)"
            )
            return
        }

        if let immediateInstallationHandler {
            DiagnosticsLogger.updater.info("Installing the staged update from the sidebar card")
            immediateInstallationHandler()
        } else {
            self.checkForUpdates()
        }
    }

    // MARK: - Sparkle events

    private func handle(_ event: UpdateCycleEvent) {
        switch event {
        case let .found(version):
            guard !self.isPreviewingBanner else { return }
            if self.availableUpdate?.version != version {
                self.availableUpdate = AvailableUpdate(version: version, stage: .available)
            }
        case let .downloading(version):
            guard !self.isPreviewingBanner else { return }
            self.availableUpdate = AvailableUpdate(version: version, stage: .downloading)
        case let .preparing(version):
            guard !self.isPreviewingBanner else { return }
            self.availableUpdate = AvailableUpdate(version: version, stage: .preparing)
        case let .ready(version):
            guard !self.isPreviewingBanner else { return }
            self.availableUpdate = AvailableUpdate(version: version, stage: .ready)
        case let .installOnQuit(version, install):
            guard !self.isPreviewingBanner else { return }
            self.immediateInstallationHandler = install
            self.availableUpdate = AvailableUpdate(version: version, stage: .ready)
        case .notFound:
            guard !self.isPreviewingBanner else { return }
            if self.availableUpdate?.stage == .available {
                self.availableUpdate = nil
            }
        case let .downloadFailed(version):
            guard !self.isPreviewingBanner else { return }
            if self.availableUpdate?.version == version {
                self.availableUpdate = AvailableUpdate(version: version, stage: .available)
            }
        case .downloadCancelled:
            guard !self.isPreviewingBanner else { return }
            if let update = self.availableUpdate, update.isDownloading {
                self.availableUpdate = AvailableUpdate(version: update.version, stage: .available)
            }
        case .skipped:
            guard !self.isPreviewingBanner else { return }
            self.availableUpdate = nil
            self.immediateInstallationHandler = nil
        }
    }

    /// A fake update for checking the sidebar card without a real release.
    private static func previewUpdate() -> AvailableUpdate? {
        let version = "0.9.6"
        switch ProcessInfo.processInfo.environment["KASET_UPDATE_BANNER_PREVIEW"]?.lowercased() {
        case "available":
            return AvailableUpdate(version: version, stage: .available)
        case "downloading":
            return AvailableUpdate(version: version, stage: .downloading)
        case "preparing":
            return AvailableUpdate(version: version, stage: .preparing)
        case "ready", "1":
            return AvailableUpdate(version: version, stage: .ready)
        default:
            return nil
        }
    }
}

// MARK: - UpdateCycleEvent

/// The Sparkle update lifecycle events the sidebar card follows.
@available(macOS 26.0, *)
private enum UpdateCycleEvent {
    case found(version: String)
    case downloading(version: String)
    case preparing(version: String)
    case ready(version: String)
    case installOnQuit(version: String, install: () -> Void)
    case notFound
    case downloadFailed(version: String)
    case downloadCancelled
    case skipped
}

// MARK: - UpdateCycleLogger

/// Reports Sparkle's update lifecycle to `UpdaterService`.
///
/// Sparkle does not send byte progress for automatic background downloads, so the card shows an
/// indeterminate download state until extraction starts.
///
/// The extraction line is what `Scripts/test-update-flow.sh` waits for, so its wording is part of that
/// test's contract.
@available(macOS 26.0, *)
@MainActor
private final class UpdateCycleLogger: NSObject, SPUUpdaterDelegate {
    var onEvent: ((UpdateCycleEvent) -> Void)?

    func updater(_: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        self.onEvent?(.found(version: item.displayVersionString))
    }

    func updaterDidNotFindUpdate(_: SPUUpdater, error _: any Error) {
        self.onEvent?(.notFound)
    }

    func updater(_: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with _: NSMutableURLRequest) {
        self.onEvent?(.downloading(version: item.displayVersionString))
    }

    func updater(_: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        self.onEvent?(.preparing(version: item.displayVersionString))
    }

    func updater(_: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        DiagnosticsLogger.updater.error(
            "Update download failed: \(error.localizedDescription, privacy: .public)"
        )
        self.onEvent?(.downloadFailed(version: item.displayVersionString))
    }

    func userDidCancelDownload(_: SPUUpdater) {
        self.onEvent?(.downloadCancelled)
    }

    func updater(_: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        DiagnosticsLogger.updater.info(
            "Update \(item.displayVersionString, privacy: .public) extracted; it installs when Kaset quits"
        )
        self.onEvent?(.ready(version: item.displayVersionString))
    }

    func updater(
        _: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        // Keep the handler so the sidebar card can restart immediately. The update still installs
        // on quit if the reader does not use the card. Returning true pauses Sparkle's own offer,
        // so the sidebar card is the only prompt. See ADR-0085.
        self.onEvent?(.installOnQuit(
            version: item.displayVersionString,
            install: immediateInstallHandler
        ))
        return true
    }

    func updater(
        _: SPUUpdater,
        userDidMake choice: SPUUserUpdateChoice,
        forUpdate _: SUAppcastItem,
        state _: SPUUserUpdateState
    ) {
        if choice == .skip {
            self.onEvent?(.skipped)
        }
    }
}
