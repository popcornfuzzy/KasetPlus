import Foundation
import Observation
import UserNotifications

/// Posts silent local notifications when the current track changes.
@MainActor
final class NotificationService {
    private let playerService: PlayerService
    private let settingsManager: SettingsManager
    private let logger = DiagnosticsLogger.notification
    /// Whether observation is currently active.
    private(set) var isObserving = false
    /// Previous track observed for transition detection.
    private var previousTrack: Song?
    /// Previous playback state observed for transition detection.
    private var previousIsPlaying = false
    /// Tracks the last notified track to prevent duplicate notifications.
    /// Internal for testing.
    private(set) var lastNotifiedTrackId: String?

    init(playerService: PlayerService, settingsManager: SettingsManager = .shared) {
        self.playerService = playerService
        self.settingsManager = settingsManager
        self.requestAuthorization()
        self.startObserving()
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

    private func startObserving() {
        guard !self.isObserving else { return }
        self.isObserving = true
        self.previousTrack = self.playerService.currentTrack
        self.previousIsPlaying = self.playerService.isPlaying
        self.observePlayerChanges()
    }

    /// Event-driven observation of track and playback state changes (zero idle polling).
    private func observePlayerChanges() {
        guard self.isObserving else { return }
        withObservationTracking {
            _ = self.playerService.currentTrack
            _ = self.playerService.isPlaying
        } onChange: {
            // Detached: `Task {}` here would inherit the active observation scope's task-local
            // access list (see docs/common-bug-patterns.md).
            Task.detached { [weak self] in
                await self?.handlePlayerChange()
            }
        }
    }

    private func handlePlayerChange() async {
        guard self.isObserving else { return }
        // Re-arm observation before any async suspension so concurrent changes are never missed.
        self.observePlayerChanges()

        let currentTrack = self.playerService.currentTrack
        let isPlaying = self.playerService.isPlaying
        let previousTrack = self.previousTrack
        let previousIsPlaying = self.previousIsPlaying

        self.previousTrack = currentTrack
        self.previousIsPlaying = isPlaying

        // Notify once active playback starts for a new, fully resolved track.
        if let track = currentTrack,
           track.id != self.lastNotifiedTrackId,
           track.title != "Loading..."
        {
            let trackChanged = track.id != previousTrack?.id || previousTrack?.title == "Loading..."
            let playbackJustStarted = isPlaying && !previousIsPlaying

            if isPlaying, trackChanged || playbackJustStarted {
                self.lastNotifiedTrackId = track.id
                await self.postTrackNotification(track)
            }
        }
    }

    // MARK: - Notification

    private func postTrackNotification(_ track: Song) async {
        // UNUserNotificationCenter crashes without an app bundle (e.g., swift test)
        guard Bundle.main.bundleIdentifier != nil else { return }
        // Check if notifications are enabled in settings
        guard self.settingsManager.showNowPlayingNotifications else {
            self.logger.debug("Notifications disabled in settings, skipping: \(track.title)")
            return
        }

        let content = UNMutableNotificationContent()
        content.title = track.title
        content.body = track.artistsDisplay.isEmpty ? "Unknown Artist" : track.artistsDisplay
        content.sound = nil // Silent notification

        let request = UNNotificationRequest(
            identifier: "track-change-\(track.id)",
            content: content,
            trigger: nil // Deliver immediately
        )

        do {
            try await UNUserNotificationCenter.current().add(request)
            self.logger.debug("Posted notification for: \(track.title)")
        } catch {
            self.logger.error("Failed to post notification: \(error.localizedDescription)")
        }
    }

    func stopObserving() {
        self.isObserving = false
    }
}
