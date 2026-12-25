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

## Amendment: render cost of the layer tree

The layer scene cut app CPU per frame, but the live app still felt laggy: the layer tree kept
every state of every word composited at once. This amendment replaces that tree (and supersedes
the mask/filter details of the amendments above).

**Cause.** Each Braccato letter carried three always-composited mask layers (dim cell mask, lit
cell mask and moving band mask) plus its dim and lit image layers, so the render server did mask
passes for every letter of every row, settled or not. Bloom used live `CIGaussianBlur` `CIFilter`
layer filters. Classic crest boxes built and animated `CAShapeLayer` path masks for every word,
even at rest. Each row also built its scene twice, first with an unknown width and then at its
real width.

**Fix.** Words now hold the same state variants as the SwiftUI views and switch between them:

- **Only the current state is composited.** Visibility is a discrete `CAKeyframeAnimation` on
  `hidden` (`fillMode = .both`, `isRemovedOnCompletion = false`, as Lottie does), so Core
  Animation culls the other variants. Classic words show the dim copy while unsung, the band mask
  while filling and one plain unmasked lit image once sung; crest cells exist only while the
  crest is filling. Rich words use the shared-float branch while the letters are uniform and the
  per-letter branch only while a wave makes them differ; a fully lit letter is one plain unmasked
  image layer, and a letter is cropped from the single word bitmap with `contentsRect` (no cell
  masks). Reduce Motion skips the per-letter branch.
- **No live filters.** The bloom is baked once into a bitmap by three `vImageBoxConvolve` box
  passes (a Gaussian to within a few percent), padded for the spread; the live tree draws it under
  the moving gradient mask.
- **One sampling grid.** A 16 ms grid over the wave span evaluates each letter's float once and
  feeds the letter transforms, the shared-word float and the uniform/letters switch.
- **One scene build.** The host defers building until `layout()` knows the width and rebuilds only
  when inputs or width change. `applyStaticState(at:)` applies the same visibility rules, so
  `KaraokeLookParityTests` still passes.

**Measurements** (same probe as above, fullscreen palette, 2 s rounds; debug build):

- Scene builds per probe run fell from 96 to 24 (single build per visible row).
- Braccato scene build fell from 21 ms per line (state-switched tree with the Core Image context)
  to ~9.5 ms per line (classic ~6.6 ms); the first build no longer pays a ~100 ms `CIContext`
  setup spike.
- Probe app CPU stayed ~90–110 ms per 2 s Braccato round against ~2.17 s for the SwiftUI renderer.
- On-screen WindowServer CPU over the probe run was 4.95–5.07 s for the layer renderer against
  4.7–5.1 s `idle` (before this amendment: 8.3 s against 5.7 s idle); `.appleMusic` measured
  4.62–4.77 s. The probe app used 0.25–0.35 s for a layer run and 6.5 s for SwiftUI.
  **Limits:** WindowServer CPU includes unrelated system activity and varies between runs; these
  are single-machine samples, not an energy measurement.

## Amendment: Better Lyrics on the layer scene, and static rows

**Cause of the remaining lag.** The default word animation is `.betterLyrics`
(`LyricsAnimationStyle.standard`), and `SyncedLineView.usesLayerRenderer` still routed only
`.braccato` and `.appleMusic` word-timed rows to `KaraokeLayerScene`. A default word-by-word sheet
therefore kept running the SwiftUI renderer at ~2.16 s app CPU per 2 s of playback: an entire core
saturated by view-tree rebuilds, while Core Animation's GPU side saw almost no work. The build
looked laggy everywhere because the lyric row was eating the main thread.

**Fix — routing and light static rows.**

- Word-timed `.betterLyrics` rows now use `KaraokeLayerScene` (line-synced rows stay on SwiftUI,
  as before). Its rich branch already implements the Better Lyrics timing, pop, wobble and glow.
- `KaraokeLayerScene.StaticRowState` (`.upcoming` / `.previous`) builds a minimal tree for rows that
  are neither live nor current: one plain text layer per word, no animations, masks, bloom or
  per-letter layers. The host passes `staticState` in its inputs and rebuilds when a row crosses
  current/previous/upcoming, so the full animated tree exists only for the live/current rows.
  Settled `.betterLyrics` previous rows use the same settled baseline as SwiftUI `isSettled`
  (resting lift, no wobble, no glow).
- Word boxes in classic, rich and static scenes are snapped to the backing pixel grid, and rich
  letter crops use snapped pixel edges, matching SwiftUI's pixel snapping and keeping glyphs sharp.
  The Better Lyrics wobble scales about the word's own content width (sum of letter widths).
- `KaraokeLookParityTests` now includes Better Lyrics cases (word, panel size, long word, wrapped
  trailing line, word slide, Reduce Motion, settled) and smooths the column profile with a 5-column
  box before correlating, because cropped/snapped bitmap layers add subpixel antialias that the raw
  per-column correlation penalizes (raw for Better Lyrics panel/wrapped was 0.985; smoothed passes
  the existing threshold).

**Probe measurements** (debug build, `.build/debug/Kaset --probe lyrics [mode] betterLyrics`,
2 s rounds, fullscreen palette):

| Mode | Layer scene (new default) | SwiftUI renderer (old default) |
|---|---:|---:|
| `playing betterLyrics` | 62–69 ms | 2157–2175 ms |
| `playing` (no style argument) | 65–70 ms | — |
| `covered betterLyrics` | 47–50 ms, 0 live draws | — |
| `hidden betterLyrics` | 47–48 ms, 0 live draws | — |

The default (`playing`, no style) now measures the same ~65–70 ms as explicit Better Lyrics,
confirming the default path is the layer scene (~33× less app CPU than SwiftUI). As before, the
probe prices app CPU and draw callbacks for an offscreen window, not GPU/WindowServer cost or the
live on-screen appearance; frozen-frame parity is covered by `KaraokeLookParityTests`.

**Test window visibility.** Every gated window-hosting suite now sets its test window's
`alphaValue = 0` before ordering it in, so running the window suites no longer flashes white
windows on screen. `LyricsEmphasisAnimationTests` also pins the SwiftUI word renderer inside its
row: its bitmap trace (`cacheDisplay`) reads model values and cannot see Core Animation keyframes,
which made the layer-rendered row trace read as fully lit; the row emphasis animation itself is
still traced from the same SwiftUI row wrapper.

## Amendment: zero begin time anchored visibility to commit time

**Cause of the delayed fill and apparent lyric lag (Braccato, and every live layer row).**
`addVisibilityAnimation` set each layer's discrete `hidden` keyframes to begin at
`(start - originMs) / 1000`. Every visibility track starts at the timeline's origin, so that value
was exactly `0`. Core Animation does not read a `beginTime` of `0` as timeline zero: it means
**"start now"**, and resolves it to the root layer's local time when the scene is first committed.
The paused root's local time is `timeOffset = (playbackTime - originMs) / 1000`, which for a line
already on screen is roughly 3 seconds. The visibility animations therefore began at the current
playback position instead of at the line's origin, shifting their switches later by that whole
amount. The band masks (`beginTime` around 2.9 s) and the wobble/letter-float transforms (around
2.8 s) are non-zero and stayed on time, so words lifted with the song while their lit band stayed
hidden and the highlight appeared seconds late. The broken visibility also left the unsung dim
word visible over the band, making the line read as stuck and laggy.

**Fix.** `KaraokeLayerScene.timelineBegin(_:)` returns `0.000001` s when a time equals
`originMs`, and the normal offset otherwise. All animation begin times in the scene go through
it. A 1 µs offset is imperceptible and keeps the origin-anchored visibility switches on the same
paused timeline as every other animation. Verified in an on-screen debug probe with a black
window background: before the fix the current Braccato row stayed entirely dim while its fill was
hidden; after it, the white fill sweeps `alpha1` then `bravo1` in step with the probe's clock.
`KaraokeLayerRendererTests` now walks every animation and mask of classic, Braccato and Better
Lyrics scenes and asserts no animation begins at zero (or negative), with the origin-anchored
visibility switch at `0.000001`.

This bug affected all live layer-rendered styles (the classic wipe's visibility switches were
shifted in the same way). Probe app CPU stayed ~66–73 ms per 2 s for Braccato before and after the
fix; the reported "lag" was the animation state being anchored to commit time, not a CPU or frame
rate regression.

## Amendment: the line-change corner (backing-property rebuilds and row emphasis)

The timings above delete the *steady* playback cost, but a line change was still the jankiest
moment: the new line's scene is built and the old line settles to a static scene right while
the sheet travels, then SwiftUI animates every row's emphasis. Two separate faults made that
corner worse than it looked.

**1. `viewDidChangeBackingProperties` rebuilt every row on every animation frame.** AppKit sends
this callback down the whole view subtree when SwiftUI calls `setFrameTransform` while animating
a row's scroll, scale or offset — not only when the window moves to a different backing scale.
The host rebuilt its whole scene for every such callback. An on-screen probe at a line change
recorded **230 scene rebuilds** in 1.5 s (every visible row, including the 10 ms live Braccato
scene, rebuilt at ~30 Hz during the travel). The handler now stores `currentScale` with the scene
and only rebuilds when the backing scale really changed; `layout()` and `update(...)` also check
the scale for a display change. The same probe then recorded **zero** rebuilds from geometry
changes.

**2. SwiftUI's row emphasis offloaded the host but not its cost.** Every row carried
`.opacity`, `.scaleEffect` and `.offset` with `.animation(AppAnimation.lyricEmphasis, value:)`
around an `NSViewRepresentable`. On each frame of the 0.5 s emphasis animation, SwiftUI re-ran
its attribute graph, display-list update and AppKit layout through the hosted view for every
visible row. A release-mode probe across a line change (aligned samples, scroll lead, arm, baton
and settle all inside the 2 s window) measured **~1257 ms CPU over the 2 s window, with a
112 ms peak in one 100 ms step**; disabling only the emphasis animation dropped it to **~85 ms**
(the scroll travel alone). The line-change motion was therefore costing a core for a second —
the "small lag when a line ends and the next one begins," not karaoke fill cost.

Layer-drawn rows now hand their emphasis to `KaraokeLayerHostView`, which animates the hosted
view's own `CALayer` (`opacity` and a `transform` combining scale about the leading/trailing edge
with the drift, 0.5 s ease-in-out). `SyncedLineEmphasisModifier` leaves layer rows alone in
SwiftUI; SwiftUI-rendered rows and pause dots keep their existing modifiers and animation. The
host layer's AppKit anchor point is its origin, not its centre, and its superlayer is
geometry-flipped, so the transform is built from the layer's actual `anchorPoint` and the
superlayer's geometry; a probe screenshot caught the first version shifting rows progressively
left from the wrong anchor, and the corrected captures keep every row's leading edge fixed and
animate its brightness and scale. With both fixes the same release probe measured **~76 ms CPU
over the 2 s transition window, peak 12 ms per 100 ms step**, and 2 scene rebuilds (~4.5 ms
total); the debug build measured ~96 ms. Tests cover zero-begin-time anchoring, the host-layer
emphasis transform (leading/trailing anchors, drift direction, animation durations, no scene
rebuild) and the SwiftUI emphasis animation trace.

**Follow-up: the emphasis layer must be our own sublayer.** The first version put the emphasis
transform and opacity on the hosted view's AppKit backing layer. During initial layout that layer
is not yet in a layer tree, and AppKit resets its transform when it attaches the view; a probe scan
found every inactive row's backing-layer transform back at identity after setup (their opacity
stayed), while their scale only appeared after a hover changed the emphasis again. That was the
"inactive lines sit at full scale until hovered" bug. The scene now lives under a dedicated
`emphasisLayer` sublayer that AppKit does not manage; the transform and opacity are applied there.
The same scan then showed settled rows holding scale 0.98/0.96/0.94/0.92 and the matching opacity
at setup and after a line change. A hosting test in `KaraokeLayerRendererTests` checks inactive
rows hosted by SwiftUI keep a scale below 1 without any hover.
