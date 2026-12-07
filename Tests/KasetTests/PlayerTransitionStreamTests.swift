import Foundation
import Testing
@testable import Kaset

/// The stream three observers share, and the timers each of them holds — or does not hold — while its
/// feature is off.
///
/// The guarantee being pinned is the one the 500 ms polls could not give: nothing is scheduled unless
/// the player actually changed, and a feature that is switched off has no timer at all.
@Suite(.serialized, .tags(.service))
@MainActor
struct PlayerTransitionStreamTests {
    /// Collects everything the stream yields, so a test can assert both that a change arrived and that
    /// an unrelated one did not.
    @MainActor
    private final class Recorder {
        private(set) var transitions: [PlayerTransition] = []

        func record(_ stream: AsyncStream<PlayerTransition>) async {
            for await transition in stream {
                self.transitions.append(transition)
            }
        }
    }

    private func song(_ id: String, title: String? = nil) -> Song {
        TestFixtures.makeSong(id: id, title: title ?? id)
    }

    /// Starts a recorder and waits until it has taken the initial snapshot, which is the only reliable
    /// signal that the stream is subscribed and observing.
    private func startRecording(_ player: PlayerService) async -> (Recorder, Task<Void, Never>) {
        let recorder = Recorder()
        let stream = player.trackTransitions()
        let task = Task { @MainActor in await recorder.record(stream) }
        for _ in 0 ..< 50 where recorder.transitions.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return (recorder, task)
    }

    @Test("The stream starts with the player as it is")
    func startsWithTheCurrentSnapshot() async {
        let player = PlayerService()
        player.currentTrack = self.song("track-a")
        player.state = .playing

        let (recorder, task) = await self.startRecording(player)
        defer { task.cancel() }

        #expect(recorder.transitions.count == 1)
        #expect(recorder.transitions.first?.videoId == "track-a")
        #expect(recorder.transitions.first?.isPlaying == true)
    }

    @Test("One transition per real change, and only one")
    func oneTransitionPerRealChange() async {
        let player = PlayerService()
        let (recorder, task) = await self.startRecording(player)
        defer { task.cancel() }

        player.currentTrack = self.song("track-a")
        try? await Task.sleep(for: .milliseconds(100))
        player.state = .playing
        try? await Task.sleep(for: .milliseconds(100))
        player.currentTrack = self.song("track-b")
        try? await Task.sleep(for: .milliseconds(100))

        let videoIds = recorder.transitions.map(\.videoId)
        let playing = recorder.transitions.map(\.isPlaying)
        #expect(videoIds == [nil, "track-a", "track-a", "track-b"])
        #expect(playing == [false, false, true, true])
    }

    @Test("A seek makes no transition at all")
    func seekDoesNotTransition() async {
        let player = PlayerService()
        player.currentTrack = self.song("track-a")
        player.state = .playing

        let (recorder, task) = await self.startRecording(player)
        defer { task.cancel() }
        let before = recorder.transitions.count

        // Position is deliberately not part of the snapshot: playing on must not look like a change.
        for offset in 1 ... 6 {
            player.progress = TimeInterval(offset) * 15
            try? await Task.sleep(for: .milliseconds(30))
        }

        #expect(recorder.transitions.count == before)
    }

    @Test("A pause is one transition, not a stream of them")
    func pauseIsOneTransition() async {
        let player = PlayerService()
        player.currentTrack = self.song("track-a")
        player.state = .playing

        let (recorder, task) = await self.startRecording(player)
        defer { task.cancel() }
        let before = recorder.transitions.count

        player.state = .paused
        try? await Task.sleep(for: .milliseconds(150))

        #expect(recorder.transitions.count == before + 1)
        #expect(recorder.transitions.last?.isPlaying == false)
    }
}

/// The scrobbler's play-time tick, which is the only timer left in the three observers.
@Suite(.serialized, .tags(.service))
@MainActor
struct ScrobblingTickTests {
    private func makeCoordinator(
        player: PlayerService,
        service: MockScrobbleService
    ) throws -> ScrobblingCoordinator {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScrobblingTickTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return ScrobblingCoordinator(
            playerService: player,
            settingsManager: .shared,
            services: [service],
            queue: ScrobbleQueue(directory: dir)
        )
    }

    @Test("No service switched on means no play-time tick at all")
    func disabledServiceHoldsNoTick() async throws {
        let settings = SettingsManager.shared
        let previous = settings.isServiceEnabled("TickMock")
        settings.setServiceEnabled("TickMock", false)
        defer { settings.setServiceEnabled("Mock", previous) }

        let player = PlayerService()
        let service = MockScrobbleService(serviceName: "TickMock")
        service.authState = .connected(username: "testuser")
        let coordinator = try self.makeCoordinator(player: player, service: service)

        coordinator.startMonitoring()
        defer { coordinator.stopMonitoring() }

        player.currentTrack = TestFixtures.makeSong(id: "track-a", title: "Track A")
        player.state = .playing
        try? await Task.sleep(for: .milliseconds(200))

        #expect(!coordinator.isCountingPlayTime)
    }

    @Test("The tick runs while a connected service is tracking, and stops on pause")
    func tickFollowsTracking() async throws {
        let settings = SettingsManager.shared
        let previous = settings.isServiceEnabled("TickMock")
        settings.setServiceEnabled("TickMock", true)
        defer { settings.setServiceEnabled("Mock", previous) }

        let player = PlayerService()
        let service = MockScrobbleService(serviceName: "TickMock")
        service.authState = .connected(username: "testuser")
        let coordinator = try self.makeCoordinator(player: player, service: service)

        coordinator.startMonitoring()
        defer { coordinator.stopMonitoring() }

        player.currentTrack = TestFixtures.makeSong(id: "track-a", title: "Track A")
        player.state = .playing
        for _ in 0 ..< 50 where !coordinator.isCountingPlayTime {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.isCountingPlayTime)

        player.state = .paused
        for _ in 0 ..< 50 where coordinator.isCountingPlayTime {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!coordinator.isCountingPlayTime)
    }
}
