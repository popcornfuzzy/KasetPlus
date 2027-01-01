import Foundation
import Observation

/// Runs vocal separation for the playing track and plays the adjustable vocal/music mix.
///
/// The model is downloaded on demand. By default the WebView's own audio is captured live with a
/// Core Audio process tap and HTDemucs runs on Core ML in overlapping 7.8 s segments while the song
/// plays; the mix trails the page by ``liveDelaySeconds`` and the page clock and progress are moved
/// back by the same amount so lyrics stay in step. The page must play for the tap to capture it,
/// so it is made inaudible from the start: the song is silent while the first delayed segment
/// fills, and the clock, lyrics and progress stay at the stop position until the mix starts. The
/// Settings > Lyrics choice (default live capture) can switch to the earlier downloaded path,
/// which fetches the track's audio through the player endpoint and caches the stems.
/// Segments are handed to the mix as they finish, so the balance turns on after the first few
/// segments instead of after the whole track; the rest separates while the song plays. Stems are
/// cached per track when separation completes, on both paths: a live capture that began at the
/// start of the track writes its finished stems to the cache when it stops.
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
        /// The model download is paused by the reader; Resume continues it from the same bytes.
        case modelDownloadPaused(progress: Double?)
        case preparingAudio
        case separating(progress: Double?)
        case active
    }

    /// How the audio for separation is obtained.
    enum AudioMode: Equatable {
        /// Capture the WebView's own audio output live with a Core Audio process tap.
        case liveCapture
        /// Fetch the audio stream through the player endpoint and download it.
        case download
    }

    /// The audio source in use, from the Lyrics settings (live capture by default).
    private var audioMode: AudioMode {
        switch SettingsManager.shared.vocalSeparationAudioSource {
        case .liveCapture: .liveCapture
        case .download: .download
        }
    }

    /// How far the live mix trails the WebView: one 7.8 s segment, its inference and a safety
    /// margin. The page's clock and progress are moved back by this much while it plays.
    nonisolated static let liveDelaySeconds: Double = 12.0

    /// How long live capture may take to fill its first delayed segment before the page gets its
    /// own sound back and the downloaded stream takes over.
    nonisolated static let liveFillTimeoutSeconds: Double = 30.0

    /// How long a playing page may leave the tap without audio before the capture is given up.
    nonisolated static let liveCaptureStallSeconds: Double = 2.5

    /// How much captured audio that carries only silence means the tap is not carrying the
    /// page's sound (the system audio recording permission is missing).
    nonisolated static let liveSilenceWindowSeconds: Double = 3.0

    /// Why a live capture could not fill its first delayed segment.
    enum LiveFillFailure: String, Equatable {
        /// The tap delivered only digital silence, so it does not carry the page's sound.
        case silentCapture = "the audio tap delivered only silence"
        /// The tap stopped delivering audio while the page played.
        case stalledCapture = "the audio tap stopped delivering audio"
        /// No usable stems arrived before ``liveFillTimeoutSeconds`` (a page that stayed paused).
        case timedOut = "no separated audio arrived in time"

        var description: String { self.rawValue }
    }

    /// Whether a live capture's fill can still start the mix, or why it cannot.
    nonisolated static func liveFillFailure(
        elapsedSeconds: Double,
        capturedSeconds: Double,
        hasSignal: Bool,
        stalledSeconds: Double,
        isPlaying: Bool
    ) -> LiveFillFailure? {
        if elapsedSeconds > self.liveFillTimeoutSeconds { return .timedOut }
        // A paused page captures nothing; that is not a broken tap. The timeout ends a page that
        // never plays again.
        guard isPlaying else { return nil }
        if stalledSeconds > self.liveCaptureStallSeconds { return .stalledCapture }
        if capturedSeconds > self.liveSilenceWindowSeconds, !hasSignal { return .silentCapture }
        return nil
    }

    /// Whether a page position report shows a seek: only a fresh report can, because a stopped
    /// lyrics poll repeats the last position while the song keeps playing.
    nonisolated static func isLiveSeek(rawMs: Int, previousRawMs: Int?, expectedSeconds: Double) -> Bool {
        guard let previousRawMs, rawMs != previousRawMs else { return false }
        return abs(Double(rawMs) / 1000 - expectedSeconds) > 0.8
    }

    /// Seconds between two continuous clock readings.
    nonisolated static func elapsedSeconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> Double {
        let duration = end - start
        return Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18
    }

    /// How long the loaded model stays in memory after separation stops, so a quick restart does
    /// not load it again. High memory pressure releases it sooner.
    nonisolated static let modelRetentionSeconds: Double = 600

    /// Clock offset (ms) that keeps the visible clock at `originMs` while the page runs ahead
    /// during the live capture fill, capped at the full live delay.
    nonisolated static func liveHoldOffsetMs(rawMs: Int, originMs: Int, delayMs: Int) -> Int {
        min(delayMs, max(0, rawMs - originMs))
    }

    /// Size of the model download in megabytes, for the download prompt.
    static var modelDownloadMegabytes: Int {
        Int((Double(VocalSeparationModelStore.totalBytes) / 1_048_576).rounded())
    }

    private(set) var phase: Phase = .idle
    private(set) var errorMessage: String?
    private(set) var isModelInstalled: Bool
    private(set) var activeVideoId: String?
    /// Whether live capture holds the song silent (and the clock still) until the first separated
    /// audio is ready. The page keeps playing inaudibly so the tap can capture it.
    private(set) var isHoldingPlayback = false

    /// Vocal/music balance: 0 is music only, 0.5 the original mix, 1 vocals only.
    var balance: Double {
        didSet { self.playback.setBalance(self.balance) }
    }

    var isActive: Bool {
        self.phase == .active
    }

    /// Whether the service is downloading model, paused in that download, or separating: the
    /// edge controls stay on screen and the vocal button cancels instead of starting.
    var isWorking: Bool {
        switch self.phase {
        case .downloadingModel, .modelDownloadPaused, .preparingAudio, .separating: true
        case .idle, .active: false
        }
    }

    private let playerService: PlayerService
    private let client: any YTMusicClientProtocol
    private let modelStore: VocalSeparationModelStore
    private let stemCache: VocalSeparationStemCache
    private let playback = VocalSeparationPlayback()
    private var loadedModel: HTDemucsModel?
    /// Sleeps out the model's retention hold and releases the model when it ends or memory
    /// pressure rises.
    private var modelReleaseTask: Task<Void, Never>?
    private var workTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var stream: VocalStemStream?
    /// The live capture session while live separation is on.
    private var liveSession: VocalLiveCaptureSession?
    /// Song position (seconds) of capture frame 0 in the live stream; zero for the download path.
    private var streamOriginSeconds: Double = 0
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
    /// When live stems first fell behind the clock, so a short lag can recover before the mix stops.
    private var liveUnderrunAt: ContinuousClock.Instant?
    /// Identifies the current live restart, so a cancelled old one cannot clean up a new one.
    private var liveRestartGeneration = 0
    /// Pauses the model download in progress with URLSession resume data.
    private var downloadControl: VocalSeparationDownloadControl?
    /// Resume data of a paused model download, to continue it on Resume.
    private var downloadResumeData: Data?
    /// Progress (0...1) of the model download when it was paused, so Resume starts from it.
    private var downloadPausedProgress: Double?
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
        // A model of an older app version is deleted here, before anything reads the store; so are
        // the stems it made, which are keyed by model version and can never be read again.
        modelStore.removeOutdated()
        stemCache.removeOutdated()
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

    /// The pill's Pause button: stops the model download and keeps its bytes as resume data.
    func pauseModelDownload() {
        guard case .downloadingModel = self.phase else { return }
        self.logger.info("Pausing the vocal separation model download")
        self.downloadControl?.pause()
    }

    /// The pill's Resume button: continues a paused model download from where it stopped.
    func resumeModelDownload() {
        guard case .modelDownloadPaused = self.phase else { return }
        guard let videoId = self.playerService.currentTrack?.videoId, !videoId.isEmpty else {
            self.deactivate()
            return
        }
        self.errorMessage = nil
        self.workTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.prepareAndStart(videoId: videoId)
        }
        self.workTask = task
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
        self.liveRestartGeneration += 1
        self.workTask?.cancel()
        self.workTask = nil
        self.syncTask?.cancel()
        self.syncTask = nil
        let hadSound = self.phase != .idle || self.activeVideoId != nil || self.waitingForStems
        self.liveSession?.stop()
        self.liveSession = nil
        self.playback.stop()
        if hadSound {
            self.restoreWebViewVolume()
        }
        self.clearWebViewClockOffset()
        self.downloadControl = nil
        self.downloadResumeData = nil
        self.downloadPausedProgress = nil
        self.activeVideoId = nil
        self.errorMessage = nil
        self.stream = nil
        self.streamOriginSeconds = 0
        self.waitingForStems = false
        self.separationFinished = false
        self.scheduleModelRelease()
        self.isHoldingPlayback = false
        self.resetClock()
        if self.phase != .idle {
            self.logger.info("Vocal balance stopped")
        }
        self.phase = .idle
    }

    // MARK: - Preparation

    /// Downloads the model, showing progress in the pill. Returns `false` when the reader paused
    /// the download; the phase is then ``Phase/modelDownloadPaused(progress:)`` and the resume
    /// data is kept for Resume.
    private func downloadModel() async throws -> Bool {
        let resumeData = self.downloadResumeData
        self.downloadResumeData = nil
        let startProgress: Double? = resumeData == nil ? 0 : (self.downloadPausedProgress ?? 0)
        self.phase = .downloadingModel(progress: startProgress)
        self.logger.info("Downloading the vocal separation model")
        let control = VocalSeparationDownloadControl()
        self.downloadControl = control
        defer {
            if self.downloadControl === control {
                self.downloadControl = nil
            }
        }
        let outcome = try await self.modelStore.download(
            resumeData: resumeData,
            progress: { [weak self] progress in
                Task { @MainActor in
                    guard let self, case .downloadingModel = self.phase else { return }
                    self.phase = .downloadingModel(progress: progress)
                }
            },
            control: control
        )
        switch outcome {
        case .finished:
            self.downloadResumeData = nil
            self.downloadPausedProgress = nil
            return true
        case let .paused(pausedData, progress):
            self.downloadResumeData = pausedData
            self.downloadPausedProgress = progress
            self.phase = .modelDownloadPaused(progress: progress)
            self.logger.info(
                "Vocal separation model download paused at \(Int((progress * 100).rounded()))%"
            )
            return false
        }
    }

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
                let downloaded = try await self.downloadModel()
                guard downloaded else { return }
                self.isModelInstalled = true
            }
            try Task.checkCancellation()

            if self.audioMode == .liveCapture {
                let started = try await self.startLiveSeparation(videoId: videoId)
                if started {
                    return
                }
                self.logger.info("Live vocal capture is not available; using the downloaded stream")
            }

            self.streamOriginSeconds = 0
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
            self.scheduleModelRelease()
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
            self.liveSession?.stop()
            self.liveSession = nil
            self.playback.stop()
            self.restoreWebViewVolume()
            self.clearWebViewClockOffset()
            self.scheduleModelRelease()
            self.downloadControl = nil
            self.downloadResumeData = nil
            self.downloadPausedProgress = nil
            self.isHoldingPlayback = false
            self.phase = .idle
        } catch {
            self.logger.error("Vocal separation failed: \(error.localizedDescription, privacy: .public)")
            self.syncTask?.cancel()
            self.syncTask = nil
            self.liveSession?.stop()
            self.liveSession = nil
            self.playback.stop()
            self.restoreWebViewVolume()
            self.clearWebViewClockOffset()
            self.downloadControl = nil
            self.downloadResumeData = nil
            self.downloadPausedProgress = nil
            self.activeVideoId = nil
            self.stream = nil
            self.streamOriginSeconds = 0
            self.waitingForStems = false
            self.separationFinished = false
            self.scheduleModelRelease()
            self.isHoldingPlayback = false
            self.resetClock()
            self.errorMessage = error.localizedDescription
            self.phase = .idle
        }
    }

    // MARK: - Live capture

    /// Starts live capture from the page's current position and turns the balance on once the
    /// delayed stems cover the clock. Returns `false` when the tap cannot start or the capture
    /// cannot fill its first delayed segment, so the caller can use the downloaded stream instead.
    ///
    /// The page must keep playing for the tap to capture it, so it is made inaudible at once and
    /// the visible clock, lyrics and progress are held where the song stopped until the first
    /// delayed segment is ready. The listener hears silence for about ``liveDelaySeconds`` instead
    /// of the raw song followed by a jump back.
    private func startLiveSeparation(videoId: String) async throws -> Bool {
        // A paused page has no audio to capture: the page keeps its own sound and the downloaded
        // stream is used instead.
        guard self.playerService.isPlaying else {
            self.logger.info("Live vocal capture skipped: the page is paused")
            return false
        }
        self.phase = .separating(progress: 0)
        let model = try await self.model()
        try Task.checkCancellation()

        // The page plays at the inaudible level from the start of the capture: the listener must
        // not hear the raw song while the first segment fills.
        let volume = self.playerService.volume
        SingletonPlayerWebView.shared.setInaudiblePlayback(true, appVolume: volume)
        self.mutedAtVolume = volume
        SingletonPlayerWebView.shared.startLyricsPoll()
        // Give the page script a moment to apply the tiny volume before the tap reads it.
        try await Task.sleep(for: .milliseconds(150))
        try Task.checkCancellation()

        let originMs = self.playerService.currentTimeMs + self.playerService.webViewClockOffsetMs
        var holdOriginMs = originMs
        guard var session = try self.makeLiveSession(model: model, origin: Double(originMs) / 1000, videoId: videoId) else {
            self.restoreWebViewVolume()
            return false
        }
        self.beginLiveSession(session, origin: Double(originMs) / 1000)

        let delay = Self.liveDelaySeconds
        let delayMs = Int((delay * 1000).rounded())
        let rate = Double(HTDemucsDSP.sampleRate)
        let margin = Int((0.15 * rate).rounded())
        var waitClock = VocalPlaybackClock()
        var clockStarted = false
        let fillStart = ContinuousClock.now
        var fillStartedAt = fillStart
        var capturedFramesAtGrowth = 0
        var captureGrewAt = fillStart
        var lastReportMs: Int?
        var lastReportAt = fillStart

        while true {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(100))
            guard self.playerService.currentTrack?.videoId == videoId else {
                session.stop()
                self.liveSession = nil
                self.stream = nil
                self.streamOriginSeconds = 0
                self.separationFinished = false
                self.scheduleModelRelease()
                self.isHoldingPlayback = false
                self.restoreWebViewVolume()
                self.clearWebViewClockOffset()
                self.resetClock()
                self.phase = .idle
                return true
            }
            let now = ContinuousClock.now
            // The page's own position: the visible time plus the offset that holds it in place.
            let rawMs = self.playerService.currentTimeMs + self.playerService.webViewClockOffsetMs
            let newSeconds = Double(rawMs) / 1000
            let previousReportMs = lastReportMs
            if previousReportMs != rawMs {
                lastReportMs = rawMs
                lastReportAt = now
            }
            // The fill's clock is the lyrics poll, which a surface without synced lyrics stops;
            // without reports the clock would freeze and the position look like a seek.
            if self.playerService.isPlaying, now - lastReportAt > .milliseconds(500) {
                SingletonPlayerWebView.shared.startLyricsPoll()
                lastReportAt = now
            }

            if clockStarted,
               Self.isLiveSeek(rawMs: rawMs, previousRawMs: previousReportMs, expectedSeconds: waitClock.position(at: now)) {
                // The page seeked while the capture was still filling its first segment.
                self.logger.info("Live vocal capture restarts after a seek")
                session.stop()
                self.playerService.webViewClockOffsetMs = 0
                self.playerService.currentTimeMs = rawMs
                let restartedOrigin = newSeconds
                guard let restarted = try self.makeLiveSession(model: model, origin: restartedOrigin, videoId: videoId) else {
                    self.liveSession = nil
                    self.stream = nil
                    self.streamOriginSeconds = 0
                    self.scheduleModelRelease()
                    self.isHoldingPlayback = false
                    self.restoreWebViewVolume()
                    self.resetClock()
                    return false
                }
                session = restarted
                holdOriginMs = rawMs
                self.beginLiveSession(session, origin: restartedOrigin)
                waitClock = VocalPlaybackClock()
                clockStarted = false
                fillStartedAt = now
                capturedFramesAtGrowth = 0
                captureGrewAt = now
                continue
            }
            _ = waitClock.update(
                timeMs: rawMs,
                isPlaying: self.playerService.isPlaying,
                at: now
            )
            clockStarted = true

            // A tap that delivers nothing, or only silence, can never fill the first segment: the
            // page would stay inaudible while the song ran on. Give the page its sound back so
            // the downloaded stream can take over.
            let capturedFrames = session.capturedFrames
            if capturedFrames > capturedFramesAtGrowth {
                capturedFramesAtGrowth = capturedFrames
                captureGrewAt = now
            }
            if !self.playerService.isPlaying {
                // A paused page captures no audio; that is not the tap stalling.
                captureGrewAt = now
            }
            if let failure = Self.liveFillFailure(
                elapsedSeconds: Self.elapsedSeconds(from: fillStartedAt, to: now),
                capturedSeconds: Double(capturedFrames) / rate,
                hasSignal: session.hasAudibleAudio,
                stalledSeconds: Self.elapsedSeconds(from: captureGrewAt, to: now),
                isPlaying: self.playerService.isPlaying
            ) {
                self.logger.info(
                    "Live vocal capture cannot fill (\(failure.description, privacy: .public)); using the downloaded stream"
                )
                session.stop()
                self.liveSession = nil
                self.stream = nil
                self.streamOriginSeconds = 0
                self.separationFinished = false
                self.scheduleModelRelease()
                self.isHoldingPlayback = false
                self.restoreWebViewVolume()
                self.clearWebViewClockOffset()
                self.resetClock()
                return false
            }

            // Hold the visible clock, lyrics and progress where the song stopped until the mix
            // starts, so nothing jumps back when the first delayed segment is ready.
            let holdOffsetMs = Self.liveHoldOffsetMs(rawMs: rawMs, originMs: holdOriginMs, delayMs: delayMs)
            self.playerService.webViewClockOffsetMs = holdOffsetMs
            self.playerService.currentTimeMs = max(0, rawMs - holdOffsetMs)
            let holdSeconds = Double(holdOriginMs) / 1000
            if abs(self.playerService.progress - holdSeconds) > 0.05 {
                if self.playerService.duration > 0 {
                    self.playerService.progress = min(holdSeconds, self.playerService.duration)
                } else {
                    self.playerService.progress = holdSeconds
                }
            }

            let target = newSeconds - delay - holdSeconds
            let targetSamples = Int(max(0, target) * rate)
            guard target >= 0, session.stream.availableSamples > targetSamples + margin else { continue }

            try self.startStreamingPlayback(
                videoId: videoId,
                stream: session.stream,
                liveDelayMs: delayMs,
                alreadyInaudible: true
            )
            return true
        }
    }

    private func makeLiveSession(
        model: HTDemucsModel,
        origin: Double,
        videoId: String
    ) throws -> VocalLiveCaptureSession? {
        let trackDuration = self.playerService.duration
        let duration = trackDuration > 0 ? trackDuration : 600
        let remaining = max(1, duration - origin) + 2
        let totalSamples = Int(remaining * Double(HTDemucsDSP.sampleRate))
        // The page is already inaudible when the session starts, so the tap's samples are scaled
        // up by the tiny element volume.
        let initialGain = Float(1 / SingletonPlayerWebView.inaudiblePlaybackVolume)
        do {
            return try VocalLiveCaptureSession(
                model: model,
                originSeconds: origin,
                trackDurationSeconds: trackDuration,
                videoId: videoId,
                totalSamples: totalSamples,
                initialGain: initialGain,
                stemCache: self.stemCache,
                progress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, case .separating = self.phase else { return }
                        self.phase = .separating(progress: progress)
                    }
                }
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            self.logger.error(
                "Live vocal capture could not start: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    private func beginLiveSession(_ session: VocalLiveCaptureSession, origin: Double) {
        self.liveSession = session
        self.stream = session.stream
        self.streamOriginSeconds = origin
        self.separationFinished = false
        self.isHoldingPlayback = true
        self.phase = .separating(progress: 0)
    }

    /// Removes the clock offset and puts the clock back at the page's real position.
    private func clearWebViewClockOffset() {
        let offset = self.playerService.webViewClockOffsetMs
        guard offset != 0 else { return }
        let rawMs = self.playerService.currentTimeMs + offset
        self.playerService.webViewClockOffsetMs = 0
        self.playerService.currentTimeMs = rawMs
        let offsetSeconds = Double(offset) / 1000
        let restored = self.playerService.progress + offsetSeconds
        if self.playerService.duration > 0 {
            self.playerService.progress = min(restored, self.playerService.duration)
        } else {
            self.playerService.progress = restored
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

    /// The model, loaded into memory on first use. The service holds it while separation runs and
    /// for the retention hold after it stops.
    private func model() async throws -> HTDemucsModel {
        self.modelReleaseTask?.cancel()
        self.modelReleaseTask = nil
        if let loadedModel {
            return loadedModel
        }
        let model = try await self.modelStore.loadModel()
        self.loadedModel = model
        return model
    }

    /// Starts the hold on the loaded model when separation ends: it stays in memory for
    /// ``modelRetentionSeconds``, so a quick restart skips the load, and is released sooner when
    /// macOS reports memory pressure.
    private func scheduleModelRelease() {
        self.modelReleaseTask?.cancel()
        self.modelReleaseTask = nil
        guard self.loadedModel != nil else { return }
        self.modelReleaseTask = Task { @MainActor [weak self] in
            await self?.holdModelInMemory()
        }
    }

    private func holdModelInMemory() async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(Int(Self.modelRetentionSeconds)))
        while !Task.isCancelled {
            if Self.memoryPressureIsHigh() {
                self.logger.info("Vocal separation model released: memory pressure is high")
                self.releaseModel()
                return
            }
            let now = ContinuousClock.now
            guard now < deadline else {
                self.logger.info("Vocal separation model released: the retention hold ended")
                self.releaseModel()
                return
            }
            try? await Task.sleep(until: min(deadline, now.advanced(by: .seconds(2))), clock: .continuous)
        }
    }

    /// Drops the loaded model so its memory goes back to the system until the next start.
    private func releaseModel() {
        self.modelReleaseTask?.cancel()
        self.modelReleaseTask = nil
        guard self.loadedModel != nil else { return }
        self.loadedModel = nil
        self.logger.info("Vocal separation model released from memory")
    }

    /// Whether macOS reports elevated memory pressure (warning or critical) instead of normal.
    private nonisolated static func memoryPressureIsHigh() -> Bool {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let result = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        // 1 is normal, 2 warning, 4 critical.
        return result == 0 && level >= 2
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

    private func startStreamingPlayback(
        videoId: String,
        stream: VocalStemStream,
        liveDelayMs: Int = 0,
        alreadyInaudible: Bool = false
    ) throws {
        // Silences the WebView first; the engine becomes the audible signal from here.
        if !alreadyInaudible {
            SingletonPlayerWebView.shared.setInaudiblePlayback(true, appVolume: self.playerService.volume)
            self.mutedAtVolume = self.playerService.volume
        }
        if liveDelayMs > 0 {
            // The live mix trails the page: move the visible clock and lyrics back with it.
            let rawMs = self.playerService.currentTimeMs + self.playerService.webViewClockOffsetMs
            self.playerService.webViewClockOffsetMs = liveDelayMs
            self.playerService.currentTimeMs = max(0, rawMs - liveDelayMs)
        }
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
                try self.playback.play(from: max(0, position - self.streamOriginSeconds))
            }
        } catch {
            self.playback.stop()
            self.isHoldingPlayback = false
            self.restoreWebViewVolume()
            throw error
        }
        // The lyrics poll is what reports playback position (`currentTimeMs`), which is the clock
        // the engine follows — also when no synced lyric sheet is on screen.
        SingletonPlayerWebView.shared.startLyricsPoll()
        self.activeVideoId = videoId
        self.waitingForStems = false
        self.isHoldingPlayback = false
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
        let hasNewReport = currentMs != self.lastReportedMs
        if hasNewReport, self.liveSession != nil {
            // The live stream is tied to the page's position; a seek breaks that mapping. Only a
            // fresh report can show a seek: a stopped poll repeats the old position, and the
            // smoothed clock legitimately runs ahead of it until the poll is restarted below.
            let expected = self.clock.position(at: now)
            if abs(Double(currentMs) / 1000 - expected) > 0.8 {
                self.restartLiveAfterSeek()
                return
            }
        }
        if hasNewReport {
            self.lastReportedMs = currentMs
            self.lastReportChangeAt = now
        }
        let webSeconds = self.clock.update(
            timeMs: currentMs,
            isPlaying: self.playerService.isPlaying,
            at: now
        )

        let rate = Double(HTDemucsDSP.sampleRate)
        let streamSeconds = max(0, webSeconds - self.streamOriginSeconds)
        let webSamples = Int((streamSeconds * rate).rounded())
        let margin = Int((0.15 * rate).rounded())
        // The stems cover this position when separation has already finalised it, or the track is
        // finished and this is the rest of the song.
        let covered = webSamples < stream.availableSamples - margin
            || (self.separationFinished && webSamples < stream.totalSamples)
        if !covered {
            if self.liveSession != nil {
                // Live capture cannot be ahead of itself. A short lag (a segment boundary, a slow
                // inference) recovers by holding the mix; only a long lag gives the sound back.
                let started = self.liveUnderrunAt ?? now
                self.liveUnderrunAt = started
                if self.playback.isPlaying {
                    self.playback.pause()
                    self.syncMisses = 0
                }
                if now - started > .seconds(2) {
                    self.logger.info("Vocal balance stopped: live separation fell behind the clock")
                    self.deactivate()
                }
            } else {
                // Separation has not reached this position yet (the listener seeked ahead): the WebView
                // plays the original song until the stems catch up.
                self.waitForStems()
            }
            return
        }
        if self.waitingForStems {
            self.resumeAfterStems()
        }
        self.liveUnderrunAt = nil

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
                    try self.playback.play(from: streamSeconds)
                } catch {
                    self.failPlayback(error)
                }
            } else if abs(self.playback.currentTime - streamSeconds) > 0.4 {
                // Small differences are poll latency, not drift. A real seek shows on two ticks in
                // a row; only then are the stems moved.
                self.syncMisses += 1
                if self.syncMisses >= 2 {
                    self.syncMisses = 0
                    self.logger.info(
                        "Vocal balance re-seeked the stems to \(streamSeconds, format: .fixed(precision: 2)) s"
                    )
                    do {
                        try self.playback.play(from: streamSeconds)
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
        self.liveUnderrunAt = nil
        self.lastReportedMs = nil
        self.lastReportChangeAt = nil
    }

    /// Restarts live capture at the page's new position after a seek, so the balance stays on.
    ///
    /// The page's own sound comes back while the new capture fills its first segment, then the mix
    /// takes over again with the clock offset and the balance the listener had set.
    private func restartLiveAfterSeek() {
        guard let videoId = self.playerService.currentTrack?.videoId else {
            self.deactivate()
            return
        }
        self.logger.info("Live vocal capture restarts after a seek")
        self.syncTask?.cancel()
        self.syncTask = nil
        self.workTask?.cancel()
        self.liveSession?.stop()
        self.liveSession = nil
        self.playback.stop()
        // The page stays inaudible: the new capture fills while the listener hears nothing,
        // then the mix starts at the seek position.
        self.clearWebViewClockOffset()
        self.activeVideoId = nil
        self.stream = nil
        self.streamOriginSeconds = 0
        self.waitingForStems = false
        self.separationFinished = false
        self.resetClock()
        self.isHoldingPlayback = true
        self.phase = .separating(progress: 0)
        self.liveRestartGeneration += 1
        let generation = self.liveRestartGeneration
        self.workTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.restartLive(videoId: videoId, generation: generation)
        }
    }

    private func restartLive(videoId: String, generation: Int) async {
        do {
            let started = try await self.startLiveSeparation(videoId: videoId)
            guard self.liveRestartGeneration == generation else { return }
            if !started {
                self.logger.info("Live vocal capture could not restart after a seek")
                self.stopLiveRestart()
            }
        } catch is CancellationError {
            guard self.liveRestartGeneration == generation else { return }
            if self.liveSession != nil || self.stream != nil {
                self.stopLiveRestart()
            }
        } catch {
            guard self.liveRestartGeneration == generation else { return }
            self.logger.error("Live vocal capture restart failed: \(error.localizedDescription, privacy: .public)")
            self.stopLiveRestart()
        }
    }

    /// Stops a live restart that could not continue and leaves the page playing on its own.
    private func stopLiveRestart() {
        self.liveSession?.stop()
        self.liveSession = nil
        self.playback.stop()
        self.restoreWebViewVolume()
        self.clearWebViewClockOffset()
        self.activeVideoId = nil
        self.stream = nil
        self.streamOriginSeconds = 0
        self.waitingForStems = false
        self.separationFinished = false
        self.scheduleModelRelease()
        self.isHoldingPlayback = false
        self.resetClock()
        self.phase = .idle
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
        self.liveSession?.stop()
        self.liveSession = nil
        self.playback.stop()
        self.restoreWebViewVolume()
        self.clearWebViewClockOffset()
        self.activeVideoId = nil
        self.stream = nil
        self.streamOriginSeconds = 0
        self.waitingForStems = false
        self.separationFinished = false
        self.scheduleModelRelease()
        self.isHoldingPlayback = false
        self.resetClock()
        self.errorMessage = error.localizedDescription
        self.phase = .idle
    }

    private func restoreWebViewVolume() {
        self.mutedAtVolume = self.playerService.volume
        SingletonPlayerWebView.shared.setInaudiblePlayback(false, appVolume: self.playerService.volume)
    }
}
