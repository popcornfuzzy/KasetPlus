# ADR-0060: The Radios Page

## Status

Accepted

## Context

The sidebar's **Charts** page showed YouTube Music's country and genre charts. The app's discovery
surface is now the account's own mixes and its artists' stations, and the charts page had no reader
action behind a chart card that the playlist and album pages did not already offer.

YouTube Music has no dedicated radios browse page. Two of its own surfaces do carry the content:

- `FEmusic_mixed_for_you` is the grid behind the Home feed's "Mixed for you" shelf's **More** button.
  One request returns every mix the account has (My Supermix, My Mix 1–7, the mood mixes, recaps).
  It is sign-in gated: the same request without credentials answers HTTP 401.
- `FEmusic_library_corpus_track_artists` lists the account's followed artists, and each row's
  "Start mix" menu entry names that artist's `RDEM…` station.

## Decision

Replace the Charts page with a **Radios** page.

- `RadiosViewModel` is Home's model: account-scoped loading through `activate(accountID:)`, a load
  generation that discards a response requested before an account switch or refresh, and a feed that
  stays on screen during a refresh.
- `RadiosView` renders through `HomeFeedCollectionView`, the same AppKit shelf feed Home uses, so the
  cards, their context menus, navigation and edge fade are Home's, not a second implementation.
- `YTMusicClient.getRadios()` composes the two sources into one `HomeResponse`: a "Mixed for you"
  section and an "Artist radios" section. Cards are `Playlist` values, as Home's playlist cards are;
  their page is the station.
- The artist radios request is best-effort: an empty or unreadable library leaves the mixes page
  intact rather than showing an error.
- Charts leave the app with their page: the `FEmusic_charts` paginated content type, the Charts
  navigation item, the charts launch page option and the command bar's charts routing are removed.
  Popularity requests ("top hits", "trending") now fall back to search, which ranks them.

## Consequences

- Both sections are account-owned. The page reloads on an account switch rather than showing the
  other channel's mixes.
- There is no continuation: the mixes grid is complete in one response, and the library's first
  artist page is enough for a shelf. The page loads in two requests instead of Home's one plus
  background continuations.
- A saved launch page of `charts` no longer resolves and falls back to Home.
- `ExploreViewModel` no longer hides its Charts shelf, since the app no longer has a Charts page.
