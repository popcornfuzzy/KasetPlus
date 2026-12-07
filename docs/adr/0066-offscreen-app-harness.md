# ADR-0066: The app as an offscreen value (`KasetHarness` and `--probe`)

**Status:** Accepted
**Date:** 2026-12-05

## Context

The unit suite is fast and broad, but it never mounted the app. `MainWindow` was constructed
nowhere in `swift test`; the shell tests rebuilt its numbers by hand with `Color` panes. Anything
app-level — "does the window come up", "does the page open", "does the toolbar carry the title" —
needed `KasetUITests`, which launches an installed app, activates it, and takes the reader's screen.
An agent cannot run those unattended, and the reader notices every one.

The debugging skill already established the pieces: host the real view in a window, pump the run
loop, read pixels through `CALayer.render(in:)`. What was missing was the app above the pane.

## Decision

1. **`KasetServices` + `KasetRootView`** (`Views/KasetRootView.swift`) hold the window's whole
   environment in one list. `KasetApp` builds it from the real services; `KasetHarness` builds it
   from fixtures. A service the window reads cannot be present for the reader and missing for a test.
2. **`KasetHarness`** mounts that root in a real `NSWindow` that is fully transparent, ordered in
   beyond the display's bounds, never made key, in a process that is `.prohibited`. It reports
   `state()` (route, session, window), `litFraction()` and `renderPNG(to:)`, and navigates through
   `open(_:)`.
3. **`--probe`** is the same harness in a launched app process, printing JSON and exiting non-zero on
   a failed `scenario`. `Scripts/kaset-probe.sh` wraps it.
4. **The player WebView is off** in the harness (`EnvironmentValues.playerSurfaceEnabled`), and the
   session is stated rather than restored (`AuthService(initialState:)`, `WebKitManager.makingIsolated()`).
   Without those three, mounting the real window loads music.youtube.com and reads the Keychain, which
   is the difference between a test and a launch.

`@main` was replaced by `main.swift` so one binary has both entry points.

## What each layer can see

| | `swift test` (in-process) | `--probe` (app process) |
|---|---|---|
| Mounts the real window | yes | yes |
| Layout, drawing, PNG | yes | yes |
| Navigation and `press` by identifier | yes | yes |
| The panes' own `onAppear` / `.task` | **no** | yes |
| Content loaded from the client | **no** | yes |

In a plain test process SwiftUI never delivers `onAppear` to the panes, so their view models stay
on their skeletons. The window still lays out and paints, which is why the harness can prove
structure, geometry, rendering and state in-process, and `--probe scenario feed` proves content in a
launched (still invisible) process.

**There is no accessibility tree to read offscreen.** SwiftUI builds its accessibility elements for
an attached client; an unattended process gets anonymous `AXGroup`/`AXUnknown` nodes with no
identifier and no label. The harness therefore has no API for it: content assertions use the client
the window drove (`getHomeCalled`) or the render.

## Consequences

- App-level regressions are reachable from `swift test` and from a shell, with no screen, no
  accessibility permission and no installed bundle.
- A rendered PNG is available for diagnosis without a screenshot of the reader's desktop — but it is
  **evidence, not a verdict**. Deterministic visual gating would be a golden-image comparison, which
  this does not yet do.
- `KasetHarness` and `KasetProbe` live in the app target (it is the only module that can see the
  app's internal views) and are behind `#if DEBUG`, so a release build contains neither: no test
  machinery ships. Splitting them into a test-only target would need the app's sources to become a
  library with public API — a much larger change for no behavioural gain.
- The harness is the seam the two remaining walls need: injecting a fake player page and exposing the
  window's page models would let the queue state machine and page titles be asserted the same way.
