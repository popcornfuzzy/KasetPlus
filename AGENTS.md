# AGENTS.md

Guidance for AI coding assistants working on this repository.

## Role

You are a Senior Swift Engineer specializing in SwiftUI, Swift Concurrency, and macOS development. Your code must adhere to Apple's Human Interface Guidelines. Target **Swift 6.0+** and **macOS 26.0+**.

Kaset is a native macOS YouTube Music client (Swift/SwiftUI) using a hidden WebView for DRM playback and `YTMusicClient` API calls for all data fetching.

## Critical Rules

> 🚨 **NEVER leak secrets, cookies, API keys, or tokens** — Under NO circumstances include real cookies, authentication tokens, API keys, SAPISID values, or any sensitive credentials in code, comments, logs, documentation, test fixtures, or any output. Always use placeholder values like `"REDACTED"`, `"mock-token"`, or `"test-cookie"`. **Violation of this rule is a critical security incident.**

> ⚠️ **ALWAYS confirm before running UI tests** — UI tests launch the app and can be disruptive. Ask the human for permission before executing any UI test.

> ⚠️ **No Third-Party Frameworks** — Do not introduce third-party dependencies without asking first.

> ⚠️ **Prefer API over WebView** — Always use `YTMusicClient` API calls when functionality exists. Only use WebView for playback (DRM-protected audio) and authentication.

> 🎧 **The WebView Byline Is Not Metadata** — The player bar's text is a rendering: no artist IDs, no
> album, no like or library state. Ask YouTube Music for the record (`YTMusicClient.getSong`, the `next`
> endpoint) when a track starts — `PlayerService.enrichSongMetadataIfNeeded` does this for every track,
> including the ones YouTube starts itself (autoplay, radio, a restored session), which never go through
> `play(song:)`. Do not fix a metadata gap by parsing the byline, and do not add a search by title and
> artist to identify the playing track.

> 🎵 **Artist Lines Never Credit the Album or the Release Year** — YouTube's player-bar byline names the
> artists; a shelf or saved row can list the album and the release year beside them. That is why
> `PlayerService.heldTrack` **replaces** the row's artist list with the page's byline — the byline is the
> artist line — and keeps the row's channel IDs for the names the byline still credits, so the album and
> the year fall away and the names stay clickable. On the API side, a byline run is an artist only when it
> links to an artist page: an album link becomes the album (`SongMetadataParser.parseAlbum`) and view,
> play or like counts are not artists. Never "fix" a failing test by expecting the album or the year in
> an artist line; this has been lost more than once by agents rewriting these paths.

> 🔧 **Improve API Explorer, Don't Write One-Off Scripts** — When exploring or debugging API-related functionality, **always enhance `Sources/APIExplorer/main.swift`** instead of writing temporary scripts.

> 📝 **Document Architectural Decisions** — For significant design changes, create an ADR in `docs/adr/`. You are allowed to write comments in code, but keep them short ant concise. Use ADRs for detailed explanations of design decisions.

> ⌨️ **Preserve Standard macOS Shortcuts** — Do not override standard app/window shortcuts such as `⌘M`, `⌘W`, `⌘Q`, `⌘H`, or `⌘,` unless the human explicitly asks for it. When adding media shortcuts, prefer native macOS and Apple Music conventions, and update `docs/keyboard-shortcuts.md`.

## Build & Code Quality

```bash
# Build
swift build

# While iterating: only the suites the change touches (names, not tags)
swift test --skip KasetUITests --filter "WindowShellTitleTests|PageNavigationOpenTests"

# The full unit suite (never combine with UI tests). Serial; the environment-dependent suites skip themselves
swift test -q --no-parallel --skip KasetUITests

# Window-hosting suites put a real window on screen, so they are troubleshooting tools, not a gate
KASET_WINDOW_TESTS=1 swift test --skip KasetUITests --filter "WindowToolbarTests|WindowShellDividerTests"
# All of them, and what CI's macos_window_tests job runs (nightly and workflow_dispatch only;
# never on a pull request or a push, and not part of branch protection)
KASET_WINDOW_TESTS=1 Scripts/test.sh

# The app's own window, offscreen (nothing appears): state, navigation, press, render, scenarios
Scripts/kaset-probe.sh state
Scripts/kaset-probe.sh scenario feed

# Environment-dependent tests (opt-in: on-device model, real AVFoundation playback, frame-cost benchmark)
KASET_INTEGRATION_TESTS=1 swift test --skip KasetUITests --filter MusicIntentIntegrationTests
KASET_INTEGRATION_TESTS=1 swift test --skip KasetUITests --filter CanvasVideoViewTests
KASET_INTEGRATION_TESTS=1 swift test --skip KasetUITests --filter KaraokeLyricsPerformanceTests
```

**The full unit suite must finish within two minutes** (~57s for 2461 tests on a 10-core Mac, the three
opt-in machine suites skipped). Past that, a run is a test waiting on something it should have been told —
a persisted setting, a real-world readiness timeout — not a slow machine. See
[docs/testing.md](docs/testing.md#unit-tests). Run the affected suites while iterating; run the full
suite for a cross-cutting change, or as the last check before handing work over.

A test whose result depends on the machine is opt-in (`IntegrationTestGate`, `KASET_INTEGRATION_TESTS`),
never part of the merge gate: the on-device model parses with the machine's own language model, the
canvas player needs real AVFoundation playback, and the karaoke budget times the machine's frame rate
against an absolute 12 ms ceiling that a loaded machine misses. Run those deliberately, on their own.

## API Discovery

> ⚠️ **MANDATORY**: Before implementing ANY feature that requires a new or modified API call, you MUST explore the endpoint first using `swift run api-explorer`. Do NOT guess or assume API response structures.

```bash
swift run api-explorer auth          # Check auth status
swift run api-explorer list          # List known endpoints
swift run api-explorer browse FEmusic_home -v  # Explore with verbose output
```

## Coding Rules

These are project-specific rules that differ from standard Swift/SwiftUI conventions:

| ❌ Avoid | ✅ Use | Why |
|----------|--------|-----|
| `print()` | `DiagnosticsLogger` | Project-specific logging |
| `.background(.ultraThinMaterial)` | `.glassEffect()` | macOS 26+ Liquid Glass |
| `DispatchQueue` | Swift concurrency (`async`/`await`) | Strict concurrency policy |
| Force unwraps (`!`) | Optional handling or `guard` | Project policy |

- Mark `@Observable` classes with `@MainActor`
- Use Swift Testing (`@Test`, `#expect`) for all new unit tests
- Throw `YTMusicError.authExpired` on HTTP 401/403
- Use `.task` instead of `.onAppear { Task { } }`
- See `docs/common-bug-patterns.md` for concurrency anti-patterns and pre-submit checklists
- Use the design system's existing styles and native controls for every control, surface, spacing, radius and colour: see `docs/design-system.md` and `Sources/Kaset/DesignSystem/`. Do not invent a new look, a wrapper component or a literal spacing/radius when a token or style exists

## Task Planning

For non-trivial tasks: **Research → Plan → Get approval → Implement → QA**. Run `swift build` continuously during implementation. If things go wrong, revert and re-scope rather than patching.
