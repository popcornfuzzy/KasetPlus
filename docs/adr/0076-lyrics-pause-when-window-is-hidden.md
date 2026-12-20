# ADR-0076: Lyrics Pause When Their Window Is Hidden or Occluded

## Status

Accepted

## Context

The karaoke sheet draws its live rows from a `TimelineView(.animation)` at 60 Hz. The animation
used the same frame budget whether or not anybody could see it: a sheet whose window was hidden,
minimized, covered by another window, or hidden with the app kept running a display link and redrew
its live row every frame. A hidden window is still the player's window (ADR-0073), so playback kept
calling for frames nobody could see. A sample of the release app while its window was occluded showed
the main thread in `NSHostingView.layout` → `ViewGraphRootValueUpdater.render` → the sheet's layout on
every frame, at 38–53% CPU.

The existing `isCovered` flag already paused the sheet behind the fullscreen player. What was missing
was the other way a sheet goes out of sight: its window.

## Decision

The sheet tracks whether its hosting window is visible to the reader. `WindowVisibilityReader`, an
invisible `NSViewRepresentable` behind the sheet, reports whether the window is shown, not minimized,
not hidden with the app (`NSApplication.isHidden`), and still has `.visible` in its occlusion state.
It reports again on occlusion changes, miniaturize/deminiaturize, and app hide/unhide.

The reported visibility is folded into the same rules `isCovered` already uses:

- `KaraokeFrameBudget.plan` treats a hidden window like a covered sheet: every row, including the line
  being sung, is settled and its timeline is paused.
- `receiveClockSample` keeps advancing the display clock from the 10 Hz playback samples while the
  sheet is out of sight, so it is on the right line when the window comes back.
- `armNextChange` does not arm a wake-up for a hidden sheet.
- On becoming visible again, the sheet re-syncs its highlight from the clock, re-arms the wake-up and
  asks the page for a fresh playback sample.

Nothing changes while the window is visible: the same live rows, the same budgets and the same
animation.

Callers that host the sheet offscreen (the `lyrics` probe and window tests) state the visibility
through `statedWindowVisible`; `nil` tracks the hosting window. Their windows are never on screen, so
tracking would otherwise pause every live row in a test that is examining the live row.

## Rejected: hosting each live row in its own `NSHostingView`

The other half of the lag report was the live row re-rendering the whole sheet. A per-row
`NSHostingView` was tried so a `TimelineView` tick would lay out only the row. It was measured with
`Scripts/kaset-probe.sh lyrics`: two seconds of playing stayed at about 2.1 s of CPU, unchanged, and a
sample showed the sheet's `NSHostingView.layout` still running every frame. The hosted row is a
descendant of the sheet's hosting view, and AppKit/SwiftUI still runs a layout pass over the sheet on
each tick (constraint/layout invalidation from the descendant reaches the hosting view). A separate
window or a non-SwiftUI renderer would be needed for true isolation; both are much larger changes
with visible trade-offs, so the nested hosting view was removed rather than kept as extra overhead.

## Consequences

- A hidden, minimized, occluded or app-hidden window draws no lyric frames; the probe's `hidden` mode
  measures 0 live draws while it plays, the same cost as a covered sheet.
- A visible window animates exactly as it did, including when it comes back after being hidden.
- Watching one window needs a small AppKit probe view behind each sheet; it adds no layout of its own
  and takes no clicks.
- The live row still lays the sheet out per frame while visible; that remaining cost is open.
