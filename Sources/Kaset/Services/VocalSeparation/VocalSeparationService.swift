import Foundation
import Observation

/// Runs vocal separation for the playing track and plays the adjustable vocal/music mix.
///
/// The model is downloaded on demand, the track's audio is fetched through the player endpoint, and
/// HTDemucs runs on Core ML in overlapping 7.8 s segments. Segments are handed to the mix as they
/// finish, so the balance turns on after the first few segments instead of after the whole track;
/// the rest separates while the song plays. Stems are cached per track when separation completes.
/// While vocal balance is on, the mix plays through `AVAudioEngine` and the hidden WebView is kept
/// inaudible at a tiny volume but keeps playing, so its clock, queue and lyrics stay the authority.
/// The WebView cannot be muted or set to zero: WebKit pauses silent media when the app is inactive.
///
/// See docs/adr/0081-vocal-separation.md.
@MainActor
@Observable
final class VocalSeparationService {
    /// What the button is doing: idle, fetching the model, preparing the song, separating it, or
    /// playing the adjustable mix.
    enum Phase: Equatable {
        case idle
        case downloadingModel(progress: Double?)
        case preparingAudio
        case separating(progress: Double?)
        case active
    }

    /// Size of the model download in megabytes, for the download prompt.
    static var modelDownloadMegabytes: Int {
        Int((Double(VocalSeparationModelStore.totalBytes) / 1_048_576).rounded())
    }

    private(set) var phase: Phase = .idle
    private(set) var errorMessage: String?
    private(set) var isModelInstalled: Bool
    private(set) var activeVideoId: String?

    /// Vocal/music balance: 0 is music only, 0.5 the original mix, 1 vocals only.
    var balance: Double {
        didSet { self.playback.setBalance(self.balance) }
    }

    var isActive: Bool {
        self.phase == .active
    }

    /// Whether the service is downloading or separating and the button cancels instead.
    var isWorking: Bool {
        switch self.phase {
        case .downloadingModel, .preparingAudio, .separating: true
        case .idle, .active: false
        }
    }

    private let playerService: PlayerService
    private let client: any YTMusicClientProtocol
    private let modelStore: VocalSeparationModelStore
    private let stemCache: VocalSeparationStemCache
    private let playback = VocalSeparationPlayback()
    private var loadedModel: HTDemucsModel?
    private var workTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var stream: VocalStemStream?
    /// The app volume the WebView was muted at, so a volume change can be followed.
    private var mutedAtVolume: Double?
    /// The track the balance belongs to: a new song starts at the original mix again.
    private var balanceVideoId: String?
    /// Whether separation has reached the end of the track (or stopped producing audio).
    private var separationFinished = false
    /// Whether the WebView is currently carrying the sound because separation has not reached the
    /// play position yet.
    private var waitingForStems = false
    /// The WebView's playback time, smoothed between its ten-per-second reports.
    private var clock = VocalPlaybackClock()
    /// Consecutive sync ticks the engine has been off the clock, so one late report is no re-seek.
    private var syncMisses = 0
    /// The last WebView time report, to notice when the lyrics poll has been stopped.
    private var lastReportedMs: Int?
    private var lastReportChangeAt: ContinuousClock.Instant?
    private let logger = DiagnosticsLogger.vocalSeparation

    init(
        playerService: PlayerService,
        client: any YTMusicClientProtocol,
        modelStore: VocalSeparationModelStore = VocalSeparationModelStore(),
        stemCache: VocalSeparationStemCache = VocalSeparationStemCache()
    ) {
        self.playerService = playerService
        self.client = client
        self.modelStore = modelStore
        self.stemCache = stemCache
        // A model of an older app version is deleted here, before anything reads the store.
        modelStore.removeOutdated()
        self.isModelInstalled = modelStore.isInstalled()
        self.balance = VocalBalanceGains.original
    }

    /// The button: starts vocal balance, or stops it (or cancels the work) when it is not idle.
    func toggle() {
        if self.phase == .idle {
            Task { await self.activate() }
        } else {
            self.deactivate()
        }
    }

    /// Prepares the playing track and turns the balance on.
    func activate() async {
        guard let videoId = self.playerService.currentTrack?.videoId, !videoId.isEmpty else { return }
        guard self.phase == .idle else { return }
        self.errorMessage = nil
        self.workTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.prepareAndStart(videoId: videoId)
        }
        self.workTask = task
        await task.value
    }

    /// Stops vocal balance, cancels work in progress and gives the WebView its sound back.
    func deactivate() {
        self.workTask?.cancel()
        self.workTask = nil
        self.syncTask?.cancel()
        self.syncTask = nil
        let hadSound = self.phase == .active || self.activeVideoId != nil || self.waitingForStems
        self.playback.stop()
        if hadSound {
            self.restoreWebViewVolume()
        }
        self.activeVideoId = nil
        self.errorMessage = nil
        self.stream = nil
        self.waitingForStems = false
        self.separationFinished = false
        self.resetClock()
        if self.phase != .idle {
            self.logger.info("Vocal balance stopped")
        }
        self.phase = .idle
    }

    // MARK: - Preparation

    private func prepareAndStart(videoId: String) async {
        // The slider belongs to one song: a new track starts at the centre (the original mix).
        if self.balanceVideoId != videoId {
            self.balance = VocalBalanceGains.original
            self.balanceVideoId = videoId
        }
        do {
            try Task.checkCancellation()
            if let cached = self.stemCache.stems(for: videoId) {
                // The slider opens on the click; the cached stems load behind it and the engine
                // takes over as soon as they are in memory.
                self.phase = .active
                let stream = try await Self.loadStream(from: cached)
                try Task.checkCancellation()
                guard self.playerService.currentTrack?.videoId == videoId else {
                    self.phase = .idle
                    return
                }
                self.stream = stream
                self.separationFinished = true
                try self.startStreamingPlayback(videoId: videoId, stream: stream)
                return
            }

            if !self.modelStore.isInstalled() {
                self.phase = .downloadingModel(progress: 0)
                self.logger.info("Downloading the vocal separation model")
                try await self.modelStore.download { [weak self] progress in
                    Task { @MainActor in
                        guard let self, case .downloadingModel = self.phase else { return }
                        self.phase = .downloadingModel(progress: progress)
                    }
                }
                self.isModelInstalled = true
            }
            try Task.checkCancellation()

            self.phase = .preparingAudio
            let audioURL = try await self.client.getAudioStreamURL(videoId: videoId)
            try Task.checkCancellation()
            let client = self.client
            let audio = try await VocalSeparationAudioDecoder.fetchPCM(url: audioURL) {
                try? await client.getAudioStreamURL(videoId: videoId)
            }
            try Task.checkCancellation()
            guard self.playerService.currentTrack?.videoId == videoId else {
                self.phase = .idle
                return
            }

            let model = try await self.model()
            try Task.checkCancellation()
            guard self.playerService.currentTrack?.videoId == videoId else {
                self.phase = .idle
                return
            }

            let stream = VocalStemStream(totalSamples: audio[0].count)
            self.stream = stream
            self.separationFinished = false
            self.phase = .separating(progress: 0)
            self.logger.info("Separating vocals for \(videoId): \(audio[0].count) frames")
            let stems = try await HTDemucsDSP.separate(
                audio: audio,
                model: model,
                progress: { [weak self] progress in
                    Task { @MainActor in
                        guard let self, case .separating = self.phase else { return }
                        self.phase = .separating(progress: progress)
                    }
                },
                stemsAvailable: { [weak self] range, vocals, instrumental in
                    stream.append(range: range, vocals: vocals, instrumental: instrumental)
                    await self?.stemsBecameAvailable(videoId: videoId, stream: stream)
                }
            )
            try Task.checkCancellation()
            self.separationFinished = true
            self.logger.info("Separation finished for \(videoId)")

            // The stems stay useful for the next visit: write them once the song is playing.
            let cache = self.stemCache
            Task.detached(priority: .utility) {
                do {
                    try cache.save(vocals: stems.vocals, instrumental: stems.instrumental, videoId: videoId)
                } catch {
                    DiagnosticsLogger.vocalSeparation.error(
                        "Saving separated stems failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
        } catch is CancellationError {
            self.phase = .idle
        } catch {
            self.logger.error("Vocal separation failed: \(error.localizedDescription, privacy: .public)")
            self.syncTask?.cancel()
            self.syncTask = nil
            self.playback.stop()
            self.restoreWebViewVolume()
            self.activeVideoId = nil
            self.stream = nil
            self.waitingForStems = false
            self.separationFinished = false
            self.resetClock()
            self.errorMessage = error.localizedDescription
            self.phase = .idle
        }
    }

    /// Starts the mix as soon as separation has produced enough audio ahead of the song.
    private func stemsBecameAvailable(videoId: String, stream: VocalStemStream) {
        guard self.stream === stream, self.phase != .active, self.activeVideoId == nil else { return }
        guard self.playerService.currentTrack?.videoId == videoId else { return }
        let lead = HTDemucsDSP.segmentSamples * 2
        let webSamples = Int((Double(self.playerService.currentTimeMs) / 1000 * Double(HTDemucsDSP.sampleRate)).rounded())
        let target = min(stream.totalSamples, max(lead, webSamples + lead))
        guard stream.availableSamples >= target else { return }
        do {
            try self.startStreamingPlayback(videoId: videoId, stream: stream)
        } catch {
            self.logger.error("Vocal balance playback failed: \(error.localizedDescription, privacy: .public)")
            self.errorMessage = error.localizedDescription
            self.workTask?.cancel()
        }
    }

    private func model() async throws -> HTDemucsModel {
        if let loadedModel {
            return loadedModel
        }
        let model = try await self.modelStore.loadModel()
        self.loadedModel = model
        return model
    }

    /// Loads cached stems from disk into a stream whose samples are all available.
    ///
    /// The two files are read at the same time and their samples become the stream's buffers as
    /// they are (no second copy), so the slider appears without waiting for disk and decode work.
    private nonisolated static func loadStream(
        from stems: VocalSeparationStemCache.Stems
    ) async throws -> VocalStemStream {
        async let vocals = VocalSeparationStemCache.readStereo(from: stems.vocalsURL)
        async let instrumental = VocalSeparationStemCache.readStereo(from: stems.instrumentalURL)
        return try await VocalStemStream(stems: vocals, instrumental: instrumental)
    }

    private func startStreamingPlayback(videoId: String, stream: VocalStemStream) throws {
        // Silences the WebView first; the engine becomes the audible signal from here.
        SingletonPlayerWebView.shared.setInaudiblePlayback(true, appVolume: self.playerService.volume)
        self.mutedAtVolume = self.playerService.volume
        self.resetClock()
        let now = ContinuousClock.now
        let position = self.clock.update(
            timeMs: self.playerService.currentTimeMs,
            isPlaying: self.playerService.isPlaying,
            at: now
        )
        self.lastReportedMs = self.playerService.currentTimeMs
        self.lastReportChangeAt = now
        do {
            self.playback.load(stream: stream)
            self.playback.setBalance(self.balance)
            self.playback.setVolume(self.playerService.volume)
            if self.playerService.isPlaying {
                try self.playback.play(from: position)
            }
        } catch {
            self.playback.stop()
            self.restoreWebViewVolume()
            throw error
        }
        // The lyrics poll is what reports playback position (`currentTimeMs`), which is the clock
        // the engine follows — also when no synced lyric sheet is on screen.
        SingletonPlayerWebView.shared.startLyricsPoll()
        self.activeVideoId = videoId
        self.waitingForStems = false
        self.phase = .active
        self.startSyncLoop()
        self.logger.info("Vocal balance on for \(videoId)")
    }

    // MARK: - Keeping the mix on the WebView's clock

    private func startSyncLoop() {
        self.syncTask?.cancel()
        self.syncTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled else { return }
                self.syncPlayback()
            }
        }
    }

    private func syncPlayback() {
        guard self.phase == .active, let stream = self.stream else { return }
        guard self.playerService.currentTrack?.videoId == self.activeVideoId else {
            self.deactivate()
            return
        }

        let now = ContinuousClock.now
        let currentMs = self.playerService.currentTimeMs
        if currentMs != self.lastReportedMs {
            self.lastReportedMs = currentMs
            self.lastReportChangeAt = now
        }
        let webSeconds = self.clock.update(
            timeMs: currentMs,
            isPlaying: self.playerService.isPlaying,
            at: now
        )

        let rate = Double(HTDemucsDSP.sampleRate)
        let webSamples = Int((webSeconds * rate).rounded())
        let margin = Int((0.15 * rate).rounded())
        // The stems cover this position when separation has already finalised it, or the track is
        // finished and this is the rest of the song.
        let covered = webSamples < stream.availableSamples - margin
            || (self.separationFinished && webSamples < stream.totalSamples)
        if !covered {
            // Separation has not reached this position yet (the listener seeked ahead): the WebView
            // plays the original song until the stems catch up.
            self.waitForStems()
            return
        }
        if self.waitingForStems {
            self.resumeAfterStems()
        }

        let volume = self.playerService.volume
        if let mutedAtVolume = self.mutedAtVolume, abs(volume - mutedAtVolume) > 0.001 {
            // The reader changed the app's volume: keep the WebView silent, follow with the engine.
            self.mutedAtVolume = volume
            SingletonPlayerWebView.shared.setInaudiblePlayback(true, appVolume: volume)
            self.playback.setVolume(volume)
        }

        if self.playerService.isPlaying {
            // A lyrics view stops the poll when no synced lyric sheet is on screen; the stems still
            // need the clock, so start it again when the reports stop.
            if let changedAt = self.lastReportChangeAt, now - changedAt > .milliseconds(500) {
                SingletonPlayerWebView.shared.startLyricsPoll()
                self.lastReportChangeAt = now
            }
            if !self.playback.isPlaying {
                self.syncMisses = 0
                do {
                    try self.playback.play(from: webSeconds)
                } catch {
                    self.failPlayback(error)
                }
            } else if abs(self.playback.currentTime - webSeconds) > 0.4 {
                // Small differences are poll latency, not drift. A real seek shows on two ticks in
                // a row; only then are the stems moved.
                self.syncMisses += 1
                if self.syncMisses >= 2 {
                    self.syncMisses = 0
                    self.logger.info(
                        "Vocal balance re-seeked the stems to \(webSeconds, format: .fixed(precision: 2)) s"
                    )
                    do {
                        try self.playback.play(from: webSeconds)
                    } catch {
                        self.failPlayback(error)
                    }
                }
            } else {
                self.syncMisses = 0
            }
        } else if self.playback.isPlaying {
            self.logger.info("Vocal balance paused the stems: the player reports paused")
            self.playback.pause()
            self.syncMisses = 0
        }
    }

    /// Drops the smoothed clock: the next tick starts from the WebView's fresh report.
    private func resetClock() {
        self.clock = VocalPlaybackClock()
        self.syncMisses = 0
        self.lastReportedMs = nil
        self.lastReportChangeAt = nil
    }

    /// Hands the sound back to the WebView while the stems for the current position are made.
    private func waitForStems() {
        if self.playback.isPlaying {
            self.playback.pause()
        }
        guard !self.waitingForStems else { return }
        self.waitingForStems = true
        self.mutedAtVolume = self.playerService.volume
        SingletonPlayerWebView.shared.setVolume(self.playerService.volume)
    }

    /// Silences the WebView again: the stems now cover the play position.
    private func resumeAfterStems() {
        self.waitingForStems = false
        self.mutedAtVolume = self.playerService.volume
        SingletonPlayerWebView.shared.setInaudiblePlayback(true, appVolume: self.playerService.volume)
    }

    private func failPlayback(_ error: Error) {
        self.logger.error("Vocal balance playback failed: \(error.localizedDescription, privacy: .public)")
        self.syncTask?.cancel()
        self.syncTask = nil
        self.workTask?.cancel()
        self.workTask = nil
        self.playback.stop()
        self.restoreWebViewVolume()
        self.activeVideoId = nil
        self.stream = nil
        self.waitingForStems = false
        self.separationFinished = false
        self.resetClock()
        self.errorMessage = error.localizedDescription
        self.phase = .idle
    }

    private func restoreWebViewVolume() {
        self.mutedAtVolume = self.playerService.volume
        SingletonPlayerWebView.shared.setInaudiblePlayback(false, appVolume: self.playerService.volume)
    }
}
