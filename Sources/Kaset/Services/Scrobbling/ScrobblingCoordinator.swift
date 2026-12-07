import Foundation
import Observation

/// Bridges PlayerService to scrobbling backends.
/// Polls PlayerService at 500ms intervals (matching NotificationService pattern),
/// tracks accumulated play time, and triggers scrobbles when thresholds are met.
@MainActor
@Observable
final class ScrobblingCoordinator {
    // MARK: - Dependencies

    private let playerService: PlayerService
    private let settingsManager: SettingsManager
    /// All registered scrobbling service backends.
    let services: [any ScrobbleServiceProtocol]
    private let logger = DiagnosticsLogger.scrobbling

    /// The offline scrobble queue.
    let queue: ScrobbleQueue

    // MARK: - Tracking State

    /// The video ID of the track currently being tracked.
    private var currentTrackVideoId: String?

    /// Title of the track currently being tracked (for change detection when videoId is stale).
    private var currentTrackTitle: String?

    /// Artist of the track currently being tracked (for change detection when videoId is stale).
    private var currentTrackArtist: String?

    /// Snapshot of the tracked Song at the time tracking started (for finalization).
    private var trackedSong: Song?

    /// When the current track started playing (for scrobble timestamp).
    private var trackStartTime: Date?

    /// Accumulated play time in seconds (only counts actual playback).
    private var accumulatedPlayTime: TimeInterval = 0

    /// Last observed progress value (for detecting seeks/pauses).
    private var lastProgress: TimeInterval = 0

    /// Last time we recorded a progress update.
    private var lastProgressTime: Date?

    /// Whether this track has already been scrobbled.
    private var hasScrobbled = false

    /// Whether "now playing" has been sent for this track.
    private var hasSentNowPlaying = false

    /// The player's transitions, consumed while monitoring.
    nonisolated(unsafe) private var transitionsTask: Task<Void, Never>?

    /// The play-time tick. It exists only while a track is being tracked *and* a service is enabled
    /// and connected, because counting play time is the only thing that needs a clock.
    nonisolated(unsafe) private var progressTask: Task<Void, Never>?

    /// Queue flush task, cancelled in deinit.
    nonisolated(unsafe) private var flushTask: Task<Void, Never>?

    /// Now-playing tasks, cancelled in stopMonitoring/deinit.
    nonisolated(unsafe) private var nowPlayingTasks: [Task<Void, Never>] = []

    /// Whether the coordinator is actively monitoring.
    private(set) var isMonitoring = false

    // MARK: - Init

    /// Creates a ScrobblingCoordinator.
    /// - Parameters:
    ///   - playerService: The player service to monitor.
    ///   - settingsManager: Settings manager for threshold configuration.
    ///   - services: Scrobbling service backends to fan out scrobbles to.
    ///   - queue: Persistent scrobble queue (injectable for testing).
    init(
        playerService: PlayerService,
        settingsManager: SettingsManager = .shared,
        services: [any ScrobbleServiceProtocol],
        queue: ScrobbleQueue = ScrobbleQueue()
    ) {
        self.playerService = playerService
        self.settingsManager = settingsManager
        self.services = services
        self.queue = queue
    }

    deinit {
        transitionsTask?.cancel()
        progressTask?.cancel()
        flushTask?.cancel()
        nowPlayingTasks.forEach { $0.cancel() }
    }

    // MARK: - Service Helpers

    /// Whether any registered service is both enabled in settings and connected.
    private var hasAnyEnabledConnectedService: Bool {
        self.services.contains { service in
            self.settingsManager.isServiceEnabled(service.serviceName) && service.authState.isConnected
        }
    }

    /// All services that are currently enabled in settings and authenticated.
    private var enabledConnectedServices: [any ScrobbleServiceProtocol] {
        self.services.filter { service in
            self.settingsManager.isServiceEnabled(service.serviceName) && service.authState.isConnected
        }
    }

    // MARK: - Lifecycle

    /// Starts monitoring PlayerService for scrobble-worthy events.
    func startMonitoring() {
        guard !self.isMonitoring else { return }
        self.isMonitoring = true
        self.logger.info("Scrobbling coordinator started monitoring")

        self.startTransitions()
        self.startQueueFlush()
    }

    /// Stops monitoring and cancels all tasks.
    func stopMonitoring() {
        self.transitionsTask?.cancel()
        self.transitionsTask = nil
        self.stopProgressTick()
        self.flushTask?.cancel()
        self.flushTask = nil
        self.nowPlayingTasks.forEach { $0.cancel() }
        self.nowPlayingTasks.removeAll()
        self.isMonitoring = false
        self.logger.info("Scrobbling coordinator stopped monitoring")
    }

    /// Restores authentication state from persistent storage on app launch.
    func restoreAuthState() {
        for service in self.services {
            service.restoreSession()

            // Re-enable restored sessions only for first run/migration scenarios where
            // no explicit per-service preference exists yet (e.g., after reinstall).
            if service.authState.isConnected,
               !self.settingsManager.hasExplicitServicePreference(service.serviceName)
            {
                self.settingsManager.setServiceEnabled(service.serviceName, true)
                self.logger.info("Enabled \(service.serviceName) scrobbling after restoring session")
            }
        }
    }

    // MARK: - Polling

    /// Consumes the player's transitions: a new track, a play, a pause, a metadata change.
    ///
    /// The 500 ms loop this replaces did the same work from a clock, whether or not the player had
    /// moved. A transition is only delivered when something actually changed.
    private func startTransitions() {
        self.transitionsTask?.cancel()
        self.transitionsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // The player may already be playing when monitoring starts: no transition follows, so the
            // current snapshot is handled once.
            self.handle(self.playerService.transitionSnapshot)
            for await transition in self.playerService.trackTransitions() {
                guard !Task.isCancelled else { return }
                self.handle(transition)
            }
        }
    }

    /// Track start, finalize and "now playing", from one player transition.
    private func handle(_ transition: PlayerTransition) {
        guard self.hasAnyEnabledConnectedService else {
            // Nothing is switched on: no tracking, and above all no tick.
            self.stopProgressTick()
            return
        }

        guard let track = self.playerService.currentTrack else {
            if self.currentTrackVideoId != nil {
                self.finalizeCurrentTrack()
            }
            self.stopProgressTick()
            return
        }

        let videoIdChanged = track.videoId != self.currentTrackVideoId
        // Also detected by title and artist, for the natural transitions where the video ID is
        // carried over while the track underneath changes.
        let metadataChanged = self.currentTrackVideoId != nil
            && (track.title != self.currentTrackTitle || track.artistsDisplay != self.currentTrackArtist)

        if videoIdChanged || metadataChanged {
            self.finalizeCurrentTrack()
            self.startTrackingNewTrack(track)
        }

        if transition.isPlaying {
            if !self.hasSentNowPlaying {
                self.sendNowPlaying(track)
            }
            self.startProgressTick()
        } else {
            self.lastProgressTime = nil
            self.stopProgressTick()
        }
    }

    /// Whether the play-time tick is running. Internal so a test can assert that nothing switched on
    /// means no timer at all.
    var isCountingPlayTime: Bool {
        self.progressTask != nil
    }

    /// Starts the play-time tick, at most once, and only when there is a reason for it.
    private func startProgressTick() {
        guard self.progressTask == nil, self.hasAnyEnabledConnectedService else { return }
        self.progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.hasAnyEnabledConnectedService, self.playerService.isPlaying else {
                    self.stopProgressTick()
                    return
                }
                self.tickProgress()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func stopProgressTick() {
        self.progressTask?.cancel()
        self.progressTask = nil
    }

    /// One play-time sample. The accumulation rules are unchanged — positive deltas under two seconds
    /// of progress and under two seconds of wall clock — so the thresholds land on the same second.
    private func tickProgress() {
        guard let track = self.playerService.currentTrack else { return }
        let progress = self.playerService.progress

        if track.videoId == self.currentTrackVideoId,
           self.hasScrobbled,
           progress < self.lastProgress - 5.0
        {
            // Same track, progress jumped back a long way: a replay, not a seek.
            self.finalizeCurrentTrack()
            self.startTrackingNewTrack(track)
        }

        self.accumulatePlayTime(progress: progress)

        if !self.hasScrobbled {
            self.checkScrobbleThreshold(track: track, duration: self.playerService.duration)
        }
    }

    // MARK: - Track Lifecycle

    private func startTrackingNewTrack(_ track: Song) {
        self.currentTrackVideoId = track.videoId
        self.currentTrackTitle = track.title
        self.currentTrackArtist = track.artistsDisplay
        self.trackedSong = track
        self.trackStartTime = Date()
        self.accumulatedPlayTime = 0
        self.lastProgress = self.playerService.progress
        self.lastProgressTime = Date()
        self.hasScrobbled = false
        self.hasSentNowPlaying = false
        self.logger.debug("Started tracking: \(track.title) by \(track.artistsDisplay)")
    }

    private func finalizeCurrentTrack() {
        // Nothing to finalize if no track was being tracked
        guard self.currentTrackVideoId != nil else { return }

        // Final threshold check before discarding accumulated play time
        if !self.hasScrobbled, let song = self.trackedSong {
            let duration = song.duration ?? self.playerService.duration
            self.checkScrobbleThreshold(track: song, duration: duration)
        }

        self.logger.debug("Finalized track (accumulated: \(String(format: "%.1f", self.accumulatedPlayTime))s, scrobbled: \(self.hasScrobbled))")

        // Reset tracking state
        self.currentTrackVideoId = nil
        self.currentTrackTitle = nil
        self.currentTrackArtist = nil
        self.trackedSong = nil
        self.trackStartTime = nil
        self.accumulatedPlayTime = 0
        self.lastProgress = 0
        self.lastProgressTime = nil
        self.hasScrobbled = false
        self.hasSentNowPlaying = false
    }

    // MARK: - Play Time Accumulation

    private func accumulatePlayTime(progress: TimeInterval) {
        guard let lastTime = self.lastProgressTime else {
            self.lastProgress = progress
            self.lastProgressTime = Date()
            return
        }

        let now = Date()
        let wallClockDelta = now.timeIntervalSince(lastTime)
        let progressDelta = progress - self.lastProgress

        // Only count positive, small deltas (< 2s wall clock) to ignore seeks
        // A normal 500ms poll should show ~0.5s of progress
        if progressDelta > 0, progressDelta < 2.0, wallClockDelta < 2.0 {
            self.accumulatedPlayTime += progressDelta
        }

        self.lastProgress = progress
        self.lastProgressTime = now
    }

    // MARK: - Scrobble Threshold

    private func checkScrobbleThreshold(track: Song, duration: TimeInterval) {
        // Last.fm requires tracks to be at least 30 seconds long, but duration can be
        // temporarily unknown (0) while metadata is still loading.
        if duration > 0, duration < 30 {
            return
        }

        let percentThreshold = self.settingsManager.scrobblePercentThreshold
        let minSeconds = self.settingsManager.scrobbleMinSeconds

        // Scrobble when: accumulatedPlayTime >= duration * threshold OR >= minSeconds
        let thresholdMet: Bool = if duration > 0 {
            self.accumulatedPlayTime >= duration * percentThreshold
                || self.accumulatedPlayTime >= minSeconds
        } else {
            self.accumulatedPlayTime >= minSeconds
        }

        if thresholdMet {
            self.hasScrobbled = true

            guard let startTime = self.trackStartTime else { return }

            let scrobbleTrack = ScrobbleTrack(from: track, timestamp: startTime)
            self.queue.enqueue(scrobbleTrack)
            self.logger.info("Scrobble threshold met for: \(track.title) (accumulated: \(String(format: "%.1f", self.accumulatedPlayTime))s)")

            // Try to flush immediately so Recent Tracks updates quickly instead of
            // waiting for the next periodic 30s flush tick.
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.flushQueue()
            }
        }
    }

    // MARK: - Now Playing

    private func sendNowPlaying(_ track: Song) {
        self.hasSentNowPlaying = true

        guard let startTime = self.trackStartTime else { return }

        let scrobbleTrack = ScrobbleTrack(from: track, timestamp: startTime)

        // Cancel any in-flight now-playing tasks from a previous track
        self.nowPlayingTasks.forEach { $0.cancel() }
        self.nowPlayingTasks.removeAll()

        // Send now-playing to all enabled+connected services
        for service in self.enabledConnectedServices {
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await service.updateNowPlaying(scrobbleTrack)
                } catch is CancellationError {
                    // Expected when coordinator stops or track changes
                } catch {
                    self.logger.debug("Now playing update failed for \(service.serviceName) (non-critical): \(error.localizedDescription)")
                }
            }
            self.nowPlayingTasks.append(task)
        }
    }

    // MARK: - Queue Flush

    private func startQueueFlush() {
        self.flushTask?.cancel()
        self.flushTask = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))

                guard !Task.isCancelled else { return }
                // A service connected since the last tick: start tracking the track already playing.
                if self.currentTrackVideoId == nil {
                    self.handle(self.playerService.transitionSnapshot)
                }
                await self.flushQueue()
            }
        }
    }

    /// Flushes pending scrobbles from the queue to all enabled services.
    /// Services deduplicate naturally (e.g., Last.fm ignores duplicate artist+track+timestamp).
    func flushQueue() async {
        guard self.hasAnyEnabledConnectedService else { return }
        guard !self.queue.isEmpty else { return }

        // Prune expired entries first
        self.queue.pruneExpired()

        let batch = self.queue.dequeue(limit: 50)
        guard !batch.isEmpty else { return }

        self.logger.debug("Flushing \(batch.count) scrobbles from queue")

        // Submit to all enabled+connected services. Services deduplicate, so
        // re-submitting to a service that already accepted is safe (Option A).
        var acceptedIds = Set<UUID>()

        for service in self.enabledConnectedServices {
            do {
                let results = try await service.scrobble(batch)

                let accepted = results.filter(\.accepted)
                if !accepted.isEmpty {
                    acceptedIds.formUnion(accepted.map(\.track.id))
                    self.logger.info("Flushed \(accepted.count)/\(batch.count) scrobbles to \(service.serviceName)")
                }

                // Log rejected scrobbles
                let rejected = results.filter { !$0.accepted }
                for result in rejected {
                    self.logger.warning("Scrobble rejected by \(service.serviceName): \(result.track.title) - \(result.errorMessage ?? "unknown reason")")
                }
            } catch is CancellationError {
                return
            } catch let error as ScrobbleError {
                switch error {
                case .rateLimited:
                    self.logger.warning("\(service.serviceName) rate limited during flush, will retry next cycle")
                case .sessionExpired:
                    self.logger.warning("\(service.serviceName) session expired during flush, scrobbles kept in queue")
                default:
                    self.logger.error("\(service.serviceName) flush failed: \(error.localizedDescription)")
                }
            } catch {
                self.logger.error("\(service.serviceName) flush failed with unexpected error: \(error.localizedDescription)")
            }
        }

        // Only mark accepted tracks as completed; rejected tracks remain in the queue for retry.
        if !acceptedIds.isEmpty {
            self.queue.markCompleted(acceptedIds)
        }
    }
}
