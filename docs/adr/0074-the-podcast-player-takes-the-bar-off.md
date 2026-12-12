# ADR-0074: The Podcast Player Takes the Bar Off by the Music Player's Rule

- Status: Accepted
- Date: 2026-12-12

## Context

The music fullscreen player was rebuilt as a view in the window's theme frame, below the titlebar, and the
shell hides the toolbar's view while it is up ([ADR-0072](0072-fullscreen-player-in-the-window.md)). The
podcast player was not part of that work, and a reader reported two things about it:

- the navbar — the toolbar row with the search and sort buttons — still showed over the podcast player;
- the close button and the transcript on/off button answered only a press on the glyph, not on the glass
  capsule around it.

The two views are not in the same tree, and that is the whole of the first difference. The podcast player is
drawn in `MainWindow`'s page tree, because it declares where the episode video belongs and `MainWindow`
places the one shared WebView on that slot
([ADR-0017](0017-podcast-fullscreen-transcript.md)). A SwiftUI preference does not cross hosting views, so
moving the view into the player's host in the theme frame would move the video's slot with it and break the
placement.

The button bug is about hit testing, not about the glass: a `.plain` button answers a press on its label's
*content*, and the label was a 14 pt glyph inside a 30 pt frame, so the 16 pt of glass around the glyph took
no press.

## Decision

The podcast player keeps its place in the page tree, and the window brings it what it needs: the bar goes off
it by the music player's rule.

- `WindowShell` gains `podcastPlayerPresented`, and the controller covers the bar when *either* fullscreen
  player is up (`isBarCovered`). The **toolbar's view** is hidden, never the toolbar: hiding the toolbar
  changes the titlebar's height and moves the three window buttons (measured in ADR-0072).
- The bar's own surface gets a `covered` input (`WindowBarBackdropPolicy.isCovered`). The music player is a
  view above that surface and covers it; the podcast player is below it and would show it across its top
  band, so the surface goes with the row it belongs to.
- The podcast backdrop takes the music player's recipe: the episode artwork is blurred at 1.5× the window
  with an opaque blur and then cropped to it, so the soft edge of the blur falls outside the window. The dark
  plates stay: they are what the white transcript text and the glass controls are drawn against.
- Every control with a drawn shape takes the press on the whole shape, through `contentShape`: the close
  button and the transcript toggle (circle), the episode menu (circle), the video toggle, the speed control
  and the sleep timer (capsule). The podcast view's own controls, its episode bar and its transcript are
  otherwise untouched.
- Escape has one route, as it does in the music player: the key monitor, with `FullscreenKeyRouting` deciding
  whose key the press is. The declarative `onExitCommand` is gone.

## Consequences

- The podcast player looks like the music player where the window is concerned: no bar over it, the three
  window buttons still there, and nothing in the window moved.
- The episode video keeps its slot, because the view stays where the placement can see it.
- Measured offscreen in the app's own window (`Kaset --probe podcast <dir>`): before the change the toolbar's
  view was still drawn (`toolbarViewHidden: false`); after it is hidden, the bar's surface is down, the
  toolbar row (1280×52 at y=768), the three window buttons, the split view and the page's scroll position are
  unchanged, there are no child windows, and the bar is back when the player closes.
- The offscreen layer render does not draw this view's text — that is older than this change, and the renders
  before and after it are byte-identical — so the picture proves where the bar went, not the typography.
- A press on the glass beside a glyph cannot be measured offscreen; it is a human check in the running app.
