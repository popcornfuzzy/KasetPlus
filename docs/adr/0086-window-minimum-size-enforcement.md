# ADR-0086: The Window Minimum Is Enforced by the Window, Not by `contentMinSize`

## Status

Accepted

## Context

The main window has a stated minimum content size: 600pt high, and wide enough for the panes that are
open — 967pt with the Now Playing column closed (200 sidebar + 765 page + 2 dividers) and 1267pt with
it open (+ 300 column). `WindowShellController.applyWindowMinimumSize()` wrote it to
`window.contentMinSize`, and `AppDelegate.installMainWindow()` set an initial 900×600 there.

Both writes had no effect. The window's content is an `NSHostingController` created with
`sizingOptions = []` (ADR-0049) so AppKit does not measure the SwiftUI tree on every constraint pass.
With no sizing options the hosting controller reports a zero minimum, and AppKit writes that zero back
over `window.contentMinSize` (and `minSize`) on the next layout pass. Measured in a probe that built the
window the way `AppDelegate` does: the property read `0×0` after the first pump, and a 700×400 resize
left a 1267pt split view overflowing a 900pt window and a 400pt-tall window with its content cut off.

## Decision

- `AppDelegate` creates the window as `KasetMainWindow`, an `NSWindow` subclass that stores the
  minimum in `minimumContentSize`, independent of `contentMinSize`.
- `WindowShellLayout.minimumWindowSize(tracksColumn:)` is the one statement of the minimum — the panes'
  width sum and `minimumContentHeight` (600). The shell writes it to `KasetMainWindow.minimumContentSize`
  whenever the open panes change.
- `AppDelegate.windowWillResize(_:to:)` clamps every interactive resize to at least that minimum content
  size plus the window's chrome, narrowed to the visible screen so a small display can still hold the
  window.
- `WindowShellController.growWindowToMinimumIfNeeded()` grows a window that is below the minimum in
  either dimension (a restored frame, or a programmatic `setContentSize`) on its next layout pass.
- Windows that are not the app's own (tests, the offscreen harness) still use `contentMinSize`, where
  nothing resets it.

## Consequences

- The window cannot be dragged narrower or shorter than the stated minimum; content no longer clips and
  the split view no longer draws past the window's edge.
- `NSWindow.contentMinSize` stays zero on the app's window. Code that needs the minimum reads
  `WindowShellLayout` or `KasetMainWindow.minimumContentSize`.
- The minimum height (600) is part of the same arithmetic as the width, so a change to either is stated
  once in `WindowShellLayout` and passed from `MainWindow.Layout`.
