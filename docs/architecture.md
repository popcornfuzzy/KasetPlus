# Architecture & Services

This document provides detailed information about Kaset's architecture, services, and design patterns.

## Core Structure

The codebase follows a clean architecture pattern:

```
Sources/
  └── Kaset/            → Main app target
      ├── KasetApp.swift    → App entry point (scenes, commands, root view)
      ├── AppDelegate.swift → Window lifecycle (creates the app's main window)
      ├── Models/       → Data types (Song, Playlist, Album, Artist, etc.)
      ├── Services/     → Business logic
      │   ├── API/      → YTMusicClient, Parsers/
      │   ├── Auth/     → AuthService (login state machine)
      │   ├── Player/   → PlayerService, NowPlayingManager (media keys)
      │   ├── Scripting/→ ScriptCommands (AppleScript integration)
      │   ├── WebKit/   → WebKitManager (cookie persistence)
      │   └── HapticService.swift → Force Touch trackpad haptic feedback
      ├── ViewModels/   → State management (HomeViewModel, etc.)
      ├── Utilities/    → Helpers (DiagnosticsLogger, extensions)
      └── Views/        → SwiftUI views (MainWindow, Sidebar, PlayerBar, etc.)
  └── APIExplorer/      → API explorer CLI tool
Tests/                  → Unit tests (KasetTests/)
docs/                   → Documentation
  └── adr/              → Architecture Decision Records
```

## Service Protocols

All major services have protocol definitions for testability:

```swift
// Sources/Kaset/Services/Protocols.swift
protocol YTMusicClientProtocol: Sendable { ... }
protocol AuthServiceProtocol { ... }
protocol PlayerServiceProtocol { ... }
```

ViewModels accept protocols via dependency injection with default implementations:

```swift
@MainActor @Observable
final class HomeViewModel {
    private let client: YTMusicClientProtocol

    init(client: YTMusicClientProtocol = YTMusicClient.shared) {
        self.client = client
    }
}
```

## State Management

- **Source of Truth**: Services are `@MainActor @Observable` singletons
- **Environment Injection**: Views access services via `@Environment`
- **Cookie Persistence**: `WKWebsiteDataStore` with persistent identifier

## Key Services

### WebKitManager

**File**: `Sources/Kaset/Services/WebKit/WebKitManager.swift`

Manages WebKit infrastructure for the app:

- Owns a persistent `WKWebsiteDataStore` for runtime cookie storage
- Backs up auth cookies to **macOS Keychain** for persistence across app updates
- Provides cookie access via `getAllCookies()`
- Observes cookie changes via `WKHTTPCookieStoreObserver`
- Creates WebView configurations with shared data store

```swift
@MainActor @Observable
final class WebKitManager {
    static let shared = WebKitManager()

    func getAllCookies() async -> [HTTPCookie]
    func createWebViewConfiguration() -> WKWebViewConfiguration
}
```

### AuthService

**File**: `Sources/Kaset/Services/Auth/AuthService.swift`

Manages authentication state:

| State | Description |
|-------|-------------|
| `.loggedOut` | No valid session |
| `.loggingIn` | Login sheet presented |
| `.loggedIn` | Valid `__Secure-3PAPISID` cookie found |

**Key Methods**:
- `checkLoginStatus()` — Checks cookies for valid session
- `startLogin()` — Presents login sheet
- `sessionExpired()` — Handles 401/403 from API

### YTMusicClient

**File**: `Sources/Kaset/Services/API/YTMusicClient.swift`

Makes authenticated requests to YouTube Music's internal API:

- Computes `SAPISIDHASH` authorization per request
- Uses browser-style headers to avoid bot detection
- Throws `YTMusicError.authExpired` on 401/403
- Delegates response parsing to modular parsers

**Endpoints**:
- `getHome()` → Home page sections (with pagination via `getHomeContinuation()`)
- `getExplore()` → Explore page (new releases, charts, moods)
- `search(query:)` → Search results
- `getLibraryPlaylists()` → User's playlists
- `getLikedSongs()` → User's liked songs (with pagination via `getLikedSongsContinuation()`)
- `getPlaylist(id:)` → Playlist details (with pagination via `getPlaylistContinuation()`)
- `getPlaylistAllTracks(playlistId:)` → All tracks via queue API (for radio playlists)
- `getArtist(id:)` → Artist details with songs and albums
- `getLyrics(videoId:)` → Lyrics for a track (two-step: next → browse)
- `rateSong(videoId:rating:)` → Like/dislike a song
- `subscribeToArtist(channelId:)` → Subscribe to an artist
- `unsubscribeFromArtist(channelId:)` → Unsubscribe from an artist
- `getLibraryContent()` → Library shelves; fetches the landing, the artists corpus and `FEmusic_liked_albums`, because saved albums are not in the landing
- `subscribeToPlaylist(playlistId:)` → Add playlist to library (`like/like`, playlist IDs only: `PlaylistDetail.libraryId` prefers the target the page's own save action names, and falls back through the album's `OLAK5uy_…` audio playlist, never the `MPREb_…` page the album is browsed by)
- `unsubscribeFromPlaylist(playlistId:)` → Remove playlist from library (`like/removelike`, same ID rule)

### API Parsers

**Directory**: `Sources/Kaset/Services/API/Parsers/`

Response parsing is extracted into specialized modules:

| Parser | Purpose |
|--------|---------|
| `ParsingHelpers.swift` | Shared utilities (thumbnails, artists, duration) |
| `HomeResponseParser.swift` | Home/Explore page sections |
| `SearchResponseParser.swift` | Search results |
| `PlaylistParser.swift` | Playlist details, library playlists, queue tracks, pagination |
| `ArtistParser.swift` | Artist details (songs, albums, subscription status) |
| `RadioQueueParser.swift` | Radio queue from "next" endpoint |
| `SongMetadataParser.swift` | Full song metadata with feedback tokens |
| `LyricsParser.swift` | Lyrics extraction |

**Design**: Static enum-based parsers with pure functions for testability.

### PlayerService

**File**: `Sources/Kaset/Services/Player/PlayerService.swift`

Controls audio playback via singleton WebView:

| Property | Type | Description |
|----------|------|-------------|
| `currentTrack` | `Song?` | Currently playing track |
| `isPlaying` | `Bool` | Playback state |
| `progress` | `Double` | Current position (seconds) |
| `duration` | `Double` | Track length (seconds) |
| `pendingPlayVideoId` | `String?` | Video ID to play |
| `isSidebarVideoEnabled` | `Bool` | Sidebar shows video instead of artwork (effective while `hasVideoSurface`) |
| `showLyrics` | `Bool` | Lyrics panel visibility |
| `nowPlayingSidebarPage` | `NowPlayingSidebarPage?` | Now Playing sidebar page (`nil` = hidden) |

**Key Methods**:
- `play(videoId:)` — Loads and plays a video
- `play(song:)` — Plays a Song model
- `confirmPlaybackStarted()` — Marks playback confirmed started

### SingletonPlayerWebView

**File**: `Sources/Kaset/Views/MiniPlayerWebView.swift`

Manages the singleton WebView for playback:

- Creates exactly ONE WebView for app lifetime
- Handles video loading with pause-before-load
- JavaScript bridge for playback state updates
- Survives window close for background audio
- Is **re-parented** into whichever host shows it (hidden audio layer, sidebar video, fullscreen podcast slot), so exactly one host owns it at a time — see [ADR-0065](adr/0065-sidebar-video-replaces-mini-player.md)

```swift
@MainActor
final class SingletonPlayerWebView {
    static let shared = SingletonPlayerWebView()

    func getWebView(webKitManager:, playerService:) -> WKWebView
    func loadVideo(videoId: String)
}
```

### NowPlayingManager

**File**: `Sources/Kaset/Services/Player/NowPlayingManager.swift`

Remote command center integration for media key support, and owner of the system's Now Playing entry:

- Registers `MPRemoteCommandCenter` handlers
- Handles media keys (play/pause, next, previous, seek)
- Routes commands to `PlayerService` → `SingletonPlayerWebView`
- Pushes `currentTrack`'s title, byline, album and artwork into the WebView's media session, and pins
  that session's metadata so the page cannot replace it
- Pins the session's `nexttrack`/`previoustrack` actions to Kaset's queue at the point the page registers
  them, so the system's Next/Previous always reach `PlayerService` (no frame loop, so a closed window
  cannot stale them)
- Publishes no `MPNowPlayingInfoCenter` entry of its own: the WebView's card is a separate Now Playing
  client, and a second publisher showed up as a second row in the panel

**Note**: Now Playing is displayed from WKWebView's Media Session API, which is why the metadata and the
transport actions are pushed there rather than through `MPNowPlayingInfoCenter`. See `docs/playback.md`
and [ADR-0038](adr/0038-pinned-media-session-actions.md).

### HapticService

**File**: `Sources/Kaset/Services/HapticService.swift`

Provides tactile feedback on Macs with Force Touch trackpads:

| Feedback Type | Pattern | Used For |
|---------------|---------|----------|
| `.playbackAction` | `.generic` | Play, pause, skip |
| `.toggle` | `.alignment` | Shuffle, repeat, like/dislike |
| `.sliderBoundary` | `.levelChange` | Volume/seek at 0% or 100% |
| `.navigation` | `.alignment` | Sidebar selection |
| `.success` | `.generic` | Add to library, search submit |
| `.error` | `.generic` | Action failures |

**Accessibility**: Respects user preference (Settings → General) and system "Reduce Motion" setting.

### NotificationService

**File**: `Sources/Kaset/Services/Notification/NotificationService.swift`

Posts local notifications when the current track changes:

- Observes `PlayerService.currentTrack` for changes
- Posts silent alerts with track title and artist
- Respects user preference via `SettingsManager.showNowPlayingNotifications`
- Requests notification authorization on init

**Usage**: Instantiated in `MainWindow` and kept alive for app lifetime.

### NetworkMonitor

**File**: `Sources/Kaset/Services/NetworkMonitor.swift`

Monitors network connectivity using `NWPathMonitor`:

| Property | Type | Description |
|----------|------|-------------|
| `isConnected` | `Bool` | Whether network is available |
| `isExpensive` | `Bool` | Cellular or hotspot connection |
| `isConstrained` | `Bool` | Low Data Mode enabled |
| `interfaceType` | `InterfaceType` | WiFi, cellular, wired, etc. |
| `statusDescription` | `String` | Human-readable status |

**Note**: Uses `DispatchQueue` for `NWPathMonitor` callbacks (no async/await API from Apple).

### SettingsManager

**File**: `Sources/Kaset/Services/SettingsManager.swift`

Manages user preferences persisted via `UserDefaults`:

| Setting | Type | Default | Description |
|---------|------|---------|-------------|
| `showNowPlayingNotifications` | `Bool` | `true` | Track change notifications |
| `defaultLaunchPage` | `LaunchPage` | `.home` | Initial page on app launch |
| `hapticFeedbackEnabled` | `Bool` | `true` | Force Touch feedback |
| `rememberPlaybackSettings` | `Bool` | `false` | Persist shuffle/repeat state |
| `syncedLyricsEnabled` | `Bool` | `true` | Enable synced lyrics provider lookup before plain lyrics fallback |
| `lyricsProviderOrder` | `[LyricsProviderID]` | BetterLyrics, Paxsenix, Unison, KuGo, LRCLIB | Priority order for lyrics providers |
| `disabledLyricsProviders` | `Set<LyricsProviderID>` | `[]` | Providers switched off in Lyrics settings |

**Lyrics Providers** are configured per-provider in the dedicated **Lyrics** settings tab (`LyricsSettingsView`): each source can be toggled independently and dragged to set priority. A hidden **Provider Status** card probes each provider's host and shows a red/green LED. The legacy single-choice preset (`settings.lyricsProvider`) is migrated into this model on first launch.

**LaunchPage Options**: Home, Explore, Radios, Moods & Genres, New Releases, Liked Music, Playlists, Last Used

### SyncedLyricsService

**File**: `Sources/Kaset/Services/Lyrics/SyncedLyricsService.swift`

Coordinates synced and plain lyrics resolution for the current track:

| Property | Type | Description |
|----------|------|-------------|
| `currentLyrics` | `LyricResult` | Currently displayed `.synced`, `.plain`, or `.unavailable` lyrics |
| `activeProvider` | `String?` | Provider/source label surfaced in the lyrics UI |
| `availableLyricsVariants` | `[LyricsVariant]` | Alternative community versions for the current track (memory-only) |
| `selectedLyricsVariantID` | `String?` | Which version is on screen, when a variant list exists |
| `isLoading` | `Bool` | Whether synced provider search is currently running |

**Key Behaviors**:
- Searches all enabled `LyricsProvider` implementations concurrently using `LyricsSearchInfo`; the enabled set and its priority come from `SettingsManager`
- Ships with `BetterLyricsProvider`, `PaxsenixProvider`, `UnisonProvider`, `KuGoProvider`, and `LRCLibProvider`; the highest-fidelity result across them wins (word > line > plain). When BetterLyrics only has unsynced lyrics it serves a TTML document with no timing; the provider returns that as `.plain` rather than "no lyrics".
- A catalog answer is only accepted when it is the same recording: LRCLib's search is full-text, so a track it does not have still answers with the artist's other titles that contain the words (a 2:38 "Home" got the 4:06 "HoMe boy" sheet). `LRCLibProvider` rejects a submission whose title — minus `feat.`/remaster decorations — is not the track's, or whose length differs by more than 10 s, and reports no lyrics rather than the nearest text. See [ADR-0059](adr/0059-lyrics-match-identity.md)
- Caches results in memory by `videoId` and can upgrade cached plain lyrics when synced lyrics become available later
- Persists each resolved result to one file per song via `LyricsCacheStore` (`~/Library/Application Support/Kaset/LyricsCache/<videoId>.json`) when a store is injected
- Resolves the real home directory (via `getpwuid`) instead of the sandbox container; `Kaset.entitlements` grants the sandboxed app a home-relative temporary exception for `~/Library/Application Support/Kaset/`
- Migrates a legacy single-file lyrics cache (`~/Library/Application Support/Kaset/lyrics-cache.json`) into per-song files in the background on launch
- Uses `fetchGeneration` to ignore stale async completions when the user changes tracks quickly
- Preserves plain lyrics fallback state until a higher-quality synced result is resolved
- Credits community submitters via `LyricsAttribution` (name, profile URL, avatar) and, when a winning `LyricsVariantProvider` (Unison) offers more than one version, loads its alternatives so the lyrics footer can switch between them; the chosen version becomes the cached result
- Unison also lets listeners vote on the version on screen: `LyricsVoteProvider` reads the record back with the listener's `x-key-id` for its net count and their own vote, and writes a vote (`POST`/`DELETE /lyrics/:id/vote`) as an ECDSA P-256 signed envelope. The private key is Kaset's own, created on first vote and kept in the Keychain (`UnisonVoteSigner`), because Unison identifies a voter by the signing key; the controls render beside the submitter credit at the end of the sheet and apply a tap optimistically, while the footer's version picker lists each version's count. `LyricsAttribution.recordID` carries the Unison record id through parsing, display conversion and the cache. See [ADR-0044](adr/0044-unison-voting.md)
- The submitter credit renders at the end of the lyric sheet (never pinned over the lyrics) and carries Unison's vote controls beside the name; the sticky footer carries `Source:` and the version picker, whose menu rows show each version's vote count. When Unison supplied the sheet, the footer's provider name links to the song's page on Unison (`/song/<videoId>`) and underlines on hover without changing colour
- Models backing vocals: `TimedWord.isBackground` and `SyncedLyricLine.backgroundWords` keep `ttm:role="x-bg"` (and Paxsenix `background`) phrases out of the lead line, so the lead text is never glued to a backing phrase and the karaoke fill is not dragged backwards. A source that marks no backing vocal at all spells one in parentheses — Apple's own TTML keeps the brackets *inside* the `x-bg` span, and KuGo and LRCLib write the phrase inline or as a line of its own — so `LyricsBackingParentheses`, applied in `SyncedLyricsService.forDisplay` ahead of the pause rows, moves such a phrase onto the backing row without its parentheses, drops a phrase that names part of the sheet (`(Chorus)`, `(x2)`), and leaves a line that was nothing else as a backing-only row. A phrase read out of a line's **text** was never timed apart from the line, so it goes to `SyncedLyricLine.untimedBackgroundText` rather than to `backgroundWords`: `KaraokeFillModel.backgroundWords(for:)` returns no fill windows for it, and `backingVocalLine` hands it to the layout as a line-synced row, so the phrase is revealed whole with the line instead of being wiped word by word over a window nobody measured. Backing vocals are driven by the one display clock inside `KaraokeTimeSource`: a word-timed one runs the same per-character wipe as the lead — its fill windows come from its own onsets — and `KaraokeLayoutCache` keys by (line, font size, lead-or-backing) so a row's two layouts never evict each other. A **duet** is modelled on the line too: `SyncedLyricLine.isOppositeTurn` marks a line that belongs to a singer other than the sheet's lead, which is what the display draws against the trailing edge in both the panel and the fullscreen player (the row's frame and scale anchor, the line-synced `Text`'s alignment, and every visual row of `KaraokeWordFlowLayout`). `SyncedLyrics.isTrailingAligned(at:)` is the one question the display asks, so a row with nothing to sing — the pause dots, or the short `♪` gap — is drawn on the edge of the line above it, which is the section it is a pause in. `TTMLParser` resolves a line's turn from `ttm:agent` on each paragraph and the agents declared in the document's metadata — the first `type="person"` declared leads, a `type="group"` agent is both singers together and is therefore not a turn, an agent on the enclosing `<div>` is inherited, and a document that declares no agents is led by the first agent it sings — while `PaxsenixProvider` maps its `oppositeTurn` flag and its ELRC `{v2}` voice markers onto the same field. See [ADR-0032](adr/0032-two-singer-lyrics.md). Instrumental interludes become pause-dot rows: providers leave them implicit as a **gap between consecutive lines** rather than as an empty line — word-synced TTML has no empty paragraphs at all — so `SyncedLyrics.withPauseInterludes(minimumGapMs:)`, applied once in `SyncedLyricsService.apply`, inserts a row spanning each gap of 600 ms or more. The dots' own silence begins where the row above stopped sounding (`KaraokeFillModel.settleBoundaryMs`, the boundary the highlight waits for) rather than at the row's timestamp, so a backing phrase still filling over what the sheet calls a pause leaves the dots resting instead of burning through their thirds (`SyncedLyrics.pauseInterlude(forLineAt:)`). The three dots' bounce is timed by the interlude rather than by a clock of its own (`SyncedLyrics.PauseInterlude.dotLift`, served as `SyncedLyrics.PauseDots`): each dot's turn holds a whole number of bounces sized so one takes about 750 ms, so the dot is at rest at both ends of its turn and never appears mid-air, whatever the gap is — a 600 ms one gets a single quick pulse and a half-minute one does not flutter. See [ADR-0025](adr/0025-background-vocals.md)
- Three word animations are selectable (`SettingsManager.lyricsAnimationStyle`, a picker in Lyrics settings): `.betterLyrics` is `RichLyricsAnimation`/`RichLyricsWordView`, porting Better Lyrics' crisp overshooting swipe, word pop and staggered per-letter wave — including the stretched float and `1.11` swell a word held past 900 ms gets — `.braccato` (default) is the Braccato demo's look (`RichLyricsTiming.braccato`, `KaraokeTiming.braccato`, `BraccatoLineSyncedWordView`) with its `150 ms`/`115 ms` timing offsets, raw word durations, lift-only wobble without a scale pop or slide, long-word-only shrinking-radius glow, `1500 ms` strict long-word threshold and staggered line-synced words, while `.appleMusic` is the ADR-0018 feathered wipe in `KaraokeFillModel`/`KaraokeWordView`. All read `KaraokeLineLayout`; a line's per-letter wave schedule is derived once with its layout, a word with nothing in flight is drawn as one `Text`, and `KaraokeLyricsLineView.isSettled` puts a finished Better Lyrics line's letters back on the baseline (Braccato holds the lifted rest its words settle to, `RichLyricsTiming.settledLiftEm`). The scroll lead stays Kaset's `500 ms` for every style. See [ADR-0036](adr/0036-lyrics-word-animation-styles.md) and [ADR-0037](adr/0037-braccato-lyrics-style.md)

**Related Files**:
- `Sources/Kaset/Services/Lyrics/LyricsProvider.swift` — Provider protocol and search model
- `Sources/Kaset/Services/Lyrics/LyricsProviderStatusService.swift` — Host reachability probe for the status card
- `Sources/Kaset/Views/LyricsSettingsView.swift` — Lyrics settings tab (toggles, priority, status card)
- `Sources/Kaset/Services/Lyrics/Providers/BetterLyricsProvider.swift` — Apple Music TTML via `lyrics-api.boidu.dev`
- `Sources/Kaset/Services/Lyrics/Providers/PaxsenixProvider.swift` — Apple Music TTML/LRC via `lyrics.paxsenix.org`
- `Sources/Kaset/Services/Lyrics/Providers/UnisonProvider.swift` — Community TTML/LRC via `unison.boidu.dev`, including variants and votes
- `Sources/Kaset/Services/Lyrics/UnisonVoteSigner.swift` — Signed Unison requests and the Keychain-held vote key
- `Sources/Kaset/Models/LyricsVote.swift` — Vote direction and the state the footer renders
- `Sources/Kaset/Services/Lyrics/Providers/KuGoProvider.swift` — Line-synced LRC via KuGou
- `Sources/Kaset/Services/Lyrics/Providers/LRCLibProvider.swift` — External synced lyrics provider
- `Sources/Kaset/Services/API/Parsers/LRCParser.swift` — LRC to `SyncedLyrics` parser
- `Sources/Kaset/Services/API/Parsers/TTMLParser.swift` — Apple Music TTML to `SyncedLyrics` (and untimed TTML to plain `Lyrics`) parser
- `Sources/Kaset/Models/LyricsBackingParentheses.swift` — Parenthesized backing vocals to backing rows (and out of plain sheets)

**Integration**: Created once in `KasetApp` and injected through the SwiftUI environment for lyrics views.

See [ADR-0012: Synced Lyrics Provider Architecture](adr/0012-synced-lyrics-architecture.md) for design details.
See [ADR-0018: Karaoke Lyrics Animation](adr/0018-karaoke-lyrics-animation.md) for how the display clock, fill model, and renderer turn the 10 Hz playback samples into the word-by-word wipe.

### ShareService

**File**: `Sources/Kaset/Services/ShareService.swift`

Provides share sheet functionality via the `Shareable` protocol:

```swift
protocol Shareable {
    var shareTitle: String { get }
    var shareSubtitle: String? { get }
    var shareURL: URL? { get }
}
```

**Conforming Types**: `Song`, `Playlist`, `Album`, `Artist`

**Share Text Format**: "Title by Artist" or just "Title" for artists.

### SongLikeStatusManager

**File**: `Sources/Kaset/Services/SongLikeStatusManager.swift`

Caches and syncs like/dislike status for songs:

| Method | Description |
|--------|-------------|
| `status(for:)` | Get cached status for video ID or Song |
| `isLiked(_:)` | Check if song is liked |
| `hasUserRating(for:)` | Whether the user rated this video in this session (outranks a fetched record) |
| `setStatus(_:for:)` | Update cache (optimistic update) |
| `rate(_:status:)` | Sync rating with YouTube Music API |

**Optimistic Updates**: Updates cache immediately, rolls back on API failure.

**Authority**: the `next` record (`fetchSongMetadata`) is the answer for a video, including its
`.indifferent` (not rated); a rating the user made in this session outranks it, since a cached record
can predate the click. The player bar's like button only counts when it describes the track being
played. See [ADR-0042](adr/0042-like-status-authority.md).

### URLHandler

**File**: `Sources/Kaset/Services/URLHandler.swift`

Parses YouTube Music and custom `kaset://` URLs:

| URL Pattern | ParsedContent |
|-------------|---------------|
| `music.youtube.com/watch?v=xxx` | `.song(videoId:)` |
| `music.youtube.com/playlist?list=xxx` | `.playlist(id:)` |
| `music.youtube.com/browse/MPRExxx` | `.album(id:)` |
| `music.youtube.com/channel/UCxxx` | `.artist(id:)` |
| `kaset://play?v=xxx` | `.song(videoId:)` |
| `kaset://playlist?list=xxx` | `.playlist(id:)` |
| `kaset://album?id=xxx` | `.album(id:)` |
| `kaset://artist?id=xxx` | `.artist(id:)` |

**Usage**: Called from `AppDelegate.application(_:open:)` to handle deep links (it was the `Window` scene's `.onOpenURL`; see [ADR-0030](adr/0030-appkit-window-shell.md) for why the main window is AppKit's now).

### ScriptCommands (AppleScript)

**File**: `Sources/Kaset/Services/Scripting/ScriptCommands.swift`

Provides AppleScript support for external automation via NSScriptCommand subclasses:

| Command Class | AppleScript Command | Description |
|---------------|---------------------|-------------|
| `PlayCommand` | `play` | Resume playback |
| `PauseCommand` | `pause` | Pause playback |
| `PlayPauseCommand` | `playpause` | Toggle play/pause |
| `NextTrackCommand` | `next track` | Skip to next track |
| `PreviousTrackCommand` | `previous track` | Go to previous track |
| `SetVolumeCommand` | `set volume N` | Set volume (0-100) |
| `ToggleMuteCommand` | `toggle mute` | Toggle mute state |
| `ToggleShuffleCommand` | `toggle shuffle` | Toggle shuffle mode |
| `CycleRepeatCommand` | `cycle repeat` | Cycle repeat (Off → All → One) |
| `LikeTrackCommand` | `like track` | Like current track |
| `DislikeTrackCommand` | `dislike track` | Dislike current track |
| `GetPlayerInfoCommand` | `get player info` | Returns player state as JSON |

**Implementation Details**:

- Commands access `PlayerService.shared` via `MainActor.assumeIsolated` (AppleScript runs on main thread)
- Synchronous methods (shuffle, repeat, like/dislike) execute directly
- Async methods (play, pause, volume) spawn detached Tasks
- All commands return AppleScript errors (`-1728`) if `PlayerService.shared` is nil
- Logging via `DiagnosticsLogger.scripting`

**Related Files**:
- `Sources/Kaset/Kaset.sdef` — AppleScript dictionary definition
- `Sources/Kaset/Info.plist` — `NSAppleScriptEnabled` and `OSAScriptingDefinition` keys

**Usage**:
```applescript
tell application "Kaset"
    play
    set volume 50
    get player info  -- Returns JSON string
end tell
```

### UpdaterService

**File**: `Sources/Kaset/Services/UpdaterService.swift`

Manages application updates via Sparkle framework:

| Property | Type | Description |
|----------|------|-------------|
| `automaticChecksEnabled` | `Bool` | Daily background checks (on by default) |
| `canCheckForUpdates` | `Bool` | Whether check is allowed now |

**Key Methods**:
- `checkForUpdates()` — Manually trigger update check

See [ADR-0007: Sparkle Auto-Updates](adr/0007-sparkle-auto-updates.md) for design details.

### AppDelegate

**File**: `Sources/Kaset/AppDelegate.swift`

Application lifecycle management:

- **Creates and owns the app's main window** (`installMainWindow()`): an `NSWindow` with `MainWindow` as its `NSHostingController`'s root view, the app's chrome, a `KasetMainWindow` autosave name, and no SwiftUI window controller behind it — which is what leaves the window's toolbar to the app ([ADR-0030](adr/0030-appkit-window-shell.md)). The view comes from `KasetApp.makeRootView()`, handed over in `KasetApp.init`
- Because that handover happens in `init`, `KasetApp` holds its services as **plain stored properties** and the window's UI state in an `@Observable` `AppWindowState`: a `@State` read outside a view/scene body is not a read (SwiftUI returns a constant binding and a fresh instance per read), which broke the navigation sidebar's selection and left `MainWindow` on its initializing branch — and therefore without a toolbar — until it was removed
- Is the app's URL entry point (`application(_:open:)`), since there is no `Window` scene carrying `.onOpenURL`
- **Owns every window the app makes**: the main window ([ADR-0031](adr/0031-window-model-and-player-surface-ownership.md)). The detached mini player panel was removed in [ADR-0065](adr/0065-sidebar-video-replaces-mini-player.md). Windows are AppKit's when they have to outlive a scene, be found by the app, or carry an app-owned toolbar; `Settings` stays a SwiftUI scene because nothing else needs to know about it
- Implements `NSWindowDelegate` to hide window instead of close
- Keeps app running when window is closed (`applicationShouldTerminateAfterLastWindowClosed` returns `false`)
- Handles dock icon click to reopen window

### CastService

**File**: `Sources/Kaset/Services/Cast/CastService.swift`

Streams Kaset's audio to a Google Cast device. Kaset stays the player: the audio the WebView decodes is
tapped, encoded, and served to the device's built-in Default Media Receiver. See
[ADR-0015](adr/0015-chromecast-audio-casting.md) for the design and [docs/playback.md](playback.md#google-cast)
for the pipeline.

| Property | Type | Description |
|----------|------|-------------|
| `state` | `State` | `idle`, `searching`, `connecting`, `casting`, or `failed` |
| `devices` | `[CastDevice]` | Cast devices visible on the network |
| `isCasting` | `Bool` | Whether audio is being streamed to a device |
| `isReceiverConnected` | `Bool` | Whether the device is reading the audio stream |
| `activeDevice` | `CastDevice?` | Device being connected to or cast to |

Supporting types: `CastDeviceDiscovery` (mDNS), `CastConnection` and `CastReceiverSession` (CASTV2),
`AudioProcessTap` and `AACStreamEncoder` (capture and encode), `LocalAudioStreamServer` (HTTP stream).

**Note**: `LocalAudioStreamServer` uses `DispatchQueue` for `NWListener` callbacks, since Network framework
has no async/await entry points.

## Authentication Flow

```
App Launch
    │
    ▼
┌─────────────────┐
│ Check cookies   │──── __Secure-3PAPISID exists? ────┐
│ in WebKitManager│                                    │
└─────────────────┘                                    │
    │ No                                               │ Yes
    ▼                                                  ▼
┌─────────────────┐                          ┌─────────────────┐
│ Show LoginSheet │                          │ AuthService     │
│ (WKWebView)     │                          │ .loggedIn       │
└─────────────────┘                          └─────────────────┘
    │
    │ User signs in → cookies set
    │
    ▼
┌─────────────────┐
│ Observer fires  │
│ cookiesDidChange│
└─────────────────┘
    │
    ▼
┌─────────────────┐
│ Extract SAPISID │
│ Dismiss sheet   │
└─────────────────┘
```

## Account Switching

A brand account (channel) is selected by `context.user.onBehalfOfUser` on every request (`YTMusicClient.brandIdProvider`), and `APICache` keys include the brand ID, so a response cached for one channel is never served to another. `AccountService.switchAccount(to:)` is the only writer of `currentAccount`.

What a switch must do, and who does it:

- **Requests already in flight belong to the channel that asked.** Their responses are discarded rather than applied: `HomeViewModel` and `PlaylistDetailViewModel` carry a load generation that a refresh bumps, and `YTMusicClient.resetSessionStateForAccountSwitch()` drops every continuation token (home/explore/moods/new releases/podcasts, search, liked songs, playlist pages). A continuation requested under one channel would otherwise append the other channel's sections.
- **The window reloads the feeds** (`MainWindow.refreshAllContent`, driven by `currentAccount?.id`). The library goes through `LibraryViewModel.refreshForAccountSwitch()` rather than `refresh()`: the refresh path deliberately preserves a snapshot (a landing-fallback artist list, optimistic artist edits), which across a switch would keep the previous channel's state on screen.
- **A page that holds its own account-owned list reloads itself**: `PlaylistDetailView` keys its `.task` on the account ID and calls `PlaylistDetailViewModel.loadIfAccountChanged`, which drops the loaded tracks first. The Liked Music page is the same view, and its rows' like state comes from that list.
- **Like and playlist-membership state is per account** in `SongLikeStatusManager` and `PlaylistMembershipManager` (keyed by account ID), and the active scope is set by `AccountService`. A surface that shows a song's like state reads it through those caches; the `Song.likeStatus` it was handed is only a fallback from the data that produced it.

## API Request Flow

```
YTMusicClient.getHome()
    │
    ▼
┌─────────────────────────────────────────────────┐
│ buildAuthHeaders()                              │
│  1. Get cookies from WebKitManager              │
│  2. Extract __Secure-3PAPISID                   │
│  3. Compute SAPISIDHASH = ts_SHA1(ts+sapi+origin)│
│  4. Build Cookie, Authorization, Origin headers │
└─────────────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────────────┐
│ POST https://music.youtube.com/youtubei/v1/browse│
│ Body: { context: { client: WEB_REMIX }, ... }   │
└─────────────────────────────────────────────────┘
    │
    ├── 200 OK → Parse JSON → Return HomeResponse
    │
    └── 401/403 → Throw YTMusicError.authExpired
                  → AuthService.sessionExpired()
                  → Show LoginSheet
```

## Playback Flow

```
User clicks Play
    │
    ▼
┌─────────────────────────────────────────────────┐
│ PlayerService.play(videoId:)                    │
│  → Sets pendingPlayVideoId                      │
└─────────────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────────────┐
│ PersistentPlayerView appears                    │
│  → Gets singleton WebView                       │
│  → Loads music.youtube.com/watch?v={videoId}    │
└─────────────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────────────┐
│ WKWebView plays audio (DRM handled by WebKit)   │
│  → JS bridge sends STATE_UPDATE messages        │
│  → PlayerService updates isPlaying, progress    │
└─────────────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────────────┐
│ WKWebView Media Session (native)                │
│  → Updates macOS Now Playing (with album art)   │
│ NowPlayingManager                               │
│  → Registers media key handlers → PlayerService │
└─────────────────────────────────────────────────┘
```

## Background Audio Flow

```
User closes window (⌘W or red button)
    │
    ▼
┌─────────────────────────────────────────────────┐
│ AppDelegate.windowShouldClose(_:)               │
│  → Returns false (prevents close)               │
│  → Hides window instead                         │
└─────────────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────────────┐
│ WebView remains alive (in singleton)            │
│  → Audio continues playing                      │
│  → Media keys still work                        │
└─────────────────────────────────────────────────┘
    │
    │ User clicks dock icon
    ▼
┌─────────────────────────────────────────────────┐
│ AppDelegate.applicationShouldHandleReopen       │
│  → Shows hidden window                          │
│  → Same WebView still playing                   │
└─────────────────────────────────────────────────┘
    │
    │ User quits (⌘Q)
    ▼
┌─────────────────────────────────────────────────┐
│ App terminates                                  │
│  → WebView destroyed → Audio stops              │
└─────────────────────────────────────────────────┘
```

The fullscreen player is a view in that window ([ADR-0072](adr/0072-fullscreen-player-in-the-window.md)),
so a window that is hidden is still the player's window: the player's host stays in the theme frame and the
presentation is left as it was. Taking it out on the close put it back on the hidden window's next layout,
and the appear that followed ordered the window the reader had just closed back in
([ADR-0073](adr/0073-a-hidden-window-is-still-the-players-window.md)).

## Error Handling

### YTMusicError

**File**: `Sources/Kaset/Models/YTMusicError.swift`

Unified error type for the app:

| Error | Description |
|-------|-------------|
| `.authExpired` | Session invalid (401/403) |
| `.notAuthenticated` | No valid session |
| `.networkError` | Connection failed |
| `.parseError` | JSON decoding failed |
| `.apiError` | API returned error with code |
| `.playbackError` | Playback-related failure |
| `.unknown` | Generic error |

### Error Flow

1. API returns 401/403 → `YTMusicClient` throws `.authExpired`
2. `AuthService.sessionExpired()` called → state becomes `.loggedOut`
3. `AuthService.needsReauth` set to `true`
4. `MainWindow` observes and presents `LoginSheet`
5. User re-authenticates → sheet dismissed, view reloads

## Logging

All services log via `DiagnosticsLogger`:

```swift
DiagnosticsLogger.player.info("Loading video: \(videoId)")
DiagnosticsLogger.auth.error("Cookie extraction failed")
```

**Categories**: `.player`, `.auth`, `.api`, `.webKit`, `.haptic`, `.notification`, `.scripting`

**Levels**: `.debug`, `.info`, `.warning`, `.error`

## Utilities

The `Sources/Kaset/Utilities/` folder contains shared helper components.

### ImageCache

**File**: `Sources/Kaset/Utilities/ImageCache.swift`

Thread-safe actor with memory and disk caching:

| Feature | Description |
|---------|-------------|
| Memory cache | 200 items, 50MB limit via `NSCache` |
| Disk cache | 200MB limit with LRU eviction |
| Downsampling | Images resized to display size before caching |
| Prefetch | Structured cancellation for SwiftUI `.task` lifecycle |

**Key Methods**:
- `image(for:targetSize:)` — Fetch and cache image
- `prefetch(urls:targetSize:maxConcurrent:)` — Batch prefetch for lists

### ColorExtractor

**File**: `Sources/Kaset/Utilities/ColorExtractor.swift`

Extracts dominant colors from album art for dynamic theming:

- Uses `CIAreaAverage` filter for color extraction
- Caches extracted colors to avoid repeated processing
- Used by `AccentBackground` for gradient overlays

### AnimationConfiguration

**File**: `Sources/Kaset/Utilities/AnimationConfiguration.swift`

Standardized animation timing for consistent motion design:

| Animation | Duration | Curve | Used For |
|-----------|----------|-------|----------|
| `.standard` | 0.25s | `.easeInOut` | General transitions |
| `.quick` | 0.15s | `.easeOut` | Button feedback |
| `.slow` | 0.4s | `.easeInOut` | Panel reveals |

### AccessibilityIdentifiers

**File**: `Sources/Kaset/Utilities/AccessibilityIdentifiers.swift`

Centralized UI test identifiers organized by feature:

```swift
enum AccessibilityID {
    enum Player { static let playButton = "player.playButton" }
    enum Queue { static let container = "queue.container" }
    // ...
}
```

**Benefits**: Prevents string duplication, enables IDE autocomplete in tests.

### IntelligenceModifier

**File**: `Sources/Kaset/Utilities/IntelligenceModifier.swift`

SwiftUI modifier to hide AI features when unavailable:

```swift
.requiresIntelligence()  // Hides view if Apple Intelligence unavailable
```

Checks `FoundationModelsService.shared.isAvailable` and applies opacity/disabled state.

### RetryPolicy

**File**: `Sources/Kaset/Utilities/RetryPolicy.swift`

Exponential backoff for network retries:

```swift
try await RetryPolicy.execute(
    maxAttempts: 3,
    initialDelay: .seconds(1),
    shouldRetry: { ($0 as? YTMusicError)?.isRetryable ?? false }
) {
    try await client.fetchData()
}
```

## Performance Guidelines

This section documents performance patterns and optimizations used throughout the codebase.

### Network Optimization

**File**: `Sources/Kaset/Services/API/YTMusicClient.swift`

The API client uses an optimized `URLSession` configuration:

```swift
let configuration = URLSessionConfiguration.default
configuration.httpMaximumConnectionsPerHost = 6   // Connection pool size (HTTP/2 multiplexing is automatic)
configuration.urlCache = URLCache.shared          // HTTP caching
configuration.timeoutIntervalForRequest = 15      // Fail fast
```

### API Caching

**File**: `Sources/Kaset/Services/API/APICache.swift`

In-memory cache with TTL and LRU eviction:

| TTL | Endpoints |
|-----|-----------|
| 5 minutes | Home, Explore, Library |
| 2 minutes | Search |
| 30 minutes | Playlist, Song metadata |
| 1 hour | Artist |
| 24 hours | Lyrics |

**Design**:
- Pre-allocated dictionary capacity to reduce rehashing
- Periodic eviction (every 30 seconds) instead of per-write
- Stable cache keys using SHA256 hash of sorted JSON body

### Image Caching

**File**: `Sources/Kaset/Utilities/ImageCache.swift`

Thread-safe actor with memory and disk caching:

| Feature | Description |
|---------|-------------|
| Memory cache | 200 items, 50MB limit via `NSCache` |
| Disk cache | 200MB limit with LRU eviction |
| Downsampling | Images resized to display size before caching |
| Structured cancellation | Prefetch respects SwiftUI `.task` cancellation |

**Prefetch Pattern**:
```swift
// In view's .task modifier - cancellation is automatic when view disappears
await ImageCache.shared.prefetch(
    urls: section.items.prefix(10).compactMap { $0.thumbnailURL },
    targetSize: CGSize(width: 160, height: 160),
    maxConcurrent: 4
)
```

### SwiftUI View Optimization

#### Stable ForEach Identity

**Avoid** creating new array identity on every render:

```swift
// ❌ Bad: Array(enumerated()) creates new array identity
ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
    Row(item)
}

// ✅ Good: Direct iteration with stable id
ForEach(items) { item in
    Row(item)
}

// ✅ Good: Enumeration only when rank is needed (charts)
ForEach(Array(chartItems.enumerated()), id: \.element.id) { index, item in
    ChartRow(item, rank: index + 1)
}
```

#### Throttled UI Updates

For frequently changing values (e.g., playback progress at 60Hz), cache formatted strings:

```swift
// In PlayerBar
@State private var formattedProgress: String = "0:00"
@State private var lastProgressSecond: Int = -1

.onChange(of: playerService.progress) { _, newValue in
    let currentSecond = Int(newValue)
    if currentSecond != lastProgressSecond {
        lastProgressSecond = currentSecond
        formattedProgress = formatTime(newValue)  // Only 1x per second
    }
}
```

#### Task Cancellation

Cancel async work when views disappear or inputs change:

```swift
// In CachedAsyncImage
@State private var loadTask: Task<Void, Never>?

.task(id: url) {
    loadTask?.cancel()
    loadTask = Task {
        guard !Task.isCancelled else { return }
        image = await ImageCache.shared.image(for: url)
    }
}
.onDisappear {
    loadTask?.cancel()
}
```

### Memory Management

- **NSCache** for images responds to memory pressure automatically
- `DispatchSource.makeMemoryPressureSource` clears image cache on system warning
- Prefetch tasks are cancellable to prevent memory buildup during fast scrolling

### Profiling Checklist

Before completing non-trivial features, verify:

- [ ] No `await` calls inside loops or `ForEach`
- [ ] Long, scroll-critical lists of rich rows use `List`, not `ScrollView` + `LazyVStack`:
      a `LazyVStack` re-measures and re-renders the whole realised page every scroll frame, so
      scroll cost scales with each row's view-tree size — see [adr/0014](adr/0014-playlist-scroll-performance.md)
- [ ] Network calls cancelled on view disappear (`.task` handles this)
- [ ] Parsers have `measure {}` tests if processing large payloads
- [ ] Images use `ImageCache` with appropriate `targetSize`
- [ ] Search input is debounced (not firing on every keystroke)
- [ ] ForEach uses stable identity (avoid `Array(enumerated())` unless needed)
- [ ] Large lists use their own row view (not inline row builders in the parent body) so a
      parent update doesn't rebuild every visible row — see [adr/0014](adr/0014-playlist-scroll-performance.md)
- [ ] Rich rows in a `List` draw their highlight **full-bleed** at row level (negative
      `listRowInsets` — `List` itself insets each row's content by 8 pt a side on macOS 26 — plus an
      internal content inset). Right-clicking a row makes SwiftUI decorate
      the whole row — full-width fill plus a 2 pt accent outline — and that decoration cannot be
      removed (`selectionHighlightStyle = .none`, `focusRingType = .none` on the table/row/cell
      views, `deselectAll` and `.focusEffectDisabled()` all leave it in place). A highlight that
      is inset and rounded disagrees with it, so the row's own highlight has to occupy the same
      rectangle (see [adr/0014](adr/0014-playlist-scroll-performance.md))

## UI Design (macOS 26+)

The app uses Apple's **Liquid Glass** design language introduced in macOS 26.

### Glass Effect Patterns

| Component | Glass Pattern |
|-----------|---------------|
| `PlayerBar` | `.glassEffect(.regular.interactive(), in: .capsule)` |
| `Sidebar` | AppKit's `sidebarWithViewController:` material (no hand-rolled effect view) |
| `FullscreenPodcastView` top bar | `GlassEffectContainer` + `.glassEffect(.regular.interactive(), in: .circle)` (close, transcript toggle) and `.capsule` (volume); each label states its own `contentShape` so the whole glass takes the press, not the glyph in it ([ADR-0074](adr/0074-the-podcast-player-takes-the-bar-off.md)) |
| `QueueView` / `LyricsView` | `.glassEffectTransition(.materialize)` |

| Playlist/album header action row | `.buttonStyle(.glassProminent)` (Play) and `.buttonStyle(.glass)` (Shuffle, the secondary actions); the overflow "…" control is drawn by the row — `.buttonStyle(.plain)` + `.menuIndicator(.hidden)` + `.glassEffect(.regular.interactive(), in: .capsule)` on a labelled `Image` whose `.contentShape(.rect)` is what makes the whole 46 × 26 pt capsule clickable rather than just the glyph — because no menu or button style gives a `Menu` that look. See [ADR-0033](adr/0033-playlist-header-action-row.md) |

Search is the one place that opts out: its field and the completions under it are a single flat card
— a `controlBackgroundColor` fill, a hairline and a 14 pt corner — so the list reads as part of the
field rather than a second floating layer. The card grows downward as an overlay, leaving the page's
layout alone. See [ADR-0054](adr/0054-search-suggestion-list.md).

### Glass Effect Best Practices

1. **Use `GlassEffectContainer`** to wrap multiple glass elements
2. **Use `.glassEffectTransition(.materialize)`** for panels that appear/disappear
3. **Use `@Namespace` + `.glassEffectID()`** for morphing between states
4. **Avoid glass-on-glass** — don't apply `.buttonStyle(.glass)` to buttons already inside a glass container
5. **Reserve glass for navigation/floating controls** — not for content areas

## Foundation Models (Apple Intelligence)

Kaset integrates Apple's on-device Foundation Models framework for AI-powered features. See [ADR-0005: Foundation Models Architecture](adr/0005-foundation-models-architecture.md) for detailed design decisions.

### Architecture Overview

```
User Input (natural language)
    │
    ▼
┌─────────────────────────────────────────────────┐
│ FoundationModelsService                         │
│  → Check availability                           │
│  → Create session with tools                    │
└─────────────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────────────┐
│ LanguageModelSession                            │
│  → Parse input to @Generable type               │
│  → Call tools for grounded data                 │
│  → Return structured response                   │
└─────────────────────────────────────────────────┘
    │
    ▼
┌─────────────────────────────────────────────────┐
│ Execute Action                                  │
│  → MusicIntent → PlayerService                  │
│  → QueueIntent → PlayerService queue methods    │
│  → LyricsSummary → Display in UI                │
└─────────────────────────────────────────────────┘
```

### Key Components

| Component | Location | Purpose |
|-----------|----------|---------|
| `FoundationModelsService` | `Sources/Kaset/Services/AI/` | Singleton managing AI availability and sessions |
| `@Generable` Models | `Sources/Kaset/Models/AI/` | Type-safe structured outputs (`MusicIntent`, `LyricsSummary`, etc.) |
| Tools | `Sources/Kaset/Services/AI/Tools/` | Ground AI responses in real catalog data |
| `AIErrorHandler` | `Sources/Kaset/Services/AI/` | User-friendly error messages |
| `RequiresIntelligenceModifier` | `Sources/Kaset/Utilities/` | Hide AI features when unavailable |

### AI Tools

Tools ground AI responses in real data from the YouTube Music catalog, preventing hallucination.

**MusicSearchTool** (`Sources/Kaset/Services/AI/Tools/MusicSearchTool.swift`)

Searches the YouTube Music catalog for songs, artists, and albums:

```swift
@Generable
struct MusicSearchResult {
    let songs: [SongResult]
    let artists: [ArtistResult]
    let albums: [AlbumResult]
}
```

**QueueTool** (`Sources/Kaset/Services/AI/Tools/QueueTool.swift`)

Provides access to the current playback queue for AI-driven queue management:

- Returns current queue contents
- Used by `QueueIntent` for natural language queue manipulation
- Enables commands like "remove duplicates" or "play upbeat songs next"

### @Generable Models

Type-safe structured outputs for AI responses:

| Model | File | Purpose |
|-------|------|---------|
| `MusicIntent` | `Sources/Kaset/Models/AI/MusicIntent.swift` | Parsed user commands (play, pause, search, etc.) |
| `LyricsSummary` | `Sources/Kaset/Models/AI/LyricsSummary.swift` | Lyrics explanation with themes and mood |
| `PlaylistChanges` | `Sources/Kaset/Models/AI/PlaylistChanges.swift` | Queue refinement operations |

### AI Features

| Feature | Trigger | Model Used |
|---------|---------|------------|
| Command Bar | ⌘K | `MusicIntent`, `MusicQuery` |
| Lyrics Explanation | "Explain" button in lyrics view | `LyricsSummary` |
| Queue Management | Natural language in command bar | `QueueIntent` |
| Queue Refinement | Refine button in queue view | `QueueChanges` |

### Best Practices

1. **Token Limit**: 4,096 tokens per session. Chunk large playlists, truncate long lyrics.
2. **Streaming**: Use `streamResponse` for long-form content (lyrics explanation).
3. **Tools**: Always use tools to ground responses in real data—prevents hallucination.
4. **Graceful Degradation**: Use `.requiresIntelligence()` modifier to hide unavailable features.
5. **Error Handling**: Use `AIErrorHandler` for user-friendly messages.

## UI Components

This section documents key SwiftUI views and their integration patterns.

### QueueView

**File**: `Sources/Kaset/Views/QueueView.swift`

Right sidebar panel displaying the playback queue:

- Shows "Up Next" header with shuffle/clear actions
- Displays queue items with drag-to-reorder support
- AI-powered "Refine" button for natural language queue editing
- Uses `.glassEffect(.regular.interactive())` with `.glassEffectTransition(.materialize)`

**Integration**: Toggled via `PlayerService.showQueue`, placed outside `NavigationSplitView` in `MainWindow`.

### LyricsView

**File**: `Sources/Kaset/Views/LyricsView.swift`

Right sidebar panel displaying song lyrics:

- Reads `SyncedLyricsService` from the environment for the current `LyricResult`
- When `SettingsManager.syncedLyricsEnabled` is enabled, builds `LyricsSearchInfo` from the active track and requests synced lyrics first
- Falls back to `YTMusicClient.getLyrics(videoId:)` for plain YouTube Music lyrics when synced providers return `.unavailable`
- Starts 10 Hz WebView playback polling only while rendering `.synced` lyrics so line highlighting stays aligned without constant idle polling
- `SyncedLyricsDisplayView` auto-centers the current line and supports tap-to-seek
- Word-by-word karaoke wipe: `LyricsPlaybackClock` interpolates the 10 Hz samples into a display-rate position (absorbing sample jitter by changing rate, snapping on seeks, freezing on pause), `KaraokeFillModel` turns word timings into per-word fill windows and slices each word's window per character, and `KaraokeLyricsLineView` draws the dim base plus a bright copy masked to the *word's* own fill edge with a feathered glow, so the emphasis travels through a word as the edge does. Only the rows the highlight needs are redrawn per frame, so a line change is continuous; the same view renders the fullscreen lyrics. A syllable-timed line (a duet) carries three times the units of a word-timed one, so the Better Lyrics style draws a word's letters as one layer when they are within a quarter point of each other (`RichLyricsAnimation.sharedFloat`) and hands a word that has finished its swipe, pop, bloom and floats a constant display position instead of the clock (`renderTimeMs`), which is what keeps the many short units of a duet affordable
- The wipe's frame budget is bounded on purpose: each line's words are measured once (`KaraokeLineLayout`, memoized in `KaraokeLayoutCache`) so a frame is arithmetic on known widths, a word's text is drawn as **one run cut by a mask** rather than a run per character (a settled word is a single layer, and only the crest the edge is in is cut out of the word and drawn again above it — drawing the word as runs at their own origins stepped every character behind the edge by a pixel each time the wave moved), and rows redraw at the rate they need (`KaraokeFrameBudget` — 60 Hz for the line being sung, 30 Hz for a row that is on the clock but is not the one being sung, 20 Hz while paused or under Reduce Motion, and no frames at all on a sheet the fullscreen player covers or whose window is hidden, minimized or occluded, which takes its clock from the playback samples instead). A settled row draws nothing at all: its `TimelineView` is paused rather than removed
- The 10 Hz playback stream stops at the sheet: `LyricsClockReader` is the leaf that reads `PlayerService.currentTimeMs`, `isPlaying` and the fullscreen flag a sheet needs to know it is covered. The surface *around* a sheet does not change with playback, and reading the stream there rebuilt a panel's glass, a column's artwork and cards, and the fullscreen player's backdrop and controls ten times a second to hand a sheet a number only the sheet uses (`LyricsClockReaderTests`)
- Every line still being sung — usually one, two when a provider overlaps them (`KaraokeFillModel.activeLineIndices`), each drawn bright and filling — the line after the newest one *once its own first ramp is approaching* (`armBoundaryMs`, from its lead or backing words — before that it could only redraw the frame it already drew, since a row that has not started renders every word unsung), and the line that has just finished until its own content is settled (`KaraokeFillModel.isLiveRow` / `settleBoundaryMs` — the later of its declared end and the end of its last fill ramp) run on the display clock; every other row is handed a settled position by the *same* `KaraokeTimeSource` timeline, paused in place. The hand-off is therefore a value change in a subtree that keeps its identity rather than a replacement — SwiftUI does not animate a subtree it replaces, and the hand-off lands on the frame the departing line's own departure begins
- Nothing inside a lyric row is a hit-test target (`.allowsHitTesting(false)` on `KaraokeLyricsLineView`): the row owns the tap through its own content shape, and the per-word text layers and the masks cut out of them are otherwise responders that hit testing walks for every mouse move over a redrawing sheet — sampling the running app with the pointer over heavy lyrics puts that walk at the top of the profile, ahead of any drawing
- One row is the line being sung at a time, except where a provider puts two lines on the same stretch of time — both are then drawn being sung until the earlier one settles — and the baton passes on the newest line's **own first content** — `KaraokeFillModel.lineChanges(in:timing:)` builds, once per sheet, when each line takes the baton and when the sheet starts travelling to it; the highlight is the last change whose baton has passed and the scroll target is the last whose travel has started, so a playback sample only searches a list. The scroll is the only thing with a lead (`KaraokeTiming.scrollLeadMs`, Better Lyrics' own `0.5 s`), and it takes that whole lead to travel on the ease-out of `AppAnimation.lyricTravel`, so the row lands as its first word opens — where an earlier pass gave the *emphasis* that lead too, and the sheet showed two bright rows for half a second. A line change is a moment between two 10 Hz samples, so the sheet sleeps until it (`KaraokeChangeWakeUp` / `nextChangeMs`) instead of waiting for the next sample, which on a fast line meant the first word was already filling on a row that had not been made current yet. The departure leaves from a frame it had finished being sung on and animates on `AppAnimation.lyricEmphasis`. A row with nothing to sing never takes the baton off a row that is still sounding — the dots, and the shorter `♪` gap, are silence — and it waits for that row's lead *and* backing alike: a backing vocal can outlast the line it sits under, and Apple Music writes exactly that (a phrase whose onsets lie past its own paragraph's end), so the dots used to sit under a line that was plainly still being sung
- The characters being sung **lift rather than scale** (`KaraokeCrest.swell` — the crest is the run of characters the fill edge is in whose own fill lasts `KaraokeTiming.minimumCrestMs`, so the wave keeps the time a wave needs rather than fit inside one character's 60–90 ms slice — while the halo is the *word's* own `glowStrength`, because a character's slice of a word's window is far shorter than the halo's rise, so a per-character glow reads as no glow), by a fraction of a pixel at the peak: both envelopes are time-based and reach zero at their own unit's end, because SwiftUI re-rasterizes scaled text every frame (and snaps hardest as it returns to rest — 40 ms before the line ends, in the middle of the line's scale-down, which read as the line jumping in place), and because a glow that vanishes with its unit is a jump too. The lift is what forces the character under the edge to be cut out of the word's text: a translation moves a raster, and it is drawn only where its wave is over a quarter point of travel — the panel's 16 pt line at 0.55 emphasis is under half a device pixel and keeps the halo and the feathered edge instead of paying for two masks and a compositing group a frame
- Opening the sheet is a settle, not an animation: `settleScroll(using:)` reads the highlight from state (never from the playback time its task captured), repeats an unanimated jump until the lazy stack has materialized the target row (bounded by wall clock, not by iteration count), and holds `isSettling` so no *scroll* animation runs through the sheet's first paint
- A row's emphasis animation is **never conditional**: `isSettling` means only that the sheet is still being put in position. It used to also suppress the rows' emphasis spring to hide the pop-in of the sheet's first highlight, and that window restarts on every lyric-sheet replacement and stretches with main-thread load — so a line change inside it had its scale, opacity and drift applied in a single step, while the words kept animating (the fill is driven by the display clock, not by an implicit animation). The pop-in is gone at its source instead: the sheet seeds its highlight from the playback position it is handed, so the first frame is already correct and there is nothing to suppress (`LyricsEmphasisAnimationTests` renders the real panel in a window and follows the departing line's scaled width frame by frame)
- Lyrics a provider timed only as a whole **appear as a line** at their own start and then stay lit, rather than brightening across the line or faking word timings; they keep the same halo, which blooms in with them and settles
- "Explain" button triggers AI-powered `LyricsSummary` generation for either synced or plain lyrics
- Width: 280px, animated show/hide

**Integration**: Toggled via `PlayerService.showLyrics`, persists across all navigation states, and consumes playback time from `PlayerService.currentTimeMs`.

### WindowShell / WindowShellController

**File**: `Sources/Kaset/Views/WindowShell.swift`

The window's own layout, and the reason the toolbar's items land where a macOS app puts them:

- The window is the app's `NSWindow`, created by `AppDelegate.installMainWindow()` with `MainWindow` as its hosting controller's root view — no SwiftUI `Window` scene, so no SwiftUI window controller is behind the window and nothing but the app touches its toolbar (see [ADR-0030](adr/0030-appkit-window-shell.md))
- One `NSSplitViewController` with three panes — `NSSplitViewItem(sidebarWithViewController:)` for the navigation sidebar, a plain item for the page, `NSSplitViewItem(inspectorWithViewController:)` for the Now Playing column — each hosting SwiftUI; older designs nested a `NavigationSplitView` inside SwiftUI and laid the column beside it in an `HStack`
- Those two *named* items are what AppKit's standard `sidebarTrackingSeparator` / `inspectorTrackingSeparator` items discover and align to, which is what bounds the page's toolbar items by the column's divider (see [ADR-0030](adr/0030-appkit-window-shell.md)); SwiftUI exposes neither the items nor a placement for them
- The window's chrome is **the system's**, not an app-drawn band: an opaque `NSWindow` with `fullSizeContentView`, a transparent titlebar, `toolbarStyle = .unified` and no separator hairline. The panes run under the bar — the sidebar and inspector items are full height (`allowsFullHeightLayout = true`). AppKit draws the toolbar's item platters but, in windowed mode, no surface behind them, so the app supplies that one surface (`WindowBarBackdropView`: an `NSVisualEffectView` above the content and below the titlebar, with the **`.titlebar`** material — the material of a real titlebar; `.headerView` is for table headers and left the bar visually absent). The surface **spans the page column only** and ends on a hard, blurred edge: its rectangle is the page pane's (`band(pane:themeFrameHeight:)`), it follows that pane through divider drags and resizes, and the pointer is read inside it — so the navigation sidebar's material and the Now Playing column's artwork reach the window's top edge untouched by the bar, and their top edges do not raise it. It is shown by `WindowBarBackdropPolicy` while the pointer is in the band or the page has content under it, and only while the window's toolbar is visible, watched by KVO rather than on the next layout pass, which hiding the toolbar never causes; real fullscreen stays AppKit's own. The fullscreen Now Playing player does not hide the toolbar: it is a view above the content and above this surface, below the titlebar, and while it is up the shell hides the toolbar's **view** so the row draws nothing over it — the toolbar itself stays, because hiding it moves the three window buttons ([ADR-0072](adr/0072-fullscreen-player-in-the-window.md)). The podcast player covers the bar by the same rule, though it is drawn in the page tree: the shell hides the toolbar's view for it too, and the policy's `isCovered` takes this surface down, because the podcast player is *below* it rather than above ([ADR-0074](adr/0074-the-podcast-player-takes-the-bar-off.md)). The content signal is the page's **scroll position**, not the gesture: the controller follows the page's own scroll view (`pageScrollView(in:)`, the outermost and tallest in the column) through `NSView.boundsDidChangeNotification` on its clip view, so a scroll that ends, a pointer that leaves the window or another app becoming active does not put the bar away while content is still under it, and a page scrolled back to its top puts it away without waiting for a timer. The band is also the page column's **titlebar for dragging**: it is the view that receives the press and tracks the drag itself from the window origin plus the pointer's screen delta (with the system's double-click action and the window menu, and scrolling forwarded to the view beneath it), because a press that fell through to the page's SwiftUI content only dragged the window when that view happened to accept it — the flakiness that made the page's top edge unreliable while the sidebars, whose AppKit item views accept the drag, were fine. `NSWindow.performDrag(with:)` was tried first and did not move this window; the tracked drag is deterministic and is what a test can verify. It is inserted **below** the titlebar so the toolbar's items keep their clicks `WindowShellController.applyWindowChrome` re-asserts the window values whenever a layout pass finds something else. The earlier clear-sheet window and every other app-drawn band are withdrawn — see [ADR-0035](adr/0035-standard-window-chrome.md)
- AppKit owns the divider, its cursor, its clamping, the collapse animation and the width (`autosaveName`); the app states only whether the column is open and the width it opens at the first time, and reads a reader's collapse back off the item
- The **window's minimum width is the panes' own minimums plus the dividers**, never below the 900pt floor the app has always stated (`WindowShellLayout.minimumWindowWidth(tracksColumn:)`, written to the window by `WindowShellController` and stated again on `MainWindow`'s content so the two agree): 967 with the column closed, 1267 with it open. And a window narrower than its minimum is **grown** to it rather than left to crop (once, never shrinking, and never on a reader's divider drag). So a window *resize* never squeezes the page — a page squeezed below its own minimum is a page whose controls are cut off, and a split view cannot satisfy a requirement larger than its own width (what AppKit did with one was break a constraint and draw the page past the window's edge; `Shell overflow: …` reports it if it ever happens)
- A **divider drag is the one thing that trades page width for a sidebar's range**, and the shell states that as a second, lower floor: `WindowShellLayout.contentSqueezeWidth` (500) is the split item's `minimumThickness`, while `minContentWidth` (765) stays what the window's minimum is computed from. Stating the page's floor as the item's hard minimum instead left the side panes no room at the window's own opening width — at 1280 the Now Playing column's cap was 313 at best, and 293 with the navigation sidebar at its usual 220, under the column's own 300pt minimum — so its divider could not be dragged outward and a drag inward collapsed it (the column then had to be toggled back open). With the squeeze floor the column has its whole 300–560 range at the window's 1267 minimum; what remains capped is a **side pane** against the other (`WindowShellLayout.sidebarMaximum` / `inspectorMaximum`), so the three panes always add up to the split view
- `MainWindow.Layout.pageMinWidth` is the page's own minimum, **765**, measured rather than guessed: with the column open the split view sized itself to 200 + 765 + 300 — each pane at its own floor — and stayed there in a narrower window. The player bar is what needs it (`PlayerBar` lays out its controls in both hover states for exactly this reason)
- The navigation sidebar's surface is AppKit's again: `SidebarMaterialPane` hosts the sidebar's SwiftUI **inside** an `NSVisualEffectView` with the `.sidebar` material at `blendingMode = .withinWindow`, and `Sidebar`'s list hides its own background (`.scrollContentBackground(.hidden)`) — a standalone sidebar list otherwise paints an opaque background over whatever is behind it. `.behindWindow` was used while the window was a clear sheet to blur the desktop; with a standard opaque window it would only blur the window's own background, and the transparent window it required is what produced the band the app kept trying to fix
- The sidebar's rows are **tagged rows, not `NavigationLink`s**: the split view this shell replaced was the navigation container those links belonged to, and a link with no container left to navigate renders its label in the inactive style — the rendered ink measures 0.498 grey against 0.000 for a tagged row, whatever `foregroundStyle` the label is given. The page has always been driven by the list's own `selection` binding, so nothing was lost (`Sidebar.navigationRow(_:)`), and `WindowShell`'s `Sidebar ink:` line measures the rendered result
- The sidebar's content also draws in a **vibrant** appearance, so its labels state literal colours: `.primary` *is* `labelColor`, which `VibrantLight`/`VibrantDark` resolve to a lower-alpha colour (black @ 0.70 against `Aqua`'s 0.85). The appearance cannot be overridden from inside the pane, so `Sidebar.rowForeground(for:)` names the colour — and the icons carry `PackageResourceLookup.brandAccent` while the labels stay neutral, the way Apple Music tints its sidebar glyphs. `SidebarBackingStyleConfigurator` keeps each source-list row's emphasis in step with the window's key state, which is what the row's selection highlight draws with; `Sidebar surface rows:` publishes the appearance and the resolved label colour. The row's **emphasis is also re-stated after every first-responder change** (`Coordinator.repairEmphasis`), because AppKit's own rule is not the app's: the list un-emphasises the selected row the moment it stops being the window's first responder — which a page can cause on a key window by focusing a control of its own — and the highlight then draws in the dimmed, unemphasised style. Measured in the running app with `SearchView`'s focus-on-appear: `rowEmph=true effEmph=true` with a red pill (21609 red pixels) before the page appeared, `rowEmph=false effEmph=false` with a grey one (0 red) after. Both the emphasis rule and the window's key state are facts about a **window**, so the coordinator installs its observations from `BackingView.viewDidMoveToWindow` — `makeNSView`/`updateNSView` run with the view not yet in one, and installing from there left the sidebar observing nothing at all
- `WindowToolbarController` installs the app's own `NSToolbar` (deferred one main-actor turn; a recreated shell controller takes over the toolbar this app already installed, since `NSToolbar.delegate` is weak). Its item list is stated **before** the toolbar goes into the window, so the window is never left with a toolbar that has no items in it. The item list has to be the app's *and* the object has to be the app's, which is why the window is AppKit's: on a SwiftUI-owned window, SwiftUI's window controller rewrote the toolbar's items from its own content every constraint pass, and replacing that toolbar made its `updateToolbarIfNeeded` throw out of `removeObserver:forKeyPath:` inside a constraint pass (`+[NSApplication _crashOnException:]`, `SIGTRAP`)
- The page's **back control is the app's** (`WindowToolbarItem.back`), a plain bordered chevron, with the page's **name as plain text beside it** (`WindowToolbarItem.pageTitle`, a hosted label broken out of the chevron's glass capsule by a fixed space). Taking SwiftUI's toolbar back takes SwiftUI's back button with it — that item (`com.apple.SwiftUI.navigationStack.back`) is the *only* thing SwiftUI's toolbar carried, so a pushed page was left with the page's other controls and no way back: "the other buttons are there but the back button disappears". So a page's stack publishes whether it can be popped, and how (`PageNavigationModel`), through `PageNavigationStack` — a `NavigationStack` that takes the page's own path binding and adds nothing else, so everything that pushes into it is unchanged. The control is drawn only while `canGoBack`, and `goBack()` refuses to run an action that outlived its page. The window's own title stays hidden in every state — including across the fullscreen player's exit — so no stale visible title can ever hold the back control's slot again
- That control leads the page's region — and to do so, the **window title gives the slot up** (`WindowShellController.applyTitleVisibility`). AppKit draws the title as a flexible view at the *leading* edge of the region right of the sidebar's tracking separator, and lays the region's items out after it, so an item's place in `WindowToolbarItems.identifiers` cannot put it at that edge. Measured in a reproduction of this window (1240pt, the app's item order): with the title visible the first page item sat at x=740, immediately left of the Ask AI button and the page's own controls; with the title hidden it moved to x=224 — the region's leading edge. So the title is hidden while the page has a back control (verified in the running app: the back item renders at x=244, right of the sidebar's divider at ~204–244) and restored when the page is a root. A hidden toolbar is not something the rule un-hides: the fullscreen Now Playing state hides both, and it is `MainWindow.updateWindowTitleVisibility`'s state, not the shell's
- The page's name is **plain text, not a control**: `WindowToolbarItem.pageTitle` is hosted in an unbordered item, so AppKit draws none of its Liquid Glass behind it. Where the name *leads* the page's region — a root page, with no back control ahead of it — it carries a 12pt leading inset (`WindowToolbarItems.pageTitleLeadingInset`); AppKit lays the first item almost against the sidebar's divider (measured at 3.5pt), which read as the title hanging off the page's left edge
- The window's **title is the shell's** (`PageTitleModel` → `WindowShell.windowTitle` → `window.title`): no shell-hosted page states `.navigationTitle`, which is toolbar-managed content SwiftUI's window controller would answer by replacing the window's toolbar. See [ADR-0034](adr/0034-shell-owned-window-title.md). The toolbar is still **re-taken** whenever anything else puts its own in the window (`WindowShellController.observeToolbarTakeover`) — it used to be SwiftUI's window controller on every navigation (a page stating a `navigationTitle` as the reader opened an album or a playlist, and `window.toolbar = nil` on the way back) — KVO on `NSWindow.toolbar` (there is no notification for it) plus a restored install on the next main-actor turn; each restore is logged (`Toolbar replaced, restoring the app's: …`) The window is then left with a titlebar holding no sidebar toggle, no page controls and no Now Playing toggle — the "the bar on top disappears and the sort/search icons are gone" report — until something re-states the app's, which used to be the next layout or appearance pass. KVO on `NSWindow.toolbar` (there is no notification for it) plus a restored install on the next main-actor turn; each restore is logged (`Toolbar replaced, restoring the app's: …`)
- **The page's stack hides SwiftUI's back button** (`.navigationBarBackButtonHidden(true)`, stated once on the stack's content in `PageNavigationStack`). The back control the reader uses is the app's (`WindowToolbarItem.back`); SwiftUI's own is what makes it install a one-item toolbar on every push and take the window's toolbar away entirely (`window.toolbar = nil`) on every pop. A window without a toolbar loses its 52pt top inset, so the whole page jumped up for the turn the takeover observer needed to re-take it — the flicker on every push into, and pop out of, an artist or album page. Removing `.navigationTitle` was not enough: the back button alone causes the replacement (`WindowToolbarTakeoverTests` drives the real shell through a push and a pop)

### WindowPageToolbar / PlaylistToolbarControls

**File**: `Sources/Kaset/Views/WindowPageToolbar.swift`

How a page's own controls (search, sort, refresh) get into the window's titlebar, bounded by the Now Playing column's divider:

- The page *publishes* them (`PageToolbarModel.contribute`, retracted by id on disappearance), kept as a stack so popping a destination falls back to the still-mounted root's entry underneath instead of leaving the popped page's controls (or nothing) behind
- The window renders the contribution as **one hosted `NSToolbarItem`** (`NSHostingView`, `sizingOptions: [.intrinsicContentSize]`) placed before the inspector tracking separator, and updates it in place as the page changes; the order that puts it there is `WindowToolbarItems.identifiers`, covered by `WindowToolbarTests`
- The hosted controls read the page's model **during a render of the toolbar's tree**, which is what keeps the titlebar field and the page's list in step — so the state they share lives on the model (`PlaylistDetailViewModel.searchText`, `isRefreshing`; `LibraryViewModel`/`HistoryViewModel.isRefreshing`) rather than in the page's `@State`. A manual refresh is a *background* refresh, so `loadingState` cannot say whether one is running: `isRefreshing` is why the flag exists. The refresh control shows an indeterminate spinner while one runs (a restarted `repeatForever` spin juddered through every load, because the hosted view re-renders on each window update), the playlist toolbar reserves the sort menu's slot before the detail loads so the item never resizes mid-load, and the toolbar controller only re-renders a hosted view when what it draws changed
- Nested pages publish too (`LibraryView` → `PlaylistDetailView`), so the titlebar follows the page on screen rather than the sidebar selection

### NowPlayingSidebarView

**File**: `Sources/Kaset/Views/NowPlayingSidebarView.swift`

The artwork-first right sidebar, the alternative to the two panels above (see [ADR-0029](adr/0029-now-playing-sidebar.md)):

- The window's third pane, laid out by `WindowShell`'s `NSSplitViewController` as an **inspector** item (300–560pt, draggable divider, remembered width) rather than a card floating over the content; see [ADR-0030](adr/0030-appkit-window-shell.md) and `WindowShell.swift`. Its item states `canCollapse = false`, so a divider drag **stops at the minimum** (and a double click on the divider does nothing) — AppKit's own rule for a collapsible item is to collapse it on either gesture, which read as the column breaking at the width where it is still useful. The resize range is kept at every window width by `WindowShellLayout.contentSqueezeWidth`, the page width a divider drag may trade away (`WindowShellDividerTests` drives the real split view)
- The collapse toggle is the window toolbar's last item in **both** states, and always at the window's trailing edge: while the column is closed it is the last member of the page region's right-aligned run — behind the same flexible space that pushes the page's own controls, because a separate item after that run was only as far right as whatever preceded it, which on a page with no controls and no Ask AI button is the page's name — and while the column is open it is the trailing control of the toolbar's *inspector* region, pushed there by its own flexible space (`WindowToolbarItems`) — so it is never drawn on the column. It used to move into the column's top-trailing corner when opened; that put a small glyph in the band the cover art owns, and the column has no interactive view over its backdrop any more. The toolbar item carries an explicit target (the shell's `toggleNowPlayingColumn()`, AppKit's animated inspector toggle with the item's `canCollapse` enabled for that call — it is the only way a user collapses the column) rather than `target = nil`
- The navigation sidebar sits on `SidebarMaterialPane` (see `WindowShell`), which hosts it inside AppKit's sidebar material; `Sidebar` no longer wraps its `List` in a `GlassEffectContainer` either, since nothing in it uses a glass effect, and its rows name their own colours because that material puts the content in a vibrant appearance where `labelColor` is dimmed- The column's **own header is the toolbar's**: while one of its pages is open, `WindowToolbarItem.sidebarHeader` leads the region above the column and draws the back chevron plus the page's name (`NowPlayingSidebarToolbarHeaderView`, from `NowPlayingSidebarPage.toolbarTitle`). The pages used to draw that header themselves, just below the window's toolbar — but the band is the window's chrome, so nothing can be laid out in it, and each page carried a strip of empty column above its first row while the toggle was the band's only content. With the header stated as a toolbar item the pages begin at the top of the column, and the back control is AppKit's to hit-test rather than text drawn on the backdrop
- The column's contents are sized from the *current* layout, never from a remembered one: `ShellPane` hands the pane's size down from a `GeometryReader` (same layout pass as the frame the divider is moving), and the embedded `QueueSidePanelView` fills its width with its AppKit table sizing its column from the scroll view's own width in `viewDidLayout` — a width passed down from SwiftUI state is one pass behind the divider, which is what made a drag look like the contents were tearing away
- Chosen by `SettingsManager.nowPlayingSidebarEnabled` (on by default; a reader who never touched the setting has no stored key and gets the sidebar, one who turned it off keeps the classic panels and their own presentation state). `SettingsManager.nowPlayingSidebarWidth` is only the width the column opens at the first time — `NSSplitView.autosaveName` owns it after that, and the app never writes a width. With the setting on, the column is **open when the app launches** (`PlayerService.init` sets `nowPlayingSidebarPage = .overview`, before the window reads it), so the choice of design is the choice of what the window opens with; the column has a "Nothing playing" state, so it is safe on the transport's first, empty frame
- One column, three pages (`NowPlayingSidebarPage`): the `overview` *is* the column — cover art edge to edge at the top, title and artist under it, a three-line lyric window with the line being sung in the middle, and the next song, with the cover fixed and those rows scrolling over it on a feathered copy of the wash ([ADR-0058](adr/0058-now-playing-overview-scrolls-over-its-cover.md)) — and the two sections open `lyrics` (the shared `SyncedLyricsDisplayView` sheet plus `LyricsSourceFooter`, whose trailing edge carries the page's refresh control — refreshing means "search again for this song", which is what the provider line right under the sheet is about) and `queue` (the classic `QueueSidePanelView` with its header and card chrome suppressed, whose rows open their context menu through `DraggableTableView.menu(for:)` and whose playing row is locked in place — `PlayerService.reorderMovesPlayingRow`)
- The three-line window is that *same* sheet in a 116pt window (`allowsScrolling: false`, faded at the edges), so the karaoke wipe, the emphasis, the pause dots and the centering are the panel's; the empty and loading states are the shared `LyricsStateView`, so both surfaces say the same thing
- A **podcast episode** gets the transcript in that card's place: `PodcastTranscriptView` — the same rows, chapter headings and follow-the-spoken-paragraph behaviour as the fullscreen podcast experience, drawn in the sidebar's own style — behind a card that is **collapsed to its header** until the reader opens it. A transcript paragraph is long, so drawing a preview there would clutter the overview; nothing is drawn and nothing is fetched until the card is opened, its open window is 280pt (`NowPlayingSidebarLayout.transcriptPanelHeight`) and seeks on a click, and a new episode closes it. Songs keep the lyric card unchanged
- The column's background is a blurred copy of the cover (`NowPlayingSidebarBackground`), washing down into the window background and running to the window's top edge: the pane reaches behind the toolbar, so the artwork and its wash are genuinely *behind* the titlebar rather than below it, and both are `.allowsHitTesting(false)` (a `Color` in a background is hit-testable, and an invisible layer over the toolbar band swallowed clicks aimed at what was beneath it) — the visual layers stay inert, and the media's controls — the cover's invisible switch and the video toggle — are drawn in front of the scrolling rows by `NowPlayingSidebarMediaControls`, trimmed to the part of the media the rows have not reached, because a scroll view takes every click in its bounds; the switch's top edge starts below the toolbar band (the column's `topInset`), and clicking the artwork flips between the still cover and the animated canvas — a session choice (`CanvasService.isCanvasVisible`) the fullscreen artwork's own invisible switch shares, and one that exists only while a canvas is resolved and did not fail to load; the lyric window and up-next row sit in translucent `NowPlayingSidebarCard` glass so the colours show through, and each card is one click target — `onTap` adds a simultaneous tap over the card's whole glass rect (shape taken after its padding, so it is the card's bounds and not its ink), so the card's padding, empty space and the gaps in its lyric window open it too while the header, the up-next row and the lyric rows keep their own clicks; the page is opened once because `expand(to:)` ignores the page already open
- The artwork crossfades to the track's animated canvas with the fullscreen player's readiness rule (first *rendered* frame, never "item is ready"); `CanvasService` lookups are cache-backed, so the sidebar and the fullscreen player share one lookup per track
- Owns one lyrics lookup on its root so the window and the sheet share it — a page change never looks like a new track and never re-searches

- Each card **opens into its page by growing**: the card's rect (its own 16pt corners and all) is the window a masked shape grows into the column, while the page is drawn at its final size from the first frame and only uncovered — so the page never re-lays out and the two are never crossfaded as different views. The column draws its own copy of the page state (`presentedPage`), one update behind the app's, so no frame can show a new page before the window it lives in has been prepared; the geometry comes from the cards' own measurements (`onGeometryChange` into `NowPlayingSidebarCardWindows`), because a card's y is a function of the artwork's height, the title's lines and the scroll position. See [ADR-0051](adr/0051-now-playing-card-expansion.md)

**Integration**: Hosted as the inspector pane of `WindowShell` (see [ADR-0030](adr/0030-appkit-window-shell.md)); shown via `PlayerService.nowPlayingSidebarPage`, and the transport's lyrics/queue buttons and ⌘L follow whichever design is enabled (`isLyricsPanelActive` / `isQueuePanelActive`).

### LyricsSurfaceViews

**File**: `Sources/Kaset/Views/LyricsSurfaceViews.swift`

What every lyric surface says when it has no sheet to draw, shared by `LyricsView` and the Now Playing sidebar so the two cannot drift apart: `LyricsStateView` (loading with the provider being searched, no track, no lyrics — `compact` changes only type size), `LyricsSourceFooter` (provider credit and the community-variant picker) and `LyricsSearchingCaption` (the "still searching" shimmer).

### CommandBarView

**File**: `Sources/Kaset/Views/CommandBarView.swift`

Spotlight-style command palette triggered by ⌘K:

- Natural language input parsed via `MusicIntent`
- Shows suggestions and action previews
- Supports commands: play, pause, skip, search, queue management
- Floating overlay with glass effect

**Trigger**: `@Environment(\.showCommandBar)` environment key.

### ToastView

**File**: `Sources/Kaset/Views/ToastView.swift`

Temporary notification overlay for user feedback:

| Toast Type | Duration | Purpose |
|------------|----------|---------|
| Success | 2s | Action completed (e.g., "Added to library") |
| Error | 3s | Action failed with message |
| Info | 2s | Informational feedback |

**Usage**: Managed via environment or direct state binding.

### SharedViews

**Directory**: `Sources/Kaset/Views/SharedViews/`

Reusable components used across the app:

| Component | Purpose |
|-----------|---------|
| `ErrorView` | Standardized error display with retry button |
| `LoadingView` | Skeleton loading states |
| `SkeletonView` | Shimmer placeholder for loading content |
| `EqualizerView` | Animated bars for "now playing" indicator |
| `HomeSectionItemCard` | Card component for carousel items |
| `HomeFeedCollectionView` | Home's feed as one `NSCollectionView` with orthogonal shelf sections and pure AppKit cards (see [ADR-0084](adr/0084-home-appkit-card-grid.md)) |
| `HomeCardView` | A Home card as one layer-backed `NSView`, one recycled item per card (see [ADR-0084](adr/0084-home-appkit-card-grid.md)) |
| `PodcastFeedCollectionView` | The podcasts page's shelves in the same shape, with a mixed-width shelf group (see [ADR-0050](adr/0050-podcast-shelf-feed.md)) |
| `ShelfFeedCollectionView` | The `NSCollectionView` both feeds use: document sizing and shelf scroll appearance; `ShelfFeedScrollView` carries the page-edge fade as an overlay, not a mask |
| `InteractiveCardStyle` | Hover/press effects for cards |
| `NavigationDestinationsModifier` | Centralized navigation destination handling |
| `ShareContextMenu` | Context menu for sharing content, aligned to the row or card's `ShareAnchor` (see [ADR-0080](adr/0080-share-popover-anchors.md)) |
| `ShareAnchor` | Row/card bounds the native share picker claims and aligns to |
| `StartRadioContextMenu` | Radio controls: context menu items for a song, plus the playlist/album radio action (see [ADR-0033](adr/0033-playlist-header-action-row.md)) |
| `SongActionsHelper` | Common song action handlers |
| `AnimationModifiers` | Reusable animation view modifiers |

### PlayerBar

**File**: `Sources/Kaset/Views/PlayerBar.swift`

A floating capsule-shaped player bar at the bottom of the content area:

```
┌─────────────────────────────────────────────────────────────┐
│  ◀◀  ▶  ▶▶  │  🎵 [Thumbnail] Song Title - Artist  │  🔊━━━ │
└─────────────────────────────────────────────────────────────┘
         ↑                      ↑                        ↑
    Playback              Now Playing              Volume
    Controls               Info                   Control
```

**Implementation**:
```swift
GlassEffectContainer(spacing: 0) {
    HStack {
        playbackControls
        Spacer()
        centerSection  // thumbnail + track info
        Spacer()
        volumeControl
    }
    .glassEffect(.regular.interactive(), in: .capsule)
}
```

**Key Points**:
- Uses `GlassEffectContainer` to wrap glass elements
- `.glassEffect(.regular.interactive(), in: .capsule)` for the liquid glass look
- Only shows functional buttons (no placeholder buttons)
- Thumbnail and track info in center section

### PlayerBar Integration

The `PlayerBar` is drawn **once**, by the window's content pane, and every page only reserves its band:

```swift
// PagePaneController (the content split item's view controller)
pageView  // the page's NSHostingView, filling the pane
barView   // PlayerBar's NSHostingView, pinned to the bottom, height PlayerBar.bandHeight

// In HomeView, LibraryView, SearchView, PlaylistDetailView, …
.safeAreaInset(edge: .bottom, spacing: 0) { PlayerBar.reservedBand }
```

**Why the bar is not the page's** ([ADR-0055](adr/0055-page-push-pop-slide.md)). It used to be: every page
attached its own with `safeAreaInset`, inside its stack, because an inset on the stack outlives a push and
every destination page brought a bar of its own — the "two bars stacked one above the other" report,
measured as `green@568 … red@620` for the inset on the stack against `green@568` for the inset on the
root page. A page's bar is part of the page, though, so when the page gained the system's push/pop slide it
slid away with it — reported as "it works but the playerbar is in the animation". A `CATransition` moves the
whole layer, so the bar cannot be pinned inside one: it had to leave the page.

The bar is a **sibling** of the page's hosting view, so the transition never covers it. The page still
fills the pane behind the bar, which keeps its own background — an artist page's accent gradient included —
under the bar's glass, and each page's inset still belongs *inside* its stack, so a pushed page reserves the
band too. The band is `PlayerBar.bandHeight` (52pt capsule + 12pt under it), stated in one place.

The bar's SwiftUI is a new root, so it inherits nothing from the window: `MainWindow` states the objects it
reads (`PlayerService`, `WebKitManager`, `LibraryViewModel`, `CastService`) where it builds it.

### Sidebar

**File**: `Sources/Kaset/Views/Sidebar.swift`

Clean, minimal sidebar with only functional navigation:

```
┌──────────────────┐
│ 🔍 Search        │  ← Main navigation
│ 🏠 Home          │
├──────────────────┤
│ Library          │  ← Section header
│ 🎵 Playlists     │  ← Functional items only
└──────────────────┘
```

**Design Principles**:
- Only show items that have implemented functionality
- Remove placeholder items (Artists, Albums, Songs, Liked Songs, etc.)
- Use standard SwiftUI `List` with `.listStyle(.sidebar)`

### Persistent UI Elements

UI elements that must remain visible across all navigation states (like the lyrics sidebar) should be placed **outside** the `NavigationSplitView` hierarchy in `MainWindow`:

```swift
// MainWindow.swift
var mainContent: some View {
    HStack(spacing: 0) {
        NavigationSplitView { ... }  // Sidebar + detail navigation

        // Lyrics sidebar OUTSIDE navigation - persists across all pushed views
        LyricsView(...)
            .frame(width: playerService.showLyrics ? 280 : 0)
    }
}
```

**Why?**
- Views pushed onto a `NavigationStack` replace content *inside* the stack
- If a sidebar is inside the stack, pushed views won't see it
- Placing persistent elements outside the navigation hierarchy ensures they remain visible regardless of navigation state

**Pattern**: Global overlays/sidebars → `MainWindow` level, outside `NavigationSplitView`

### @available Attributes

All UI components require macOS 26.0+ for Liquid Glass:

```swift
@available(macOS 26.0, *)
struct PlayerBar: View { ... }

@available(macOS 26.0, *)
struct MainWindow: View { ... }
```
