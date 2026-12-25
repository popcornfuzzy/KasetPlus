#if DEBUG
import AppKit
import SwiftUI

// MARK: - KaraokeDrawProbe

/// Debug-only counters for the offscreen lyrics probe: how often a lyric row handed its
/// content a position while it was live, and while it was settled.
///
/// A settled row is supposed to draw once and then stop. Counting the calls here turns that
/// claim into a number instead of a comment: read it before and after a change with
/// `Scripts/kaset-probe.sh lyrics`.
@MainActor
enum KaraokeDrawProbe {
    static var live = 0
    static var settled = 0

    static func reset() {
        self.live = 0
        self.settled = 0
    }

    static func record(isLive: Bool) {
        if isLive {
            self.live += 1
        } else {
            self.settled += 1
        }
    }
}

// MARK: - LyricsProbe

/// Measures the lyric sheet offscreen: how much the rows draw and how much CPU the process
/// spends while playback samples arrive at the 10 Hz the WebView's lyrics poll reports at.
///
/// Modes, all with the fullscreen palette:
/// - `idle` — settled rows, no playback samples: the cost of the offscreen host itself.
/// - `covered` — every row settled (`isCovered`), so all drawing is settled rows reacting to
///   samples. This is the cost of rows being re-rendered for playback updates.
/// - `playing` — the sheet playing as if its window were on screen; the probe's own window is
///   offscreen, so it states the window is visible instead of letting the sheet track it.
/// - `hidden` — the sheet playing in a window stated hidden: every row must be settled, so only the
///   samples cost anything while the animation is paused.
@MainActor
enum LyricsProbe {
    @Observable
    final class Driver {
        var currentTimeMs = 0
    }

    private struct Host: View {
        let driver: Driver
        let lyrics: SyncedLyrics
        let isPlaying: Bool
        let isCovered: Bool
        let statedWindowVisible: Bool
        let style: LyricsAnimationStyle?
        let forcesSwiftUIRenderer: Bool

        var body: some View {
            SyncedLyricsDisplayView(
                lyrics: self.lyrics,
                currentTimeMs: self.driver.currentTimeMs,
                isPlaying: self.isPlaying,
                isCovered: self.isCovered,
                statedWindowVisible: self.statedWindowVisible,
                allowsScrolling: false,
                animationStyle: self.style,
                forcesSwiftUIRenderer: self.forcesSwiftUIRenderer,
                palette: .fullscreen,
                onSeek: { _ in }
            )
        }
    }

    private static let width: CGFloat = 640
    private static let height: CGFloat = 520
    /// Six seconds a line, four timed words each: enough lines to fill more than the window, and
    /// long enough that a 2 s measurement stays inside one line with no line change or scroll.
    private static let lineMs = 6000
    private static let lineCount = 16
    private static let startMs = 6500

    private static func sheet() -> SyncedLyrics {
        SyncedLyrics(
            lines: (0 ..< Self.lineCount).map { index in
                let start = index * Self.lineMs
                return SyncedLyricLine(
                    timeInMs: start,
                    duration: Self.lineMs,
                    text: "alpha bravo charlie delta",
                    words: [
                        TimedWord(timeInMs: start, word: "alpha"),
                        TimedWord(timeInMs: start + 1400, word: " bravo"),
                        TimedWord(timeInMs: start + 2800, word: " charlie"),
                        TimedWord(timeInMs: start + 4200, word: " delta"),
                    ]
                )
            },
            source: "LyricsProbe"
        )
    }

    private static func host(
        isCovered: Bool,
        statedWindowVisible: Bool = true,
        style: LyricsAnimationStyle? = nil,
        forcesSwiftUIRenderer: Bool = false
    ) -> (NSWindow, Driver) {
        let driver = Driver()
        driver.currentTimeMs = Self.startMs
        let hosting = NSHostingView(
            rootView: Host(
                driver: driver,
                lyrics: Self.sheet(),
                isPlaying: true,
                isCovered: isCovered,
                statedWindowVisible: statedWindowVisible,
                style: style,
                forcesSwiftUIRenderer: forcesSwiftUIRenderer
            )
        )
        hosting.frame = NSRect(x: 0, y: 0, width: Self.width, height: Self.height)
        hosting.wantsLayer = true
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.contentView = hosting
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        return (window, driver)
    }

    private static func pump(_ seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
    }

    private static func cpuMs() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) * 1000 + Double(usage.ru_utime.tv_usec) / 1000
        let system = Double(usage.ru_stime.tv_sec) * 1000 + Double(usage.ru_stime.tv_usec) / 1000
        return user + system
    }

    /// Drives 2 s of 10 Hz playback samples and reports CPU and draw counts.
    /// - Parameter sendsSamples: false leaves the sheet alone for the same 2 s, to price the
    ///   offscreen host itself.
    private static func sample(
        isCovered: Bool,
        sendsSamples: Bool = true,
        statedWindowVisible: Bool = true,
        style: LyricsAnimationStyle? = nil,
        forcesSwiftUIRenderer: Bool = false
    ) -> [String: Any] {
        let (window, driver) = self.host(
            isCovered: isCovered,
            statedWindowVisible: statedWindowVisible,
            style: style,
            forcesSwiftUIRenderer: forcesSwiftUIRenderer
        )
        // Let the sheet lay out, scroll into place and finish its first paint.
        self.pump(0.8)

        let startCpu = self.cpuMs()
        let startWall = Date()
        KaraokeDrawProbe.reset()
        var time = Self.startMs
        for _ in 0 ..< 20 {
            if sendsSamples {
                driver.currentTimeMs = time
                time += 100
            }
            self.pump(0.1)
        }
        let cpu = self.cpuMs() - startCpu
        let wall = Date().timeIntervalSince(startWall) * 1000
        let live = KaraokeDrawProbe.live
        let settled = KaraokeDrawProbe.settled
        // Tear the sheet down completely, so its timelines cannot leak into the next sample.
        window.orderOut(nil)
        window.contentView = nil
        self.pump(0.3)
        return [
            "cpuMs": (cpu * 100).rounded() / 100,
            "wallMs": (wall * 100).rounded() / 100,
            "liveDraws": live,
            "settledDraws": settled,
        ]
    }

    /// Runs the probe: the lowest CPU of three rounds for every mode, or only `mode` when given.
    /// `style` pins the word animation; `nil` uses the reader's setting. `forcesSwiftUIRenderer`
    /// draws the pinned style with the SwiftUI renderer instead of the layer scene, so the two
    /// renderers can be priced on the same style.
    static func report(
        mode: String? = nil,
        style: LyricsAnimationStyle? = nil,
        forcesSwiftUIRenderer: Bool = false
    ) -> [String: Any] {
        var idle: [[String: Any]] = []
        var covered: [[String: Any]] = []
        var playing: [[String: Any]] = []
        var hidden: [[String: Any]] = []
        for _ in 0 ..< 3 {
            if mode == nil || mode == "idle" {
                idle.append(self.sample(isCovered: true, sendsSamples: false, style: style, forcesSwiftUIRenderer: forcesSwiftUIRenderer))
            }
            if mode == nil || mode == "covered" {
                covered.append(self.sample(isCovered: true, style: style, forcesSwiftUIRenderer: forcesSwiftUIRenderer))
            }
            if mode == nil || mode == "playing" {
                playing.append(self.sample(isCovered: false, style: style, forcesSwiftUIRenderer: forcesSwiftUIRenderer))
            }
            if mode == nil || mode == "hidden" {
                hidden.append(self.sample(isCovered: false, statedWindowVisible: false, style: style, forcesSwiftUIRenderer: forcesSwiftUIRenderer))
            }
        }
        func best(_ runs: [[String: Any]]) -> [String: Any] {
            runs.min { ($0["cpuMs"] as? Double ?? .infinity) < ($1["cpuMs"] as? Double ?? .infinity) } ?? [:]
        }
        return [
            "idle": best(idle),
            "covered": best(covered),
            "playing": best(playing),
            "hidden": best(hidden),
            "rounds": ["idle": idle, "covered": covered, "playing": playing, "hidden": hidden],
        ]
    }
}
#endif
