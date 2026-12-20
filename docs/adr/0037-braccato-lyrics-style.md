# ADR-0037: The Braccato Word Animation Style

## Status

Accepted

## Context

ADR-0036 added a `betterLyrics` style as a port of Better Lyrics' word animation. Comparing it
with the current `@braccato/core` 1.22.0 renderer showed that Braccato has moved on: its timing
offset, raw word durations, long-word threshold, word pop easing, glow settling, and line-synced
delivery all differ from that port.

A reader asked for the current Braccato look as a third selectable style. One thing must not
change: the sheet still scrolls to the next line `KaraokeTiming.scrollLeadMs` (`500 ms`) before that
line starts.

## Decision

Add `.braccato` to `LyricsAnimationStyle` (the picker lists it as **Braccato**). It is a separate
style; `.betterLyrics` and `.appleMusic` are unchanged, and the default stays `.betterLyrics`.

What `.braccato` copies is the look of the demo on <https://braccato.boidu.dev>, which runs
`@braccato/core` 1.22.0 with the demo page's own CSS overrides. The demo page is important: its
stylesheets replace the package's scale-and-slide word pop with a small upward lift, and hide the
bloom on every word except a long one. The demo also offers four theme presets and three lyric
timing modes, but no animation modes; Kaset copies the demo's default theme and timing.

1. **Word windows (`KaraokeTiming.braccato`).** Word-timed lines run `150 ms` ahead of the
   provider timestamps (`--blyrics-richsync-timing-offset`) and keep their raw duration: both ends
   move by the same offset, so no minimum or maximum clamp changes it. Line-synced lines run
   `115 ms` ahead (`--blyrics-timing-offset`). The style chooses its timing in one place
   (`LyricsAnimationStyle.karaokeTiming`), and the display view builds its line schedule, row
   arming and layout cache with it. The scroll lead is still `KaraokeTiming.scrollLeadMs`.

2. **Word wobble (`RichLyricsTiming.braccato`).** The demo page overrides the package's
   `scaleX(1.025)` and `translateX(0.05em)` pop with a lift-only keyframe sequence: `translateY(0)`,
   `translateY(-0.005em)` at the peak, `translateY(-0.028em)` at the settle offset, and
   `translateY(-0.0375em)` at the end. There is no scale and no sideways slide. Web Animations
   applies the effect easing (`ease`) to the whole progress first; the keyframe easing after the
   peak is `ease-in-out`, the last leg is linear (the settle keyframe has no easing of its own),
   and the `ease-out` set on the final keyframe is ignored. `fill: forwards` holds the final lift
   while the line is being sung, so the word stays slightly raised until the line settles. The
   model stores this in `wobbleOverallCurve`, `wobblePeakCurve` and the `wobbleLift*Em` values.

3. **Letter wave.** The demo loads the package variables unchanged: `0.9 s`, crest at `0.4`,
   `ease-in-out` rise, `ease-out` fall, `0.05em` crest, `0.02em` settle, stretched on a held word,
   and a `1.11` swell on a long word.

4. **Long-word threshold.** A word is long only when its raw duration is strictly past `1500 ms`
   (`longWordThresholdIsStrict`), where `.betterLyrics` uses `>= 900 ms`.

5. **Glow.** The demo's default theme sets a `90%` glow color and the demo page makes the glow
   transparent on every word that is not long. A long word's bloom therefore runs at `90%` opacity
   and shrinks its blur radius from `0.8/3em` to nothing over the longer of `1.2 ×` the word and
   `1.2 s` (`glowShrinksRadius`, `glowOnlyOnLongWords`). All other words do not bloom at all.
   Reduce Motion turns off the word motion but keeps the swipe and this glow, as Braccato does.

6. **Line-synced lyrics.** A line the provider timed as a whole is split into its words; each word
   starts `50 ms` after the previous one, fades in over `0.33 s` `ease`, lifts with the demo's
   wobble and the `0.9 s` letter wave (all letters share one phase because a line-synced word has
   zero duration), and has no glow (`KaraokeFillModel.braccatoLineWords`,
   `BraccatoLineSyncedWordView`).

## What is not ported

- **Scroll and line-level motion stay Kaset's.** The scroll lead (`500 ms`), the row emphasis
  falloff, and the row tap/seek behavior are unchanged. Braccato's line scale (`0.95 → 1`) and its
  highlight fade-out on line exit are line-level motion; Kaset dims departing rows through
  `LyricLineEmphasis` instead.
- **Theme variables and the drift-learning clock.** Braccato lets themes override every constant
  and learns a per-song drift offset; Kaset keeps its own constants and `LyricsPlaybackClock`.
  The glow uses the sheet's text color at `90%` opacity instead of the demo's warm-white glow
  color, so it fits dark surfaces. In light appearances that text color is black, so the Now
  Playing sidebar hides the glow (`LyricsSheetPalette.hidesGlowInLightMode`); the classic panel and
  the fullscreen player keep theirs.
- **Per-cell composited sweep.** Braccato draws its sweep as sliding masks over cells; Kaset
  draws the same gradient band over the word/letters. The band stops, lead and duration match.

## Attribution and license

Braccato is MIT-licensed, Copyright (c) 2025 Better Lyrics. Kaset+ is
GPL-3.0-or-later; MIT code may be combined with a GPL work when the MIT
copyright and permission notice are kept. The full notice, with the list of
ported files, is in `THIRD-PARTY-NOTICES.md`; the README and the model's header
comment point to it. The `betterLyrics` style from ADR-0036 ports the same
project and is covered by the same notice.

## Consequences

- A reader can choose **Braccato** in Lyrics settings. Changing the style while a sheet is open
  rebuilds its line schedule and re-seeds the highlight; layouts are cached per style.
- **Word Slide** remains a `.betterLyrics`-only toggle; `.braccato` matches the demo's lift-only
  wobble and has no slide or scale pop.
- `KaraokeLayoutCache` now keys by style, because a line-synced line is laid out as its words only
  in the `.braccato` style.
