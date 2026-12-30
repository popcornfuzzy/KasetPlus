# ADR-0084: Home Cards as Pure AppKit Collection-View Items

## Status

Accepted

## Context

Home's feed was an `NSCollectionView`, but the recycling stopped at the shelf: each shelf row was
one `NSHostingView` holding a SwiftUI `ScrollView(.horizontal)` and a `LazyHStack` of full
`HomeSectionItemCard` trees. A shelf entering the viewport attached or rebuilt ~10 card trees at
once, each with a `Button`, button style, two hover trackers, a context menu and a
`ShareAnchorView` representable (a real `NSView` per card).

Two other costs sat on every scroll frame:

- The page-edge fade was a `CALayer.mask` on the whole document view of the collection view. A mask
  forces Core Animation to re-render the visible content into an offscreen surface while scrolling.
  An offscreen probe of the same feed measured the mask at about +3.1 ms per frame at 1× raster
  scale, before Retina's 4× pixels.
- Cards kept their `NSTrackingArea`-equivalent hover tracking active under `isHoverEnabled: false`.
  Cards carried under a stationary pointer still entered and left hover and wrote SwiftUI state
  during the scroll. ADR-0014 measured hover tracking at 12–15% of main-thread samples.

ADR-0046 originally used orthogonal shelves with one card per cell, but the cards were hosted
SwiftUI views and the window-attach cost of a hosting view per card stalled vertical scrolling.
_Moving to one hosting view per shelf fixed that attach cost and left the card trees, nested SwiftUI
scroll view, mask and hover tracking in the scroll path._

## Decision

Home's feed (shared by Explore, New Releases, Radios and Moods & Genres) is a pure AppKit shelf
grid:

- **Orthogonal shelves.** One `NSCollectionView` with an `NSCollectionViewCompositionalLayout`.
  Each shelf is an items section with `orthogonalScrollingBehavior = .continuous`; its cards are
  individual `NSCollectionViewItem`s in fixed 180 × 244 slots (160 × 224 card plus 10 pt bleed).
  The page has one AppKit scroll view and AppKit owns the horizontal scrolling too.
- **One layer-backed view per card.** `HomeCardView` is a single `NSView` that draws the artwork
  (or the same title/API-colour gradient placeholder), chart rank glyph, title and subtitle in one
  `draw(_:)` pass. Its backing layer carries the hover scale and shadow; the hover feedback is an
  explicit `CASpringAnimation` matching `AppAnimation.spring` (response 0.35, damping 0.7), so it
  does not snap. A hovered song card temporarily adds one circular `NSVisualEffectView` play badge
  (`.underWindowBackground`, `.withinWindow` — the AppKit counterpart of `.ultraThinMaterial`)
  with a 0.15 s scale-and-opacity transition; it is removed when the hover ends or a scroll starts.
  No artwork, text or rank view exists per card, and no `NSHostingView` or SwiftUI tree lives in
  the scrolling content. Click, hover and the context menu are `mouseDown`/`mouseUp`,
  `NSTrackingArea` and `menu(for:)`.
- **Cards paint on arrival.** The card's layer redraws on `needsDisplay` (`layerContentsRedrawPolicy
  = .onSetNeedsDisplay`) and the collection-view delegate calls `displayIfNeeded()` when an item is
  about to display, so a cell reused during a fast scroll never composites an empty slot while its
  first draw waits for a later pass. AppKit recycles the shelf scroll views themselves too, and a
  recycled one comes back with its default opaque background and horizontal scroller — the empty
  bar seen at the top or bottom of a fast scroll — so every layout pass clears those settings on
  every current shelf scroll view.
- **Menu built on demand.** `HomeCardMenuBuilder` constructs an AppKit `NSMenu` on right-click
  with the same actions as the old SwiftUI menu (play, like/dislike, Start Radio, Share, queue,
  Add to Playlist submenu, Go to Artist/Album, album and playlist/artist actions). The share
  popover anchors on the card view itself, so no per-card anchor view exists.
- **Prefetching.** `ImageCache` prefetches the artwork for the visible shelves and the shelf below
  on scroll events and for the first two shelves when the feed loads. Cards load their thumbnail
  at 160 × 160 (320 px on Retina) through the same candidate chain as `CachedAsyncImage`.
- **Full-page feed.** SwiftUI shrinks an `NSViewControllerRepresentable` to the page's safe area,
  which left the AppKit feed as a band between the toolbar and the player bar: empty top and
  bottom strips in the window background, and content that stopped above the bar. Every shelf page
  applies `.ignoresSafeArea(.container, edges: [.top, .bottom])` to the feed so the scroll view
  fills the page (measured in the app window: the feed view moved from y=64/h=704 to y=0/h=820 in
  the 820 pt page). `ShelfFeedScrollView` adds `PlayerBar.bandHeight` as `additionalSafeAreaInsets`
  bottom, which `NSScrollView` turns into a 64 pt content inset: content scrolls under the bar and
  the last shelf still clears it (measured: the bottom card row lands at y=64). The collection view's
  document is floored at the visible height inside those insets, not the full clip height: a document
  as tall as the clip leaves the insets' worth of empty scroll range, so a short feed (Radios' two
  shelves) scrolled into blank space and dragged its content; floored at the visible height, it has no
  scroll range at all.
- **No page mask.** The page-edge fade is two fixed gradient `CALayer`s in a hit-test-transparent
  overlay above the scroll view's content and below its scrollers. The collection view is never
  masked. The podcasts feed uses the same `ShelfFeedScrollView` overlay.
- **No hover tracking during scroll.** `HomeFeedScrollActivity` still tracks the page's and each
  shelf's live scroll (plus a short timer for legacy wheel scrolling). While scrolling, the
  controller removes the tracking area from every visible card and configures newly visible cards
  without one. When the scroll ends, tracking is restored and a card under the pointer shows its
  hover without another mouse move.

## Consequences

### Easier

- Scroll cost no longer scales with SwiftUI view nodes, hosting views, nested scroll views or a
  per-frame mask. Only visible cards exist, each as one drawn layer.
- Cards are cheap to reuse: their state is the item, rank, image and text, and one cancelable
  image task.
- The same card grid serves every shelf page, and the card has no SwiftUI environment to thread
  through a hosting root.

### Harder / given up

- The card is drawn by hand in `draw(_:)`; its title/subtitle typography, hover badge, placeholder
  gradient and rank glyph must stay in step with `HomeSectionItemCard` (which other pages still
  use).
- Hover scale and shadow are Core Animation layer animations; the spring mirrors
  `AppAnimation.spring` and every card animation respects Reduce Motion. The badged card owns one
  `NSVisualEffectView` only while hovered.
- The context menu is an `NSMenu`; adding a SwiftUI-only menu item later means adding an AppKit
  action too. Navigation targets (album, playlist, artist) are passed into the feed as closures
  from each page's own navigation path.
- The fade is an overlay painted in `windowBackgroundColor`. It assumes the shelf pages have the
  window background behind them, which they do; a page with an artwork-derived accent background
  would need a different fade colour.
