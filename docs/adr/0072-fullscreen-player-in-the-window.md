# ADR-0072: The Fullscreen Player Is a View in the Window, Under Its Titlebar

- Status: Accepted
- Date: 2026-12-12

## Context

The fullscreen now-playing player had been made to work by moving it into a window of its own, and by
hiding parts of the app window behind it: the toolbar, the page, and the page's own views. The reader's
report of that build was specific:

- the toolbar row with the search and sort buttons jumped 52 pt up when the player opened, and the page
  content moved under it;
- the three window buttons (red, yellow, green) disappeared in the player;
- the app showed through the player, which looked transparent;
- the window's background — light in light mode, dark in dark mode — was what showed behind the player
  instead of the song's art;
- a second thing rose from the bottom of the window under the blur.

Measured in the app's own window, hiding the toolbar moves the three window buttons 10 pt up and left
(x=19 y=767 with the bar, x=9 y=777 without). Fading the toolbar's items made the page's own feed answer:
`ShelfFeedCollectionView` y −1754 → −1702 at 120 ms, while the titlebar row and the split view did not
move. `withAnimation` around the presentation flag makes the window animate its own layout, and a toolbar
the app does not own is the one case where hiding is still needed.

## Decision

**The player is one view in the app window's theme frame**, added below the titlebar and above the
content and the bar's surface (`PlayerOverlayHost`, installed by `WindowShellController`). It is installed
once and never replaced, because replacing a hosting view's root from a layout pass crashes the app
inside observation tracking. It takes no clicks while it is down.

That one placement answers all five reports, because the window is not changed at all:

- the titlebar keeps its size and its three window buttons, and the toolbar's **view** is hidden while
  the player is up, so the row draws nothing over it. The toolbar itself is not hidden: hiding it changes
  the titlebar's height and moves the buttons (see below);
- the page is never hidden, disabled, taken out of the accessibility tree or faded, so nothing in it can
  answer the presentation;
- the player is above the page and the bar's surface, so the app cannot show through it;
- its backdrop is one static, opaque, full-window copy of the track's art, blurred and darkened for text,
  drawn in place, and it fades in with the cover. There is no plate under the blur and nothing rises
  from the bottom.

Verified in the offscreen harness (`Kaset --probe player <dir>`), with the player opened and closed by a
plain write of the flag, as the app writes it:

| what | before | player up | closed |
|---|---|---|---|
| toolbar row | x=0 y=768 w=1280 h=52 | same | same |
| split view | x=0 y=0 w=1280 h=820 | same | same |
| page scroll origin | 0 | 0 | 0 |
| three window buttons | x=19/42/65 y=787 | same | same |
| toolbar visible, items | true, 6 | true, 6 | true, 6 |
| toolbar's view hidden | false | true | false |
| child windows | 0 | 0 | 0 |
| band pixel, 26 pt from the top | 0.12 | 0.37 | 0.12 |
| page pixel | 0.30 | 0.40 | 0.30 |
| player over the page, max channel difference | — | 0 | — |

The band's pixel is the decisive one: with the player up it is the player's own art, not the window's
surface. AppKit does not paint a surface behind the toolbar in a windowed window — the app supplies it
(`WindowBarBackdropView`), and the player is above that surface. The renders are in
`player-0-before.png` … `player-7-page-hidden.png`.

## The three reports from the running app, and what each one measured

**"The blurred background is half transparent."** A plain `.blur` fades out at the edge of what it blurs,
and the backdrop was blurred after it was clipped to the window, so a band of the player — wide, because
the radius is 68 pt — was a mix of the art and the page. The art is now blurred at 1.5× the window with
`opaque: true` and then cropped to it, so the soft edge falls outside the window. Measured by drawing the
window twice, once with the page at `alphaValue = 0`: the largest channel difference over the whole window
is **0**, and the share of differing pixels is **0**. Two renders with nothing changed also differ by 0,
so the comparison has no noise of its own. (The layer render does not apply the blur's Core Image filter,
so the render shows the art sharp; the opacity number is the evidence, not the picture.)

**"The navbar is still showing."** Three ways to take the bar off the player were measured against the
player's own frames:

| method | toolbar row | three buttons | split view | page scroll |
|---|---|---|---|---|
| hide the toolbar's items | same | **moved** | same | same |
| hide the toolbar's view | same | same | same | same |
| hide the toolbar | **1280×52 → 0** | **moved** | same | same |

Hiding the toolbar's view is the only one that moves nothing, so that is what the shell does while the
player is presented, and it restores it on close. The three window buttons stay, as asked.

**"The background has no animation."** The backdrop has its own progress, 0 → 1 over 0.24 s with
`easeOut` when the player opens, and back to 0 with the close; it is a fade in place, with no offset and
no scale. The band pixel at 40 ms is 0.16, at 90 ms 0.37, and 0.37 at rest: the fade is running and it
ends where the player rests.

**The opening move is kept, and only the opening move.** The player bar reports its 36 pt thumbnail's
frame in window coordinates (`FullscreenCoverOrigin`), the card reports its resting frame from a marker
beside it, and `FullscreenCoverEntrance` turns the pair into a scale and an offset. The real card flies —
nothing is swapped in at the end — and the close is the same move backwards. The move belongs to the
player's own state, and the presentation flag is written without an animation.

**One artwork, not two.** The flying card is a second view of the same artwork, and the bar's 36 pt
thumbnail stayed visible underneath it — through the fade of the backdrop for the whole opening move,
and in the bar while the cover flew back. The reader saw two copies overlap at the start and merge into
one. The bar now hides its thumbnail while the cover stands in for it (`FullscreenCoverMotion`), from
the frame the cover appears until the frame the overlay leaves after landing; the two swap in the same
frame. The cover also starts with the bar thumbnail's 4 pt corner radius and no shadow (both come in
with the progress), so the handoff has no visible seam.

**Escape has one route.** The player's key monitor answers it; the declarative `onExitCommand` is not
used. An exit command arriving from the window's own bookkeeping closed the player about a second after
it opened, with no keystroke and no line from the monitor.

## Real fullscreen: the bar is hidden for the player only

In a native macOS fullscreen Space AppKit hosts the titlebar (the bar with the toolbar and the traffic lights)
in a detached fullscreen titlebar window of its own, above the app's window, and keeps it visible by default.
In the fullscreen player the toolbar's **view** is hidden, so that bar is empty with no buttons — the dark bar
the reader reported above the player. Reordering the player above the theme frame's titlebar container did
nothing, because the bar is not in the app's window at all.

`WindowShellController` now hides that detached titlebar window (`alphaValue = 0`, clicks ignored) while a
player is presented and the window is in fullscreen. The window is found through the close button's own
window (`window.standardWindowButton(.closeButton)?.window`), which is the detached window in fullscreen. The
shell owns the reveal: a local `mouseMoved` monitor reveals the bar when the pointer reaches the top 4 pt of
the screen and hides it again when the pointer drops below the revealed bar (90 pt). AppKit itself sets the
titlebar's alpha back to 1 on a top-edge hover, so the shell observes the window's `alphaValue` (KVO) and
re-asserts its own revealed/hidden decision. The window is restored when the player closes, the window leaves
the Space, or the view disappears. `.autoHideToolbar` in `willUseFullScreenPresentationOptions` was tried
first but hides the toolbar for the whole fullscreen session, not only while the player is open; changing
`NSApp.presentationOptions` while already fullscreen did not take effect.

## What was removed

- The player's own window over the app, its clear titlebar and its red-button handling.
- Hiding the window's toolbar, and hiding or fading the toolbar's items and their glass capsules.
- Hiding, fading, disabling or accessibility-hiding the page.
- The panel that rose from the bottom of the window.
- An opaque plate under the blurred backdrop.

## Consequences

- Nothing in the window moves when the player opens or closes, so the toolbar, the page and the window
  buttons are the same before and after. `WindowPlayerPanesTests` pins that in a real window, behind
  `KASET_WINDOW_TESTS`.
- The player's own controls must stay clear of the titlebar row: the titlebar is above it and takes the
  clicks in its 52 pt band, so the close button sits below that band.
- The motion itself was not observed offscreen: the harness renders the start frame (the card on the bar's
  thumbnail), the resting frame and the closed frame, and the arithmetic between them is covered by
  `FullscreenCoverEntranceTests`. Watching the cover travel is a human check in the running app.
