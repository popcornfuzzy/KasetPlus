# ADR-0058: The Now Playing Overview Scrolls Over Its Cover

## Status

Accepted

## Context

The overview drew the cover as a fixed header with the title, the lyric card and Up Next in a
`ScrollView` underneath it. That viewport ended at the cover's bottom edge, so the rows were clipped
there: over-scrolling cut the top of the content, and every section added below Up Next would have
lost the top of itself the moment the overview outgrew the column. The reader asked for two things:
the rows should be able to travel above the cover, and the cover should stay put behind them while
the surface they ride on travels with them — so that the artwork is what is being covered, blurred.

## Decision

- **The media is the column's backdrop.** `overview` is a `ZStack` of the fixed media
  (`mediaSection`) and one full-column `ScrollView`; the media is not in the scroll document. The
  document begins with a spacer exactly `mediaHeight` tall, so at rest the rows start under the cover —
  where they have always started — and anything added below them scrolls up over it. The height is
  `mediaHeight` rather than the cover's, so a video and the cover cannot disagree about where the
  media ends.
- **The rows ride on a copy of the wash.** `rowsBackdrop` draws `NowPlayingSidebarBackground` under
  the rows, pinned to the **column** (measured in the column's coordinate space), so it is the same
  pixels as the wash behind the media: invisible at rest, and what the cover becomes where the rows
  have passed. It is a copy of the wash rather than a material because the wash already *is* the
  album's own colour, and a `ScrollView` this size cannot be a background of the media it covers.
- **The cover's fade is carried on, not cut.** The cover's own bottom mask ends where the rows begin,
  so the backdrop feathers in over `NowPlayingSidebarLayout.rowsBackdropFeather` (64pt) *above* the
  first row. That band lies above the rows' glyphs, which stand on the wash at full strength. The mask
  is applied before the backdrop's offset: applied after it, the gradient is measured from the rows'
  top and travels with them — measured after a 120pt scroll, a hard-cut boundary at the rows' top
  instead of the ramp from 116–180pt.
- **The media's controls move in front of the scroll view.** A `ScrollView` takes every click in its
  bounds, including the transparent band the cover shows through (measured: a card behind one never
  heard the press). So the cover's invisible canvas switch and the glass video toggle are drawn by
  `NowPlayingSidebarMediaControls`, above the scroll view and only over the part of the media the rows
  have not reached; the overlay's height is trimmed as the rows travel, so it can never take a click
  meant for them. The video toggle is hidden once the rows reach the media's bottom edge, where it
  would belong to their surface.
- **The scroll's offset is published, not hoisted.** `NowPlayingSidebarScrollState` is an
  `@Observable` box filled from `onScrollGeometryChange`. Only the controls read it, so scrolling
  re-renders the controls — not the artwork, the cards and the column with them.
- **The scroll view ignores the toolbar band** (`.ignoresSafeArea(.container, edges: .top)`), as the
  cover itself is pulled up over it, so the rows reach the window's top edge. Measured: a plain
  `ScrollView` starts its content 52pt down in a window whose toolbar band is 52, and at 0 with the
  safe area ignored.

## Consequences

**Easier**

- Content can be added to the overview indefinitely; the rows travel over the fixed cover instead of
  being squeezed into a viewport under it.
- The cover turns into its own blur as it is covered, because the surface the rows ride is the wash
  the column was already made of — no second visual language, and no seam at rest.
- The controls' geometry is derived from the scroll view, so they cannot disagree with it.

**Harder / accepted trade-offs**

- The blur is pinned to the column rather than sliding with the rows: the artwork reads as blurring in
  place. A surface that travelled with the rows would move its own pattern over the artwork, which
  cannot be aligned with the wash behind it.
- The canvas switch lives outside `NowPlayingSidebarArtwork` and outlives a failed canvas: a click can
  flip visibility for a canvas that never loaded, which does nothing visible until the next track.
- Scrolling re-evaluates the controls and the backdrop's own geometry each frame — both small views;
  the rest of the column is not re-evaluated.
- The overlay is a second place a media control must be stated: anything interactive the media gains
  has to be drawn there, not inside `mediaSection`, or the scroll view will swallow it.
