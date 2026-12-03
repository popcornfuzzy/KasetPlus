# ADR-0059: A Lyrics Match Must Be the Same Recording

## Status

Accepted

## Context

`LRCLibProvider` searched LRCLib with the track's title and artist and then
ranked whatever came back. Ranking was the only filter: `selectBestMatch`
always returned a candidate, and a title that merely *contained* the queried
one scored a bonus.

LRCLib's `/api/search` is a full-text search, not a lookup. A track it does not
have still answers — with the artist's other submissions whose titles share the
query's words. A 2:38 track "Home" by CODE KUNST (LRCLib has no submission for
it; `/api/get` answers `TrackNotFound`) returned five submissions of the
artist's 4:06 "HoMe boy (feat. LeeHi)", and one of them scored 3762: exact
artist (2000 + 800 + 300), the title match `"home boy (feat. leehi)".contains("home")`
(+600), a synced submission (+50), and the length — 88 s apart — still added 12.
That sheet was shown for the wrong song and cached under its video id.

## Decision

A candidate must agree with the track before it is ranked
(`LRCLibProvider.isSameRecording`):

- **Title.** It has to be the song's name, compared through
  `LyricsArtistNormalizer.normalizeTitleForMatching`, which removes only the
  credits and release tags that cannot be part of a name — a `(…)`/`[…]` group
  or a `- …` suffix that opens with `feat.`, `remaster`, `live`, `version`,
  `from`, `official`, … — and keeps anything else (`Song (Pt. 2)`). "Home" is
  therefore not "Home boy"; "Song (feat. X)" still is "Song".
- **Length.** When both the track's and the submission's durations are known they
  must agree within 10 s. A submission from another recording of the same song
  (a live take, an extended mix) is another recording.

`selectBestMatch` returns an optional and the provider answers `.unavailable`
when nothing survives, so the song gets no lyrics from this provider instead of
the nearest text. A query variant that only answers with other songs no longer
stops the search: the next spelling is tried.

The artist stays a ranking signal rather than a gate, because LRCLib
submissions spell non-Latin artists in their own script ("CODE KUNST" and
"코드 쿤스트" are one artist) and rejecting those would lose correct sheets.

`LyricsCacheStore.schemaVersion` is bumped to 5 so results chosen by the old
ranking are re-fetched instead of staying on screen.

## Consequences

- A track LRCLib does not have now reports no lyrics rather than another song's
  — the other providers' results, and their "no lyrics" state, are unaffected.
- A matching submission whose title differs beyond these decorations is no longer
  found by LRCLib. Since the search itself runs on that title, such a submission
  was rarely returned anyway.
- The 10 s tolerance accepts intro/outro and tag differences between a music
  video and the release, and rejects a different recording.
- The whole lyrics cache is discarded once, on the first launch after the
  version bump.
