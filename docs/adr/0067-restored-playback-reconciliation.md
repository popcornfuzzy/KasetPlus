# 0067 — Restoring a session is one decision, not seven gates

## Status

Accepted.

## Context

A launch that has a saved session does not start playing: it mounts the queue in a paused,
resume-ready state and points the WebView at the saved position. From then until the listener
actually resumes, every report from the page goes through `reconcileRestoredPlaybackState`
instead of the ordinary `applyObservedPlaybackState`, because a restored session has to wait
for two things the ordinary path never waits for — the seek landing, and the page being ready
to play.

That logic grew as seven sequential gates spread over four functions
(`reconcilePendingRestoredSeek`, `finishRestoredAutoResumeLoad`, `finishRestoredPausedLoad`,
`reconcileRestoredPlaybackWithoutPendingSeek`), each of which could return early, each of which
wrote `state`, `progress` and the WebView in its own order. Reading one outcome meant holding
four functions in your head, and no test named an outcome: the suites asserted the loading strip
around the edges.

## Inputs

The decision reads exactly these, and nothing else:

| Input | Where it comes from | Values that matter |
|---|---|---|
| `pendingSeek` | `pendingRestoredSeek`, set by `applyRestoredPlaybackSession` | absent / a target |
| `autoResume` | `shouldAutoResumeAfterRestoredLoad` | resume after the seek / stay paused |
| `isPlaying` | the page's own report | page is producing audio |
| `resolvedDuration` | observed duration, else the stored one | `> 0` / `== 0` (cannot seek) |
| `target` | `pendingSeek`, clamped to the duration | `> 0` / `== 0` |
| `observedProgress` | the page's own report | within 1.5 s of `target` or not |
| `previousProgress` | `progress` before the report | used when the page reports `0` |

## Outcomes

`state`, `progress` and the WebView, for every combination. "kept" means the restored-session
flags stay set, so the next report is reconciled again; "cleared" means `clearRestoredPlaybackSessionState`
runs and the ordinary path takes over.

| # | pending seek | autoResume | playing | duration | target | at target | state | progress | WebView | flags |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | no | yes | yes | any | — | — | `playing` | observed, else previous | — | cleared |
| 2 | no | yes | no | > 0 | — | — | `loading` | observed, else previous | `play()` | cleared |
| 3 | no | yes | no | 0 | — | — | `loading` | observed, else previous | — | kept |
| 4 | no | no | no | > 0 | — | — | `paused` | observed, else previous | — | cleared |
| 5 | no | no | no | 0 | — | — | `paused` | observed, else previous | — | kept |
| 6 | no | no | yes | any | — | — | `paused` | observed, else previous | — | kept |
| 7 | yes | yes | any | 0 | > 0 | — | `loading` | target | — | kept |
| 8 | yes | no | any | 0 | > 0 | — | `paused` | target | — | kept |
| 9 | yes | yes | yes | > 0 | > 0 | no | `loading` | target | `seek`, `pause` | kept |
| 10 | yes | yes | no | > 0 | > 0 | no | `loading` | target | `seek` | kept |
| 11 | yes | yes | yes | > 0 | > 0 | yes | `playing` | observed | — | cleared |
| 12 | yes | yes | no | > 0 | > 0 | yes | `loading` | observed | `play()` | cleared |
| 13 | yes | no | yes | > 0 | > 0 | — | `paused` | target | `seek` if not at target, `pause` | kept |
| 14 | yes | no | no | > 0 | > 0 | no | `paused` | target | `seek` | kept |
| 15 | yes | no | no | > 0 | > 0 | yes | `paused` | observed | — | cleared |
| 16 | yes | yes | no | > 0 | 0 | yes | `loading` | observed | `play()` | cleared |
| 17 | yes | no | no | > 0 | 0 | yes | `paused` | observed | — | cleared |
| 18 | yes | yes | yes | > 0 | 0 | no | `playing` | target (0) | `seek(0)` | cleared |
| 19 | yes | no | yes | > 0 | 0 | no | `paused` | target (0) | `seek(0)`, `pause` | kept |

Rows 11 and 12 issue no seek even when the target is far away? No — a seek is issued whenever the
page is not at the target and a duration exists, which is why 9, 10, 13, 14, 18 and 19 carry one.
Rows 11, 12, 15, 16 and 17 are the arrivals: the page is already where the session left it.

## Findings

**Two of the gates are the same idea, spelled twice.** `resolvedDuration > 0 || target == 0` (rows
7–8) and `isAtRestoredPosition || target == 0` (rows 9–19) both mean "a zero target has nothing to
seek to and nothing to wait for". They are kept as one condition in the collapsed decision, but the
table keeps their two rows separate: with no duration the session waits (7, 8), and with a duration
but a zero target it goes straight through (16–19). Merging them into a single early return would
change row 18, where a zero target with a duration still seeks.

**Row 18 is a quirk, not a bug, and is left exactly as it was.** The page reports a position far
from zero, the session seeks to zero, and the progress is then set to the target (0) rather than to
what the page reported. It only happens when the saved position was zero and the page came back
somewhere else, which is the state the seek is correcting; the next report reconciles normally.

**Rows 9 and 13 pause the page before the seek has landed** and leave the flags set. That is what
makes the restore a wait rather than a guess: the session stays in charge until a report arrives at
the target, so it can pause a page that started on its own.

## Decision

The gates become one evaluated decision: `PlayerService.restoredPlaybackDecision(_:)` is a pure
function from those inputs to an ordered list of steps — `setProgress`, `setState`, `seek`, `play`,
`pause`, `clearRestoredSession` — and `applyRestoredPlaybackDecision` performs them in order. The
order is the order the four functions wrote them, so the observable sequence is unchanged; what
changed is that it can be read in one place and asserted by name.

Every row above has a test in `RestoredPlaybackDecisionTests`, named for its outcome, so an edit
that changes a row fails that row's test rather than passing quietly.

## Consequences

- The reconciler is data: a case can be driven in a unit test with no WebView, no window and no page.
- `reconcilePendingRestoredSeek`, `finishRestoredAutoResumeLoad`, `finishRestoredPausedLoad` and
  `reconcileRestoredPlaybackWithoutPendingSeek` no longer exist; nothing else called them.
- Adding an outcome means adding a row to this table and a test named after it.
