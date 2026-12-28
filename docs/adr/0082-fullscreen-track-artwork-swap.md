# ADR-0082: The Fullscreen Artwork Swap Is One Two-Cover Slide

- Status: Accepted
- Date: 2026-12-26

## Context

When the track changed in the fullscreen player, the artwork, the scrubber and the track meta only
nudged 26 pt in from the side of the skip and faded up. That needed the queue highlight to tell the
direction, so autoplay and station changes did not animate at all. It also showed one cover: the old
cover was replaced in place, so the reader saw the new art slide a little instead of the old one
leaving and the new one arriving as one sequence.

## Decision

**The artwork card carries two covers through a track change.** The cover on screen is captured as a
``FullscreenArtworkSnapshot`` (video id and the two URLs the card draws). The card loads the still
cover itself from ``ImageCache`` and holds the decoded `NSImage` instead of drawing through
`CachedAsyncImage`, so the old cover stays on the card while the new image loads and the move starts
only when both decoded images are in hand. A cover that is already in memory is put on the card
synchronously in the track-change handler, so the move does not wait for a task turn. That snapshot
becomes the outgoing cover and the new one arrives:

- the outgoing cover slides out by one full card width and the incoming cover slides in from the
  other side to rest, both fully opaque and clipped to the card;
- the direction follows the skip: forward (next, autoplay) sends the old cover out to the left and
  brings the new one in from the right; backward (a skip back, judged from the queue highlight
  moving to a lower row) mirrors both;
- the two offsets differ by exactly one card width at every step, so the old cover's leading edge is
  the new cover's trailing edge — the pair reads as one strip sliding across;
- the two run together on the existing `AppAnimation.smooth` (0.35 s ease-in-out);
- the swap is applied to the card's inner layers, so the entrance move, the paused dip, the corner
  radius, the canvas and the click-to-flip switch are unchanged.

**The move is a plain slide: no mask, no blur, no cross-fade.** Two earlier versions were dropped
after the reader reported a slow, laggy change. The first faded the covers through each other while
blurring them and moved them only a third of the card. The second slid them full width behind an
animated gradient mask that dissolved the card's edges; it read as a slow cross-fade at first because
the mask never showed, and then as laggy and visually wrong once the mask did show. A gradient mask
over the moving covers forces an offscreen render pass on every frame and a mask seam mid-card looks
wrong, while plain offset layers stay on the compositor. The card's shadow is also cast by a plain
rounded shape behind the card rather than by the card itself: a shadow under moving content is
rasterized offscreen again every frame, a static shape is not.

**The swap runs on every track change in fullscreen** (skip, autoplay, station), not only when the
queue highlight moved. A first song with nothing on screen, and a change under Reduce Motion, cuts
with no swap. (ADR-0083 later moved the slide itself to Core Animation layers and dropped the
scrubber and track meta travel, which was part of the per-frame SwiftUI cost.)

The arithmetic lives in ``FullscreenArtworkSwap`` so it can be tested without a view; the outgoing
image is dropped once the move has landed so the previous cover is not held in memory. A same-track
thumbnail URL upgrade (YouTube rotating the image) replaces the picture in place without a swap, and a
cover that fails to load shows the placeholder and retries with backoff while the track is up.

## Consequences

- A track change shows both covers moving as one strip: the old one leaves and the new one arrives
  from the opposite side, reversing on a skip back.
- The slide is latency-free at the start when the cover is cached, and otherwise waits for the new
  decode with the old cover still up, then runs.
- A track changed mid-swap cancels the running swap and starts again from the cover the reader was
  last shown; a presentation exit cancels the swap and draws the current cover at rest.
- No mask or blur pass is added during the move; the card's clip and static shadow carry it.
- `FullscreenArtworkSwapTests` pins the travel, the seam between the covers and both directions;
  `Kaset --probe swap` draws the card at each step of a forward and a backward change offscreen, and
  the motion itself is a human check in the running app.
