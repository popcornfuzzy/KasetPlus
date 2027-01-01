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
///     --probe launch <path.png> [width] [height]
///     --probe design-system <path.png> [light|dark]
///     --probe artist-card <path.png> [light|dark] [photo]
///     --probe artist-card-window [light|dark] [photo]
///     --probe scenario feed|draws
///     --probe transition <directory> [rounds] [lyricsDelayMs] [noclock]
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
            // `lyrics [mode] [style] [swiftui]`: the mode and the animation style can be given in
            // either order (`lyrics playing braccato` or `lyrics braccato`). `swiftui` forces the
            // SwiftUI renderer for a style that also has a layer scene, for an A/B measurement.
            let rest = Array(arguments.dropFirst())
            var mode: String?
            var style: LyricsAnimationStyle?
            var forcesSwiftUIRenderer = false
            for argument in rest {
                if let parsed = LyricsAnimationStyle(rawValue: argument) {
                    style = parsed
                } else if argument == "swiftui" {
                    forcesSwiftUIRenderer = true
                } else if mode == nil {
                    mode = argument
                }
            }
            let report = LyricsProbe.report(mode: mode, style: style, forcesSwiftUIRenderer: forcesSwiftUIRenderer)
            self.emit(report)
            exit(0)
        }

        // The launch screen alone: no harness, no services, no app window.
        if arguments.first == "launch" {
            let rest = Array(arguments.dropFirst())
            guard let path = rest.first else {
                print(self.help)
                exit(2)
            }
            let width = rest.count > 1 ? CGFloat(Double(rest[1]) ?? 1000) : 1000
            let height = rest.count > 2 ? CGFloat(Double(rest[2]) ?? 700) : 700
            if rest.count > 3 {
                // `light` or `dark`: the app's appearance decides which palette the screen uses.
                NSApp.appearance = NSAppearance(named: rest[3] == "dark" ? .darkAqua : .aqua)
            }
            let url = URL(fileURLWithPath: path)
            do {
                try LaunchScreenProbe.render(to: url, width: width, height: height)
                self.emit(["path": url.path, "bytes": (try? Data(contentsOf: url).count) ?? 0])
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("probe: \(error)\n".utf8))
                exit(1)
            }
        }

        // The sidebar artist card in a real window, so the system glass effect renders.
        if arguments.first == "artist-card-window" {
            let rest = Array(arguments.dropFirst())
            let appearance = rest.first == "system" ? nil : rest.first
            let photo = rest.count > 1 ? URL(fileURLWithPath: rest[1]) : nil
            NSApp.setActivationPolicy(.accessory)
            do {
                try ArtistCardProbe.show(appearance: appearance, photoURL: photo)
            } catch {
                FileHandle.standardError.write(Data("probe: \(error)\n".utf8))
                exit(1)
            }
            exit(0)
        }

        // The sidebar artist card alone: no harness, no services, no app window.
        if arguments.first == "artist-card" {
            let rest = Array(arguments.dropFirst())
            guard let path = rest.first else {
                print(self.help)
                exit(2)
            }
            let appearance = rest.count > 1 ? rest[1] : "light"
            let photo = rest.count > 2 ? URL(fileURLWithPath: rest[2]) : nil
            let url = URL(fileURLWithPath: path)
            do {
                try ArtistCardProbe.render(to: url, appearance: appearance, photoURL: photo)
                self.emit(["path": url.path, "bytes": (try? Data(contentsOf: url).count) ?? 0])
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("probe: \(error)\n".utf8))
                exit(1)
            }
        }

        // The design-system gallery alone: no harness, no services, no app window.
        if arguments.first == "design-system" {
            let rest = Array(arguments.dropFirst())
            guard let path = rest.first else {
                print(self.help)
                exit(2)
            }
            let appearance = rest.count > 1 ? rest[1] : "light"
            let url = URL(fileURLWithPath: path)
            do {
                try DesignSystemProbe.render(to: url, appearance: appearance)
                self.emit(["path": url.path, "bytes": (try? Data(contentsOf: url).count) ?? 0])
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("probe: \(error)\n".utf8))
                exit(1)
            }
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

        case "swap":
            // A track change in the fullscreen player: a frame at each step of the two-cover move.
            guard let directory = rest.first else { return 2 }
            let report = try harness.artworkSwapReport(into: URL(fileURLWithPath: directory))
            self.emit(report)

        case "transition":
            // Main-thread frame pacing through a fullscreen track change with lyrics up.
            guard let directory = rest.first else { return 2 }
            let rounds = rest.count > 1 ? (Int(rest[1]) ?? 1) : 1
            let lyricsDelay = rest.count > 2 ? (Double(rest[2]) ?? 120) : 120
            let stepsClock = rest.count > 3 ? rest[3] != "noclock" : true
            let report = try harness.transitionReport(
                into: URL(fileURLWithPath: directory),
                rounds: rounds,
                lyricsDelayMs: lyricsDelay,
                stepsClock: stepsClock
            )
            self.emit(report)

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
      launch <path.png> [width] [height] [light|dark]  draw the launch screen alone to a PNG offscreen
      design-system <path.png> [light|dark]  draw the design-system gallery alone to a PNG offscreen
      artist-card <path.png> [light|dark] [photo]  draw the sidebar artist card alone to a PNG offscreen
      artist-card-window [light|dark] [photo]  show the sidebar artist card in a small window
      player <directory>             open and close the fullscreen player, draw it, report the layout
      swap <directory>              swap the track in the fullscreen player, draw frames of the move
      transition <directory> [rounds]  frame pacing through a fullscreen track change with lyrics
      lyrics                         offscreen lyric sheet: draw counts and CPU per 2 s of samples
      scenario feed|draws            run a check and exit non-zero when it fails
    """
}
#endif
