#if DEBUG
import AppKit
import Foundation

// MARK: - KasetProbe

/// The app's window, offscreen, driven from a shell.
///
/// Debug builds only: `main.swift` compiles the branch that reaches it out of a release app.
///
/// `Kaset --probe state` mounts the same view `KasetApp` hands to its window (see `KasetHarness`),
/// prints what it shows as JSON and exits. Nothing is activated, no window is ordered in, and the
/// process is `.prohibited`, so it can be run while the reader is using the machine.
///
/// Verbs:
///
///     --probe state
///     --probe open home|explore|library|search|radios|moods|newReleases|podcasts|likedMusic
///     --probe render <path.png> [width]
///     --probe scenario feed|draws
@MainActor
enum KasetProbe {
    nonisolated static var isRequested: Bool {
        CommandLine.arguments.contains("--probe")
    }

    static func runAndExit() -> Never {
        _ = NSApplication.shared
        // No Dock icon, no menu bar, no activation: this process never becomes the app.
        NSApp.setActivationPolicy(.prohibited)

        let arguments = Array(CommandLine.arguments.drop { $0 != "--probe" }.dropFirst())

        // The lyrics probe measures CPU and hosts its own sheet, so it skips the app window
        // (whose feed and animations would mix into the measurement).
        if arguments.first == "lyrics" {
            let report = LyricsProbe.report(mode: arguments.dropFirst().first)
            self.emit(report)
            exit(0)
        }

        let harness = KasetHarness()
        harness.mount()

        let status: Int32
        do {
            status = try self.run(arguments, on: harness)
        } catch {
            FileHandle.standardError.write(Data("probe: \(error)\n".utf8))
            status = 1
        }
        exit(status)
    }

    private static func run(_ arguments: [String], on harness: KasetHarness) throws -> Int32 {
        guard let verb = arguments.first else {
            print(self.help)
            return 2
        }
        let rest = Array(arguments.dropFirst())

        switch verb {
        case "state":
            self.emit(harness.state())

        case "open":
            guard let route = rest.first else { return 2 }
            harness.open(route)
            self.emit(harness.state())

        case "player":
            // The fullscreen player, opened and closed offscreen: every stage is a PNG, every layout claim
            // is a pair of numbers. Exits non-zero when a check fails.
            guard let directory = rest.first else { return 2 }
            let report = try harness.playerReport(into: URL(fileURLWithPath: directory))
            self.emit(report)
            return (report["passed"] as? Bool) == true ? 0 : 1

        case "podcast":
            // The podcast player: the bar comes off it while it is up, and back when it closes.
            guard let directory = rest.first else { return 2 }
            let report = try harness.podcastReport(into: URL(fileURLWithPath: directory))
            self.emit(report)
            return (report["passed"] as? Bool) == true ? 0 : 1

        case "close":
            // The red button with the player up: the window must stay closed, and the player must still be
            // there when the reader brings the window back.
            guard let directory = rest.first else { return 2 }
            let report = try harness.closeReport(into: URL(fileURLWithPath: directory))
            self.emit(report)
            return (report["passed"] as? Bool) == true ? 0 : 1

        case "render":
            guard let path = rest.first else { return 2 }
            // A launched app loads Home a moment after it mounts; rendering before that draws skeletons.
            _ = harness.waitUntil { harness.feedRequested }
            let url = URL(fileURLWithPath: path)
            try harness.renderPNG(to: url)
            self.emit(["path": url.path, "bytes": (try? Data(contentsOf: url).count) ?? 0])

        // A scenario is the pass/fail form: it exits non-zero, so a shell can gate on it.
        case "scenario":
            guard let name = rest.first else { return 2 }
            switch name {
            case "feed":
                let passed = harness.waitUntil(timeout: 10) { harness.feedRequested }
                self.emit(["scenario": name, "passed": passed])
                return passed ? 0 : 1

            case "draws":
                let lit = try harness.litFraction()
                let passed = lit > 0.08
                self.emit(["scenario": name, "passed": passed, "lit": Int(lit * 100)])
                return passed ? 0 : 1

            default:
                print(self.help)
                return 2
            }

        default:
            print(self.help)
            return 2
        }

        return 0
    }

    private static func emit(_ object: Any) {
        let data = (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )) ?? Data("{\"error\":\"unserialisable\"}".utf8)
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    private static let help = """
    usage: Kaset --probe <verb> [arguments]

      state                          what the window is showing
      open <route>                   home|explore|library|search|radios|moods|newReleases|podcasts|likedMusic
      render <path.png> [width]      draw the window to a PNG offscreen
      player <directory>             open and close the fullscreen player, draw it, report the layout
      lyrics                         offscreen lyric sheet: draw counts and CPU per 2 s of samples
      scenario feed|draws            run a check and exit non-zero when it fails
    """
}
#endif
