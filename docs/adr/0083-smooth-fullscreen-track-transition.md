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

**The cover slide is a Core Animation animation on two layers, not a SwiftUI animation.**
``FullscreenArtworkSlide`` is an `NSViewRepresentable` whose view owns a clipped container layer with
an outgoing and an incoming cover layer. On a new slide token it sets both images as layer contents
and animates `transform.translation.x` on each with a 0.35 s ease-in-out `CABasicAnimation` — the
same move ADR-0082 defines (one full card width, direction from the skip). SwiftUI is not ticked per
frame, so the lyric sheet stays untouched on screen. `FullscreenArtworkSwapModel` now carries only a
token, a direction, the outgoing image and a running flag; nothing in it changes per frame. A
`CATransaction` completion ends the slide, with a 700 ms timer as a fallback for a window that never
ticks. The scrubber and track meta no longer travel in behind the cover: their SwiftUI offset/opacity
animation was part of the per-frame cost, and the title, artist and scrubber change with the track.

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
  12–13 ms with no gap over 20 ms (previously 25–50 ms frames through the whole slide), and the only
  gaps over a frame are the track-change commit (~35–45 ms), one commit right after it (~40 ms), and
  the new sheet's build (~60 ms) once the covers have landed. Pre-fix the lyrics arrival alone was a
  110–175 ms gap followed by ~400 ms of 40–50 ms frames. The numbers are from a debug build; the
  release build's SwiftUI cost is lower, and the release binary cannot run the debug-only probe.
- The probe also reports the steady window's main-thread CPU (`steadyMainThreadCpuMs`) next to the
  transition window's (`mainThreadCpuMs`) and the player's CPU thread time, so a comparison does not
  depend only on the machine's load.
- The artwork swap tests still pin the travel arithmetic. The slide's motion is a Core Animation
  animation, so `--probe swap` snapshots (which capture the model layer state) show only the resting
  state; the motion itself remains a human check in the running app.
- `--probe swap` and ADR-0082's description of the swap remain the reference for the geometry; this
  ADR changes how it is driven, not where the covers travel.
