#if DEBUG
import AppKit
import SwiftUI

// MARK: - FrameRecorder

/// Records main-thread display-link ticks around an event and reports the gaps between them.
///
/// A display link on the main run loop only fires when the main thread is free, so a gap much wider
/// than one display refresh is a dropped frame. The link comes from the screen rather than a view:
/// the harness window is offscreen, and `NSView.displayLink` stops ticking for it.
@MainActor
private final class FrameRecorder: NSObject {
    private var link: CADisplayLink?
    private var ticks: [CFTimeInterval] = []

    func start() {
        let link = NSScreen.main?.displayLink(target: self, selector: #selector(self.tick(_:)))
        link?.add(to: .main, forMode: .common)
        self.link = link
    }

    func reset() {
        self.ticks.removeAll()
    }

    func stop() {
        self.link?.invalidate()
        self.link = nil
    }

    @objc private func tick(_: CADisplayLink) {
        self.ticks.append(CACurrentMediaTime())
    }

    func report() -> [String: Any] {
        let ticks = self.ticks
        guard let first = ticks.first, let last = ticks.last, ticks.count > 1 else {
            return ["ticks": ticks.count]
        }
        var gaps: [Double] = []
        for index in 1 ..< ticks.count {
            gaps.append((ticks[index] - ticks[index - 1]) * 1000)
        }
        let maxGap = gaps.max() ?? 0
        let meanGap = gaps.reduce(0, +) / Double(gaps.count)
        let over20 = gaps.filter { $0 > 20 }
        let over33 = gaps.filter { $0 > 33 }
        let over50 = gaps.filter { $0 > 50 }
        var longGaps: [[String: Any]] = []
        for index in 1 ..< ticks.count where (ticks[index] - ticks[index - 1]) * 1000 > 20 {
            longGaps.append([
                "atMs": Int((ticks[index - 1] - first) * 1000),
                "gapMs": ((ticks[index] - ticks[index - 1]) * 1000 * 10).rounded() / 10,
            ])
        }
        // The worst gap in each 100 ms slice, so a stall's time in the transition is readable.
        var slices: [Double] = []
        var sliceStart = first
        var sliceMax = 0.0
        for index in 1 ..< ticks.count {
            let gap = (ticks[index] - ticks[index - 1]) * 1000
            if (ticks[index] - sliceStart) >= 0.1 {
                slices.append((sliceMax * 10).rounded() / 10)
                sliceStart = ticks[index]
                sliceMax = 0
            }
            sliceMax = max(sliceMax, gap)
        }
        slices.append((sliceMax * 10).rounded() / 10)
        return [
            "ticks": ticks.count,
            "durationMs": Int((last - first) * 1000),
            "maxGapMs": (maxGap * 10).rounded() / 10,
            "meanGapMs": (meanGap * 100).rounded() / 100,
            "gapsOver20": over20.count,
            "gapsOver33": over33.count,
            "gapsOver50": over50.count,
            "longGaps": longGaps,
            "worstGapPer100ms": slices,
        ]
    }
}

// MARK: - KasetHarness

/// One instance of the app's real window, mounted offscreen and readable.
///
/// Debug builds only: a release app carries no test machinery.
///
/// It builds the same `KasetRootView` the app hands to its window, from fixtures, with the player
/// WebView off and no Keychain read — so mounting it neither reaches the network nor the account.
///
/// The window is ordered in but cannot be seen or focused: fully transparent, beyond every display,
/// never made key, in a process that `--probe` marks `.prohibited`. That is what lets tests and a
/// shell look at the app without taking the reader's screen.
///
/// What it can see, measured rather than assumed:
///
/// - layout, drawing and `renderPNG` — yes;
/// - navigation and the state the window publishes — yes;
/// - the pages' own `onAppear`/`.task` — only in a launched process (`--probe`), never in
///   `swift test`; that is why `feedRequested` exists and why content is a probe scenario;
/// - the accessibility tree — not at all offscreen, so there is no API for it here.
@MainActor
final class KasetHarness {
    enum HarnessError: Error, CustomStringConvertible {
        case notMounted
        case noDrawing

        var description: String {
            switch self {
            case .notMounted: "the harness was not mounted"
            case .noDrawing: "the mounted window produced no layer to draw"
            }
        }
    }

    /// The app's own opening size.
    static let width: CGFloat = 1280
    static let height: CGFloat = 820

    let services: KasetServices
    let windowState = AppWindowState()
    private(set) var window: NSWindow?
    private var hosting: NSHostingView<AnyView>?

    /// - Parameter client: The API fixture the window reads. Defaults to the app's own UI-test fake,
    ///   so the harness and the UI suites describe the same world.
    init(client: (any YTMusicClientProtocol)? = nil) {
        let client = client ?? MockUITestYTMusicClient()
        let webKit = WebKitManager.makingIsolated()
        let auth = AuthService(webKitManager: webKit, initialState: .loggedIn(sapisid: "test-cookie"))
        let player = PlayerService()

        self.services = KasetServices(
            authService: auth,
            webKitManager: webKit,
            playerService: player,
            client: client,
            accountService: AccountService(ytMusicClient: client, authService: auth),
            likeStatusManager: .shared,
            scrobblingCoordinator: ScrobblingCoordinator(playerService: player, services: []),
            discordPresenceService: DiscordPresenceService(),
            syncedLyricsService: SyncedLyricsService(cacheStore: LyricsCacheStore()),
            podcastTranscriptService: PodcastTranscriptService(client: client),
            // The harness reaches nothing: comments stay empty rather than asking the web host.
            commentsService: CommentsService(client: CommentsClientStub()),
            canvasService: CanvasService(),
            castService: nil,
            updaterService: nil,
            vocalSeparationService: VocalSeparationService(playerService: player, client: client),
            playerSurfaceEnabled: false
        )
    }

    // MARK: - Mounting

    func mount() {
        guard self.window == nil else { return }

        let hosting = NSHostingView(
            rootView: AnyView(KasetRootView(services: self.services, windowState: self.windowState))
        )
        hosting.frame = NSRect(x: 0, y: 0, width: Self.width, height: Self.height)
        hosting.wantsLayer = true

        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.contentMinSize = NSSize(width: 900, height: 600)
        window.contentView = hosting

        // Invisible before it is ordered in, so no frame of it is ever drawn: zero alpha, placed past
        // every display, ordered without activating, never made key.
        //
        // Ordered in at all because SwiftUI realizes its content for a window that is on screen; an
        // unordered window laid out and painted, but its pages stayed empty. Nothing here touches the
        // process (activation policy, `finishLaunching`): those are process-wide, and a suite that
        // states them changes every suite after it.
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        self.pump(0.3)

        self.window = window
        self.hosting = hosting
    }

    func close() {
        self.window?.orderOut(nil)
        self.window = nil
        self.hosting = nil
    }

    // MARK: - The fullscreen player

    /// A podcast episode in the player bar, so the fullscreen podcast view is the one that is presented.
    func installPodcastFixtureTrack() {
        // The artist marker is what `isPodcastTrack` reads, and it is read from the track itself, so the
        // classification needs no playback: a podcast that is classified through `isSidebarVideoEnabled`
        // asks the WebView for a video variant the harness does not have.
        self.services.playerService.currentTrack = Song(
            id: "fixture-episode",
            title: "Fixture Episode",
            artists: [Artist(id: "podcast", name: "Fixture Podcast")],
            videoId: "fixture-episode"
        )
    }

    /// The podcast player, opened and closed: the bar must come off it while it is up and come back when it
    /// closes, and nothing in the window may move.
    func podcastReport(into directory: URL) throws -> [String: Any] {
        _ = self.waitUntil(timeout: 10) { self.feedRequested }
        self.installPodcastFixtureTrack()
        let before = self.playerReading()
        _ = try self.renderThemeFrame(to: directory.appendingPathComponent("podcast-0-before.png"))

        self.services.playerService.showFullscreenNowPlaying = true
        self.pump(0.8)
        let open = self.playerReading()
        let openIsPodcast = self.services.playerService.isFullscreenPodcastPresented
        _ = try self.renderThemeFrame(to: directory.appendingPathComponent("podcast-1-open.png"))

        self.services.playerService.showFullscreenNowPlaying = false
        self.pump(0.5)
        let closed = self.playerReading()
        _ = try self.renderThemeFrame(to: directory.appendingPathComponent("podcast-2-closed.png"))

        let checks: [String: Bool] = [
            "podcastIsPresented": (open["fullscreenPresented"] as? Bool) == true && openIsPodcast,
            "musicPlayerNotPresented": (open["hostTakesClicks"] as? Bool) == false,
            "barHiddenOverPodcast": (open["toolbarViewHidden"] as? Bool) == true,

            "toolbarRowUnchanged": Self.sameRect(before["toolbarRow"], open["toolbarRow"]),
            "windowButtonsUnchanged": Self.sameRects(before["trafficLights"], open["trafficLights"]),
            "splitUnchanged": Self.sameRect(before["split"], open["split"]),
            "pageScrollUnchanged": (before["pageScrollY"] as? Double) == (open["pageScrollY"] as? Double),
            "noChildWindows": (open["childWindows"] as? Int) == 0,
            "barBackAfterClose": (closed["toolbarViewHidden"] as? Bool) == false,
        ]
        return [
            "passed": checks.values.allSatisfy { $0 },
            "checks": checks,
            "before": before,
            "open": open,
            "closed": closed,

        ]
    }

    /// Swaps the track while the fullscreen player is open and draws a frame at each step of the move.
    ///
    /// The second cover is green left / orange right, unlike the first pink / blue, so a frame says
    /// where each cover is. Each stage saves a PNG and samples the colour across the card's middle row.
    func artworkSwapReport(into directory: URL) throws -> [String: Any] {
        _ = self.waitUntil(timeout: 10) { self.feedRequested }
        self.installFixtureTrack()
        let player = self.services.playerService
        let firstSong = player.currentTrack
        let artworkURL = URL(string: "https://example.invalid/fixture-artwork-b.jpg")
        if let artworkURL {
            ImageCache.shared.storeForHarness(Self.secondFixtureArtwork(), for: artworkURL)
        }
        let secondSong = Song(
            id: "fixture-song-b",
            title: "Second Fixture Song",
            artists: [Artist(id: "fixture-artist-b", name: "Second Fixture Artist")],
            duration: 180,
            thumbnailURL: artworkURL,
            videoId: "fixture-video-b"
        )
        // A two-song queue, so the queue highlight says which way each skip went.
        if let firstSong {
            player.queue = [firstSong, secondSong]
            player.currentIndex = 0
        }
        player.showFullscreenNowPlaying = true
        self.pump(1.0)
        // The offscreen host paints the overlay only after a display pass; capture until the card
        // shows its cover rather than timing it by a fixed wait.
        var before = try self.renderSwapFrame(to: directory.appendingPathComponent("swap-before.png"))
        for _ in 0 ..< 20 where !Self.cardHasCover(before) {
            self.pump(0.25)
            before = try self.renderSwapFrame(to: directory.appendingPathComponent("swap-before.png"))
        }
        player.currentIndex = 1
        let forward = try self.captureSwap(to: directory, prefix: "fwd", changingTo: secondSong)
        self.pump(0.6)
        player.currentIndex = 0
        var backward: [[String: Any]] = []
        if let firstSong {
            backward = try self.captureSwap(to: directory, prefix: "back", changingTo: firstSong)
        }
        player.showFullscreenNowPlaying = false
        self.pump(0.6)
        return [
            "directory": directory.path,
            "before": before,
            "forward": forward,
            "backward": backward,
        ]
    }

    // MARK: - Fullscreen track transition pacing

    /// Measures the main thread's frame pacing through a fullscreen track change with lyrics on
    /// screen: a display link ticks at the display rate while the track changes, the new track's
    /// lyrics arrive partway through the move, and every gap between ticks above a frame is counted.
    ///
    /// The report is the before/after number for "the transition stutters": a smooth transition
    /// has no gap much past 16.7 ms at 60 Hz, while a stalled main thread drops frames and shows up
    /// as a long gap and a share of the window with no ticks at all.
    func transitionReport(
        into directory: URL,
        rounds: Int = 1,
        lyricsDelayMs: Double = 120,
        stepsClock: Bool = true
    ) throws -> [String: Any] {
        _ = self.waitUntil(timeout: 10) { self.feedRequested }
        // The shell runs a one-time sidebar surface / ink diagnostic 2.5 s after launch that renders
        // the whole sidebar and scans its pixels on the main thread. Let it finish before measuring,
        // so the probe prices the track change and not the launch report.
        self.pump(3.0)
        self.installFixtureTrack()
        let player = self.services.playerService
        guard let firstSong = player.currentTrack else { throw HarnessError.noDrawing }
        let artworkURL = URL(string: "https://example.invalid/fixture-artwork-b.jpg")
        if let artworkURL {
            ImageCache.shared.storeForHarness(Self.secondFixtureArtwork(), for: artworkURL)
        }
        let secondSong = Song(
            id: "fixture-song-b",
            title: "Second Fixture Song",
            artists: [Artist(id: "fixture-artist-b", name: "Second Fixture Artist")],
            duration: 180,
            thumbnailURL: artworkURL,
            videoId: "fixture-video-b"
        )
        player.state = .playing
        player.currentTimeMs = 6500
        player.duration = 245
        player.queue = [firstSong, secondSong]
        player.currentIndex = 0
        let service = self.services.syncedLyricsService
        service.currentLyrics = .synced(Self.transitionLyrics(seed: 1))
        service.currentLyricsVideoId = "fixture-video"
        service.isLoading = false
        player.showFullscreenNowPlaying = true
        // The opening move and the first paint of the sheet, before anything is measured.
        self.pump(1.6)

        var roundReports: [[String: Any]] = []
        for round in 0 ..< rounds {
            let forward = round.isMultiple(of: 2)
            let target = forward ? secondSong : firstSong
            let targetVideoId = forward ? "fixture-video-b" : "fixture-video"
            let targetIndex = forward ? 1 : 0
            if !forward {
                // Back to the first track's lyrics before the swap starts.
                service.currentLyrics = .synced(Self.transitionLyrics(seed: 1))
                service.currentLyricsVideoId = "fixture-video"
            }
            self.pump(0.4)
            player.currentIndex = targetIndex

            let recorder = FrameRecorder()
            recorder.start()
            self.pump(0.2)
            recorder.reset()

            let cpuStart = Self.cpuMs()
            let threadCpuStart = Self.threadCpuMs()
            let started = CACurrentMediaTime()
            player.currentTrack = target
            // A new track starts at zero and the WebView's poll reports it at 10 Hz.
            if stepsClock {
                player.currentTimeMs = 0
            }
            var lyricsAppliedAtMs: Int?
            var lastClockMs = -1
            while true {
                let elapsed = CACurrentMediaTime() - started
                let clockMs = Int(elapsed * 10) * 100
                if stepsClock, clockMs != lastClockMs, clockMs < 1200 {
                    lastClockMs = clockMs
                    player.currentTimeMs = clockMs
                }
                if lyricsAppliedAtMs == nil, elapsed >= lyricsDelayMs / 1000 {
                    lyricsAppliedAtMs = Int(elapsed * 1000)
                    service.currentLyrics = .synced(Self.transitionLyrics(seed: forward ? 2 : 1))
                    service.currentLyricsVideoId = targetVideoId
                    service.isLoading = false
                }
                if elapsed >= 1.4 { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.004))
            }
            let cpuMs = Self.cpuMs() - cpuStart
            let threadCpuMs = Self.threadCpuMs() - threadCpuStart
            recorder.stop()
            var report = recorder.report()
            report["round"] = round
            report["direction"] = forward ? "forward" : "backward"
            report["lyricsAppliedAtMs"] = lyricsAppliedAtMs ?? -1
            report["cpuMs"] = (cpuMs * 100).rounded() / 100
            report["mainThreadCpuMs"] = (threadCpuMs * 100).rounded() / 100

            // The same sheet, playing on with no track change: the cost of the steady player, so the
            // transition window can be read against it rather than against zero.
            recorder.start()
            self.pump(0.2)
            recorder.reset()
            let steadyCpuStart = Self.threadCpuMs()
            let steadyStarted = CACurrentMediaTime()
            var steadyClockMs = 1400
            while true {
                let elapsed = CACurrentMediaTime() - steadyStarted
                if elapsed >= 1.4 { break }
                if stepsClock, steadyClockMs < 2400, elapsed >= Double(steadyClockMs - 1400) / 1000 {
                    player.currentTimeMs = steadyClockMs
                    steadyClockMs += 100
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.004))
            }
            let steadyCpu = Self.threadCpuMs() - steadyCpuStart
            recorder.stop()
            let steadyReport = recorder.report()
            report["steadyMainThreadCpuMs"] = (steadyCpu * 100).rounded() / 100
            report["steadyMaxGapMs"] = steadyReport["maxGapMs"]
            report["steadyMeanGapMs"] = steadyReport["meanGapMs"]
            roundReports.append(report)
        }
        player.showFullscreenNowPlaying = false
        self.pump(0.6)
        return ["rounds": roundReports]
    }

    private static func cpuMs() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) * 1000 + Double(usage.ru_utime.tv_usec) / 1000
        let system = Double(usage.ru_stime.tv_sec) * 1000 + Double(usage.ru_stime.tv_usec) / 1000
        return user + system
    }

    /// CPU time burned by the calling thread — the main thread here, which is the one frames wait on.
    /// Unlike the frame gaps it does not move with what else the machine is doing.
    private static func threadCpuMs() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) * 1000 + Double(time.tv_nsec) / 1_000_000
    }

    /// Word-timed lyrics for the transition probe: sixteen 6 s lines, four words each.
    private static func transitionLyrics(seed: Int) -> SyncedLyrics {
        let lineMs = 6000
        let lineCount = 16
        let words = ["alpha", "bravo", "charlie", "delta"]
        return SyncedLyrics(
            lines: (0 ..< lineCount).map { index in
                let start = index * lineMs
                let text = words.map { "\($0)\(seed)" }.joined(separator: " ")
                return SyncedLyricLine(
                    timeInMs: start,
                    duration: lineMs,
                    text: text,
                    words: words.enumerated().map { offset, word in
                        TimedWord(timeInMs: start + offset * 1400, word: offset == 0 ? "\(word)\(seed)" : " \(word)\(seed)")
                    }
                )
            },
            source: "TransitionProbe"
        )
    }

    /// Changes to `song` and saves a frame every ~20 ms of run loop for the length of the move.
    private func captureSwap(to directory: URL, prefix: String, changingTo song: Song) throws -> [[String: Any]] {
        let started = Date()
        self.services.playerService.currentTrack = song
        var stages: [[String: Any]] = []
        for index in 0 ..< 20 {
            // Let the run loop turn so the swap's own task and the animation advance between frames.
            self.pump(0.02)
            let path = directory.appendingPathComponent(String(format: "%@-%02d.png", prefix, index))
            var stage = try self.renderSwapFrame(to: path)
            stage["atMs"] = Int(Date().timeIntervalSince(started) * 1000)
            stages.append(stage)
        }
        return stages
    }

    /// Where the artwork card rests in the 1280x820 harness window.
    private static let swapCardRect = NSRect(x: 60, y: 137, width: 380, height: 380)

    private static func cardHasCover(_ stage: [String: Any]) -> Bool {
        guard let samples = stage["samples"] as? [String: [Int]],
              let middle = samples["0.50"], middle.count >= 3
        else { return false }
        return middle.max() ?? 0 > 60
    }

    /// Saves the artwork card, and reads the colour across its middle row. The fullscreen host is
    /// drawn with `cacheDisplay` over just the card's rect: the theme-frame layer render comes out
    /// transparent for the fullscreen player, and the card alone is quick enough to catch the move.
    private func renderSwapFrame(to url: URL) throws -> [String: Any] {
        guard let window, let themeFrame = self.themeFrame,
              let host = Self.view(in: themeFrame, named: "PlayerOverlayHost")
        else { throw HarnessError.noDrawing }
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        let rect = Self.swapCardRect
        guard let rep = host.bitmapImageRepForCachingDisplay(in: rect) else {
            throw HarnessError.noDrawing
        }
        host.cacheDisplay(in: rect, to: rep)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try rep.representation(using: .png, properties: [:])?.write(to: url)
        let width = rep.pixelsWide
        let height = rep.pixelsHigh
        guard let data = rep.bitmapData, rep.bytesPerRow > 0, rep.samplesPerPixel >= 3 else {
            throw HarnessError.noDrawing
        }
        func pixel(_ x: Int, _ y: Int) -> [Int] {
            let row = min(max(y, 0), height - 1)
            let col = min(max(x, 0), width - 1)
            let offset = row * rep.bytesPerRow + col * rep.samplesPerPixel
            return [Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2])]
        }
        let row = height / 2
        var samples: [String: [Int]] = [:]
        for fraction in [0.08, 0.25, 0.42, 0.5, 0.58, 0.75, 0.92] {
            let x = Int(Double(width) * fraction)
            samples[String(format: "%.2f", fraction)] = pixel(x, row)
        }
        return [
            "path": url.lastPathComponent,
            "width": width,
            "height": height,
            "samples": samples,
        ]
    }

    /// A stand-in for the second song's cover: green left, orange right, so the two covers differ at
    /// every sample point across the card.
    private static func secondFixtureArtwork(side: CGFloat = 760) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        NSColor(calibratedRed: 0.10, green: 0.70, blue: 0.25, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: side * 0.5, height: side).fill()
        NSColor(calibratedRed: 0.95, green: 0.55, blue: 0.10, alpha: 1).setFill()
        NSRect(x: side * 0.5, y: 0, width: side * 0.5, height: side).fill()
        image.unlockFocus()
        return image
    }

    /// The window's theme frame: the view above the content, the titlebar and everything AppKit draws.
    private var themeFrame: NSView? { self.window?.contentView?.superview }

    /// A track in the player bar, so the fullscreen player has a cover to fly and art to blur.
    ///
    /// The artwork is put in the image cache directly: the harness reaches no network, and a decode that
    /// never arrives would hold the opening move at its 300 ms gate and leave the backdrop on its
    /// placeholder — the two things the probe is here to look at.
    func installFixtureTrack() {
        let artworkURL = URL(string: "https://example.invalid/fixture-artwork.jpg")
        if let artworkURL {
            ImageCache.shared.storeForHarness(Self.fixtureArtwork(), for: artworkURL)
        }
        self.services.playerService.currentTrack = Song(
            id: "fixture-song",
            title: "Fixture Song",
            artists: [Artist(id: "fixture-artist", name: "Fixture Artist")],
            duration: 245,
            thumbnailURL: artworkURL,
            videoId: "fixture-video"
        )
        self.services.playerService.duration = 245
        self.pump(0.2)
    }

    /// A stand-in for the song's artwork: three flat colours, so the blur and its edges are visible.
    private static func fixtureArtwork(side: CGFloat = 760) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        NSColor(calibratedRed: 0.10, green: 0.35, blue: 0.75, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        NSColor(calibratedRed: 0.85, green: 0.25, blue: 0.45, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: side * 0.55, height: side).fill()
        NSColor(calibratedRed: 0.95, green: 0.80, blue: 0.20, alpha: 1).setFill()
        NSRect(x: side * 0.55, y: side * 0.6, width: side * 0.45, height: side * 0.4).fill()
        image.unlockFocus()
        return image
    }

    /// The window around the player, as numbers: the chrome, the panes, the three window buttons and the
    /// player's own host. A claim about "nothing moved" is a comparison of two of these.
    func playerReading() -> [String: Any] {
        guard let window, let themeFrame else { return ["mounted": false] }
        let splitView = Self.view(in: themeFrame, named: "NSSplitView") as? NSSplitView
        let titlebar = Self.view(in: themeFrame, named: "Titlebar")
        let host = Self.view(in: themeFrame, named: "PlayerOverlayHost")
        let pageScroll = splitView.flatMap { split in
            split.arrangedSubviews.count > 1
                ? WindowBarBackdropController.pageScrollView(in: split.arrangedSubviews[1])
                : nil
        }
        let titlebarIndex = titlebar.flatMap { themeFrame.subviews.firstIndex(of: $0) } ?? -1
        let hostIndex = host.flatMap { themeFrame.subviews.firstIndex(of: $0) } ?? -1
        let dragStrip = Self.view(in: themeFrame, named: "PlayerTitlebarDragStripView")
        let dragStripIndex = dragStrip.flatMap { themeFrame.subviews.firstIndex(of: $0) } ?? -1
        let bandHit = themeFrame.hitTest(NSPoint(x: themeFrame.bounds.midX, y: themeFrame.bounds.maxY - 26))
        let scrollY = pageScroll?.contentView.bounds.origin.y ?? 0
        return [
            "mounted": true,
            "window": Self.dict(themeFrame.bounds),
            "titlebar": Self.dict(Self.windowRect(titlebar)),
            "toolbarRow": Self.dict(Self.windowRect(Self.view(in: themeFrame, named: "ToolbarView"))),
            "glassPlatter": Self.dict(Self.windowRect(Self.view(in: themeFrame, named: "Platter"))),
            "toolbarVisible": window.toolbar?.isVisible ?? false,
            "toolbarItems": window.toolbar?.itemIdentifiers.count ?? -1,
            "titleVisible": window.titleVisibility == .visible,
            "split": Self.dict(Self.windowRect(splitView)),
            "pageScrollY": scrollY.isFinite ? scrollY : -9999,
            "trafficLights": Self.buttons(in: titlebar).map { Self.dict(Self.windowRect($0)) },
            "host": Self.dict(Self.windowRect(host)),
            "hostIndex": hostIndex,
            "titlebarIndex": titlebarIndex,
            "dragStripIndex": dragStripIndex,
            "bandHit": bandHit.map { String(describing: type(of: $0)) } ?? "nil",
            "bandDragStrip": bandHit is PlayerTitlebarDragStripView,
            "hostBelowTitlebar": hostIndex >= 0 && titlebarIndex > hostIndex,
            "hostTakesClicks": (host as? PlayerOverlayHost)?.presented ?? false,
            "toolbarViewHidden": Self.toolbarView(in: themeFrame)?.isHidden ?? false,
            "barSurfaceVisible": (themeFrame.subviews.first { $0 is WindowBarBackdropView } as? WindowBarBackdropView)?
                .isSurfaceVisible ?? false,
            "hostInsideContent": window.contentView.map { content in host.map { content.isDescendant(of: $0) } ?? false } ?? false,
            "themeFrameSubviews": themeFrame.subviews.map { view in
                "\(String(describing: type(of: view))) \(Int(view.frame.width))x\(Int(view.frame.height)) hidden=\(view.isHidden)"
            },
            "childWindows": window.childWindows?.count ?? 0,
            "fullscreenPresented": self.services.playerService.showFullscreenNowPlaying,
            "barThumbnail": Self.dict(FullscreenCoverOrigin.playerBarArtworkFrame),
            "coverStandingInForBarThumbnail": FullscreenCoverMotion.shared.isCoverStandingInForBarThumbnail,
        ]
    }

    /// What the window says about itself: whether it is on screen, who is in it, and whether the player
    /// is still up. The three facts a close has to leave in a sane state.
    private func visibleState() -> [String: Any] {
        guard let window else { return [:] }
        let themeFrame = window.contentView?.superview
        let host = themeFrame.flatMap { Self.view(in: $0, named: "PlayerOverlayHost") }
        let toolbarView = themeFrame.flatMap { Self.toolbarView(in: $0) }
        return [
            "visible": window.isVisible,
            "isKey": window.isKeyWindow,
            "presented": self.services.playerService.showFullscreenNowPlaying,
            "hostInThemeFrame": host?.superview === themeFrame,
            "toolbarViewHidden": toolbarView?.isHidden ?? false,
            "childWindows": window.childWindows?.count ?? 0,
        ]
    }

    /// Closes the window the way the reader's red button does, with the player up, and then reopens it the
    /// way the dock icon does.
    ///
    /// The app's window delegate hides the window on close (`orderOut`) and answers `false`, so the window
    /// is still there for the dock to bring back — and with the player open it came back by itself, which
    /// is the report this measures: `afterClose.visible` must be false, and the player must still be up
    /// when the reader brings the window back.
    func closeReport(into directory: URL) throws -> [String: Any] {
        _ = self.waitUntil(timeout: 10) { self.feedRequested }
        self.installFixtureTrack()
        // The app finds its window by this name; the player's claim uses the same lookup.
        self.window?.setFrameAutosaveName(AppDelegate.mainWindowAutosaveName)
        self.services.playerService.showFullscreenNowPlaying = true
        self.pump(0.6)
        let open = self.visibleState()
        _ = try self.renderThemeFrame(to: directory.appendingPathComponent("close-0-while-open.png"))

        // The red button: what `AppDelegate.windowShouldClose` does.
        self.window?.orderOut(nil)
        // AppKit lays the window out after ordering it out, and that pass is where the player came back:
        // the hidden window's next layout re-installs the player's host, which runs the player's appear.
        self.window?.layoutIfNeeded()
        self.pump(1.0)
        let afterClose = self.visibleState()
        let closePixels = try self.renderThemeFrame(to: directory.appendingPathComponent("close-1-after-close.png"))

        // The dock icon: `showMainWindowIfNeeded` orders the hidden window back in.
        if let window = self.window, !window.isVisible {
            window.makeKeyAndOrderFront(nil)
            self.pump(0.5)
        }
        let afterReopen = self.visibleState()
        let reopenPixels = try self.renderThemeFrame(to: directory.appendingPathComponent("close-2-after-reopen.png"))

        // Escape, in the window the reader brought back.
        self.services.playerService.showFullscreenNowPlaying = false
        self.pump(0.4)
        let afterEscape = self.visibleState()

        // The same close with the player down.
        self.window?.orderOut(nil)
        self.window?.layoutIfNeeded()
        self.pump(0.8)
        let closedDown = self.visibleState()
        if let window = self.window, !window.isVisible {
            window.makeKeyAndOrderFront(nil)
            self.pump(0.4)
        }
        let reopenedDown = self.visibleState()

        let checks: [String: Bool] = [
            "openBeforeClose": (open["visible"] as? Bool) == true && (open["presented"] as? Bool) == true,
            "windowStaysClosed": (afterClose["visible"] as? Bool) == false,
            "playerStaysMountedWhileClosed": (afterClose["hostInThemeFrame"] as? Bool) == true,
            "noPlayerWindowLeft": (afterClose["childWindows"] as? Int) == 0,
            "playerStillUpWhileClosed": (afterClose["presented"] as? Bool) == true,
            "reopensNormally": (afterReopen["visible"] as? Bool) == true,
            "playerStillUpAfterReopen": (afterReopen["presented"] as? Bool) == true,
            "barBackAfterExit": (afterEscape["toolbarViewHidden"] as? Bool) == false,
            "playerClosedAfterExit": (afterEscape["presented"] as? Bool) == false,
            "windowStaysClosedWithPlayerDown": (closedDown["visible"] as? Bool) == false,
            "reopensWithPlayerDown": (reopenedDown["visible"] as? Bool) == true
                && (reopenedDown["toolbarViewHidden"] as? Bool) == false,
        ]
        return [
            "passed": checks.values.allSatisfy { $0 },
            "checks": checks,
            "open": open,
            "afterClose": afterClose,
            "afterReopen": afterReopen,
            "afterEscape": afterEscape,
            "closedDown": closedDown,
            "reopenedDown": reopenedDown,
            "closePixels": closePixels,
            "reopenPixels": reopenPixels,
        ]
    }

    /// Opens the player in the real window, draws each stage, and closes it again.
    ///
    /// Nothing is pressed: the flag is written the way the app writes it (without an animation), so what
    /// the window does with it is the window's own answer. Every stage is a PNG, and every claim about the
    /// layout is a pair of numbers.
    func playerReport(into directory: URL) throws -> [String: Any] {
        _ = self.waitUntil(timeout: 10) { self.feedRequested }
        self.installFixtureTrack()
        let before = self.playerReading()
        let beforePixels = try self.renderThemeFrame(to: directory.appendingPathComponent("player-0-before.png"))

        self.services.playerService.showFullscreenNowPlaying = true
        var stages: [[String: Any]] = []
        var openPixels: [String: Double] = [:]
        for (name, delay) in [
            ("player-1-opening-040ms", 0.04),
            ("player-2-opening-090ms", 0.05),
            ("player-3-opening-170ms", 0.08),
            ("player-4-open-settled", 0.6),
        ] {
            self.pump(delay)
            let pixels = try self.renderThemeFrame(to: directory.appendingPathComponent("\(name).png"))
            openPixels = pixels
            stages.append(["stage": name, "pixels": pixels])
        }
        let open = self.playerReading()
        let noise = try self.renderNoise()
        let opacity = try self.playerOpacityDifference()
        // The player with the page hidden: what it draws on its own, for the eye.
        var hiddenState: [String: Any] = [:]
        if let content = self.window?.contentView, let themeFrame = self.themeFrame {
            content.alphaValue = 0
            self.window?.layoutIfNeeded()
            self.pump(0.3)
            _ = try self.renderThemeFrame(to: directory.appendingPathComponent("player-7-page-hidden.png"))
            let host = Self.view(in: themeFrame, named: "PlayerOverlayHost")
            hiddenState = [
                "hostHidden": host?.isHidden ?? true,
                "hostAlpha": host?.alphaValue ?? 0,
                "hostLayerHidden": host?.layer?.isHidden ?? true,
                "hostLayerAlpha": host?.layer?.opacity ?? 0,
                "hostSuperview": host.map { String(describing: type(of: $0.superview ?? NSView())) } ?? "none",
                "contentIsHostAncestor": host.map { content.isDescendant(of: $0) } ?? false,
                "hostIsContentDescendant": host.map { $0.isDescendant(of: content) } ?? false,
            ]
            content.alphaValue = 1
            self.window?.layoutIfNeeded()
            self.pump(0.3)
        }
        // Still open a second later: an exit command from the window's own bookkeeping would have closed
        // it by now (ADR-0072).
        self.pump(1.2)
        let later = self.playerReading()

        self.services.playerService.showFullscreenNowPlaying = false
        self.pump(0.12)
        _ = try self.renderThemeFrame(to: directory.appendingPathComponent("player-5-closing-120ms.png"))
        self.pump(0.45)
        let closed = self.playerReading()
        let closedPixels = try self.renderThemeFrame(to: directory.appendingPathComponent("player-6-closed.png"))

        let checks: [String: Bool] = [
            "playerIsOpaque": (opacity["middle"] ?? 255) <= 2 && (opacity["fraction"] ?? 1) < 0.02,
            "barHiddenOverPlayer": (open["toolbarViewHidden"] as? Bool) == true,
            "barRestoredAfterClose": (closed["toolbarViewHidden"] as? Bool) == false,
            "backdropFadesIn": abs((stages.first?["pixels"] as? [String: Double] ?? [:])["band"] ?? 0
                - (openPixels["band"] ?? 0)) > 0.02,
            "toolbarStaysVisible": (open["toolbarVisible"] as? Bool) == true,
            "toolbarKeepsItsItems": (open["toolbarItems"] as? Int) == (before["toolbarItems"] as? Int),
            "toolbarRowDoesNotMove": Self.sameRect(before["toolbarRow"], open["toolbarRow"]),
            "titlebarDoesNotMove": Self.sameRect(before["titlebar"], open["titlebar"]),
            "splitDoesNotMove": Self.sameRect(before["split"], open["split"]),
            "pageDoesNotScroll": (before["pageScrollY"] as? Double) == (open["pageScrollY"] as? Double),
            "windowButtonsDoNotMove": Self.sameRects(before["trafficLights"], open["trafficLights"]),
            "noSecondWindow": (open["childWindows"] as? Int) == 0,
            "hostCoversWindow": Self.sameRect(open["host"], open["window"]),
            "hostBelowTitlebar": (open["hostBelowTitlebar"] as? Bool) == true,
            "hostTakesClicks": (open["hostTakesClicks"] as? Bool) == true,
            "dragStripTakesBand": (open["bandDragStrip"] as? Bool) == true,
            "dragStripBetweenHostAndTitlebar": (open["dragStripIndex"] as? Int ?? -1) > (open["hostIndex"] as? Int ?? -1)
                && (open["dragStripIndex"] as? Int ?? -1) < (open["titlebarIndex"] as? Int ?? -1),
            "dragStripGoneAfterClose": (closed["bandDragStrip"] as? Bool) == false,
            "playerStaysOpen": (later["fullscreenPresented"] as? Bool) == true,
            "coverReplacesBarThumbnailWhileOpen": (open["coverStandingInForBarThumbnail"] as? Bool) == true
                && (later["coverStandingInForBarThumbnail"] as? Bool) == true,
            "barThumbnailRestoredAfterClose": (closed["coverStandingInForBarThumbnail"] as? Bool) == false,
            "bandShowsThePlayer": abs((openPixels["band"] ?? 1) - (openPixels["page"] ?? 0)) < 0.35,
            "closeRestoresSplit": Self.sameRect(closed["split"], before["split"]),
            "closeRestoresToolbar": (closed["toolbarVisible"] as? Bool) == (before["toolbarVisible"] as? Bool),
            "closeRestoresBand": abs((closedPixels["band"] ?? 0) - (beforePixels["band"] ?? 1)) < 0.2,
        ]
        return [
            "directory": directory.path,
            "before": before,
            "open": open,
            "later": later,
            "closed": closed,
            "stages": stages,
            "opacity": opacity,
            "noise": noise,
            "hiddenState": hiddenState,
            "beforePixels": beforePixels,
            "openPixels": openPixels,
            "closedPixels": closedPixels,
            "checks": checks,
            "passed": checks.values.allSatisfy { $0 },
        ]
    }

    /// The toolbar's own view, wherever AppKit put it in the theme frame.
    private static func toolbarView(in root: NSView) -> NSView? {
        var pending = [root]
        while let view = pending.popLast() {
            if String(describing: type(of: view)).contains("ToolbarView") { return view }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }

    private static func view(in root: NSView, named fragment: String) -> NSView? {
        var pending = [root]
        while let view = pending.popLast() {
            if String(describing: type(of: view)).contains(fragment) { return view }
            pending.append(contentsOf: view.subviews)
        }
        return nil
    }

    private static func buttons(in titlebar: NSView?) -> [NSView] {
        guard let titlebar else { return [] }
        var found: [NSView] = []
        var pending = titlebar.subviews
        while let view = pending.popLast() {
            if view is NSButton {
                found.append(view)
                continue
            }
            pending.append(contentsOf: view.subviews)
        }
        return found.sorted { $0.frame.minX < $1.frame.minX }
    }

    private static func windowRect(_ view: NSView?) -> CGRect {
        guard let view, view.window != nil else { return .zero }
        return view.convert(view.bounds, to: nil)
    }

    private static func dict(_ rect: CGRect) -> [String: Double] {
        func tenths(_ length: CGFloat) -> Double { (Double(length) * 10).rounded() / 10 }
        return [
            "x": tenths(rect.minX),
            "y": tenths(rect.minY),
            "width": tenths(rect.width),
            "height": tenths(rect.height),
        ]
    }

    private static func sameRect(_ a: Any?, _ b: Any?) -> Bool {
        guard let a = a as? [String: Double], let b = b as? [String: Double], !a.isEmpty else { return false }
        return a == b
    }

    private static func sameRects(_ a: Any?, _ b: Any?) -> Bool {
        guard let a = a as? [[String: Double]], let b = b as? [[String: Double]], !a.isEmpty else { return false }
        return a == b
    }

    // MARK: - Driving

    /// Navigates the window the way the app's sidebar and ⌘ shortcuts do.
    func open(_ route: String) {
        switch route {
        case "home": self.windowState.navigationSelection = .navigation(.home)
        case "explore": self.windowState.navigationSelection = .navigation(.explore)
        case "library": self.windowState.navigationSelection = .navigation(.library)
        case "search": self.windowState.navigationSelection = .navigation(.search)
        case "radios": self.windowState.navigationSelection = .navigation(.radios)
        case "moods": self.windowState.navigationSelection = .navigation(.moodsAndGenres)
        case "newReleases": self.windowState.navigationSelection = .navigation(.newReleases)
        case "podcasts": self.windowState.navigationSelection = .navigation(.podcasts)
        case "likedMusic": self.windowState.navigationSelection = .navigation(.likedMusic)
        default: break
        }
        // The selection is observable state; only the layout that follows it needs a turn.
        self.pump(0.12)
    }

    // MARK: - Reading

    /// What the window is showing, as facts a test can assert on.
    func state() -> [String: Any] {
        [
            "route": Self.routeName(self.windowState.navigationSelection),
            "signedIn": self.services.authService.state.isLoggedIn,
            "player": String(describing: self.services.playerService.state),
            "alpha": Double(self.window?.alphaValue ?? 1),
            "windowKey": self.window?.isKeyWindow ?? false,
            "appActive": NSApp?.isActive ?? false,
            "width": Int(self.window?.frame.width ?? 0),
            "height": Int(self.window?.frame.height ?? 0),
        ]
    }

    /// Whether the window asked Home for its feed.
    ///
    /// Only meaningful in a launched process (`--probe`): in a plain `swift test` process SwiftUI never
    /// delivers `onAppear` to the pages, so their tasks do not run and the feed stays on its skeleton.
    var feedRequested: Bool {
        (self.services.client as? MockUITestYTMusicClient)?.getHomeCalled ?? false
    }

    /// Waits for a condition instead of sleeping a fixed amount, so a loaded machine does not fail it.
    @discardableResult
    func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            self.pump(0.02)
        }
        return condition()
    }

    /// How much of the window is actually drawn.
    ///
    /// The cheapest honest answer to "did anything render": an empty window is almost entirely its own
    /// background, a page with artwork and text is not. It says the window painted, not that it painted
    /// the right thing — that is what a golden comparison would be for.
    func litFraction() throws -> Double {
        let drawing = try self.drawWindow(scale: 1)
        guard !drawing.pixels.isEmpty else { return 0 }
        var lit = 0
        var index = 0
        while index + 3 < drawing.pixels.count {
            let brightness = Int(drawing.pixels[index])
                + Int(drawing.pixels[index + 1])
                + Int(drawing.pixels[index + 2])
            if brightness > 180 { lit += 1 }
            index += 4
        }
        return Double(lit) / Double(drawing.pixels.count / 4)
    }

    /// Draws the mounted window's layer tree to a PNG.
    ///
    /// Through `CALayer.render(in:)`, never `cacheDisplay`: SwiftUI draws into layers, and
    /// `cacheDisplay` comes back with the text missing. See the `macos-ui-debugging` skill.
    func renderPNG(to url: URL, scale: CGFloat = 2) throws {
        try self.writePNG(try self.drawWindow(scale: scale), to: url)
    }

    /// Draws the window's **theme frame**: the content, the titlebar, the toolbar and, when it is up, the
    /// fullscreen player. The content view alone would miss the titlebar band, which is exactly what the
    /// player's top edge is about.
    ///
    /// Returns the brightness of a pixel in the band and one in the middle of the page, so "the art
    /// reaches the band" is a number rather than an opinion.
    @discardableResult
    func renderThemeFrame(to url: URL, scale: CGFloat = 1) throws -> [String: Double] {
        guard let themeFrame = self.themeFrame else { throw HarnessError.notMounted }
        let drawing = try self.drawThemeFrame(scale: scale)
        try self.writePNG(drawing, to: url)
        let bandRow = Int(26 * scale)
        let pageRow = Int(themeFrame.bounds.height * 0.55 * scale)
        return [
            "band": Self.luminance(drawing, x: drawing.width / 2, y: bandRow),
            "page": Self.luminance(drawing, x: drawing.width / 2, y: pageRow),
        ]
    }

    private func drawThemeFrame(scale: CGFloat = 1) throws -> Drawing {
        guard let window = self.window, let themeFrame = self.themeFrame else {
            throw HarnessError.notMounted
        }
        window.layoutIfNeeded()
        themeFrame.layoutSubtreeIfNeeded()
        if themeFrame.layer == nil { themeFrame.wantsLayer = true }
        guard let layer = themeFrame.layer,
              themeFrame.bounds.width > 1, themeFrame.bounds.height > 1
        else { throw HarnessError.noDrawing }
        return try self.draw(
            layer: layer,
            size: themeFrame.bounds.size,
            scale: scale,
            flipsVertically: false
        )
    }

    /// Whether the player hides what is under it: the same frame drawn with the window's content hidden
    /// must be the same picture. A translucent backdrop lets the page's colours through, and the two
    /// renders differ.
    /// The same frame drawn twice with nothing changed: the floor under every other comparison here. A
    /// spinner or a fade that is still running makes two renders differ, and that is not transparency.
    func renderNoise() throws -> [String: Double] {
        let first = try self.drawThemeFrame()
        let second = try self.drawThemeFrame()
        return Self.difference(first, second)
    }

    func playerOpacityDifference() throws -> [String: Double] {
        guard let window, let content = window.contentView else { throw HarnessError.notMounted }
        let shown = try self.drawThemeFrame()
        // Alpha, not `isHidden`: hiding the content view makes AppKit call the shell's `viewDidDisappear`,
        // which takes the player's host out of the window — and then the comparison measures that, not
        // transparency.
        content.alphaValue = 0
        window.layoutIfNeeded()
        self.pump(0.3)
        let hidden = try self.drawThemeFrame()
        content.alphaValue = 1
        window.layoutIfNeeded()
        self.pump(0.3)
        return Self.difference(shown, hidden)
    }

    /// Where two renders of the same window differ, and by how much: the maximum, the share of pixels that
    /// differ at all, and the maximum in the titlebar band and in the middle of the window.
    private static func difference(_ a: Drawing, _ b: Drawing) -> [String: Double] {
        guard a.width == b.width, a.height == b.height else {
            return ["max": 255, "fraction": 1, "band": 255, "middle": 255]
        }
        var worst = 0
        var differing = 0
        var band = 0
        var middle = 0
        let bandRows = Int(52 * 1)
        let middleFrom = Int(Double(a.height) * 0.3)
        let middleTo = Int(Double(a.height) * 0.7)
        for y in 0 ..< a.height {
            for x in 0 ..< a.width {
                let index = (y * a.width + x) * 4
                var pixel = 0
                for channel in 0 ..< 3 {
                    pixel = max(pixel, abs(Int(a.pixels[index + channel]) - Int(b.pixels[index + channel])))
                }
                worst = max(worst, pixel)
                if pixel > 8 { differing += 1 }
                if y < bandRows { band = max(band, pixel) }
                if y >= middleFrom, y < middleTo { middle = max(middle, pixel) }
            }
        }
        return [
            "max": Double(worst),
            "fraction": Double(differing) / Double(a.width * a.height),
            "band": Double(band),
            "middle": Double(middle),
        ]
    }

    private func writePNG(_ drawing: Drawing, to url: URL) throws {
        guard let provider = CGDataProvider(data: Data(drawing.pixels) as CFData),
              let image = CGImage(
                  width: drawing.width,
                  height: drawing.height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: drawing.width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw HarnessError.noDrawing }

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url)
    }

    /// Mean brightness of a pixel of a drawing, in top-down pixel coordinates.
    private static func luminance(_ drawing: Drawing, x: Int, y: Int) -> Double {
        let px = min(max(x, 0), drawing.width - 1)
        let py = min(max(y, 0), drawing.height - 1)
        let index = (py * drawing.width + px) * 4
        guard index + 3 < drawing.pixels.count else { return -1 }
        let red = Double(drawing.pixels[index])
        let green = Double(drawing.pixels[index + 1])
        let blue = Double(drawing.pixels[index + 2])
        return ((0.2126 * red + 0.7152 * green + 0.0722 * blue) / 255 * 100).rounded() / 100
    }

    // MARK: - Helpers

    private struct Drawing {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    private func drawWindow(scale: CGFloat) throws -> Drawing {
        guard let window = self.window, let content = window.contentView else {
            throw HarnessError.notMounted
        }
        window.layoutIfNeeded()
        self.pump(0.25)
        content.layoutSubtreeIfNeeded()
        if content.layer == nil { content.wantsLayer = true }
        guard let layer = content.layer else { throw HarnessError.noDrawing }
        return try self.draw(layer: layer, size: content.bounds.size, scale: scale)
    }

    private func draw(
        layer: CALayer,
        size: CGSize,
        scale: CGFloat,
        flipsVertically: Bool = true
    ) throws -> Drawing {
        let width = Int(size.width * scale)
        let height = Int(size.height * scale)
        guard width > 1, height > 1 else { throw HarnessError.noDrawing }

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // Layers draw bottom-up; a PNG is top-down. Without the flip the window comes out upside
            // down and anchored to the wrong edge. A geometry-flipped layer (the theme frame) already
            // counts from its top, so only the others are flipped here.
            if flipsVertically {
                context.translateBy(x: 0, y: CGFloat(height))
                context.scaleBy(x: scale, y: -scale)
            } else {
                // The theme frame counts its rows from the top already, so its layer is drawn as it is.
                context.scaleBy(x: scale, y: scale)
            }
            layer.render(in: context)
            return true
        }
        guard drawn else { throw HarnessError.noDrawing }
        return Drawing(width: width, height: height, pixels: pixels)
    }

    /// Advances the run loop, so the hosted tree lays out, draws and runs its own tasks.
    private func pump(_ seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
    }

    private static func routeName(_ selection: SidebarSelection?) -> String {
        switch selection {
        case .none: "none"
        case let .navigation(item): Self.slug(item)
        case let .playlist(playlistId): "playlist:\(playlistId)"
        case let .album(playlist): "album:\(playlist.id)"
        case let .artist(artist): "artist:\(artist.id)"
        }
    }

    /// The name `open(_:)` takes, so a scenario and its report use the same word.
    private static func slug(_ item: NavigationItem) -> String {
        switch item {
        case .home: "home"
        case .explore: "explore"
        case .library: "library"
        case .search: "search"
        case .radios: "radios"
        case .moodsAndGenres: "moods"
        case .newReleases: "newReleases"
        case .podcasts: "podcasts"
        case .likedMusic: "likedMusic"
        @unknown default: String(describing: item)
        }
    }
}
#endif
