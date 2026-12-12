# ADR-0071: The Player Page Always Has a Host

- Status: Accepted
- Date: 2026-12-11

## Context

There is one shared `WKWebView`, and its page is shown by one of three hosts: the sidebar's video
surface, the main window's hidden 1×1 audio layer, or the fullscreen podcast slot. Since ADR-0065 the
hidden layer stood down while the sidebar kept the surface, so that only one host was mounted at a
time.

A queue advance changes `pendingPlayVideoId` (and often `hasVideoSurface`) in one update. That
unmounted the hidden layer at once, while the sidebar's video surface was still being dismantled and
mounted again for the new track. The handoff in `SingletonPlayerWebView.unregisterHost` found no
laid-out survivor, gave up after eight run-loop turns, and logged "No player host took the shared
WebView; it stays out of the view hierarchy".

The page then had no superview, and WebKit recorded `isViewVisible(): viewWindow 0x0`. The next
track's page loaded into that windowless WebView, and WebKit refused its media: `autoplay blocked`,
`canProduceAudio=false`, and later `HTMLMediaElement::selectMediaResource … not allowed to load in
background, waiting`. The queue advanced correctly, the now-playing surfaces named the new song, and
nothing played until the page was visible again.

## Decision

The hidden 1×1 audio layer stays mounted for the whole signed-in session. It does not stand down for
the sidebar's surface. It still stands down for the fullscreen podcast slot, which is part of the
window's own layout and is up for the whole experience.

Holding both hosts is safe because the single-writer rule already exists: `PlayerSurfaceOwnership.mayHost`
stops a parked host from taking the page from a live video surface, and `PlayerWebViewHosting.preferredHost`
hands the page to the parked layer when that surface goes away.

The rule lives in `PlayerWebViewPreload.shouldHostHiddenLayer` so it can be tested without a window.

## Consequences

- A queue advance can no longer leave the page without a superview: the parked layer is registered and
  sized (1×1) at all times, so the handoff in `dismantleNSView` succeeds on its first try.
- The sidebar's surface and the parked layer are mounted together. Only one of them holds the WebView,
  and the parked host's presentation request is still ignored while another host owns it.
- WebKit keeps the page in a window across a track change, so the next track's media loads and plays.
- The parked layer is the fallback host for any surface that is dismantled without a survivor.
