# ADR-0083: The Fullscreen Track Change Stays on the Compositor

- Status: Accepted
- Date: 2026-12-28

## Context

A chapter skip in the fullscreen player felt laggy while the lyric sheet was on screen, even though
ADR-0082 had already made the artwork swap a plain two-cover slide. Frame pacing was measured with a
new probe (`Kaset --probe transition <dir> [rounds] [lyricsDelayMs] [noclock]`) that mounts the
player offscreen, changes the track with a synced sheet on screen, reports the new track's lyrics
partway through the move (like a real search does) and counts the gaps between display-link ticks on
the main thread. It showed three causes, all on the main thread:

- **The animated swap progress was read in the player's body.** Every SwiftUI animation frame of the
  slide re-evaluated the whole player — lyric sheet rows included — and re-rendered its display
  list. A frame cost 25–50 ms in a debug build and dropped frames through the whole slide.
- **The new track's lyric sheet was built at the start of the change.** The loading state swapped the
  sheet for the skeleton and then inserted a new sheet with a reveal transition the moment the
  lyrics arrived: a single 110–175 ms stall plus ~400 ms of 40–50 ms frames from the sheet build
  (row layouts, text rasters, karaoke layers) and its scroll settle.
- **The sheet fade-in was a SwiftUI animation too**, so it paid the same per-frame re-render.

The steady player (no track change) uses only ~55 ms of main-thread CPU per 1.4 s. The transition
window used 600–900 ms of it.

## Decision

**The cover slide is a Core Animation animation on two layers, not a SwiftUI animation, and it
travels behind the lyrics column.** ``FullscreenArtworkSlide`` is an `NSViewRepresentable` placed
over the backdrop and behind the lyrics column (it fills the stage, not the artwork card). Its view
owns a clip-window layer that ends at the **left edge of the lyrics column**, holding an outgoing
and an incoming cover. On a new slide token it puts both pictures on card-sized rounded covers at
the card's resting frame and animates `position.x` on each with a 0.55 s softly eased
`CABasicAnimation` (control points 0.32, 0, 0.18, 1). The old cover leaves toward the side the skip
came from; the new cover enters from the opposite side and lands on the card:

- forward (next, autoplay): the old cover leaves past the stage's left edge; the new cover starts
  at the lyrics column's left edge (behind the lyrics) and slides out of it into the card;
- backward (skip back): the old cover slides right and disappears behind the lyrics column; the new
  cover enters from the stage's left edge.

Because the clip window ends at the lyrics column, a cover that enters from or leaves to the right
is never drawn in the stage right of the lyrics: it appears to come from behind the lyrics column
instead of flying across the screen. The clip window's right edge is not a hard cut: a gradient
mask on the clip layer keeps the cover at full opacity up to the card's right edge and fades it to
clear across the gap between the card and the lyrics column (the fade is never wider than that
gap, so it cannot touch the landed card). The clip window starts at the stage's left edge, so a
cover leaving to the left is only cut off at the window.

**Each cover carries the card's drop shadow and follows the playing size.** The card draws a
shadow (`radius` 24, `y` 10, opacity `0.5 × entrance progress`); the moving covers use an unclipped
container layer with a rounded `shadowPath` and the same opacity, so the shadow travels with the
artwork and the resting card's shadow does not pop off when the card steps aside.

**The cover's size is part of the slide.** The old cover shrinks to 85% of its size while it
leaves, and the new cover starts at 85% of the card's size and grows to the card's size while it
arrives. Both use the travel's own 0.55 s and easing (a `CABasicAnimation` on `transform.scale`
next to the `position.x` one), so the size change happens with the move and not after it. The
outgoing cover starts at the scale the card is drawn at at that moment, read from a tracked copy
of the card's own spring (closed form, zero initial velocity), and the incoming cover lands at
exactly the card's scale, so the hand-over to the resting card has no pop. A playing-state change
during the slide re-targets both covers with the card's spring (response 0.35 s, damping fraction
0.7): the old cover still ends smaller than the card, the new one at the card's size.

The card itself is drawn smaller while paused (`0.94`) and full size while it plays (`1`) with that
SwiftUI spring; `.loading` and `.buffering` count as full size, so a skip does not dip the card to
the paused size and back. Earlier versions tied the moving covers to the play state only; that had
no growth on a normal skip (both covers ran at full size), so the grow/shrink now belongs to the
slide itself.

**The backdrop changes at the slide's pace.** The Metal backdrop crossfades to the new cover over
the slide's 0.55 s with the slide's ease (cubic-bezier 0.32, 0, 0.18, 1), instead of the former
1 s cosine fade. The stage passes the running slide's token to `WarpedArtworkBackdrop`; the
renderer notes when the slide starts, and when the new blurred cover is ready it starts the
crossfade on the slide's own clock (from the slide start, not from the load time), so both arrive
together when the blurred cover is ready a little after the slide starts. If no slide comes, the
backdrop starts on its own 0.15 s after the image is ready. A still backdrop (Reduce Motion or a
closed player) shows the new cover at once, because a paused Metal view does not draw again.

The artwork card's own content steps aside while the slide runs (it would otherwise show the new
art before it arrives), and the landing cover stays drawn until the resting card returns in the same
commit, so the card never flashes empty. SwiftUI is not ticked per frame, so the lyric sheet stays
untouched on screen. `FullscreenArtworkSwapModel` carries only a token, a direction, the outgoing
image and a running flag; nothing in it changes per frame. A `CATransaction` completion ends the
slide, with a 700 ms timer as a fallback for a window that never ticks. The scrubber and track meta
no longer travel in behind the cover: their SwiftUI offset/opacity animation was part of the
per-frame cost, and the title, artist and scrubber change with the track.

**The previous track's sheet is held while the next track's lyrics load.** `FullscreenLyricsSheetModel`
holds the sheet on screen (`displayed`) and the next one (`pending`). A track change no longer falls
back to the loading skeleton when a sheet is already up; the panel stays in its content phase with
the previous sheet covered (`isCovered`), so it draws no karaoke frames for a song that is no longer
playing. Plain or unavailable lyrics clear the held sheet as before.

**The new sheet swaps in after the slide lands.** `applyPendingLyricsIfPossible` waits while
`isRunning` is true and only replaces `displayed` once the cover layers have finished; the sheet is
then built in one commit at rest, with no SwiftUI fade. The heavy build no longer overlaps the
moving covers.

The synced sheet's `onChange(of: lyrics)` now computes `KaraokeFillModel.lineChanges(in:timing:)` with
the resolved karaoke timing, like its initial value.

## Consequences

- Measured with `--probe transition` (debug build, 120 Hz display, 4 rounds): the slide's frames are
  13–14 ms with no gap over 20 ms (previously 25–50 ms frames through the whole slide), and the only
  gaps over a frame are the track-change commit (~35–45 ms), one commit right after it (~40 ms), and
  the new sheet's build (~60–67 ms) once the covers have landed — the probe places that gap at
  ~540 ms, which matches the 0.55 s slide and shows the Core Animation completion fired. Pre-fix the
  lyrics arrival alone was a 110–175 ms gap followed by ~400 ms of 40–50 ms frames. The numbers are
  from a debug build; the release build's SwiftUI cost is lower, and the release binary cannot run
  the debug-only probe.
- The probe also reports the steady window's main-thread CPU (`steadyMainThreadCpuMs`) next to the
  transition window's (`mainThreadCpuMs`) and the player's CPU thread time, so a comparison does not
  depend only on the machine's load.
- The artwork swap tests still pin the travel arithmetic of ``FullscreenArtworkSwap``. The stage
  slide computes its own travel in ``FullscreenArtworkSlideView`` from the measured card frame and
  the lyrics column's left edge; its motion is Core Animation, so offscreen snapshots show only the
  resting state. The motion, the covers slipping behind the lyrics, the travelling shadow, the
  shrink/grow of the covers and the backdrop crossfade's timing remain a human check in the running
  app. The probe's stderr log was used once to confirm the values: old cover `1.0 → 0.85`, new
  cover `0.85 → 1.0`, backdrop crossfade start lag 52–115 ms after the slide start and finishing on
  the slide's 0.55 s clock (574–578 ms).
- `--probe swap` and ADR-0082's description of the swap remain the reference for the geometry; this
  ADR changes how it is driven, not where the covers travel.
