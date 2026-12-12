import Foundation

// MARK: - PlayerBarLoadingIndicator

/// What the player bar's loading strip draws while the shared WebView is bringing something up.
struct PlayerBarLoadingIndicator: Equatable {
    /// How the strip is drawn.
    enum Style: Equatable {
        /// There is a real fraction to draw: the strip fills from the left.
        case determinate
        /// There is nothing to measure: the strip breathes in place.
        case indeterminate
    }

    /// How the strip is drawn.
    let style: Style

    /// How much of the strip is filled, `0...1`. Only meaningful for ``Style/determinate``.
    let fraction: Double

    init(style: Style, fraction: Double = 0) {
        self.style = style
        self.fraction = min(max(fraction, 0), 1)
    }

    /// Whether the strip is drawn in the indeterminate style.
    var isIndeterminate: Bool {
        self.style == .indeterminate
    }
}

// MARK: - PlayerBarLoadingRule

/// Turns what the shared WebView is doing into what the player bar draws.
///
/// Three things can make the bar wait, and they want two different drawings:
///
/// - **A page load**, whose fraction the WebView reports itself. It is the preload at launch and
///   every watch page a track change navigates to, it is the longest of the waits, and it is the
///   only one Kaset can measure — so the strip crosses the bar.
/// - **Playback that has been asked for but has not started.** The page is up and YouTube is
///   working through ads, stream selection and DRM, with nothing to measure; the honest drawing is
///   a strip that keeps breathing rather than one that pretends to know how far along it is.
/// - **A page load that was over too fast to be seen.** The preload can end before the window has
///   finished appearing, and a strip that vanishes with it is indistinguishable from one that was
///   never there. That window is also real work — the page is booting its player — so it draws as
///   the same stripe with nothing to measure, until the tail runs out.
///
/// A page load outranks the other two because it is the measured answer while it lasts.
enum PlayerBarLoadingRule {
    static func indicator(
        pageLoadFraction: Double?,
        isStartingPlayback: Bool,
        isWarmingUp: Bool = false
    ) -> PlayerBarLoadingIndicator? {
        if let pageLoadFraction {
            return PlayerBarLoadingIndicator(style: .determinate, fraction: pageLoadFraction)
        }
        guard isStartingPlayback || isWarmingUp else { return nil }
        return PlayerBarLoadingIndicator(style: .indeterminate)
    }
}

// MARK: - PlayerBarLoadingLinger

/// How long the loading strip keeps pulsing once a page load has ended.
///
/// A page load is not necessarily *seen*. The preload starts as soon as the app is signed in, and it can
/// be over while the window is still appearing — so on a machine where the page takes a second and the
/// window takes three, a strip that ends with the load is indistinguishable from no strip at all. The
/// tail is what makes it visible either way, and it is honest about what it shows: the page still has to
/// boot its player, and none of that reports anything the bar could measure.
///
/// It costs nothing when there is something better to do with the bar: playback starting ends it, and a
/// fresh page load takes it over.
enum PlayerBarLoadingLinger {
    /// How long the stripe keeps pulsing after a page load ends. Long enough to survive a window that is
    /// still coming up, short enough that it is gone before the user wonders what it is waiting for.
    static let tail: TimeInterval = 4
}

// MARK: - PlayerWebViewObservation

/// How much of what the page says Kaset is entitled to believe.
///
/// A page is only worth as much as the state it is in: a warm page has no track, and a page loaded
/// early was told it started playing when its autoplay was swallowed. Splitting *which track the page
/// is showing* from *what its player is doing* is what lets a preload deliver exactly the observations
/// it can be trusted with — the track's title, artist and artwork — while keeping the ones it cannot
/// out of the app's state.
enum PlayerWebViewObservation: Equatable {
    /// Nothing: the page is not showing a track Kaset plays, so it has nothing to say.
    case none
    /// Which track the page is showing: title, artist, artwork, video id.
    case metadata
    /// The above, plus what the page's player is doing — position, duration, playing flag, ads,
    /// track end, remote control, lyric time.
    case playback
}

// MARK: - PlayerWebViewPage

/// What the page in the shared WebView is for. The distinction matters twice over: a page that is not
/// being played from must not report to the app, and a page loaded early must not be replaced.
enum PlayerWebViewPage: Equatable {
    /// Nothing has been navigated to yet.
    case empty
    /// The YouTube Music shell: loaded to be warm, carrying no track, held silent.
    case shell
    /// A track's watch page, loaded early and held silent until Kaset asks it to play.
    case preloaded
    /// A watch page Kaset is playing from, whose own observations are the app's.
    case playback

    /// What the page is allowed to change in the app.
    ///
    /// - `.shell` has no track at all.
    /// - `.preloaded` is a YouTube Music player that was told it started when its autoplay was
    ///   swallowed: its position, duration and playing flag describe a performance that never
    ///   happened, and its queue and end-of-track signals would drive `next()` and `play()` from a page
    ///   that is deliberately silent. Believing any of that would put a track that is not playing into
    ///   the app's state and would zero the progress a restored session is showing. Its *metadata* is a
    ///   different matter — which song the page is showing, and its title, artist and artwork, are
    ///   exactly what a preloaded first song is waiting to have normalized.
    /// - `.playback` is the page Kaset is playing from: its observations are the app's.
    var observation: PlayerWebViewObservation {
        switch self {
        case .empty, .shell: .none
        case .preloaded: .metadata
        case .playback: .playback
        }
    }

    /// Whether the page's own player observations may be applied to playback state.
    var isAuthoritative: Bool {
        self.observation == .playback
    }

    /// Whether the page is being kept quiet on purpose.
    var isSilent: Bool {
        self == .shell || self == .preloaded
    }

    /// Whether Kaset's own transport may drive the page's player.
    ///
    /// The shell is hosted at launch only to warm the app, and it carries no track of Kaset's: asking
    /// its player to play starts whatever YouTube Music itself holds (the account's last song), on a
    /// page whose reports the app deliberately ignores — a bar saying paused over a song nobody chose.
    /// A preloaded page is the pending track and may be driven (that is what lifts its hold), and a
    /// playback page is the one already playing.
    var acceptsPlaybackCommands: Bool {
        switch self {
        case .empty, .shell: false
        case .preloaded, .playback: true
        }
    }
}

/// What to do about a preload hold Kaset has asked to lift (see
/// ``PlayerWebViewPreload/holdRelease(isPageLoading:)``).
enum PreloadHoldRelease: Equatable {
    /// The document that carries the hold is up: lift it.
    case applyNow
    /// The document that carries the hold is still arriving: lift it there, once it is up.
    case waitForPageLoad
}

// MARK: - PlayerWebViewPreload

/// What the app does with the shared WebView before anything is played.
///
/// Creating the WebView and booting YouTube Music used to happen on the user's first press of play,
/// so the first song of every session paid for the whole page: the JS bundle, the service worker,
/// the cookie and DRM machinery, the watch page's own player boot. That is seconds of an app that
/// has been up and looked ready for a while, and it lands exactly when the user asked for music.
///
/// So the WebView is created and given a page as soon as the app is signed in:
///
/// - With a track already known — a restored session knows its song before anything plays — the
///   **track's watch page** is loaded, held silent, and (when the session has a position to resume
///   from) pointed at that position. Pressing play then starts instead of loading.
/// - With no track to be ready for, the **shell** is loaded: the cheapest thing that warms the app,
///   and it carries nothing that could play.
///
/// Neither page may make a sound before the user asks: Kaset permits autoplay, so a watch page left
/// to itself plays, and YouTube Music will start it itself if it can. The gate
/// (`SingletonPlayerWebView.preloadGateScript`) holds the page, only Kaset's own controls lift it, and a
/// held page that reports itself playing anyway is stopped (`SingletonPlayerWebView.silenceHeldPage`).
enum PlayerWebViewPreload {
    /// The page to load.
    enum Target: Equatable {
        /// A track's watch page, held ready and silent.
        case activeSong(videoId: String)
        /// The YouTube Music shell.
        case shell
    }

    /// Whether the player layer should be hosted: a pending video needs it for playback and for a
    /// restored session's resume, and a signed-in session needs it for the preload.
    static func shouldHostPlayerWebView(isSignedIn: Bool, hasPendingVideo: Bool) -> Bool {
        hasPendingVideo || isSignedIn
    }

    /// Whether the main window's hidden 1×1 audio layer is hosted.
    ///
    /// The layer stays mounted for the whole signed-in session, including while the sidebar holds the
    /// surface for a track with a video. The sidebar is not a guaranteed host: its surface lives in a
    /// sidebar page that is dismantled and mounted again when the screen changes, and a queue advance
    /// is exactly when that happens. Standing the layer down for it left the shared WebView with no
    /// superview at the moment the next track started — WebKit saw `viewWindow 0x0` — and a page with
    /// no window may not load media (`not allowed to load in background, waiting`), so the new track
    /// was shown, the queue moved on, and nothing played.
    ///
    /// Holding both hosts costs nothing: ``PlayerSurfaceOwnership/mayHost(isExpanded:owner:container:presentationEnabled:)``
    /// keeps the parked layer from taking the page from a live video surface, and when that surface is
    /// dismantled the parked layer is the surviving host the page is handed to (see
    /// ``PlayerWebViewHosting``).
    ///
    /// The fullscreen podcast slot is the exception: it is part of the window's own layout and is up
    /// for the whole experience, so the layer stands down for it.
    static func shouldHostHiddenLayer(
        playerSurfaceEnabled: Bool,
        isPodcastFullscreenPresented: Bool,
        isSignedIn: Bool,
        hasPendingVideo: Bool
    ) -> Bool {
        guard playerSurfaceEnabled, !isPodcastFullscreenPresented else { return false }
        return Self.shouldHostPlayerWebView(isSignedIn: isSignedIn, hasPendingVideo: hasPendingVideo)
    }

    /// The page to load into an empty WebView.
    ///
    /// A restored session knows its track before anything is played, and that track's watch page is
    /// exactly the page the first press of play would otherwise spend seconds loading.
    static func target(activeVideoId: String?) -> Target {
        guard let activeVideoId, !activeVideoId.isEmpty else { return .shell }
        return .activeSong(videoId: activeVideoId)
    }

    /// Whether the shell may still be loaded.
    ///
    /// Only into a WebView that has nothing in it: the shell is a placeholder for "no track yet" and
    /// must never replace a page that is being played from.
    static func canLoadShell(currentVideoId: String?, page: PlayerWebViewPage) -> Bool {
        currentVideoId == nil && page == .empty
    }

    /// Whether a track's watch page may still be preloaded.
    ///
    /// Into an empty WebView, or one showing the shell — a shell that was loaded before the session's
    /// track was known is only a placeholder, and the track is worth more. A page that already has a
    /// track in it (preloaded or playing) is never replaced: preloading exists to be ready, never to
    /// change what is on screen.
    static func canLoadPreload(currentVideoId: String?, page: PlayerWebViewPage) -> Bool {
        currentVideoId == nil && (page == .empty || page == .shell)
    }

    /// Whether a silent page may be handed over to whatever surface is drawing it.
    ///
    /// A restored session's page is loaded ahead of a play that has not happened yet: handing it over
    /// started the episode on launch, before anything was pressed. Its hold falls when Kaset drives
    /// playback, which is the reader asking for it.
    static func canHandOverToUser(isPageSilent: Bool, isPendingRestoredLoadDeferred: Bool) -> Bool {
        isPageSilent && !isPendingRestoredLoadDeferred
    }

    /// What to do about a preload hold Kaset has asked to lift.
    ///
    /// The hold is code the *document* installs for itself, from the `kaset_preload` flag in the
    /// page's URL, so a release only reaches a document that is up: one asked for while the page is
    /// loading runs against the document being replaced, and the arriving page keeps its own hold.
    static func holdRelease(isPageLoading: Bool) -> PreloadHoldRelease {
        isPageLoading ? .waitForPageLoad : .applyNow
    }

    /// Whether a host (`PersistentPlayerView`) may deliver the page for a track.
    ///
    /// The player owns the page: `play(song:)`, `play(videoId:)` and `switchPlaybackVariant` ask the
    /// WebView for the track they chose. A host only draws that page, and may load one itself in one
    /// case — the first host to mount after a play that had no WebView to load into yet. Hosts used to
    /// load whenever the page was not on *their own* id, so every host that mounted or re-rendered
    /// during a track change navigated for the same change: one skip asked the page's player three
    /// times in eleven milliseconds, each call overwriting the id the previous had just set.
    static func canLoadTrackPage(currentVideoId: String?, page: PlayerWebViewPage) -> Bool {
        currentVideoId == nil && (page == .empty || page == .shell)
    }
}
