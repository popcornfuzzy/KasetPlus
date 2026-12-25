# ADR-0078: The Fullscreen Player Drags the Window Through the App's Own Titlebar Drag

- Status: Accepted
- Date: 2026-12-23

## Context

Dragging the window while the fullscreen Now Playing player is open worked briefly and then stopped
following the pointer; moving the pointer fast enough could start it again. In the normal window the
page's top band is `WindowBarBackdropView`, which moves the window itself from `mouseDragged`
(ADR-0035). The player is a view above that band (ADR-0072), so in the player its presses go to the
player's host and then to AppKit's native titlebar drag.

On macOS 27, the window server can refuse or cancel a native titlebar drag. The window follows the
pointer for a moment and then stays put, and moving fast can get the drag accepted. This is the system
bug reported against other apps with full-size content and custom title bars (Apple FB25207761). The
app moving the window from its own `mouseDragged` works every time.

## Decision

While the player is presented and the window is not in a fullscreen Space, `WindowShellController`
puts a transparent `PlayerTitlebarDragStripView` in the theme frame over the window's top 52 pt band.
It sits above `PlayerOverlayHost` and below the titlebar container, so the window buttons stay above
it and keep their clicks. It is taken out when the player closes or the window enters a fullscreen
Space.

The drag itself is `WindowTitlebarDrag`, shared with `WindowBarBackdropView`: the window origin at the
press plus the pointer's screen move, applied with `setFrameOrigin` after a 2.5 pt threshold. The
tracker watches `NSWindow.willMoveNotification` for the dragged window. When the window server accepts
the drag, the notification arrives and the tracker stops moving the window, so the two never fight.
`setFrameOrigin` does not post `willMove` (measured), so the app's own moves do not trigger this.

Double-click runs the system action (`AppleActionOnDoubleClick`) as the page band does. Right-click
shows the window menu.

## Consequences

- Dragging the player by the top band follows the pointer steadily, also when the window server
  refuses its own drag. The page band in the normal window uses the same tracker.
- The paced drag has no window-server-only features (edge tiling, Space switching, window snapping),
  as the page band already trades off.
- The band's geometry and hit target are covered by `WindowPlayerPanesTests` and the offscreen player
  probe. A real drag is a human check in the running app.
