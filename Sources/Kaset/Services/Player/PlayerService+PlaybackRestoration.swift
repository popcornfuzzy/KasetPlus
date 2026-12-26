import Foundation

// MARK: - Playback Restoration

@MainActor
extension PlayerService {
    /// How often the advancing position is written to the saved playback session.
    ///
    /// The observer reports about once a second, and writing the queue on each report would be a
    /// UserDefaults write per second. A restored session only has to be within a few seconds of where
    /// the song was, so the checkpoint is coarse on purpose — and a pause is written at once, because a
    /// pause is the listener saying "this is where I stopped".
    static let playbackPositionSaveInterval: Duration = .seconds(10)

    /// Updates playback state from the persistent WebView observer.
    func updatePlaybackState(isPlaying: Bool, progress: Double, duration: Double) {
        let previousProgress = self.progress

        guard !self.isRestoringPlaybackSession else {
            self.reconcileRestoredPlaybackState(
                isPlaying: isPlaying,
                progress: progress,
                duration: duration,
                previousProgress: previousProgress
            )
            return
        }

        self.applyObservedPlaybackState(
            isPlaying: isPlaying,
            progress: progress,
            duration: duration,
            previousProgress: previousProgress
        )
    }

    /// Applies a previously persisted playback session in a paused, resume-ready state.
    func applyRestoredPlaybackSession(
        queue: [Song],
        currentIndex: Int,
        progress: TimeInterval,
        duration: TimeInterval,
        manualQueueCount: Int = 0,
        tunerChips: [QueueTunerChip] = [],
        activeTunerId: String? = nil,
        mixContinuationToken: String? = nil
    ) {
        guard let originalSong = queue[safe: currentIndex] else { return }

        // Legacy sessions may hold video tracks; resolve them to their song variants on restore.
        let preparedQueue = self.normalizedVariants(queue)
        let preferredVideoId = self.audioPreferredVariant(originalSong).videoId
        let preparedIndex = preparedQueue.firstIndex(where: { $0.videoId == preferredVideoId })
            ?? min(currentIndex, preparedQueue.count - 1)
        guard let currentSong = preparedQueue[safe: preparedIndex] else { return }

        self.clearRestoredPlaybackSessionState()
        self.clearForwardSkipNavigationStack()
        self.queue = preparedQueue
        self.currentIndex = preparedIndex
        // Restored after the index, because its observer trims the count for the move it sees.
        self.manualQueueCount = max(0, min(manualQueueCount, max(0, preparedQueue.count - preparedIndex - 1)))
        self.currentTrack = currentSong
        self.currentTrackVideoVariant = self.preferAudioVersions
            ? self.variantMatcher.videoVariant(of: currentSong)
            : nil
        self.pendingPlayVideoId = currentSong.videoId
        self.currentTrackHasVideo = currentSong.isVideoVariant
            || self.currentTrackVideoVariant != nil
            || (currentSong.hasVideo ?? false)
        self.songNearingEnd = false
        self.isKasetInitiatedPlayback = false

        let resolvedDuration = max(duration, currentSong.duration ?? 0)
        let clampedProgress = self.clampedRestoredProgress(progress, duration: resolvedDuration)

        self.progress = clampedProgress
        self.duration = resolvedDuration
        self.state = .paused
        self.pendingRestoredSeek = clampedProgress
        self.isPendingRestoredLoadDeferred = true

        if let tokens = currentSong.feedbackTokens {
            self.currentTrackFeedbackTokens = tokens
            self.currentTrackInLibrary = currentSong.isInLibrary ?? false
            self.currentTrackLikeStatus = currentSong.likeStatus ?? .indifferent
        } else {
            self.resetTrackStatus()
        }

        // Seed the SongLikeStatusManager cache from the persisted song's likeStatus
        // so that fetchSongMetadata won't overwrite it with a parsed .indifferent default.
        if let persistedLikeStatus = currentSong.likeStatus, persistedLikeStatus != .indifferent {
            SongLikeStatusManager.shared.setStatus(persistedLikeStatus, for: currentSong.videoId)
            self.currentTrackLikeStatus = persistedLikeStatus
        }

        // SongLikeStatusManager cache is the most up-to-date source for like status
        if let cachedStatus = SongLikeStatusManager.shared.status(for: currentSong.videoId) {
            self.currentTrackLikeStatus = cachedStatus
        }

        // The restored queue is still the automix the listener tuned, so its row comes back with it,
        // along with the continuation that keeps the mix loading past the songs that were saved.
        self.restoreQueueTunerChips(tunerChips, activeTunerId: activeTunerId)
        self.mixContinuationToken = mixContinuationToken

        // Resolve the song variants of the upcoming entries ahead of their playback.
        self.resolveUpcomingVariants()

        // At app launch the cache may be empty and the persisted song may lack likeStatus.
        // Fetch metadata from the API to get the correct like status.
        Task { [videoId = currentSong.videoId] in
            await self.fetchSongMetadata(videoId: videoId)
        }
    }

    /// Clears one-shot state used while reconciling a restored playback session.
    func clearRestoredPlaybackSessionState() {
        self.pendingRestoredSeek = nil
        self.isPendingRestoredLoadDeferred = false
        self.isRestoringPlaybackSession = false
        self.shouldAutoResumeAfterRestoredLoad = false
    }

    /// Starts loading a restored session into the WebView without discarding the saved seek target.
    func beginRestoredPlaybackLoad(autoResumeAfterSeek: Bool) {
        self.isPendingRestoredLoadDeferred = false
        self.isRestoringPlaybackSession = true
        self.shouldAutoResumeAfterRestoredLoad = autoResumeAfterSeek

        if autoResumeAfterSeek {
            self.state = .loading
        }
    }

    /// Whether the pending track must be loaded into the WebView before playback can resume.
    ///
    /// A page Kaset preloaded for the track is the case this is really about: it counts as loaded, so
    /// the resume plays it instead of navigating — which is exactly the wait the preload removes. A
    /// preload that has not finished does not count, and takes the ordinary load instead.
    var shouldLoadPendingVideoBeforePlayback: Bool {
        guard let pendingPlayVideoId = self.pendingPlayVideoId else { return false }
        return !SingletonPlayerWebView.shared.canPlay(videoId: pendingPlayVideoId)
    }

    /// The position a restored, not-yet-resumed session should begin from, or `nil` when there is no
    /// deferred session (a normal play starts at the beginning).
    ///
    /// A restored session's track is preloaded into the WebView before the user asks for it, and this
    /// is what the page is pointed at: beginning *there* is what makes the first press of play start
    /// the song where the user left off, rather than starting at zero and being corrected afterwards.
    var deferredResumePosition: TimeInterval? {
        guard self.isPendingRestoredLoadDeferred,
              let position = self.pendingRestoredSeek,
              position >= 1
        else { return nil }
        return position
    }
}

private extension PlayerService {
    func applyObservedPlaybackState(
        isPlaying: Bool,
        progress: Double,
        duration: Double,
        previousProgress: TimeInterval
    ) {
        let clockOffset = Double(self.webViewClockOffsetMs) / 1000
        let displayedProgress = max(0, progress - clockOffset)

        // A pause the reader asked for while the page was loading outranks the page's own report:
        // YouTube Music may start the track before the pause script reaches it, and that report must
        // not turn the transport back on. The page-side poll keeps it paused until a command replaces
        // the intent (see `cancelPendingPauseIntent()`).
        if self.pauseWhenPageReady {
            self.progress = displayedProgress
            self.duration = duration
            if isPlaying {
                SingletonPlayerWebView.shared.pauseWhenReady()
            }
            if self.state != .paused {
                self.state = .paused
            }
            return
        }

        let wasPlaying = self.state == .playing
        self.progress = displayedProgress
        self.duration = duration

        if isPlaying {
            self.state = .playing
        } else if self.state == .playing {
            self.state = .paused
        }

        // Detect when song is about to end (within last 4 seconds).
        // Background playback can deliver sparse progress updates, so relying on a single
        // threshold crossing can miss the near-end marker entirely.
        if duration > 0, progress >= duration - 4 {
            self.songNearingEnd = true
        }

        self.checkpointPlaybackPosition(isPlaying: isPlaying, wasPlaying: wasPlaying)
    }

    /// Writes where the song has got to, so a launch that never reaches a normal quit still restores
    /// the position the listener left rather than the one the queue last changed at.
    func checkpointPlaybackPosition(isPlaying: Bool, wasPlaying: Bool) {
        guard self.duration > 0 else { return }

        let didPause = wasPlaying && !isPlaying
        if !didPause,
           let lastSave = self.lastPlaybackPositionSaveInstant,
           ContinuousClock.now - lastSave < Self.playbackPositionSaveInterval
        {
            return
        }

        self.lastPlaybackPositionSaveInstant = ContinuousClock.now
        self.saveQueueForPersistence(isCheckpoint: true)
    }

    func reconcileRestoredPlaybackState(
        isPlaying: Bool,
        progress: Double,
        duration: Double,
        previousProgress: TimeInterval
    ) {
        let resolvedDuration = self.resolveRestoredDuration(from: duration)
        let decision = Self.restoredPlaybackDecision(.init(
            pendingSeek: self.pendingRestoredSeek,
            autoResume: self.shouldAutoResumeAfterRestoredLoad,
            isPlaying: isPlaying,
            resolvedDuration: resolvedDuration,
            observedProgress: progress,
            previousProgress: previousProgress
        ))
        self.applyRestoredPlaybackDecision(decision)
    }

    func resolveRestoredDuration(from duration: Double) -> TimeInterval {
        let resolvedDuration = duration > 0 ? duration : self.duration
        self.duration = resolvedDuration
        return resolvedDuration
    }

    /// Performs a decision's steps in the order the decision gives them.
    func applyRestoredPlaybackDecision(_ decision: RestoredPlaybackDecision) {
        for step in decision.steps {
            switch step {
            case let .setProgress(value):
                self.progress = value
            case let .setState(state):
                self.state = state
            case let .seek(time):
                SingletonPlayerWebView.shared.seek(to: time)
            case .play:
                SingletonPlayerWebView.shared.play()
            case .pause:
                SingletonPlayerWebView.shared.pause()
            case .clearRestoredSession:
                self.clearRestoredPlaybackSessionState()
            }
        }
    }

    func clampedRestoredProgress(_ progress: TimeInterval, duration: TimeInterval) -> TimeInterval {
        Self.clampedRestoredProgress(progress, duration: duration)
    }
}

// MARK: - The one decision

extension PlayerService {
    /// What one report from the page means for a session that is being restored.
    ///
    /// Seven gates over four functions used to decide this, each able to return early from its own
    /// place, each writing `state`, `progress` and the WebView in its own order. The order is now
    /// data, so it can be read in one place and asserted by name. ADR 0067 has the table.
    struct RestoredPlaybackDecision: Equatable {
        enum Step: Equatable {
            case setProgress(TimeInterval)
            case setState(PlaybackState)
            case seek(TimeInterval)
            case play
            case pause
            case clearRestoredSession
        }

        let steps: [Step]
    }

    /// Everything the decision reads. Nothing else in the service is consulted.
    struct RestoredPlaybackInputs {
        var pendingSeek: TimeInterval?
        var autoResume: Bool
        var isPlaying: Bool
        var resolvedDuration: TimeInterval
        var observedProgress: Double
        var previousProgress: TimeInterval
    }

    /// How close the page has to be to the saved position to count as there.
    static let restoredPositionTolerance: TimeInterval = 1.5

    /// The decision for one report, in the order the steps are written (see ADR 0067).
    static func restoredPlaybackDecision(_ inputs: RestoredPlaybackInputs) -> RestoredPlaybackDecision {
        var steps: [RestoredPlaybackDecision.Step] = []
        let duration = inputs.resolvedDuration

        guard let pendingSeek = inputs.pendingSeek else {
            steps.append(.setProgress(inputs.observedProgress > 0 ? inputs.observedProgress : inputs.previousProgress))
            if inputs.autoResume {
                steps.append(.setState(.loading))
                if inputs.isPlaying {
                    steps.append(.clearRestoredSession)
                    steps.append(.setState(.playing))
                } else if duration > 0 {
                    steps.append(.clearRestoredSession)
                    steps.append(.play)
                }
            } else {
                steps.append(.setState(.paused))
                if !inputs.isPlaying, duration > 0 {
                    steps.append(.clearRestoredSession)
                }
            }
            return RestoredPlaybackDecision(steps: steps)
        }

        let target = clampedRestoredProgress(pendingSeek, duration: duration)
        steps.append(.setProgress(target))

        // Without a duration there is nothing to seek to and no arrival to wait for — except at a
        // zero target, which is already where it would seek to.
        guard duration > 0 || target == 0 else {
            steps.append(.setState(inputs.autoResume ? .loading : .paused))
            return RestoredPlaybackDecision(steps: steps)
        }

        let isAtTarget = abs(inputs.observedProgress - target) <= restoredPositionTolerance
        if !isAtTarget, duration > 0 {
            steps.append(.seek(target))
        }

        if inputs.autoResume {
            steps.append(.setState(.loading))
            guard isAtTarget || target == 0 else {
                if inputs.isPlaying {
                    steps.append(.pause)
                }
                return RestoredPlaybackDecision(steps: steps)
            }
            steps.append(.setProgress(isAtTarget ? inputs.observedProgress : target))
            steps.append(.clearRestoredSession)
            if inputs.isPlaying {
                steps.append(.setState(.playing))
            } else {
                steps.append(.play)
            }
        } else {
            steps.append(.setState(.paused))
            if inputs.isPlaying {
                steps.append(.pause)
            }
            guard !inputs.isPlaying, isAtTarget || target == 0 else {
                return RestoredPlaybackDecision(steps: steps)
            }
            steps.append(.setProgress(isAtTarget ? inputs.observedProgress : target))
            steps.append(.clearRestoredSession)
        }

        return RestoredPlaybackDecision(steps: steps)
    }

    static func clampedRestoredProgress(_ progress: TimeInterval, duration: TimeInterval) -> TimeInterval {
        duration > 0 ? min(max(progress, 0), duration) : max(progress, 0)
    }

}
