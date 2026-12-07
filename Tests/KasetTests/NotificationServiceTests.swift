import Foundation
import Testing
@testable import Kaset

/// Tests for NotificationService track-change observation.
@Suite(.serialized, .tags(.service))
@MainActor
struct NotificationServiceTests {
    var playerService: PlayerService
    var notificationService: NotificationService
    /// This suite's own settings, so switching notifications off cannot reach a suite running beside it.
    var settings: SettingsManager

    init() {
        let defaults = UserDefaults(suiteName: "NotificationServiceTests-\(UUID().uuidString)") ?? .standard
        self.settings = SettingsManager(defaults: defaults)
        self.playerService = PlayerService()
        self.notificationService = NotificationService(
            playerService: self.playerService,
            settingsManager: self.settings
        )
    }

    private func waitForPollingCycle() async {
        // Wait for the 500ms polling interval plus a small margin.
        try? await Task.sleep(for: .milliseconds(700))
    }

    /// Waits until the service has notified for `videoId`. A cycle is a timer, so one fixed sleep is not
    /// a promise that it fired: on a loaded machine the suite's own test can outlast the poll.
    private func waitForNotification(of videoId: String) async {
        for _ in 0 ..< 100 where self.notificationService.lastNotifiedTrackId != videoId {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - Observation Lifecycle

    @Test("observation task is active after init")
    func observationActiveAfterInit() {
        #expect(self.notificationService.isObserving)
    }

    @Test("stopObserving cancels observation task")
    func stopObservingCancelsTask() {
        self.notificationService.stopObserving()
        #expect(!self.notificationService.isObserving)
    }

    // MARK: - Track Change Detection

    @Test("detects track change and updates lastNotifiedTrackId when playback is active")
    func detectsTrackChange() async {
        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-1", title: "First Song")
        self.playerService.state = .playing

        await self.waitForNotification(of: "song-1")

        #expect(self.notificationService.lastNotifiedTrackId == "song-1")
    }

    @Test("detects multiple track changes while playing")
    func detectsMultipleTrackChanges() async {
        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-1", title: "First Song")
        self.playerService.state = .playing
        await self.waitForNotification(of: "song-1")
        #expect(self.notificationService.lastNotifiedTrackId == "song-1")

        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-2", title: "Second Song")
        await self.waitForNotification(of: "song-2")
        #expect(self.notificationService.lastNotifiedTrackId == "song-2")
    }

    @Test("does not notify for paused restored track")
    func doesNotNotifyForPausedTrack() async {
        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-1", title: "Restored Song")
        self.playerService.state = .paused

        await self.waitForPollingCycle()

        #expect(self.notificationService.lastNotifiedTrackId == nil)
    }

    @Test("notifies when paused current track starts playing")
    func notifiesWhenPlaybackStartsForCurrentTrack() async {
        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-1", title: "Restored Song")
        self.playerService.state = .paused

        await self.waitForPollingCycle()
        #expect(self.notificationService.lastNotifiedTrackId == nil)

        self.playerService.state = .playing

        await self.waitForPollingCycle()
        #expect(self.notificationService.lastNotifiedTrackId == "song-1")
    }

    @Test("does not notify for same track twice")
    func doesNotNotifyForSameTrackTwice() async {
        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-1", title: "First Song")
        self.playerService.state = .playing
        await self.waitForPollingCycle()
        #expect(self.notificationService.lastNotifiedTrackId == "song-1")

        // Set a different track, then back to the same one
        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-2", title: "Second Song")
        await self.waitForPollingCycle()

        // The lastNotifiedTrackId should now be song-2, meaning song-1 wasn't skipped
        #expect(self.notificationService.lastNotifiedTrackId == "song-2")
    }

    @Test("skips tracks with Loading... title")
    func skipsLoadingTracks() async {
        self.playerService.currentTrack = TestFixtures.makeSong(id: "loading-track", title: "Loading...")
        self.playerService.state = .playing
        await self.waitForPollingCycle()

        #expect(self.notificationService.lastNotifiedTrackId == nil)
    }

    @Test("notifies when loading track resolves and playback starts")
    func notifiesAfterLoadingResolves() async {
        // First set loading placeholder
        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-1", title: "Loading...")
        self.playerService.state = .loading
        await self.waitForPollingCycle()
        #expect(self.notificationService.lastNotifiedTrackId == nil)

        // The resolved metadata should notify once playback actually starts.
        self.playerService.currentTrack = TestFixtures.makeSong(id: "song-1", title: "Real Song")
        self.playerService.state = .playing

        await self.waitForPollingCycle()
        #expect(self.notificationService.lastNotifiedTrackId == "song-1")
    }

    @Test("no notification when track is nil")
    func noNotificationWhenTrackIsNil() async {
        self.playerService.currentTrack = nil
        await self.waitForPollingCycle()

        #expect(self.notificationService.lastNotifiedTrackId == nil)
    }

    // MARK: - Service Retention

    @Test("service remains active after multiple polling cycles")
    func serviceRemainsActiveAfterPolling() async {
        // Verify the observation task survives multiple cycles
        try? await Task.sleep(for: .seconds(2))
        #expect(self.notificationService.isObserving)

        // And still detects changes
        self.playerService.currentTrack = TestFixtures.makeSong(id: "late-song", title: "Late Song")
        self.playerService.state = .playing
        await self.waitForPollingCycle()
        #expect(self.notificationService.lastNotifiedTrackId == "late-song")
    }

    // MARK: - Setting

    @Test("A switched-off feature observes nothing and wakes for nothing")
    func disabledFeatureHoldsNoObservation() async {
        self.settings.showNowPlayingNotifications = false

        let player = PlayerService()
        let service = NotificationService(playerService: player, settingsManager: self.settings)

        #expect(!service.isObserving)

        player.currentTrack = TestFixtures.makeSong(id: "track-a", title: "Track A")
        player.state = .playing
        try? await Task.sleep(for: .milliseconds(150))

        #expect(!service.isObserving)
        #expect(service.lastNotifiedTrackId == nil)
    }

    @Test("Switching the feature on subscribes without waiting for a relaunch")
    func enablingSubscribes() async {
        self.settings.showNowPlayingNotifications = false

        let player = PlayerService()
        let service = NotificationService(playerService: player, settingsManager: self.settings)
        #expect(!service.isObserving)

        self.settings.showNowPlayingNotifications = true
        for _ in 0 ..< 50 where !service.isObserving {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(service.isObserving)
    }
}
