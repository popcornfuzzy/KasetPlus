import Foundation
import Testing

/// Whether the suites that host a real window run.
///
/// These suites measure something a window has to produce — a frame, a pixel, an animation's alpha
/// trace, a split view's limits, AppKit's own toolbar layout. They are the right tool for that.
/// They order a real window in (`orderBack`) so AppKit and Core Animation produce frames, and they
/// set it to `alphaValue = 0` first so it stays off the reader's screen. A full `swift test` used to
/// flicker a dozen white windows before that; the suites are still gated because they need a real
/// host window and a display link, which a normal unit run neither needs nor should wait for.
///
/// They are troubleshooting tools: run deliberately, on the machine, while investigating a layout,
/// colour or animation report.
///
/// ```bash
/// KASET_WINDOW_TESTS=1 swift test --skip KasetUITests --filter WindowShellTitleTests
/// KASET_WINDOW_TESTS=1 swift test --skip KasetUITests --filter "WindowToolbarTests|WindowShellDividerTests"
/// ```
///
/// App-level coverage that must run every time lives in `KasetHarness`, which mounts the app's real
/// window **invisibly** — transparent, beyond the display, never key — and needs no gate.
/// See `docs/adr/0066-offscreen-app-harness.md`.
enum WindowTestGate {
    /// Whether the window-hosting suites were asked for.
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["KASET_WINDOW_TESTS"] == "1"
    }

    /// What a suite states about itself when it is skipped, so a run that skips it says why.
    static let requirement: Comment =
        "run with KASET_WINDOW_TESTS=1: these suites host a real window to sample AppKit/Core Animation output"
}
