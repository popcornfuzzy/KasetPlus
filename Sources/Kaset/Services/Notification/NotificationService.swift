import Foundation
import UserNotifications

/// Posts silent local notifications when the current track changes.
@MainActor
final class NotificationService {
    private let playerService: PlayerService
    private let settingsManager: SettingsManager
    private let logger = DiagnosticsLogger.notification
    /// Task for observing player changes, cancelled in deinit.
    /// nonisolated(unsafe) required for deinit access; Swift 6.2 warning is expected.
    nonisolated(unsafe) private var observationTask: Task<Void, Never>?
    /// Tracks the last notified track to prevent duplicate notifications.
    /// Internal for testing.
    private(set) var lastNotifiedTrackId: String?

    /// - Parameter startsAutomatically: `false` in Xcode's preview host, which needs no
    ///   notification permission request and no player observation.
    init(playerService: PlayerService, settingsManager: SettingsManager = .shared, startsAutomatically: Bool = true) {
        self.playerService = playerService
        self.settingsManager = settingsManager
        guard startsAutomatically else { return }
        self.requestAuthorization()
        self.observeSetting()
        self.startObserving()
    }

    deinit {
        observationTask?.cancel()
    }

    // MARK: - Authorization

    private func requestAuthorization() {
        // UNUserNotificationCenter crashes without an app bundle (e.g., swift test)
        guard Bundle.main.bundleIdentifier != nil else { return }
        Task {
            do {
                let granted = try await UNUserNotificationCenter.current()
                    .requestAuthorization(options: [.alert])
                self.logger.info("Notification authorization: \(granted)")
            } catch {
                self.logger.error("Notification authorization failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Observation

    /// Consumes the player's transitions, unless the feature is switched off.
    ///
    /// A switched-off feature holds no observation at all: the stream is never subscribed, so a track
    /// change schedules nothing (the old loop woke twice a second whether or not anyone wanted it).
    /// Turning the setting on subscribes again — see ``observeSetting()``.
    private func startObserving() {
        self.stopObserving()
        guard self.settingsManager.showNowPlayingNotifications else {
            self.logger.debug("Now Playing notifications are off; not observing the player")
            return
        }
        self.observationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await transition in self.playerService.trackTransitions() {
                guard !Task.isCancelled else { return }
                await self.notifyIfNeeded(for: transition)
            }
        }
    }

    /// Notifies once active playback starts for a new, fully resolved track.
    private func notifyIfNeeded(for transition: PlayerTransition) async {
        guard self.settingsManager.showNowPlayingNotifications else { return }
        guard transition.isPlaying,
              let videoID = transition.videoId,
              videoID != self.lastNotifiedTrackId,
              transition.title != "Loading..."
        else { return }

        self.lastNotifiedTrackId = videoID
        await self.postTrackNotification(
            title: transition.title,
            artistLine: transition.artistLine,
            videoID: videoID
        )
    }

    /// Subscribes or unsubscribes the moment the feature is switched, the way
    /// `DiscordPresenceCoordinator` watches its own setting.
    private func observeSetting() {
        withObservationTracking {
            _ = self.settingsManager.showNowPlayingNotifications
        } onChange: {
            // Detached: a `Task {}` here would inherit the access list of the scope the setting was
            // written in (see `docs/common-bug-patterns.md`).
            Task.detached { [weak self] in
                await self?.settingChanged()
            }
        }
    }

    private func settingChanged() async {
        self.observeSetting()
        self.startObserving()
    }

    // MARK: - Notification

    private func postTrackNotification(title: String, artistLine: String, videoID: String) async {
        // UNUserNotificationCenter crashes without an app bundle (e.g., swift test)
        guard Bundle.main.bundleIdentifier != nil else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = artistLine.isEmpty ? "Unknown Artist" : artistLine
        content.sound = nil // Silent notification

        let request = UNNotificationRequest(
            identifier: "track-change-\(videoID)",
            content: content,
            trigger: nil // Deliver immediately
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
            self.logger.debug("Posted notification for: \(title)")
        } catch {
            self.logger.error("Failed to post notification: \(error.localizedDescription)")
        }
    }

    /// Whether the observation loop is actively running.
    var isObserving: Bool {
        if let task = self.observationTask {
            return !task.isCancelled
        }
        return false
    }

    func stopObserving() {
        self.observationTask?.cancel()
        self.observationTask = nil
    }
}
