# ADR-0073: A Hidden Window Is Still the Player's Window

- Status: Accepted
- Date: 2026-12-12

## Context

The app does not close its window: `AppDelegate.windowShouldClose` orders it out and answers `false`, so
playback keeps going in a window nobody can see, and the dock icon brings it back
([docs/architecture.md](../../docs/architecture.md#background-audio-flow)).

The fullscreen player is a view in that window's theme frame, and the shell's `viewDidDisappear` took it
out — the player's window was going away, so the player went with it. Both halves were true in isolation
and wrong together. With the player up, a close ran this loop:

1. `windowShouldClose` orders the window out.
2. `viewDidDisappear` removes the player's host from the theme frame, so the player's view disappears and
   `endPresentation` runs. The presentation flag is still `true`.
3. The hidden window's next layout pass puts the host back. The player's view appears again, and its
   `onAppear` starts the presentation.
4. `startPresentation` claims the window — `makeKeyAndOrderFront` — because claiming is how the player
   takes a window it does not key.

The window the reader had just closed ordered itself back in. The app's own log shows the three steps on
one close: `windowShouldClose: prevented close` at 21:44:05.508, `Fullscreen player host installed` at
.512, `Fullscreen now playing took the window: appActive=true windowKey=false` at .710.

The report was "I cannot close the app window while the fullscreen player is open".

## Decision

The shell keeps the player's host in the theme frame when the window disappears. `viewDidDisappear` still
removes the bar's surface, which is re-installed on appear; it no longer touches the player.

The player's presentation is owned by `PlayerService.showFullscreenNowPlaying`, not by the window's
visibility. A hidden window is not a player that has been left: it is the same presentation, off screen.
So nothing is torn down and nothing is started again, and step 3 has nothing to re-install.

## Consequences

- The window closes and stays closed, with the player up or down. In UI-test mode, where the delegate
  returns `true` and the window really closes, the host stays with the window it belongs to.
- The player is exactly as the reader left it when the dock icon brings the window back, and Escape then
  leaves it as usual.
- Cost: while the window is hidden with the player up, the player keeps its own work — the lyrics poll
  runs, as it does for a window that is merely covered.
- Measured offscreen in the app's own window (`Kaset --probe close <dir>`, twelve checks): after the close
  the window is not visible, the player's host is still in the theme frame, the player is still presented,
  and there are no child windows; after reopening, the window is visible and the player unchanged; Escape
  then closes the player and the bar returns; closing again with the player down behaves the same.
  `WindowPlayerPanesTests` pins the host staying in a real window, behind `KASET_WINDOW_TESTS`.
