# ADR-0077: The Playlist Header Cover Reads from the Cache

## Status

Accepted

## Context

Opening a playlist showed its 180pt header cover as a grey placeholder and then faded it in, even when
the cover had been loaded before. Two causes stacked:

- `PlaylistDetailView` put `.fadeIn(duration: 0.3)` on the header `CachedAsyncImage`. The fade started
  from opacity 0 every open, so a cover seeded from memory was invisible for 300ms anyway.
- `ImageCache`'s memory cache rejected any decode smaller than the requested target. Playlist covers
  are often served at 120px or 226px, and the header asked for the default 320pt target, so the decode
  could never satisfy it: every open read and decoded the cover from disk again. In addition, the
  accent background asked for the same URL at a 64pt target and shared one in-flight task keyed only
  by URL, so when its small decode finished first the header received a 128px image and stayed soft.

## Decision

- `ImageCache` remembers the largest pixel dimension the source bytes for a URL hold (from ImageIO
  properties at decode time). A memory decode at that size is served for any target, because a larger
  target cannot produce sharper pixels. The disk copy is only re-read when the decode is genuinely
  smaller than the source.
- A request that waits on an in-flight fetch checks the returned image against its own target. If the
  shared task decoded for a smaller slot, the request re-decodes its target from the bytes that task
  stored, and fetches again only when no disk copy exists.
- `CachedAsyncImage`'s first-frame cache lookup accepts a full-resolution decode through
  `ImageCache.cachedImage(for:targetSize:)`; `ArtworkDisplayRule.canSeedDisplayedImage` remains the
  resolution rule for stored decodes.
- The playlist header passes the display size (`180×180`) as its target and no longer applies
  `.fadeIn`; `CachedAsyncImage` still crossfades artwork that had to load.
- `ColorExtractor` keeps extracted palettes in an `NSCache` keyed by cover URL. `AccentBackground`
  seeds its state from that cache in `init`, and `loadPalette` reuses the stored palette instead of
  sampling the image again.

## Consequences

### Easier

- A playlist open paints the stored cover and its backdrop colour on the first frame, without a
  fade, a disk decode or a second palette extraction, and the cover stays sharp when the accent
  background fetched its sample first.

### Harder

- `ImageCache` keeps one extra `NSCache` entry per decoded URL for its source size; it is bounded and
  cleared with the memory cache.
