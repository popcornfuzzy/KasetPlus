# ADR-0085: Sidebar Update Card

## Status

Accepted

## Context

Sparkle checks for updates daily and downloads them in the background. Until now the only offer to
restart and install was Sparkle's own window, shown at the next daily check, or the app quitting
on its own. Readers who keep Kaset open for days did not see that an update was ready. Arc and Zen
show a small update banner in the sidebar instead.

## Decision

The navigation sidebar shows a small Liquid Glass card above the profile row when Sparkle has an
update.

- `UpdaterService` turns Sparkle's delegate callbacks into an observable `availableUpdate`
  (`available` when an update is found, `downloading` when the background download starts,
  `preparing` after it downloads, `ready` after it is extracted).
- The card shows the version in every state. It shows "Downloading update" and "Preparing update"
  with an indeterminate progress indicator inside a disabled pill in the button's shape while work
  runs, and "Update ready" with a **Restart** pill once it is staged. Sparkle exposes no byte
  progress for automatic background downloads, so the progress indicator is indeterminate. **Update**
  asks Sparkle to check when the update is not staged yet. A failed or canceled download returns the
  card to "Update available".
- The card uses the design tokens: outer radius `Radius.panel` (20) with `Spacing.s` (8) padding,
  and the pill button uses `Radius.concentric(outer:padding:)` (12) so its corners sit parallel to
  the card's. The card uses Liquid Glass (`.glassEffect(.regular, …)`) with no extra fill, so the
  sidebar stays visible behind it and the text uses the adaptive primary and secondary colors. A
  backdrop gradient behind the card is the sidebar surface color, matching the profile area, from
  the bottom to the card's middle, and fades to clear above it, separating the card from the content.
  The card floats over the list with bottom scroll margin so the last rows scroll clear of it.
- Closing the card hides it until the next launch, as Arc does. The staged update still installs
  when Kaset quits.
- `UpdaterService` keeps Sparkle's `immediateInstallationBlock` from
  `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)` so **Restart** installs and
  relaunches directly. Returning `true` there pauses Sparkle's own scheduler while the staged update
  waits, which is why the card replaces Sparkle's delayed offer.
- `KASET_UPDATE_BANNER_PREVIEW=available|downloading|preparing|ready` forces the card on with a
  fake version so the UI can be checked without a release.

## Consequences

- A reader who keeps Kaset open sees that an update is ready and can restart with one click.
- The card lives in the sidebar, so its dismissal is per launch, not persisted.
- Sparkle's own ready-to-install window is no longer shown for background downloads; the card is
  the offer.
- The install-on-quit path (`Scripts/test-update-flow.sh`) is unchanged.
