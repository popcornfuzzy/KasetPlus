# ADR-0079: The Classic Karaoke Wipe on Core Animation Layers

## Status

Accepted

## Context

The karaoke wipe was drawn by SwiftUI: `KaraokeLyricsLineView` built a view tree of per-word text
layers, gradient masks and a blurred copy, and `KaraokeTimeSource`'s `TimelineView` re-evaluated
that tree every tick. `KaraokeLyricsPerformanceTests` prices a live line at roughly 1.45 ms/frame at
the panel's size and 1.9 ms/frame at the fullscreen player's (ADR-0018) — ~9% and ~11% of one core
per animating surface at 60 Hz — and the sheet's cost is the most expensive per-frame work in the
app. Even when the GPU rasterizes the result, the app still rebuilds and diffs the SwiftUI view
tree, the masks and the blurred layers every frame.

Apple Music's lyrics, and the macOS lyric apps that aim for the same battery profile (FlowX's
`CALayer` + `CAAnimation` renderer), hand the motion to Core Animation instead: the layer tree is
built once and animation runs in the render server.

## Decision

Port the **classic (`.appleMusic`) word-timed wipe** to a Core Animation layer tree first, behind
the same look and model:

- **`KaraokeLayerScene`** (`Sources/Kaset/Views/SharedViews/KaraokeLayerRenderer.swift`) builds one
  layer tree per line from `KaraokeLineLayout`: a dim text layer per word, a lit copy masked by a
  2-stop `CAGradientLayer` whose `startPoint`/`endPoint` move across the word's fill window, and a
  blurred copy (a container with a `CIGaussianBlur` layer filter over a masked inner copy, so the
  bloom spreads past the word box). Text is rasterized **once per word** with CoreText into an
  image at the display's backing scale, not per frame and not per layout pass.
- **One timeline, scrubbed by one number.** The tree's root stays at `speed = 0`; every fill and
  glow envelope is a `CAKeyframeAnimation` on the root's local timeline (absolute lyric seconds,
  `fillMode = .both`, `isRemovedOnCompletion = false`, keyframes sampled about every 20 ms). The
  live position is written as `rootLayer.timeOffset` in `setTime(_:)` — a seek, a pause and the
  row hand-off are all just another `timeOffset`.
- **`KaraokeLayerLineView`** (`NSViewRepresentable`) hosts the scene. While the row is live its
  host view runs a `CADisplayLink`, advances `LyricsPlaybackClock`, and writes `timeOffset`; no
  SwiftUI body evaluation, text layout or view diffing happens per frame. When the row is not live
  the link is invalidated and the view draws the settled position once. The display-link tick keeps
  the existing `KaraokeDrawProbe` counters working for the offscreen lyrics probe.
- **`KaraokeFlow`** is the greedy wrap shared by `KaraokeWordFlowLayout` and the layer scene, so the
  two renderers cannot wrap a line differently.
- `SyncedLineView` picks the layer path for rows that are `.appleMusic` and word-timed (lead and
  backing vocal); all other styles and line-synced rows stay on the SwiftUI renderer for now.

### Scope of this step

- **Not yet ported**: line-synced (single-text) classic rows and `.betterLyrics` still use the
  SwiftUI renderer. The classic crest lift is now ported (see the look-parity amendment).
- **Verification**: `KaraokeLayerRendererTests` covers the flow, the tree structure, the fill and
  glow keyframes, the mask geometry, and the static evaluation; `KaraokeLookParityTests` compares
  frozen frames against the SwiftUI renderer (see the amendment below).

## Consequences

### Positive

- For the classic word-timed wipe the per-frame app cost is one display-link callback and one
  `timeOffset` write; Core Animation evaluates all keyframes and composites the layers on the GPU.
- The scene is a plain value-agnostic builder over `KaraokeLineLayout`: the crest lift, the rich
  styles and line-synced rows can be added as more layers/keyframes without touching SwiftUI.
- The timeline model (`speed = 0` + `timeOffset`) gives seeking and pausing for free and keeps the
  existing `KaraokeTimeSource`/`KaraokeFrameBudget` rates.

### Negative

- Two renderers temporarily coexist (`KaraokeLyricsLineView` for the SwiftUI path and
  `KaraokeLayerScene` for the layer path), so a look change to the classic wipe must be made in
  both until the SwiftUI path is retired.
- Text rasterized into a bitmap resolves dynamic colours (`.primary`, palette colours) at build
  time, so a change of appearance rebuilds the scene.
- The display link is owned per live row; the frame budget (`KaraokeFrameBudget`) is applied twice
  — as the display link's preferred rate and as a tick skip.
- The layer path bypasses `KaraokeTimeSource`'s `TimelineView`, so `KaraokeDrawProbe` is recorded
  from the host view for those rows.

## Amendment: Braccato on the same scene

`.braccato` is ported to `KaraokeLayerScene` (the important style for this work):

- **Word-timed Braccato**: each word is a wobble layer holding one layer per letter. Every letter
  draws the word's rasterized text twice — a dim copy masked to the letter's cell and a lit copy
  clipped to the cell and cut by a moving 2-stop swipe band (`bandPoints`, kept unclamped and
  mirrored for right-to-left words like `RichLyricsWordView.mask`). Each letter carries its own float transform
  keyframes (`RichLyricsAnimation.letterFloat`, scaled about its cell centre) and the word carries
  the Braccato lift-only wobble keyframes (`RichLyricsAnimation.wobble`). A long word (> 1.5 s) gets
  the blurred bloom on its own opacity keyframes; other words get none.
- **Line-synced Braccato**: each staggered word fades in over `0.33 s` `ease` (dim and lit opacities
  animated) and lifts with the wobble plus the `0.9 s` letter wave, holding the settled lift
  (`settledLiftEm`). The host uses the scene's `settledTimeMs` for a finished Braccato row so a
  settled line sits at the   held rest instead of mid-wave. A letter's dim copy stays under the lit copy while the swipe is
  crossing it, and is hidden once the letter is fully lit, as `RichLyricsWordView` draws it.
  Reduce Motion (`emphasis == 0`) keeps the letters and the wobble at rest and leaves only the
  swipe and the bloom, matching `RichLyricsWordView`.
- **Deviations from the SwiftUI Braccato renderer**: the bloom on a long word fades at its fixed
  radius instead of shrinking the blur radius (the same simplification the SwiftUI renderer uses);
  every letter is its own layer even when the SwiftUI path would collapse letters within a quarter
  point onto one shared layer (the per-letter animation is the more faithful one; the layer count
  is the price); `.betterLyrics` is not wired to the layer path yet.
- **Display link**: `NSView.displayLink` stops ticking for an offscreen window (the offscreen probe
  hosts one), so the host takes its link from `NSScreen` (`window?.screen ?? NSScreen.main`). A row
  in a hidden, covered or occluded window is not live and stops its link anyway.
- **Probe** (`Kaset --probe lyrics [mode] [style]`, added a style argument): Braccato `playing`
  measured ~98 ms CPU over 2 s with ~129 live draws (2 s of 10 Hz samples, fullscreen palette),
  against ~2,178 ms CPU for `.betterLyrics` on the SwiftUI path in the same probe; `covered` and
  `hidden` settled to ~53 ms with 0 live draws. The probe prices CPU and draw callbacks, not pixels;
  the live look was not inspected on screen as part of this change.

## Amendment: look parity with the SwiftUI renderer

Frozen frames of the two renderers were rendered side by side (`ImageRenderer` for the old SwiftUI
views, `CALayer.render(in:)` for `KaraokeLayerScene` after `applyStaticState(at:)`) and compared.
This found and fixed several look bugs in the layer path:

- **Gradient stops must stay distinct.** A `CAGradientLayer` whose `startPoint` equals `endPoint` does
  not draw a hard edge — it spreads a full ramp across the layer. A clamped fill mask therefore drew
  an unsung word lit and a sung word dimmed, and a clamped band did the same for rich words. Both
  mask builders now keep the two stops separated and let them cross the word's box (`maskPoints`
  uses an unclamped edge with a feather of at least half a point; `bandPoints` mirrors the raw band).
- **Classic crest lift.** The layer path originally omitted the classic per-crest lift. Each
  classic word is now cut into its current crest's cells and the rest by `CAShapeLayer` masks
  (`classicCrestFrame`, `classicMaskPaths`), keyframed across the word's fill window, with the crest
  copies lifted on the same envelope as `KaraokeWordView.lift` (`0.02 em`, suppressed below 0.25 pt
  or under Reduce Motion). Its dim copy fades out the moment the word is fully sung.
- **Dim copies and line-synced fades.** Classic and rich words hide their dim copy where the lit
  copy fully covers them. Braccato line-synced words keep the dim copy at full dim opacity under the
  fading-in lit copy until the word has appeared — the SwiftUI view's crossfade, not a symmetric
  fade of both copies.
- **Scale anchor.** `CATransform3DConcat` applies the first transform before the second; the
  letter and word transforms had the order reversed, so a long word's `1.11` swell displaced each
  letter sideways by its distance from the origin instead of swelling it in its own cell. The
  transforms now translate the centre to the origin, scale, then translate back and lift.
- **RTL rows.** Under an RTL layout direction SwiftUI mirrors custom `Layout` coordinates, so the
  old flow placed a right-to-left row at the physical leading edge in input order. The layer scene
  anchors it at the trailing edge in reading order. On an LTR system the flow is unchanged; the
  per-word RTL shaping and fill still match the old renderer.

**What the comparison holds.** `KaraokeLookParityTests` renders the old and new renderer at the same
freeze times for classic and Braccato word-timed lines, line-synced Braccato, the 16 pt panel
size at 0.55 emphasis, a long word, a wrapped trailing-aligned line, Arabic words, and Reduce
Motion. For every frame the total ink differs by under 4%, the column ink profiles correlate above
0.99 (measured 0.994–0.9998), and the alpha-weighted ink centre moves under 1.5 pt (measured under
half a point at 2x). The bloom is compared structurally, not in pixels: `CALayer.render(in:)` does
not draw `CIFilter`s while SwiftUI's `.blur` does. The classic halo matches the SwiftUI halo's
fixed-radius, opacity-envelope form; Braccato's long-word bloom still fades at a fixed radius
instead of shrinking the blur radius — a known, visually small deviation.

**Probe after the parity fixes** (`Kaset --probe lyrics [mode] [style]`, fullscreen palette, 2 s):
Braccato `playing` measured 114–183 ms CPU over 2 s with ~124 live draws, `.appleMusic` 89–130 ms,
and `.betterLyrics` 2148–2192 ms on the SwiftUI path; `covered`/`hidden` were ~54–67 ms and `idle`
~27–30 ms with 0 live draws. The probe prices CPU and draw calls, not pixels, and the live on-screen
bloom was not inspected; `KaraokeLookParityTests` covers the geometry, fill, fade and motion.

### A/B measurement: the same style on each renderer

The probe takes `swiftui` as a fourth word (`Kaset --probe lyrics [mode] [style] [swiftui]`), which
sets `SyncedLyricsDisplayView.forcesSwiftUIRenderer` and draws the pinned style with the SwiftUI
renderer instead of `KaraokeLayerScene`. Three runs of `playing` (fullscreen palette, 2 s of 10 Hz
samples, ~124 live draws) per configuration:

| Style | SwiftUI renderer (old) | Layer scene (new) | Reduction |
|---|---:|---:|---:|
| `.appleMusic` word-timed | 2181–2191 ms (median 2187) | 74.6–75.7 ms (median 75.0) | ~29× |
| `.braccato` word-timed | 2170–2178 ms (median 2174) | 86.3–87.8 ms (median 86.6) | ~25× |

The `idle` baseline of this build is ~25 ms per 2 s, so the animation itself costs roughly 50–62 ms
per 2 s on the layer path against ~2.15 s on SwiftUI. Both paths drew the same number of live
frames, so the gain is the cost of drawing, not a reduced frame rate. **Limits:** the probe measures
the app process's CPU time (`getrusage`) for an offscreen window; it does not measure GPU work,
WindowServer/compositing CPU, energy, or a live on-screen window. On the layer path the per-frame
fill and transforms run in Core Animation's render server rather than in the app process, which is
where the measured saving comes from.
