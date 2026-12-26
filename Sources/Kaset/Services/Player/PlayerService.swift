import Foundation
import Observation
import os

// MARK: - PlayerService

/// Controls music playback via a hidden WKWebView.
@MainActor
@Observable
final class PlayerService: NSObject {
    enum RemoteSkipDirection {
        case next
        case previous
    }

    /// Shared instance for AppleScript access.
    ///
    /// **Safety Invariant:** This property is set exactly once during app initialization
    /// in `KasetApp.init()` before any AppleScript commands can be received, and is never
    /// modified afterward. The property is `@MainActor`-isolated along with the entire class,
    /// ensuring thread-safe access from AppleScript commands (which run on the main thread).
    ///
    /// AppleScript commands should handle the `nil` case gracefully by returning an error
    /// to the caller, as there's a brief window during app launch before initialization completes.
    static var shared: PlayerService?
    /// Current playback state.
    enum PlaybackState: Equatable {
        case idle
        case loading
        case playing
        case paused
        case buffering
        case ended
        case error(String)

        var isPlaying: Bool {
            self == .playing
        }
    }

    /// Repeat mode for playback.
    enum RepeatMode {
        case off
        case all
        case one
    }

    // MARK: - Observable State

    /// Current playback state.
    var state: PlaybackState = .idle

    /// Page-load fraction of the shared WebView's current navigation (`0...1`), or `nil` when no
    /// page load is in flight.
    ///
    /// Reported by the WebView layer (see `PlayerService+WebViewLoading`), and `nil` for most of the
    /// app's life: a load only happens at launch (the preload), on a track change, or on recovery
    /// from a crashed page.
    var webViewPageLoadFraction: Double?

    /// Whether the bar is still pulsing after a page load ended, because that load may have been over
    /// before anyone could see it (see `PlayerService.finishWebViewPageLoad()`).
    var isWebViewLoadWarmingUp: Bool = false

    /// The pending end of the strip's tail (`PlayerService+WebViewLoading`).
    @ObservationIgnored
    var webViewLoadLingerTask: Task<Void, Never>?

    /// How long the stripe keeps pulsing once a page load ends. Injectable for tests.
    ///
    /// The preload at launch is often finished before the window is even on screen: the page is loaded
    /// as soon as the app is signed in, while the window still has to appear and lay itself out. A
    /// stripe that ends with the load is then a flash the user never sees, which is indistinguishable
    /// from a bar that never had one — the very thing this stripe exists to avoid.
    @ObservationIgnored
    var webViewLoadingLingerDuration: TimeInterval = PlayerBarLoadingLinger.tail

    /// Currently playing track.
    ///
    /// Every change of its title or video id is logged (`NOWPLAYING`), together with the code that
    /// wrote it, because a wrong title in any now-playing surface is a write to this one value: the
    /// player bar, the Now Playing column and the fullscreen player all render it.
    var currentTrack: Song? {
        didSet {
            let previous = oldValue
            guard previous?.title != currentTrack?.title || previous?.videoId != currentTrack?.videoId else {
                return
            }
            DiagnosticsLogger.player.notice(
                "NOWPLAYING '\(previous?.title ?? "nil", privacy: .public)' (\(previous?.videoId ?? "-", privacy: .public)) -> '\(self.currentTrack?.title ?? "nil", privacy: .public)' (\(self.currentTrack?.videoId ?? "-", privacy: .public))"
            )
            #if DEBUG
                let frames = Thread.callStackSymbols.dropFirst().prefix(8).map { frame -> String in
                    let parts = frame.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
                    return parts.count == 4 ? String(parts[3]) : String(frame)
                }.joined(separator: " <- ")
                DiagnosticsLogger.player.debug("NOWPLAYING writer: \(frames, privacy: .public)")
            #endif
        }
    }

    /// The title and (separator-normalized) artist the WebView last observed for the
    /// playing track.
    ///
    /// `play(videoId:)` seeds `currentTrack` with "Loading...", and a queue entry can
    /// carry a title/artist YouTube later refines (a different edit label, a localized
    /// artist byline, missing artists). A consumer that needs the authoritative
    /// metadata — the lyrics pipeline — waits for this observation instead of searching
    /// against the placeholder or the un-refined queue entry.
    struct ObservedWebMetadata: Sendable, Equatable {
        let videoId: String
        let title: String
        let artist: String
    }

    var observedWebMetadata: ObservedWebMetadata?

    /// Artist-page episode backing the current playback, when applicable.
    var currentEpisode: ArtistEpisode?

    /// Whether playback is active.
    var isPlaying: Bool {
        self.state.isPlaying
    }

    /// Current playback position in seconds.
    var progress: TimeInterval = 0

    /// High-resolution playback time in milliseconds, updated at ~10Hz when synced lyrics are active.
    var currentTimeMs: Int = 0

    /// Milliseconds subtracted from the WebView clock and progress while delayed live vocal
    /// stems play (see `VocalSeparationService.liveDelaySeconds`). Zero otherwise.
    var webViewClockOffsetMs: Int = 0

    /// Total duration of current track in seconds.
    var duration: TimeInterval = 0

    /// Current volume (0.0 - 1.0).
    private(set) var volume: Double = 1.0

    /// Current playback rate (1.0 = normal speed). Podcasts are the main consumer:
    /// the fullscreen podcast experience offers 0.75x – 2x speed control.
    private(set) var playbackRate: Double = 1.0

    /// Lowest playback rate the UI offers.
    static let minimumPlaybackRate = 0.75

    /// Highest playback rate the UI offers.
    static let maximumPlaybackRate = 2.0

    /// Volume before muting, for unmute restoration.
    private var volumeBeforeMute: Double = 1.0

    /// Whether audio is currently muted.
    var isMuted: Bool {
        self.volume == 0
    }

    /// Whether shuffle mode is enabled.
    private(set) var shuffleEnabled: Bool = false

    /// Current repeat mode.
    private(set) var repeatMode: RepeatMode = .off

    /// Playback queue.
    var queue: [Song] = []

    /// Number of rows directly below the playing row that the reader queued by hand.
    ///
    /// The queue is two queues in one list, the way Spotify's is: the songs a playlist, album, mix or
    /// radio loaded (the *context*), and the songs the reader added with "Add to Queue" or "Play Next".
    /// The hand-queued rows are the contiguous run right under the playing row, which is what makes
    /// them play before the rest of the context. "Add to Queue" appends to the end of that run and
    /// "Play Next" to its front, so a second add lands below the first and above every song the
    /// playlist still has to play.
    ///
    /// The run belongs to the queue it was added to: every path that loads a new queue clears it, and
    /// an observer on ``currentIndex`` drops a row from it as playback passes that row — including the
    /// moves the page's own queue drives, so no advance can leave the count behind.
    var manualQueueCount: Int = 0

    /// Index of current track in queue.
    var currentIndex: Int = 0 {
        didSet {
            let moved = self.currentIndex - oldValue
            guard moved != 0 else { return }
            // Moving forward past hand-queued rows plays them, so the run shrinks by however many rows
            // were passed. Moving back does not put them in front again: the array order is untouched,
            // so playback still walks the same songs, and a new hand-queued song belongs directly below
            // the playing row rather than under rows the reader has already heard.
            self.manualQueueCount = moved > 0
                ? max(0, self.manualQueueCount - moved)
                : 0
        }
    }

    /// Whether the right sidebar shows the music/video-podcast video instead of the artwork.
    ///
    /// Sticky across tracks: it is only effective while ``hasVideoSurface`` is true, so a track
    /// without a video falls back to artwork and the next track with one shows video again.
    var isSidebarVideoEnabled: Bool = false

    /// Whether the sidebar video is actually on screen: enabled, with a video available and a
    /// track loaded to show it for.
    var isSidebarVideoShowing: Bool {
        self.isSidebarVideoEnabled && self.hasVideoSurface && self.pendingPlayVideoId != nil
    }

    /// Sticky classification for the currently active playback item.
    /// This avoids relying on transient web metadata that may omit podcast markers.
    private(set) var currentPlaybackIsPodcast: Bool = false

    /// The video this classification belongs to.
    ///
    /// Reconciling against the WebView re-derives `currentTrack` with `unknown` as the artist, and
    /// the byline never carries the `podcast` marker. Without remembering which item was
    /// classified, the flag could drop mid-episode and flip the transport controls and the
    /// fullscreen presentation back to their music variants.
    private var podcastClassificationVideoId: String?

    /// Observed video aspect ratio (width / height) from the active HTML video element.
    /// `nil` means the UI should use its fallback ratio until dimensions become available.
    /// Drives the right sidebar video height; kept under its historic name so observations
    /// and tests keep working.
    private(set) var miniPlayerVideoAspectRatio: Double?

    /// The video the observed ratio belongs to.
    ///
    /// The ratio describes *one* video, so it must be tagged with it rather than with "the
    /// current playback": re-classifying the item that is already playing (an API verdict, a
    /// podcast re-reconciliation) must not forget the shape of the picture on screen, or the
    /// sidebar falls back to 16:9 and letterboxes a video that was filling its surface.
    private(set) var miniPlayerVideoAspectRatioVideoId: String?

    /// The video ID that needs to be played in the mini player.
    var pendingPlayVideoId: String?

    // MARK: - In-Page Playback State

    /// What this document's player can do (see ``WebPagePlaybackCapability``).
    @ObservationIgnored var pagePlaybackCapability: WebPagePlaybackCapability = .unknown

    /// Watchdog for a track the page was asked to start without a document load.
    @ObservationIgnored var inPagePlayWatchdog: Task<Void, Never>?

    /// The track Kaset is still waiting for the page to prove it is playing (see ``WebQueueSettleRules``).
    @ObservationIgnored var pageSettleVideoId: String?
    /// How many in-place corrections the settle check may still make for ``pageSettleVideoId``.
    @ObservationIgnored var pageSettleReassertionsLeft: Int = 0
    /// The pending settle check.
    @ObservationIgnored var pageSettleTask: Task<Void, Never>?

    /// When the near-end handler last advanced the queue.
    ///
    /// Near the end of a track the WebView reports several times as the page moves on, so an
    /// unexpected track can be seen twice in a row. Advancing on each sighting skipped a queue row.
    @ObservationIgnored var lastNearEndAdvanceInstant: ContinuousClock.Instant?

    /// When Kaset last started a row *because the previous track ended*.
    ///
    /// The page finishes its own advance after reporting that end, so a row started in that gap cannot
    /// have been skipped by the user: a report of another track is that leftover advance (see
    /// ``isWithinTrackStartGrace``).
    @ObservationIgnored var currentRowStartedAt: ContinuousClock.Instant?

    /// Set where a track ending advances the queue, and consumed by the start that follows it.
    @ObservationIgnored var pendingStartGrace: ContinuousClock.Instant?

    /// The track Kaset most recently started, and when.
    ///
    /// Right after a start the page's player bar can still paint the previous state under the new
    /// video's id; see ``isWithinStartedTrackTextGrace(_:)``.
    @ObservationIgnored var lastStartedTrack: (videoId: String, at: ContinuousClock.Instant)?

    /// Tracks playback has left recently, their text, and when it left them.
    ///
    /// The page goes on reporting the track it is replacing for a moment after a start (a poll that
    /// raced the swap, an update queued before it). Believing such a report moved the queue pointer
    /// back a row and flashed the previous song's title in the now-playing surfaces — see
    /// ``isObservationOfDepartedTrack(_:title:)``.
    @ObservationIgnored var departedTracks: [(videoId: String, titles: Set<String>, at: ContinuousClock.Instant)] = []

    /// Whether an advance caused by a track ending is running.
    ///
    /// Two signals can report the same end (the page's `ended` event and a metadata observation near
    /// the end of the song), and `next()` is not re-entrant: it moves the index before it awaits, so a
    /// second call lands one row further. Only one automatic advance may run at a time.
    @ObservationIgnored var isAutomaticQueueAdvanceInFlight = false

    /// The video the structured record was last asked for (see ``enrichSongMetadataIfNeeded(videoId:)``).
    /// One request per track: the observation pipeline reports the same track over and over.
    @ObservationIgnored var songMetadataRequestedVideoId: String?

    /// The video whose album has been corrected (see ``resolveAlbumIfNeeded(videoId:)``). One lookup
    /// per track: the answer cannot change while that track is the one playing.
    @ObservationIgnored var albumResolvedVideoId: String?

    /// Whether the user has successfully interacted at least once this session.
    /// After first successful playback, we can auto-play without showing the popup.
    private(set) var hasUserInteractedThisSession: Bool = false

    /// Saved seek position to apply once a restored session finishes loading.
    var pendingRestoredSeek: TimeInterval?

    /// Whether a restored session is waiting for an explicit user-triggered load.
    var isPendingRestoredLoadDeferred: Bool = false

    /// Whether launch-time session restoration is still reconciling with the player observer.
    var isRestoringPlaybackSession: Bool = false

    /// Whether a restored load should automatically resume after seeking to the saved position.
    var shouldAutoResumeAfterRestoredLoad: Bool = false

    /// When the listening position was last written to the saved playback session.
    ///
    /// The session carries the position a restored one resumes from, and it used to be written only
    /// when the queue changed and on a normal quit — so a crash, a force quit or a machine that shut
    /// the app down left the song at the position the queue last changed at instead of where it was
    /// left. The observation pipeline now checkpoints the position as it advances; this is the
    /// throttle's memory.
    @ObservationIgnored var lastPlaybackPositionSaveInstant: ContinuousClock.Instant?

    /// Like status of the current track.
    var currentTrackLikeStatus: LikeStatus = .indifferent

    /// Whether the current track is in the user's library.
    var currentTrackInLibrary: Bool = false

    /// Feedback tokens for the current track (used for library add/remove).
    var currentTrackFeedbackTokens: FeedbackTokens?

    /// Whether the lyrics panel is visible.
    var showLyrics: Bool = false {
        didSet {
            // Mutual exclusivity: opening lyrics closes queue
            if self.showLyrics, self.showQueue {
                self.showQueue = false
            }
            // Mutual exclusivity: opening lyrics exits fullscreen now playing
            if self.showLyrics, self.showFullscreenNowPlaying {
                self.showFullscreenNowPlaying = false
            }
            // Mutual exclusivity: only one right sidebar design at a time
            if self.showLyrics, self.nowPlayingSidebarPage != nil {
                self.nowPlayingSidebarPage = nil
            }
        }
    }

    /// Whether the queue panel is visible.
    var showQueue: Bool = false {
        didSet {
            // Mutual exclusivity: opening queue closes lyrics
            if self.showQueue, self.showLyrics {
                self.showLyrics = false
            }
            // Mutual exclusivity: opening queue exits fullscreen now playing
            if self.showQueue, self.showFullscreenNowPlaying {
                self.showFullscreenNowPlaying = false
            }
            // Mutual exclusivity: only one right sidebar design at a time
            if self.showQueue, self.nowPlayingSidebarPage != nil {
                self.nowPlayingSidebarPage = nil
            }
        }
    }

    /// Whether the full-window now playing experience is visible.
    ///
    /// It leaves the **Now Playing sidebar where it is**. The player covers the window, so the column
    /// behind it is out of sight either way — but closing it here changed the reader's window layout from a
    /// view they did not touch, and gave the presentation a *window* operation to perform (AppKit collapses
    /// the split item, the window's minimum width is restated for the panes that are left, and it may be
    /// resized to hold them) in the same turn that the player was being put up. A column that was open is
    /// still open when the reader comes back out, which is what they left.
    var showFullscreenNowPlaying: Bool = false {
        didSet {
            if self.showFullscreenNowPlaying {
                self.showLyrics = false
                self.showQueue = false
            }
        }
    }

    /// Page the "Now Playing" right sidebar is showing; `nil` means it is hidden.
    ///
    /// Only consulted while `SettingsManager.nowPlayingSidebarEnabled` is on — the classic
    /// `showLyrics`/`showQueue` panels keep their own state, so switching the setting never leaves a
    /// stale panel behind. `overview` is the sidebar itself; `lyrics`/`queue` are the two cards
    /// expanded to the full experience.
    var nowPlayingSidebarPage: NowPlayingSidebarPage? {
        didSet {
            guard self.nowPlayingSidebarPage != nil else { return }
            // One right sidebar at a time. Opening the column is the reader asking for it, so it also
            // leaves the fullscreen player — the reverse direction of `showFullscreenNowPlaying`, which
            // deliberately leaves the column alone.
            if self.showLyrics { self.showLyrics = false }
            if self.showQueue { self.showQueue = false }
            if self.showFullscreenNowPlaying { self.showFullscreenNowPlaying = false }
        }
    }

    /// Whether the current track has video available.
    /// Kept for metadata compatibility with the web observer.
    var currentTrackHasVideo: Bool = false

    /// Video ID the authoritative (API) video-availability verdict belongs to.
    ///
    /// Once the API has spoken for the playing video (`musicVideoType`/counterpart),
    /// later DOM updates stop overriding it: the DOM toggle scan false-positives on some
    /// pages, and an ATV still frame still reports video dimensions — either of which
    /// resurrects the button on a track the API confirmed has no video.
    private var authoritativeVideoAvailabilityVideoId: String?

    /// Video-variant id learned from the page while the sidebar video is showing.
    ///
    /// The Song/Video tab switch moves the page to the video variant, whose id Kaset may
    /// not know (unresolved pairing, `preferAudioVersions` off, queue-less play). The first
    /// observation of an unknown id for the current song while its video is on screen *is*
    /// that switch — not queue drift — so it is learned and folded back onto the song (see
    /// `foldUnknownObservationIfSidebarSwitch`). Without this the drift handlers reload the
    /// song page out from under the video. Scoped to one song
    /// (`observedVideoVariantForVideoId`); reset on every track change. Never learned for
    /// podcasts (no variants there) and never for an id that belongs to the queue (a
    /// genuine move must still be caught).
    /// Internal (not private): the WebQueueSync extension assigns it. Tests read it.
    var observedVideoVariantVideoId: String?
    /// Song the learned variant belongs to. Internal (not private): the WebQueueSync
    /// extension reads it; `private` would confine it to this file.
    var observedVideoVariantForVideoId: String?

    /// Whether a video surface is worth showing for the current playback item: either the
    /// metadata says a video exists, or the WebView player has already reported video dimensions.
    var hasVideoSurface: Bool {
        // Music with an API verdict for this video: the verdict rules. The ATV still
        // frame decodes at real dimensions, so bare dimensions must not count as video.
        // Podcasts keep the legacy behavior — episode video-ness is only observable
        // from the player itself, so dimensions stay a valid signal there.
        if !self.isCurrentTrackPodcast,
           let verdictId = self.authoritativeVideoAvailabilityVideoId,
           verdictId == (self.pendingPlayVideoId ?? self.currentTrack?.videoId)
        {
            return self.currentTrackHasVideo || self.currentTrackVideoVariant != nil
        }
        return self.currentTrackHasVideo || self.miniPlayerVideoAspectRatio != nil
    }

    /// The video variant paired with the currently playing song, when it has one.
    ///
    /// Kaset plays the song version; this is the music video the sidebar video switches to on
    /// demand. Set by ``play(song:webLoadStrategy:episode:)`` from the song/video matcher.
    var currentTrackVideoVariant: Song?

    /// Matches music-video tracks with their song-only counterparts.
    let variantMatcher = SongVariantMatcher()

    /// Whether Kaset should play the song/audio version of paired tracks (General settings).
    var preferAudioVersions: Bool {
        SettingsManager.shared.preferAudioVersionsEnabled
    }

    /// The entry to play for a song: its audio variant when matching is enabled, else unchanged.
    func audioPreferredVariant(_ song: Song) -> Song {
        self.preferAudioVersions ? self.variantMatcher.audioPreferred(song) : song
    }

    /// Rewrites a batch of queue songs to their audio variants when matching is enabled.
    func normalizedVariants(_ songs: [Song]) -> [Song] {
        self.preferAudioVersions ? self.variantMatcher.normalize(songs) : songs
    }

    /// The video id of the current track's video variant, when known.
    var currentTrackVideoVariantVideoId: String? {
        self.currentTrackVideoVariant?.videoId
    }

    /// Whether the Web player currently reports ad playback.
    private(set) var isAdPlaying: Bool = false

    // MARK: - Internal Properties (for extensions)

    let logger = DiagnosticsLogger.player
    var ytMusicClient: (any YTMusicClientProtocol)?

    /// Continuation token for loading more songs in infinite mix/radio.
    var mixContinuationToken: String?

    /// Whether we're currently fetching more mix songs.
    var isFetchingMoreMixSongs: Bool = false

    /// Tuning row the server supplied for the current automix queue.
    /// Empty for queues the server does not tune (playlists, albums, local queues).
    /// Managed by `setQueueTunerChips(_:)` / `markQueueTunerChipSelected(_:)`.
    var queueTunerChips: [QueueTunerChip] = []

    /// Identifier of the tuning currently applied to the queue, when the server offers a row.
    var activeQueueTunerId: String?

    /// Whether a tuning request is in flight; the tuning row disables itself meanwhile.
    var isApplyingQueueTuner = false

    /// Undo/redo history for queue (up to 10 states). In-memory only.
    private struct QueueSnapshot {
        let queue: [Song]
        let currentIndex: Int
        let manualQueueCount: Int
    }

    private var queueUndoHistory: [QueueSnapshot] = []
    private var queueRedoHistory: [QueueSnapshot] = []
    private static let queueUndoMaxCount = 10

    /// Queue index before each `next()`; `previous()` pops so Back returns to the track you skipped from (shuffle- and seek-safe).
    private var forwardSkipIndexStack: [Int] = []

    /// One-shot fallback task that reveals the mini player if the first hidden song fails to start quickly.
    /// UserDefaults key for persisting volume.
    static let volumeKey = "playerVolume"
    /// UserDefaults key for persisting the playback rate.
    static let playbackRateKey = "playerPlaybackRate"
    /// UserDefaults key for persisting volume before mute.
    static let volumeBeforeMuteKey = "playerVolumeBeforeMute"
    /// UserDefaults key for persisting shuffle state.
    static let shuffleEnabledKey = "playerShuffleEnabled"
    /// UserDefaults key for persisting repeat mode.
    static let repeatModeKey = "playerRepeatMode"

    /// The pass a queue change started, so a burst of changes becomes one pass instead of several.
    var enrichmentPass: Task<Void, Never>?

    /// Video IDs already asked about, so a row whose metadata stays incomplete after a fetch is not
    /// asked for again on the next change.
    var enrichedVideoIds: Set<String> = []

    // MARK: - Initialization

    override init() {
        super.init()
        // Restore saved volume from UserDefaults
        if UserDefaults.standard.object(forKey: Self.volumeKey) != nil {
            let savedVolume = UserDefaults.standard.double(forKey: Self.volumeKey)
            self.volume = max(0, min(1, savedVolume))
            self.logger.info("Restored saved volume: \(self.volume)")
        }
        // Restore the podcast/listening speed so it survives app restarts.
        if UserDefaults.standard.object(forKey: Self.playbackRateKey) != nil {
            let savedRate = UserDefaults.standard.double(forKey: Self.playbackRateKey)
            if savedRate >= Self.minimumPlaybackRate, savedRate <= Self.maximumPlaybackRate {
                self.playbackRate = savedRate
                self.logger.info("Restored saved playback rate: \(savedRate)")
            }
        }

        // The Now Playing sidebar is the app's right sidebar, and the Setting that switches to it is the
        // reader's choice of design — so the window opens with the column already open rather than making
        // them open it on every launch. It is stated here, in the service's own construction, because the
        // window is created from `isNowPlayingSidebarVisible` and has to see it before its first layout.
        // The column has a "Nothing playing" state, so this is safe with nothing on the transport.
        if SettingsManager.shared.nowPlayingSidebarEnabled {
            self.nowPlayingSidebarPage = .overview
            self.logger.info("Now Playing sidebar opened at launch (the sidebar design is enabled)")
        }

        // Restore volumeBeforeMute for proper unmute behavior
        if UserDefaults.standard.object(forKey: Self.volumeBeforeMuteKey) != nil {
            let savedVolumeBeforeMute = UserDefaults.standard.double(
                forKey: Self.volumeBeforeMuteKey)
            self.volumeBeforeMute = savedVolumeBeforeMute > 0 ? savedVolumeBeforeMute : 1.0
            self.logger.info("Restored volumeBeforeMute: \(self.volumeBeforeMute)")
        } else {
            self.volumeBeforeMute = self.volume > 0 ? self.volume : 1.0
        }

        // Restore shuffle and repeat settings if enabled in settings
        if SettingsManager.shared.rememberPlaybackSettings {
            if UserDefaults.standard.object(forKey: Self.shuffleEnabledKey) != nil {
                self.shuffleEnabled = UserDefaults.standard.bool(forKey: Self.shuffleEnabledKey)
                self.logger.info("Restored shuffle state: \(self.shuffleEnabled)")
            }

            if let savedRepeatMode = UserDefaults.standard.string(forKey: Self.repeatModeKey) {
                switch savedRepeatMode {
                case "all":
                    self.repeatMode = .all
                case "one":
                    self.repeatMode = .one
                case "off":
                    self.repeatMode = .off
                default:
                    self.logger.warning(
                        "Unexpected repeat mode value in UserDefaults: \(savedRepeatMode), defaulting to off"
                    )
                    self.repeatMode = .off
                }
                self.logger.info("Restored repeat mode: \(String(describing: self.repeatMode))")
            }
        }

        // Load mock state for UI tests
        self.loadMockStateIfNeeded()

        // Enrich whatever the queue is missing, from the queue's own changes.
        self.observeQueueEnrichment()
    }

    /// Returns true if the given song is the current track.
    func isCurrentTrack(_ song: Song) -> Bool {
        self.currentTrack?.videoId == song.videoId
    }

    /// Whether the persistent player should navigate to the pending video immediately.
    var shouldAutoloadPendingVideo: Bool {
        !self.isPendingRestoredLoadDeferred
    }

    /// A variant switch waiting for its page to load (see ``switchPlaybackVariant(toVideo:)``).
    @ObservationIgnored var pendingPlaybackVariantSeek: PendingPlaybackVariantSeek?

    /// Whether a pause asked for while a track was loading still has to be applied to the page.
    ///
    /// The transport shows a loading track as "not playing", so a pause at that moment is the
    /// reader asking for the track to stay quiet. It cannot be applied to a page that has no media
    /// yet, and YouTube's own autoplay would otherwise start it. The intent is kept here until the
    /// page can take it (see `SingletonPlayerWebView.pauseWhenReady()`), and cleared by any play.
    @ObservationIgnored var pauseWhenPageReady = false

    /// The end of the window a pause held across the machine sleeping is given (see
    /// ``holdPauseAcrossSleep()``).
    @ObservationIgnored var pauseAcrossSleepDeadline: Task<Void, Never>?

    /// How long a pause is held after the machine sleeps and wakes. Exposed for tests.
    ///
    /// Long enough for the page WebKit hands back — a document whose content process went away is
    /// reloaded, and its player restarts the media it believed was playing — and short enough that
    /// the page's own controls are not fought once the wake is over.
    @ObservationIgnored var pauseAcrossSleepWindow: Duration = .seconds(30)

    /// The newest playback request. A request that had to wait for metadata before it could start
    /// (a video whose song variant is being looked up) must not start if another request replaced it
    /// meanwhile: the older, slower request used to set `currentTrack` and load its page after the
    /// newer one, which is heard as the app picking a song by itself after a quick skip.
    @ObservationIgnored var playbackRequestGeneration = 0

    /// Whether the currently active track is a podcast episode.
    var isCurrentTrackPodcast: Bool {
        self.currentPlaybackIsPodcast || self.isPodcastTrack(self.currentTrack)
    }

    /// Whether the fullscreen presentation should be the podcast listening experience
    /// (video + transcript) rather than the music one (artwork + lyrics).
    var isFullscreenPodcastPresented: Bool {
        self.showFullscreenNowPlaying && self.isCurrentTrackPodcast
    }

    /// Sets the playback rate, persists it, and applies it to the WebView player.
    func setPlaybackRate(_ rate: Double) {
        let clampedRate = min(max(rate, Self.minimumPlaybackRate), Self.maximumPlaybackRate)
        self.playbackRate = clampedRate
        UserDefaults.standard.set(clampedRate, forKey: Self.playbackRateKey)
        SingletonPlayerWebView.shared.setPlaybackRate(clampedRate)
        self.logger.info("Playback rate set to \(clampedRate)x")
    }

    /// Toggles the right sidebar between artwork and video.
    func toggleSidebarVideo() {
        self.setSidebarVideoEnabled(!self.isSidebarVideoEnabled)
    }

    /// Shows the sidebar video (`true`) or the artwork (`false`). Enabling without a video
    /// available is a no-op so the toggle cannot blank the artwork.
    func setSidebarVideoEnabled(_ enabled: Bool) {
        guard enabled != self.isSidebarVideoEnabled else { return }
        if enabled, !self.hasVideoSurface {
            self.logger.debug("Sidebar video toggle ignored: no video available")
            return
        }
        self.isSidebarVideoEnabled = enabled
        self.logger.info("Sidebar video \(enabled ? "enabled" : "disabled")")

        // The video is a different upload from the song, so showing it means playing it. The
        // queue entry stays the song either way; see `switchPlaybackVariant(toVideo:)`.
        self.switchPlaybackVariant(toVideo: enabled)
    }

    /// Whether a track is a podcast episode.
    ///
    /// A row carries one or the other: the recorded type is what YouTube says the video is, and the
    /// `"podcast"` artist marker is what `PodcastEpisode.playbackSong` says. Reading the marker alone
    /// made every row that came from search, a playlist, history or a link a music track.
    func isPodcastTrack(_ song: Song?) -> Bool {
        guard let song else { return false }
        if song.musicVideoType?.isPodcastEpisode == true { return true }
        return song.artists.contains(where: { $0.id == "podcast" })
    }

    func updateCurrentPlaybackKind(using song: Song?) {
        if self.isPodcastTrack(song) {
            // Video on by default for podcasts: only on the transition into podcast
            // playback, so a reader who turns it off mid-episode is not fought.
            let wasPodcast = self.currentPlaybackIsPodcast
            self.currentPlaybackIsPodcast = true
            self.podcastClassificationVideoId = song?.videoId
            if !wasPodcast { self.isSidebarVideoEnabled = true }
            return
        }

        // Never downgrade while the reported item is still the one classified as a podcast: its
        // metadata may simply have lost the marker. A different item — or no identity at all —
        // means playback really moved on.
        if let videoId = song?.videoId, videoId == self.podcastClassificationVideoId { return }
        self.currentPlaybackIsPodcast = false
        self.podcastClassificationVideoId = nil
    }

    private func applyPlaybackKindForPlayback(videoId: String, isPodcast: Bool) {
        // Callers that only know a video ID — `play(videoId:)`, queue-drift correction, autoplay —
        // pass `isPodcast: false`. Replaying the item we already classified must keep that
        // classification, or restarting an episode mid-playback would flip the transport controls
        // and the fullscreen presentation back to their music variants.
        let classifiedVideoId = self.podcastClassificationVideoId
        let isPodcastPlayback = isPodcast || (classifiedVideoId != nil && videoId == classifiedVideoId)

        let wasPodcast = self.currentPlaybackIsPodcast
        self.currentPlaybackIsPodcast = isPodcastPlayback
        self.podcastClassificationVideoId = isPodcastPlayback ? videoId : nil
        // The observed ratio belongs to a video, not to a playback: keeping it for the item it
        // describes is what stops a reclassification of the playing song from collapsing the
        // sidebar surface back to the 16:9 fallback (and letterboxing the picture).
        if self.miniPlayerVideoAspectRatioVideoId != videoId {
            self.miniPlayerVideoAspectRatio = nil
            self.miniPlayerVideoAspectRatioVideoId = nil
        }
        // A new video means a newly learnable variant: the previous track's learned
        // id must not fold observations for this one.
        self.observedVideoVariantVideoId = nil
        self.observedVideoVariantForVideoId = nil
        // A new video means a new verdict: the previous track's API answer must not
        // gate the DOM fast path (or `hasVideoSurface`) for this one.
        self.authoritativeVideoAvailabilityVideoId = nil
        // Video on by default for podcasts (transition only; sticky afterwards).
        if isPodcastPlayback, !wasPodcast { self.isSidebarVideoEnabled = true }
        // Sidebar video preference is sticky: a track without video falls back to artwork
        // via `isSidebarVideoShowing`, and the next track with one shows video again.
    }

    // MARK: - Now Playing Sidebar

    /// Whether the Setting that swaps the classic lyrics/queue panels for the Now Playing sidebar is on.
    var isNowPlayingSidebarEnabled: Bool {
        SettingsManager.shared.nowPlayingSidebarEnabled
    }

    /// Whether the Now Playing sidebar is on screen.
    var isNowPlayingSidebarVisible: Bool {
        self.nowPlayingSidebarPage != nil
    }

    /// Whether the transport's lyrics button reads as active.
    ///
    /// On an episode the same button opens the column's transcript page, so that page counts as the
    /// button's own state: the control stays lit while the transcript it opened is on screen.
    var isLyricsPanelActive: Bool {
        guard self.isNowPlayingSidebarEnabled else { return self.showLyrics }
        return self.nowPlayingSidebarPage == .lyrics || self.nowPlayingSidebarPage == .transcript
    }

    /// Whether the transport's queue button reads as active.
    var isQueuePanelActive: Bool {
        self.isNowPlayingSidebarEnabled ? self.nowPlayingSidebarPage == .queue : self.showQueue
    }

    /// Shows, switches, or collapses the Now Playing sidebar from a transport button.
    ///
    /// The first press opens the overview rather than a page, because the overview *is* the design:
    /// artwork, lyric preview and up next. A second press on the same button expands its card, and
    /// pressing the other button switches straight to that card. The sidebar's own close button is
    /// what hides it.
    func toggleNowPlayingSidebar(page: NowPlayingSidebarPage) {
        switch self.nowPlayingSidebarPage {
        case nil:
            self.nowPlayingSidebarPage = .overview
        case .overview:
            self.nowPlayingSidebarPage = page
        case let current:
            self.nowPlayingSidebarPage = current == page ? .overview : page
        }
        self.logger.debug("Now Playing sidebar page: \(self.nowPlayingSidebarPage?.rawValue ?? "hidden")")
    }

    /// Shows the Now Playing sidebar on a specific page (used by the cards' expand actions).
    func setNowPlayingSidebarPage(_ page: NowPlayingSidebarPage) {
        self.nowPlayingSidebarPage = page
    }

    /// Hides the Now Playing sidebar.
    func closeNowPlayingSidebar() {
        self.nowPlayingSidebarPage = nil
    }

    // MARK: - Queue Undo / Redo

    /// Whether queue undo is available.
    var canUndoQueue: Bool {
        !self.queueUndoHistory.isEmpty
    }

    /// Whether queue redo is available.
    var canRedoQueue: Bool {
        !self.queueRedoHistory.isEmpty
    }

    /// Records current queue state for undo (call before mutating queue). Clears redo. Keeps up to 3 states.
    func recordQueueStateForUndo() {
        let state = QueueSnapshot(
            queue: self.queue,
            currentIndex: self.currentIndex,
            manualQueueCount: self.manualQueueCount
        )
        self.queueUndoHistory.append(state)
        if self.queueUndoHistory.count > Self.queueUndoMaxCount {
            self.queueUndoHistory.removeFirst()
        }
        self.queueRedoHistory.removeAll()
        self.logger.debug(
            "Recorded queue state for undo, undo count: \(self.queueUndoHistory.count)")
    }

    /// Restores the previous queue state. Does nothing if undo history is empty.
    func undoQueue() {
        guard let state = self.queueUndoHistory.popLast() else { return }
        self.queueRedoHistory.append(self.currentQueueSnapshot)
        self.clearYouTubeAutoplayState()
        self.restoreQueueSnapshot(state)
        self.saveQueueForPersistence()
        self.logger.info(
            "Undid queue to \(state.queue.count) songs at index \(self.currentIndex)")
        self.clearForwardSkipNavigationStack()
    }

    /// Restores the next queue state after an undo. Does nothing if redo history is empty.
    func redoQueue() {
        guard let state = self.queueRedoHistory.popLast() else { return }
        self.queueUndoHistory.append(self.currentQueueSnapshot)
        self.clearYouTubeAutoplayState()
        self.restoreQueueSnapshot(state)
        self.saveQueueForPersistence()
        self.logger.info("Redid queue to \(state.queue.count) songs at index \(self.currentIndex)")
        self.clearForwardSkipNavigationStack()
    }

    private var currentQueueSnapshot: QueueSnapshot {
        QueueSnapshot(queue: self.queue, currentIndex: self.currentIndex, manualQueueCount: self.manualQueueCount)
    }

    /// Puts a snapshot back, hand-queued run included.
    ///
    /// The run is written after `currentIndex`, because that observer trims the count for the move it
    /// sees; the snapshot's own count is the one the queue had at the time.
    private func restoreQueueSnapshot(_ snapshot: QueueSnapshot) {
        self.queue = snapshot.queue
        self.currentIndex = min(snapshot.currentIndex, max(0, snapshot.queue.count - 1))
        self.manualQueueCount = max(0, min(snapshot.manualQueueCount, max(0, self.queue.count - self.currentIndex - 1)))
    }

    /// Clears forward-skip undo when the queue is replaced or reordered so indices are not stale.
    func clearForwardSkipNavigationStack() {
        self.forwardSkipIndexStack.removeAll()
    }

    /// Records the current index before `next()` moves to `newIndex` (no-op if unchanged).
    private func pushForwardSkipStackIfLeavingIndex(for newIndex: Int) {
        let from = self.currentIndex
        guard from != newIndex else { return }
        self.forwardSkipIndexStack.append(from)
    }

    /// Loads mock player state from environment variables for UI testing.
    private func loadMockStateIfNeeded() {
        guard UITestConfig.isUITestMode else { return }

        // Load mock current track
        if let jsonString = UITestConfig.environmentValue(for: UITestConfig.mockCurrentTrackKey),
            let data = jsonString.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = dict["id"] as? String,
            let title = dict["title"] as? String,
            let videoId = dict["videoId"] as? String
        {
            let artist = dict["artist"] as? String ?? "Unknown Artist"
            let duration: TimeInterval? = (dict["duration"] as? Int).map { TimeInterval($0) }
            self.currentTrack = Song(
                id: id,
                title: title,
                artists: [Artist(id: "mock-artist", name: artist)],
                album: nil,
                duration: duration,
                thumbnailURL: nil,
                videoId: videoId
            )
            self.logger.debug("Loaded mock current track: \(title)")
        }

        // Load mock playing state
        if let isPlayingString = UITestConfig.environmentValue(for: UITestConfig.mockIsPlayingKey) {
            let isPlaying = isPlayingString == "true"
            self.state = isPlaying ? .playing : .paused
            self.logger.debug("Loaded mock playing state: \(isPlaying)")
        }

        // Load mock video availability
        if let hasVideoString = UITestConfig.environmentValue(for: UITestConfig.mockHasVideoKey) {
            let hasVideo = hasVideoString == "true"
            self.currentTrackHasVideo = hasVideo
            self.logger.debug("Loaded mock video availability: \(hasVideo)")
        }
    }

    /// Sets the YTMusicClient for API calls (dependency injection).
    func setYTMusicClient(_ client: any YTMusicClientProtocol) {
        self.ytMusicClient = client
    }

    /// Whether the WebView has reported observed (and normalized) metadata for `videoId`.
    func hasObservedWebMetadata(for videoId: String) -> Bool {
        self.observedWebMetadata?.videoId == videoId
    }

    /// Title and artist the lyrics search should run with for `videoId`.
    ///
    /// Prefers the WebView's observed, normalized metadata — that is what the user sees
    /// on the player bar — and falls back to the current track only so a slow or silent
    /// WebView cannot leave the lyrics panel permanently empty. Returns `nil` while the
    /// metadata is still a placeholder.
    func lyricsSearchMetadata(for videoId: String) -> (title: String, artist: String)? {
        if let observed = self.observedWebMetadata,
           observed.videoId == videoId,
           !observed.title.isEmpty,
           !observed.artist.isEmpty
        {
            return (observed.title, observed.artist)
        }

        guard let track = self.currentTrack,
              track.videoId == videoId,
              !track.title.isEmpty,
              track.title != "Loading...",
              !track.artistsDisplay.isEmpty
        else { return nil }
        return (track.title, track.artistsDisplay)
    }

    // MARK: - Public Methods

    /// Plays a track by video ID.
    func play(videoId: String) async {
        self.logger.debug("play() called with videoId: \(videoId)")
        self.logger.info("Playing video: \(videoId)")
        self.playbackRequestGeneration += 1
        self.cancelPendingPauseIntent()
        self.clearRestoredPlaybackSessionState()
        self.deactivateYouTubeAutoplayOutsideQueueState()
        self.currentEpisode = nil
        self.state = .loading
        self.songNearingEnd = false
        self.shouldSuppressAutoplayAfterQueueEnd = false
        // Playback is being decided here now: an in-place start or settle check still in flight for
        // the previous track must not act on a queue that has moved on.
        self.cancelPagePlaybackWatchdogs()

        // See `play(song:webLoadStrategy:episode:)`: release the previous video's per-track state.
        // Compare against the last loaded video so callers that update `currentTrack` before
        // calling in (e.g. `playWithMix`) still release it.
        if (self.pendingPlayVideoId ?? self.currentTrack?.videoId) != videoId {
            self.resetTrackStatus()
        }

        // Create a minimal Song object for now. Keep any artwork we already have for this video:
        // callers such as `playWithMix` set `currentTrack` from the queue first, and repeat-one
        // replays the song that is playing — dropping the thumbnail there blanked the now-playing
        // artwork until `fetchSongMetadata` happened to answer.
        let knownThumbnailURL = (self.currentTrack?.videoId == videoId ? self.currentTrack?.thumbnailURL : nil)
            ?? self.queue.first(where: { $0.videoId == videoId })?.thumbnailURL
        let previousTrack = self.currentTrack
        self.currentTrack = Song(
            id: videoId,
            title: "Loading...",
            artists: [],
            album: nil,
            duration: nil,
            thumbnailURL: knownThumbnailURL,
            videoId: videoId
        )

        // Remember the paired video when the entry (or a prior resolution) knows one.
        let variantSource = self.queue.first(where: { $0.videoId == videoId }) ?? self.currentTrack
        self.currentTrackVideoVariant = self.preferAudioVersions
            ? variantSource.flatMap { self.variantMatcher.videoVariant(of: $0) }
            : nil
        self.currentTrackHasVideo = self.currentTrackVideoVariant != nil

        self.pendingPlayVideoId = videoId
        self.pendingPlaybackVariantSeek = nil
        self.applyPendingStartGrace()
        self.noteTrackStart(from: previousTrack, to: videoId)

        // The position and the length belong to the track that just ended. Keeping them would leave the
        // player bar at the old song's position, make the *next* observation look like the end of a song
        // (see `isInsideNearEndTransitionWindow`) — which advanced the queue a second time — and hand the
        // lyrics search another track's length, which is what its version matching uses.
        self.progress = 0
        self.duration = 0

        self.applyPlaybackKindForPlayback(videoId: videoId, isPodcast: false)
        SingletonPlayerWebView.shared.loadVideo(videoId: videoId)

        // Fetch full song metadata in the background to get feedbackTokens
        await self.fetchSongMetadata(videoId: videoId)

        // Resolve the song variants of the upcoming queue entries ahead of their playback.
        self.resolveUpcomingVariants()
    }

    /// Whether a row carries only an id: the placeholder a link, or any caller that knows only a
    /// video id, builds before the API has said what the track is.
    private func isUnidentified(_ song: Song) -> Bool {
        song.title == "Loading..." && song.artists.isEmpty && song.musicVideoType == nil
    }

    /// Plays a song.
    func play(song: Song) async {
        await self.play(song: song, webLoadStrategy: .standard)
    }

    /// Plays a song.
    /// - Parameter webLoadStrategy: Controls duplicate-`videoId` behavior in ``SingletonPlayerWebView/loadVideo(videoId:strategy:)``
    ///   (repeat-one prefers in-place restart; queue drift correction may force a full page load).
    /// - Parameter episode: Artist episode metadata to preserve for standalone episode playback.
    func play(
        song: Song,
        webLoadStrategy: SingletonPlayerWebView.VideoLoadStrategy,
        episode: ArtistEpisode? = nil
    ) async {
        self.playbackRequestGeneration += 1
        let requestGeneration = self.playbackRequestGeneration
        self.cancelPendingPauseIntent()

        let requestedVideoId = song.videoId

        // A row that carries no type cannot be told from a song here, and the type is what decides
        // the page. A link is the obvious case — `AppDelegate` hands in a "Loading..." placeholder —
        // but a browsed row can lack it too: an album whose entry is the music video lists it under
        // the song's title with no `musicVideoType`, so it played the video while every surface
        // called it the song. The record is therefore asked for whenever the variant is unknown,
        // exactly as a link is: `getSong` is the request `fetchSongMetadata` makes after the load and
        // is cached, so this moves that fetch ahead of the page choice rather than adding one.
        var identifiedSong = song
        if identifiedSong.musicVideoType == nil,
           self.preferAudioVersions,
           episode == nil,
           !self.isPodcastTrack(identifiedSong),
           let client = self.ytMusicClient,
           let record = try? await client.getSong(videoId: identifiedSong.videoId)
        {
            // Only the type is missing from a row: keep the row itself when the record adds none.
            if record.musicVideoType != nil || self.isUnidentified(identifiedSong) {
                identifiedSong = record
            }
        }
        guard requestGeneration == self.playbackRequestGeneration else {
            self.logger.debug(
                "Playback request for \(requestedVideoId) was superseded while identifying it; not starting it"
            )
            return
        }

        // Resolve a video's song counterpart *before* choosing the page, so the track starts once, on
        // the version that should play. Resolution used to happen behind playback; when the answer
        // arrived the app reloaded the page to move the already-playing video onto its song — the
        // mid-song restart that could also surface a match decided after the fact. If the lookup is
        // already in flight elsewhere the entry stays on its video, which is still the right track.
        if self.preferAudioVersions, identifiedSong.isVideoVariant, identifiedSong.counterpart == nil {
            await self.variantMatcher.resolveAudioVariant(for: identifiedSong, client: self.ytMusicClient)
            guard requestGeneration == self.playbackRequestGeneration else {
                self.logger.debug(
                    "Playback request for \(requestedVideoId) was superseded while resolving its song; not starting it"
                )
                return
            }
        }

        // Always play the song/audio variant when one exists; the video is kept as the
        // counterpart for the sidebar video (see ``currentTrackVideoVariant``).
        let song = self.audioPreferredVariant(identifiedSong)

        // The queue row for the entry that was asked for follows it onto the version that is about
        // to play. Without this the queue kept the video's id while the page played the song's, which
        // the drift handlers read as two different tracks.
        if requestedVideoId != song.videoId,
           let queueIndex = self.queue.firstIndex(where: { $0.videoId == requestedVideoId })
        {
            self.queue[queueIndex] = song
        }
        self.currentTrackVideoVariant = self.preferAudioVersions
            ? self.variantMatcher.videoVariant(of: song)
            : nil

        self.logger.info("Playing song: \(song.title)")
        self.logger.debug("Web load strategy: \(String(describing: webLoadStrategy))")
        self.clearRestoredPlaybackSessionState()
        self.deactivateYouTubeAutoplayOutsideQueueState()
        self.currentEpisode = episode
        // Brief `.loading` until the observer reports playback; in-place restarts may flash loading briefly.
        self.state = .loading
        self.songNearingEnd = false
        self.shouldSuppressAutoplayAfterQueueEnd = false
        // Playback is being decided here now: an in-place start or settle check still in flight for
        // the previous track must not act on a queue that has moved on.
        self.cancelPagePlaybackWatchdogs()
        let previousTrack = self.currentTrack
        self.currentTrack = song
        // A paired music video is a video surface for the sidebar toggle even though the song plays.
        self.currentTrackHasVideo = self.currentTrackVideoVariant != nil
        // An episode's page draws a picture, so its video can be placed while it starts.
        if song.musicVideoType?.hasPicture == true {
            self.currentTrackHasVideo = true
        }

        // Kaset-driven track changes (`next()`, `previous()`, `playFromQueue`) don't produce a
        // WebView metadata change, so `updateTrackMetadata`'s `trackChanged` reconciliation never
        // runs. Reset the outgoing song's like/library state here so it cannot stick to the
        // incoming song.
        if previousTrack?.videoId != song.videoId {
            self.resetTrackStatus()
        }

        // Mark that we initiated this playback (to detect and correct YouTube's autoplay override)
        self.isKasetInitiatedPlayback = true

        // Use existing feedbackTokens if the song already has them
        if let tokens = song.feedbackTokens {
            self.currentTrackFeedbackTokens = tokens
            self.currentTrackInLibrary = song.isInLibrary ?? false
        }

        // SongLikeStatusManager cache is the most up-to-date source for like status;
        // use it to correct stale/missing song.likeStatus immediately.
        if let cachedStatus = SongLikeStatusManager.shared.status(for: song.videoId) {
            self.currentTrackLikeStatus = cachedStatus
        } else if let likeStatus = song.likeStatus, likeStatus != .indifferent {
            // A rating the song itself states is trusted and seeded into the cache, exactly as a
            // restored session does (see `applyRestoredPlaybackSession`). This is what lights the
            // transport's thumb for a song played from the Liked Music page: that page states each
            // row's rating (it *is* the list of liked songs) and its rows carry no feedback tokens,
            // because playlist parsing reads no per-track menus — so gating the stated rating on
            // tokens dropped it, and the thumb read "not liked" for a liked song.
            self.currentTrackLikeStatus = likeStatus
            SongLikeStatusManager.shared.setStatus(likeStatus, for: song.videoId)
        }
        // Nothing known about this song leaves the status as it is: a new track has already had it
        // reset above, and replaying the *same* track must not wipe a rating that only exists on this
        // service (the cache is written on every rating, but a state a surface set directly is not in
        // it). `fetchSongMetadata` below, and the WebView's own observation, fill an unknown status in.

        // The queue row is the song; the page is the variant the sidebar is showing. Normally that
        // is the song too, which is what gives the track its album art and album-version master.
        self.pendingPlayVideoId = self.playbackPageVideoId(for: song)
        self.pendingPlaybackVariantSeek = nil
        self.applyPendingStartGrace()
        self.noteTrackStart(from: previousTrack, to: song.videoId)

        // The position and the length belong to the track that just ended. Keeping them would leave the
        // player bar at the old song's position, make the *next* observation look like the end of a song
        // (see `isInsideNearEndTransitionWindow`) — which advanced the queue a second time — and hand the
        // lyrics search another track's length, which is what its version matching uses.
        self.progress = 0
        self.duration = 0

        self.applyPlaybackKindForPlayback(
            videoId: song.videoId, isPodcast: self.isPodcastTrack(song))
        SingletonPlayerWebView.shared.loadVideo(
            videoId: self.pendingPlayVideoId ?? song.videoId, strategy: webLoadStrategy)

        // Ask for the structured record when the row does not already state all of it. The like status
        // and the library state are what the transport draws, and a row parsed from a page carries
        // neither: `getSong` is the only place they come from (`fetchSongMetadata`).
        if song.feedbackTokens == nil || song.likeStatus == nil || song.isInLibrary == nil {
            await self.fetchSongMetadata(videoId: song.videoId)
        }

        // Resolve the song variants of the upcoming queue entries ahead of their playback.
        self.resolveUpcomingVariants()
    }

    /// Marks playback as confirmed started (used by tests and playback handoffs).
    func confirmPlaybackStarted() {
        self.state = .playing
        self.hasUserInteractedThisSession = true
        self.logger.info("Playback confirmed started, user interaction recorded")
    }

    func markPlaybackEnded() {
        self.state = .ended
    }

    func updateAdPlaybackState(_ isAdPlaying: Bool) {
        guard self.isAdPlaying != isAdPlaying else { return }
        self.isAdPlaying = isAdPlaying
        self.logger.info("Ad playback state changed: \(isAdPlaying)")
    }

    /// Flag to track when a song is nearing its end.
    var songNearingEnd: Bool = false

    /// Flag to track when we initiated a track change (to correct YouTube's autoplay interference).
    /// This is set when we call play() and cleared after the track loads.
    var isKasetInitiatedPlayback: Bool = false

    /// Flag to suppress YouTube autoplay after the native queue has finished.
    var shouldSuppressAutoplayAfterQueueEnd: Bool = false

    /// Indicates playback currently runs on a YouTube autoplay track outside Kaset's native queue.
    var isYouTubeAutoplayActive: Bool = false

    /// Seed video id for the currently observed YouTube autoplay run.
    var youTubeAutoplaySeedVideoId: String?

    /// Guards asynchronous queue synchronization while YouTube autoplay is active.
    var isFetchingYouTubeAutoplayQueue: Bool = false

    /// True while Kaset is waiting for YouTube autoplay metadata right after native queue completion.
    var isAwaitingYouTubeAutoplayAfterQueueEnd: Bool = false

    /// UI badge state for indicating the current playback session originated from YouTube autoplay.
    var isYouTubeAutoplayIndicatorVisible: Bool = false

    /// Queue row index that should be highlighted in queue UI.
    var queueHighlightIndex: Int? {
        guard !self.isYouTubeAutoplayActive, self.queue.indices.contains(self.currentIndex) else {
            return nil
        }
        return self.currentIndex
    }

    /// Marks that playback transitioned into YouTube autoplay outside Kaset's queue.
    func activateYouTubeAutoplay(videoId: String) {
        self.isYouTubeAutoplayActive = true
        self.isYouTubeAutoplayIndicatorVisible = true
        self.youTubeAutoplaySeedVideoId = videoId
        self.isAwaitingYouTubeAutoplayAfterQueueEnd = false
    }

    /// Clears only the outside-native-queue autoplay mismatch state.
    func deactivateYouTubeAutoplayOutsideQueueState() {
        self.isYouTubeAutoplayActive = false
        self.youTubeAutoplaySeedVideoId = nil
        self.isFetchingYouTubeAutoplayQueue = false
        self.isAwaitingYouTubeAutoplayAfterQueueEnd = false
    }

    /// Clears YouTube autoplay state when Kaset regains queue ownership.
    func clearYouTubeAutoplayState() {
        self.deactivateYouTubeAutoplayOutsideQueueState()
        self.isYouTubeAutoplayIndicatorVisible = false
    }

    /// Debounces repeat-one recovery `play()` when YouTube sends bursty metadata (safety net in `PlayerService+WebQueueSync`).
    /// Internal so the WebQueueSync extension can throttle; not part of the public API.
    var lastRepeatOneRecoveryInstant: ContinuousClock.Instant?

    /// Last accepted remote next/previous command for deduplicating dual command paths
    /// (MPRemoteCommandCenter and Web mediaSession).
    var lastRemoteSkipInstant: ContinuousClock.Instant?
    var lastRemoteSkipDirection: RemoteSkipDirection?

    /// Number of upcoming queue entries whose song/video variants are resolved ahead of playback.
    static let variantResolutionWindow = 4

    /// Resolves the song variants of the next few queue entries so a music video is swapped for
    /// its song **before** it starts playing.
    ///
    /// Safe to call often: entries already paired, cached, or previously found unmatched are skipped.
    func resolveUpcomingVariants() {
        guard self.preferAudioVersions, !self.queue.isEmpty else { return }
        let start = max(0, min(self.currentIndex, self.queue.count - 1))
        let end = min(start + Self.variantResolutionWindow, self.queue.count - 1)
        guard start <= end else { return }

        let window = Array(self.queue[start...end])
        let pending = self.variantMatcher.pendingResolutions(in: window)
        guard !pending.isEmpty else { return }

        let client = self.ytMusicClient
        Task { [weak self] in
            for videoSong in pending {
                guard let self else { return }
                await self.variantMatcher.resolveAudioVariant(for: videoSong, client: client)
                self.applyResolvedVariant(for: videoSong)
            }
        }
    }

    /// Applies a freshly resolved pairing to the queue and to the playing track.
    ///
    /// The playing track keeps playing uninterrupted: its display metadata becomes the song (so
    /// the album art is shown) while the video stays available as ``currentTrackVideoVariant``.
    private func applyResolvedVariant(for videoSong: Song) {
        let preferred = self.audioPreferredVariant(videoSong)
        guard preferred.videoId != videoSong.videoId else { return }

        if let index = self.queue.firstIndex(where: { $0.videoId == videoSong.videoId }) {
            self.queue[index] = preferred
        }

        if self.currentTrack?.videoId == videoSong.videoId {
            // Keep the like/library state: the rating belongs to the track, and the audio variant
            // has not been fetched yet.
            var promoted = preferred
            promoted.likeStatus = self.currentTrack?.likeStatus
            promoted.isInLibrary = self.currentTrack?.isInLibrary
            promoted.feedbackTokens = self.currentTrack?.feedbackTokens
            self.currentTrack = promoted
            self.currentTrackVideoVariant = videoSong.strippingCounterpart()
            self.currentTrackHasVideo = true

            // The page keeps playing the upload it started, at its own position. Moving an
            // already-playing track onto another upload means a page load in the middle of the
            // song — the restart that was heard as a stutter and as the app choosing a track by
            // itself. The queue row and the now-playing metadata already show the song, which is
            // what the listener sees; the next track starts on its song version from the first note.

            // A restored session is the exception, because it is not playing yet: its entry was
            // resolved after the page id was taken from the saved queue, and that page is still
            // only waiting for the first press. Leaving it on the video shows the song's artwork
            // while the video's upload plays, at the video's length. Nothing has started, so the
            // page can still be the one the track should have.
            if self.isPendingRestoredLoadDeferred, self.pendingPlayVideoId == videoSong.videoId {
                self.pendingPlayVideoId = promoted.videoId
                self.logger.info(
                    "Restored track resolved to its song; the waiting page is the song's too"
                )
            }
        }

        self.saveQueueForPersistence()
    }

    /// Updates whether the current track has video available.
    /// Kept as metadata for current track capabilities.
    ///
    /// The DOM fast path: once the API verdict for the playing video has landed, it
    /// sticks — later DOM updates for the same video are ignored so a track the API
    /// confirmed as video-less (ATV, no counterpart) keeps its button hidden.
    func updateVideoAvailability(hasVideo: Bool) {
        if let verdictId = self.authoritativeVideoAvailabilityVideoId,
           verdictId == (self.pendingPlayVideoId ?? self.currentTrack?.videoId)
        {
            return
        }
        let previousValue = self.currentTrackHasVideo
        self.currentTrackHasVideo = hasVideo

        if previousValue != hasVideo {
            self.logger.debug("Video availability updated: \(hasVideo)")
        }
    }

    /// Authoritative video availability from the API (`musicVideoType`/counterpart).
    ///
    /// Records the verdict for `videoId` so later DOM updates cannot override it.
    /// Reset on every track change (`applyPlaybackKindForPlayback`), so the DOM fast
    /// path stays live until the API answers for the new track.
    func updateVideoAvailabilityFromAPI(hasVideo: Bool, videoId: String) {
        self.authoritativeVideoAvailabilityVideoId = videoId
        let previousValue = self.currentTrackHasVideo
        self.currentTrackHasVideo = hasVideo

        if previousValue != hasVideo {
            self.logger.debug("Video availability from API updated: \(hasVideo)")
        }
    }

    /// Updates the mini player aspect ratio from observed HTML video dimensions.
    ///
    /// `videoId` is the video the dimensions were read from, so the ratio can outlive a
    /// reclassification of that same video (see ``miniPlayerVideoAspectRatioVideoId``).
    func updateMiniPlayerVideoDimensions(width: Int, height: Int, videoId: String? = nil) {
        guard width > 0, height > 0 else { return }

        let ratio = Double(width) / Double(height)
        guard ratio.isFinite, ratio >= 0.3, ratio <= 4.0 else { return }

        // A different video is a real change even when the ratio is the same: the tag is what
        // decides whether the next reclassification keeps this shape.
        if let videoId, videoId != self.miniPlayerVideoAspectRatioVideoId {
            self.miniPlayerVideoAspectRatio = ratio
            self.miniPlayerVideoAspectRatioVideoId = videoId
            return
        }

        if let currentRatio = self.miniPlayerVideoAspectRatio,
            abs(currentRatio - ratio) < 0.001
        {
            return
        }

        self.miniPlayerVideoAspectRatio = ratio
    }

    /// Toggles play/pause.
    func playPause() async {
        self.logger.debug("Toggle play/pause")

        // Follow the app's own playback state, not the mere existence of a page. Every track leaves a
        // `pendingPlayVideoId` behind, so using "a page exists" as "toggle the page" made this button
        // click YouTube's control whatever Kaset believed: from a stale `.loading` state it showed Play
        // and then paused the page, and the state never moved, so the next press played it again. The
        // transport and the page disagreed about a single press.
        if self.isPlaying || self.state == .buffering {
            await self.pause()
            return
        }

        if self.isPendingRestoredLoadDeferred
            || self.pendingPlayVideoId != nil && self.shouldLoadPendingVideoBeforePlayback
        {
            await self.resume()
            return
        }

        self.clearRestoredPlaybackSessionState()
        await self.resume()
    }

    /// Pauses playback.
    func pause() async {
        self.logger.debug("Pausing playback")

        if self.isPendingRestoredLoadDeferred {
            self.state = .paused
            // A page sounding anyway must be silenced: YouTube Music starts itself when it can, and a
            // pause that only moved the transport left the audio running with no way to stop it.
            SingletonPlayerWebView.shared.pause()
            return
        }

        self.clearRestoredPlaybackSessionState()
        // A pause is the reader's decision, so it is reflected at once instead of waiting for the
        // page's next report: a page that is still loading never reports "paused" (the state guard in
        // `applyObservedPlaybackState` keeps a load a load), which left the transport on Play while the
        // pause had been asked for.
        if self.state == .loading || self.state.isPlaying || self.state == .buffering {
            self.state = .paused
        }
        let pauseNeedsThePage = self.pendingPlayVideoId != nil
            && (self.state == .loading || self.shouldLoadPendingVideoBeforePlayback)
        if pauseNeedsThePage {
            // The page has no media to pause yet. Keep the request and apply it as soon as it has.
            self.pauseWhenPageReady = true
            SingletonPlayerWebView.shared.pauseWhenReady()
        }
        if self.pendingPlayVideoId != nil {
            SingletonPlayerWebView.shared.pause()
        } else {
            await self.evaluatePlayerCommand("pause")
        }
    }

    /// Keeps a paused transport paused while the machine sleeps and wakes.
    ///
    /// Sleep suspends the shared WebView with the machine, and wake gives it back to a page that may
    /// not honour the pause: WebKit reloads a document whose content process went away, YouTube Music
    /// restarts the media it believed was playing, and the page's own autoplay does not ask first.
    /// None of that is the listener asking for a song — the pause they chose is still their answer —
    /// so the pause is re-stated here, as the page-ready intent: a page that starts anyway is paused
    /// again, and the transport keeps saying paused while it is. Any command that asks for playback
    /// replaces the intent (`cancelPendingPauseIntent`).
    ///
    /// The hold is bounded by ``pauseAcrossSleepWindow``: past the wake it would fight the page's own
    /// controls, which a visible page owns (see `handOverToUser`).
    func holdPauseAcrossSleep() {
        self.pauseWhenPageReady = true
        SingletonPlayerWebView.shared.pauseWhenReady()
        self.logger.info("Holding the pause across sleep and wake")

        self.pauseAcrossSleepDeadline?.cancel()
        self.pauseAcrossSleepDeadline = Task { [weak self] in
            guard let window = self?.pauseAcrossSleepWindow else { return }
            try? await Task.sleep(for: window)
            guard !Task.isCancelled else { return }
            guard let self, self.pauseWhenPageReady else { return }
            self.cancelPendingPauseIntent()
            self.logger.info("The pause held across the wake is over; the page's controls are its own again")
        }
    }

    /// Resumes playback.
    func resume() async {
        self.logger.debug("Resuming playback")
        self.cancelPendingPauseIntent()

        guard let pendingPlayVideoId = self.pendingPlayVideoId else {
            self.clearRestoredPlaybackSessionState()
            await self.evaluatePlayerCommand("play")
            return
        }

        let shouldLoadPendingVideo = self.shouldLoadPendingVideoBeforePlayback
        if self.isPendingRestoredLoadDeferred {
            // `resume()` is only ever reached because something asked for playback — the play button,
            // a media key, AppleScript — so a restored session that is being resumed does start
            // playing once it is at the saved position. It used to be gated on the user having
            // interacted with the WebView earlier, which left the first press after launch seeking and
            // then sitting paused, needing a second press.
            self.beginRestoredPlaybackLoad(autoResumeAfterSeek: true)
        } else {
            self.clearRestoredPlaybackSessionState()
        }

        if shouldLoadPendingVideo {
            let isPodcast = self.isPodcastTrack(self.currentTrack)
            self.applyPlaybackKindForPlayback(videoId: pendingPlayVideoId, isPodcast: isPodcast)
            self.state = .loading
            SingletonPlayerWebView.shared.loadVideo(videoId: pendingPlayVideoId)
            return
        }

        if self.pendingPlayVideoId != nil {
            SingletonPlayerWebView.shared.play()
        } else {
            await self.evaluatePlayerCommand("play")
        }
    }

    /// Skips to next track.
    func next() async {
        self.logger.debug("Skipping to next track")
        self.clearRestoredPlaybackSessionState()

        // Prioritize local queue if we have one
        if !self.queue.isEmpty {
            // Repeat-one for natural **track end** is handled in `handleTrackEnded` (replay). The Next button advances the queue.

            // Handle shuffle mode - pick random track. The row that is playing is excluded: a draw
            // that landed on it made Next restart the current song instead of moving on.
            if self.shuffleEnabled {
                let candidates = self.queue.indices.filter { $0 != self.currentIndex }
                let randomIndex = candidates.randomElement() ?? self.currentIndex
                self.pushForwardSkipStackIfLeavingIndex(for: randomIndex)
                self.currentIndex = randomIndex
                if let nextSong = queue[safe: currentIndex] {
                    await self.play(song: nextSong)
                }
                await self.fetchMoreMixSongsIfNeeded()
                self.saveQueueForPersistence()
                return
            }

            // Normal next behavior
            if self.currentIndex < self.queue.count - 1 {
                self.pushForwardSkipStackIfLeavingIndex(for: self.currentIndex + 1)
                self.currentIndex += 1
                if let nextSong = queue[safe: currentIndex] {
                    await self.play(song: nextSong)
                }
                // Check if we should fetch more songs
                await self.fetchMoreMixSongsIfNeeded()
                self.saveQueueForPersistence()
            } else if self.repeatMode == .all {
                // Loop back to start if repeat all is enabled
                self.pushForwardSkipStackIfLeavingIndex(for: 0)
                self.currentIndex = 0
                if let firstSong = queue.first {
                    await self.play(song: firstSong)
                }
                self.saveQueueForPersistence()
            } else if self.mixContinuationToken != nil {
                // At end of queue with continuation: fetch a fresh batch and drop consumed songs.
                if await self.rolloverMixQueueAtEndIfNeeded() {
                    return
                }
            } else if self.pendingPlayVideoId != nil {
                // User pressed Next at queue end (for example after clearQueue keeps only current song).
                // Hand off to YouTube autoplay immediately instead of waiting for natural track end.
                self.shouldSuppressAutoplayAfterQueueEnd = false
                self.isAwaitingYouTubeAutoplayAfterQueueEnd = true
                SingletonPlayerWebView.shared.next()
            }
            // At end of queue with repeat off and no continuation, don't do anything
            return
        }

        // Standalone artist episodes are intentionally not in the local queue.
        // Do not let them fall through to YouTube Music's ambient next button.
        guard self.currentEpisode == nil else {
            self.logger.debug("Ignoring next for standalone artist episode playback")
            return
        }

        // Fall back to YouTube's next if no local queue
        if self.pendingPlayVideoId != nil {
            SingletonPlayerWebView.shared.next()
        }
    }

    /// Skips to next track from external remote controls (Now Playing / media keys).
    func nextFromRemoteControl() async {
        guard self.shouldAcceptRemoteSkip(.next) else {
            self.logger.debug("Ignoring duplicate remote next command")
            return
        }
        await self.next()
    }

    /// Goes to previous track.
    func previous() async {
        self.logger.debug("Going to previous track")
        self.clearRestoredPlaybackSessionState()

        // Prioritize local queue if we have one
        if !self.queue.isEmpty {
            // Standard behavior: past the first few seconds, Previous always goes to the start of the *current* track first.
            // Only when already near the start (progress ≤ 3s) do we go to the prior queue item or undo a `next()` skip.
            if self.progress > 3 {
                // Must use `seek(to:)` so `self.progress` updates immediately; raw WebView seek leaves stale progress
                // and every subsequent Previous keeps hitting this branch (never reaches prior track).
                await self.seek(to: 0)
                return
            }

            if let priorIndex = self.forwardSkipIndexStack.popLast(),
                self.queue.indices.contains(priorIndex)
            {
                self.currentIndex = priorIndex
                if let prevSong = self.queue[safe: priorIndex] {
                    await self.play(song: prevSong)
                }
                self.saveQueueForPersistence()
                return
            }

            if self.currentIndex > 0 {
                self.currentIndex -= 1
                if let prevSong = queue[safe: currentIndex] {
                    await self.play(song: prevSong)
                }
                self.saveQueueForPersistence()
            } else {
                // At start of queue, just restart current track
                await self.seek(to: 0)
            }
            return
        }

        // Standalone artist episodes are intentionally not in the local queue.
        // Do not restart them or fall through to YouTube Music's ambient previous button.
        guard self.currentEpisode == nil else {
            self.logger.debug("Ignoring previous for standalone artist episode playback")
            return
        }

        // Fall back to YouTube's previous if no local queue
        if self.progress > 3 {
            await self.seek(to: 0)
        } else {
            SingletonPlayerWebView.shared.previous()
        }
    }

    /// Goes to previous track from external remote controls (Now Playing / media keys).
    func previousFromRemoteControl() async {
        guard self.shouldAcceptRemoteSkip(.previous) else {
            self.logger.debug("Ignoring duplicate remote previous command")
            return
        }
        await self.previous()
    }

    /// Seeks to a specific time.
    func seek(to time: TimeInterval) async {
        let clampedTime = self.duration > 0 ? min(max(time, 0), self.duration) : max(time, 0)
        self.logger.debug("Seeking to \(clampedTime)")

        if self.isPendingRestoredLoadDeferred {
            self.progress = clampedTime
            self.pendingRestoredSeek = clampedTime
            return
        }

        self.clearRestoredPlaybackSessionState()
        if self.pendingPlayVideoId != nil {
            SingletonPlayerWebView.shared.seek(to: clampedTime)
            self.progress = clampedTime
        } else {
            await self.evaluatePlayerCommand("seekTo(\(clampedTime), true)")
        }
    }

    /// Sets the volume.
    func setVolume(_ value: Double) async {
        let clampedValue = max(0, min(1, value))
        self.volume = clampedValue

        // Persist volume to UserDefaults (including mute state of 0)
        UserDefaults.standard.set(clampedValue, forKey: Self.volumeKey)

        if self.pendingPlayVideoId != nil {
            SingletonPlayerWebView.shared.setVolume(clampedValue)
        } else {
            await self.evaluatePlayerCommand("setVolume(\(Int(clampedValue * 100)))")
        }
    }

    /// Toggles mute state. Remembers previous volume for unmuting.
    func toggleMute() async {
        if self.isMuted {
            // Unmute - restore previous volume
            let restoredVolume = self.volumeBeforeMute > 0 ? self.volumeBeforeMute : 1.0
            await self.setVolume(restoredVolume)
            self.logger.info("Unmuted, volume restored to \(restoredVolume)")
        } else {
            // Mute - save current volume and set to 0
            self.volumeBeforeMute = self.volume
            // Persist volumeBeforeMute so we can restore after app restart
            UserDefaults.standard.set(self.volumeBeforeMute, forKey: Self.volumeBeforeMuteKey)
            await self.setVolume(0)
            self.logger.info("Muted")
        }
    }

    /// Toggles shuffle mode.
    func toggleShuffle() {
        self.shuffleEnabled.toggle()
        // Persist shuffle state to UserDefaults if setting is enabled
        if SettingsManager.shared.rememberPlaybackSettings {
            UserDefaults.standard.set(self.shuffleEnabled, forKey: Self.shuffleEnabledKey)
        }
        let status = self.shuffleEnabled ? "enabled" : "disabled"
        self.logger.info("Shuffle mode: \(status)")
    }

    /// Cycles through repeat modes: off -> all -> one -> off.
    func cycleRepeatMode() {
        switch self.repeatMode {
        case .off:
            self.repeatMode = .all
        case .all:
            self.repeatMode = .one
        case .one:
            self.repeatMode = .off
        }
        // Persist repeat mode to UserDefaults if setting is enabled
        if SettingsManager.shared.rememberPlaybackSettings {
            let modeString =
                switch self.repeatMode {
                case .off:
                    "off"
                case .all:
                    "all"
                case .one:
                    "one"
                }
            UserDefaults.standard.set(modeString, forKey: Self.repeatModeKey)
        }
        let mode = self.repeatMode
        self.logger.info("Repeat mode: \(String(describing: mode))")
    }

    /// Stops playback and clears state.
    func stop() async {
        self.logger.debug("Stopping playback")
        self.clearRestoredPlaybackSessionState()
        self.clearYouTubeAutoplayState()
        await self.evaluatePlayerCommand("pauseVideo()")
        self.state = .idle
        self.songNearingEnd = false
        self.isKasetInitiatedPlayback = false
        self.shouldSuppressAutoplayAfterQueueEnd = false
        self.currentEpisode = nil
        self.currentTrack = nil
        self.updateCurrentPlaybackKind(using: nil)
        self.progress = 0
        self.duration = 0
    }

    // MARK: - Private Methods

    /// Legacy method for evaluating player commands - now delegates to SingletonPlayerWebView.
    private func evaluatePlayerCommand(_ command: String) async {
        // Commands are now routed through SingletonPlayerWebView
        switch command {
        case "pause", "pauseVideo()":
            SingletonPlayerWebView.shared.pause()
        case "play", "playVideo()":
            SingletonPlayerWebView.shared.play()
        default:
            if command.hasPrefix("seekTo(") {
                let timeStr = command.dropFirst(7).prefix(while: { $0 != "," && $0 != ")" })
                if let time = Double(timeStr) {
                    SingletonPlayerWebView.shared.seek(to: time)
                }
            } else if command.hasPrefix("setVolume(") {
                let volStr = command.dropFirst(10).dropLast()
                if let vol = Int(volStr) {
                    SingletonPlayerWebView.shared.setVolume(Double(vol) / 100.0)
                }
            }
        }
    }

    private func shouldAcceptRemoteSkip(_ direction: RemoteSkipDirection) -> Bool {
        let now = ContinuousClock.now
        if let lastInstant = self.lastRemoteSkipInstant,
            let lastDirection = self.lastRemoteSkipDirection,
            lastDirection == direction,
            now - lastInstant < .milliseconds(350)
        {
            return false
        }

        self.lastRemoteSkipInstant = now
        self.lastRemoteSkipDirection = direction
        return true
    }
}
