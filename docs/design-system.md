# Design System

The rules for how a control looks in Kaset live in the code, not in a design tool.

This document only lists what the app really uses today. Each row was checked against the views.
Do not add a component to the design system that no view uses.

1. **Apple's Human Interface Guidelines and the native controls** are the base. Use a standard
   SwiftUI control first. Style it only when the default is wrong.
2. **Components** — `Sources/Kaset/DesignSystem/`: the shared pieces the views draw with
   (`Notice.swift`, `StateView.swift`) and the shared button styles (`InteractiveStyles.swift`).
3. **Tokens** — `Tokens.swift`: spacing, radius, colour and text values taken from the views.
4. **The gallery** — `DesignSystemGallery.swift`: the real components in the same configuration
   the views use.

## Components

| Design | Component / style | Where it is used |
|---|---|---|
| Main action in a page header | `.buttonStyle(.glassProminent)` + `.controlSize(.large)` | Playlist/album Play, podcast header |
| Secondary header action | `.buttonStyle(.glass)` + `.controlSize(.large)` | Shuffle, artist actions |
| Main action in a dialog or empty state | `.buttonStyle(.borderedProminent)` | Error view, empty search, login |
| Normal action beside it | `.buttonStyle(.bordered)` | Artist header, lyrics panel |
| Bare click target (icon, custom label) | `.buttonStyle(.plain)` | Most icon buttons |
| Player transport icon | `.buttonStyle(.pressable)` | `PlayerBar` |
| Filter chip | `.buttonStyle(.chip(isSelected:))`, accent fill from `KasetColor` | `SearchView` filter row |
| Queue tuner chip | `QueueTunerChipsView` (accent fill when selected) | Queue side panel |
| Comment sort pill | `CommentSortChip` modifier (grey pill on the selected sort) | `NowPlayingSidebarComments` |
| Account type badge | `AccountTypeBadge` (blue primary, orange brand) | `AccountRowView`, account switcher |
| Generic list row | `.buttonStyle(.interactiveRow)` | Search rows, suggestions |
| Playlist track row | `PlaylistTrackRow` layout: index, 40 pt artwork, full-width highlight, divider | Playlist/album pages |
| Account row | `AccountRowView` (avatar, name, handle, badge, checkmark, 10 pt highlight) | Account switcher |
| Card | `.buttonStyle(.interactiveCard)` | Home shelf cards, top result card |
| Settings toggle, picker, slider, text field | Native `Toggle`, `Picker`, `Slider`, `TextField` inside `Form { }` + `.formStyle(.grouped)` | `GeneralSettingsView`, `LyricsSettingsView`, other settings |
| Volume slider | Native `Slider` with `.controlSize(.small)` and `.tint` | `PlayerBar`, fullscreen podcast |
| Notice — status | `KasetNotice(icon:message:)` (glass capsule) | `OfflineBanner` |
| Notice — toast | `ToastView` → `KasetNotice` with undo pill and close button | Add-to-playlist, account errors |
| State — page | `KasetStateView` with icon, title, message, actions | `ErrorView` |
| State — compact | `KasetStateView(compact: true)` | `LyricsStateView` in the sidebar and panel |
| Loading placeholder | `SkeletonView`, `SkeletonCardView`, `SkeletonRowView`, `SkeletonSectionView` | Home, playlist, search loading |
| Playback scrubber | `PlaybackScrubber` (times above or beside the bar) | Player bar, fullscreen player |
| Now playing indicator | `NowPlayingIndicator` (animated red bars, or speaker when paused) | Queue rows, track rows |
| Floating bar | `.glassEffect(.regular.interactive(), in: .capsule)` | Player bar |
| Popover surface | `.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 14))` | Account switcher, popovers |
| Sidebar card | `.glassEffect(.regular, in: .rect(cornerRadius: 16))` (`NowPlayingSidebarLayout.cardCornerRadius`) | Now Playing sidebar cards |
| Large panel surface | `.glassEffect(.regular, in: .rect(cornerRadius: 20))` | Command bar, lyrics panel |
| Glass control over video | `.glassEffect(.regular.tint(.black.opacity(0.25)).interactive(), in: .circle / .capsule)` | Fullscreen podcast close, transcript, volume |
| Duration badge | `.glassEffect(.regular, in: .rect(cornerRadius: 6))` | Podcast episode cards |
| Gap between elements | `Spacing.xs / .s / .m / .l / .xl` | New code; older views still use literals |
| Corner radius | `Radius.xs (4) / .s (6) / .m (8) / .l (12) / .xl (14) / .card (16) / .panel (20)` | New code; older views still use literals |
| Animation | `AppAnimation.quick / .standard / .spring / …` | Everywhere |

There are no custom wrappers for sliders, toggles, pickers or text fields. The app uses the native
controls directly, inside a grouped `Form` in settings and in `HStack` rows elsewhere. Do not add a
wrapper unless a second view needs the same look.

### Notices

Both top-of-window notices are one component, `KasetNotice`: a Liquid Glass capsule with an icon and
a message. `OfflineBanner` is the status variant with no trailing control. `ToastView` is the toast
variant, which adds an optional undo pill and a close button. Both live over a page, so both use
glass, not different materials.

### State views

Empty, error and loading surfaces draw through `KasetStateView`: icon (or spinner), title, optional
message and optional actions. The default variant is for a page (`ErrorView`); `compact: true`
shrinks the type and spacing for a narrow surface (`LyricsStateView` in the sidebar preview).

## Nested corner radius (concentric corners)

Rounded shapes nested inside rounded shapes must use:

```
inner radius = outer radius − padding
```

Use `Radius.concentric(outer:padding:)`. It returns `max(0, outer − padding)`, so a small parent
with large padding gets a square corner, not a negative radius.

Why: when the gap between the two shapes is equal on all four sides, the two curves stay parallel.
A child that copies the parent's radius, or invents its own, leaves a wedge at each corner and
breaks the nested shape.

This is a design principle, so it is written here and in the doc comment of `Radius.concentric`.
The compiler cannot check it; a reviewer or an agent reads this rule before adding a nested rounded
shape.

## Tokens: what is wired and what is reference

- `Radius.m` and `KasetColor.hoverFill` are the defaults of `InteractiveRowStyle`, so they are live.
- The other tokens are the values the existing views use most. They are not yet applied across the
  app: views still contain literals such as `cornerRadius: 8` or `.font(.system(size: 13))`.
  When you touch a view, use the token that matches its value. Do not change the value while you
  do that.

## Themes

The app has one appearance today: the standard light and dark system appearance and the reader's
accent colour. No theme layer exists yet, and this document does not pretend one does.

When a second colour theme is real, add it in one step: a `KasetTheme` value with the colours the
styles need, an environment entry, and a reader in the shared styles and the gallery. Do not add
unused theme structs before that.

## Viewing the system

### Offscreen, no Xcode Canvas (works here)

```bash
Scripts/kaset-probe.sh design-system /tmp/design-system-light.png light
Scripts/kaset-probe.sh design-system /tmp/design-system-dark.png dark
```

The probe builds the debug app, hosts `DesignSystemGallery` in an invisible window (nothing
appears on screen), draws it to a PNG and prints the path. Use this to review a change or to
check light and dark. The probe cannot draw Liquid Glass (the glass buttons, notices and the glass
surface samples come out without their backing), and tinted glass makes the probe's render come
out blank. The gallery therefore skips the tinted-glass samples when it runs under `--probe`; the
Canvas draws them. Check all glass in the Canvas.

### Xcode Canvas

`DesignSystemGallery.swift` has two `#Preview` blocks, light and dark, in a 720×760 frame that fits
a screen. The gallery scrolls vertically, so all sections are reachable at any height. (The probe
calls `DesignSystemGallery(scrolls: false)` to draw the full list at once.) They need Xcode's
Canvas, not `swift build`. `Kaset.xcodeproj` is generated and gitignored: run `xcodegen generate` after
you add a file, then open the project in Xcode and open the gallery's Preview.

A preview of an app target runs the real app executable, so `KasetApp.init` and the app delegate
run first. In a preview host (`PreviewEnvironment.isActive`) the app skips its blocking startup:
no Last.fm or auth-cookie Keychain read, no main window, no WebView, no updater, no notification
request. The Canvas connects to the host within 3 seconds; without this, the ad-hoc-signed preview
build parks on the Keychain password prompt and the Canvas fails with `Bootstrap timeout ... Agent
control service`. If the Canvas still fails, check that the project is fresh
(`xcodegen generate`) and that the `Kaset` scheme builds in Debug.

## Adding a new style

- Add the style or component to `Sources/Kaset/DesignSystem/` only when a real view needs it, then
  make that view use it.
- Give a button style a dot-shorthand (`extension ButtonStyle where Self == …`).
- Add a case to `DesignSystemGallery` and a row to the table above.
