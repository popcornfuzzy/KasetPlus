# ADR-0080: Share Popovers Align to Their Row or Card

## Status

Accepted

## Context

A share action runs from a context menu, after the user clicks "Share". At that moment the pointer is
over the menu item, not over the queue row or card the menu opened on. The picker used
`NSEvent.mouseLocation`, so the popover came out of the menu. Opening at the right-click point would
still tie the UI to the pointer instead of to the thing that was shared.

## Decision

The thing shared is the anchor.

- `ShareAnchor` wraps the AppKit view a share popover aligns to and resolves its bounds.
- A SwiftUI row or card owns a `ShareAnchor` through `ShareAnchorHost` (with `ShareAnchorView`
  behind it). AppKit rows implement `ShareAnchorProviding`; `QueueTableCellView` returns itself.
- The share menu item takes the row or card's anchor. `ShareContextMenu.showSharePicker` aligns the
  picker to that view's bounds and never reads the pointer.
- If the anchor is gone, the picker falls back to the key window's centre rather than the menu item.

Every share menu item passes an anchor: queue rows, Home cards, search rows and the top-result card,
playlist rows, history rows, top-songs rows, artist rows and cards, and the album header.

## Consequences

The popover points at the row or card the menu was opened on. Each SwiftUI row or card that can
share carries one invisible background `NSView` for its anchor; it ignores hit testing and takes no
clicks. Adding a new share menu means giving its row or card an anchor, not computing a point.
