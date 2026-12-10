# ADR-0069: The Observation Read-List Crash (`_AccessList.addAccess`)

**Status:** Accepted
**Date:** 2026-12-09

## The bug

Five crash reports from the owner's Mac (Kaset 0.9.3 (29), macOS 27.2.1 (26B131)) die in the same
place: `swift_isUniquelyReferenced_nonNull_native` inside
`ObservationTracking._AccessList.addAccess`, called from `ObservationRegistrar.access`. That function
only runs when Swift's observation runtime records that a property was read. The record goes into a
*read list* — a list that belongs to the observation-tracking scope the thread is inside.

The fault addresses are `0x48`, `0x0`, and one pointer-authentication failure. `0x48` is 72 bytes
into nothing: the object that holds the list has already been freed. The property being read is not
dereferenced before `addAccess`, so the object that owns it is intact — **the list is the dangling
thing, not the object**.

| Report | Fault | Where the read was made |
| --- | --- | --- |
| Dec 4 22:57 | `KERN_INVALID_ADDRESS` (PAC failure) | AppKit display cycle → SwiftUI/AppKit internals |
| Dec 4 23:03 | `0x0` | WebKit `didFinish` → `PlayerService.finishWebViewPageLoad()` → `state` |
| Dec 7 23:04:01 | `0x48` | AppKit display cycle → SwiftUI/AppKit internals |
| Dec 7 23:04:08 | `0x0` | WebKit `didFinish` → `PlayerService.finishWebViewPageLoad()` → `state` |
| Dec 9 10:08 | `0x48` | Accessibility hit test from another process (`CopyElementAtPosition`) → SwiftUI `ScrollEnvironmentStorage.properties` |

The Dec 9 report names the path, not the caller: the `.ips` does not record which process asked for
the accessibility element. The two Dec 7 reports are four seconds apart — the app crashed, relaunched,
and crashed again three seconds later in the same `didFinish` path.

## No Kaset object was released

Every `@Observable` type Kaset puts into the SwiftUI environment is created **once** and lives as long
as the app: `KasetApp.init` builds `PlayerService`, `AuthService`, `CommentsService` and the rest, and
holds them in `let`s; `MainWindow`/`KasetRootView` receive the same instances through
`KasetServices`. `SingletonPlayerWebView`, `NowPlayingManager` and `SongLikeStatusManager` are
`static let` singletons. There is no `unowned`, no view model recreated into a live environment, and
no `@State` that outlives its owner on these paths.

The crash frames confirm it: `ObservationRegistrar.access(_:keyPath:)` records the access **before** it
touches the property's storage, and it is that first step that faults.

## What Kaset contributed, and what changed

WebKit delivers `didStartProvisionalNavigation`, `didFailProvisionalNavigation`, `didFinish` and
`webViewWebContentProcessDidTerminate` from its own run-loop source — not from a task. An
`@Observable` read made inline there goes through whichever read list the thread was last left with.
If that list belonged to a scope that has already returned, the next access writes into freed memory
(see `docs/common-bug-patterns.md` for the same fault reached through `Task {}`).

Two of the five reports fault inside exactly that path. `didFinish` did the most work inline: it
finished the page-load strip, reset the page-playback bridge, refreshed the Now Playing metadata, read
volume, rate and the deferred pause, and re-applied a pending variant seek. It also started a `Task {}`
from inside the callout.

Now each delegate snapshots only what WebKit states (`url`, the current video id), then hands the
update to `Task.detached { @MainActor in … }`. A detached task inherits neither the actor nor any
task-local value, so no read in it can be recorded through a stale list. The four methods are only
wrappers; the work lives in `finishPageLoad()` and `recoverAfterContentProcessTermination(videoId:)`.
`PlayerBarLoadingTests` guards the shape at the source, because no test that runs without launching
the app can produce the crash.

## What is still unexplained

The Dec 9 report has no Kaset frame between `CopyElementAtPosition` and the crash: the read was made by
SwiftUI's own graph update while it built accessibility nodes, and reached
`EnvironmentValues.isScrollViewTransformClippingEnabled` through a scroll view in our tree. If the
freed list was created and dropped outside our callouts, that part is Apple's runtime, and this
change does not remove it — it removes our contribution to the same failure mode.

## When this can be removed

Keep the hand-off: it is the rule for every WebKit callout in this repo, not a temporary patch. Revisit
only if macOS no longer keeps a read list on the thread across a WebKit callback, which can be checked
by putting an inline `@Observable` read back into a delegate and running the AX-hit-test stress case
for a long session. If the accessibility crashes continue after this change, the next step is a report
to Apple with the Dec 9 `.ips`, and an experiment that hides the window's scroll views from the
accessibility tree to see whether the read moves elsewhere.

## How it was checked

- `Scripts/test.sh`: 2485 tests passed (58 s).
- The new source guard in `PlayerBarLoadingTests` fails on the source before this change (three
  issues) and passes after it.
- Reproduction: the app's own window, hit-tested from a second process with
  `AXUIElementCopyElementAtPosition` — the path the Dec 9 report names, 405 points per pass, every
  point answering with an element — while ⌘1…⌘9 switched the sidebar page. Four attempts (one on a
  warm app, three on a fresh launch, 20–25 passes each): 95 passes, about 38 000 hit tests, and the
  app stayed up every time. It did not reproduce.
- What the stress run could not do: start playback (it would have made sound on the owner's machine
  without being asked), and drive Magnet itself (not scriptable). The offscreen harness has no
  accessibility tree, which is why the first attempt could not reproduce it there.
