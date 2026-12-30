# Architecture Decision Records

This directory contains Architecture Decision Records (ADRs) for the Kaset project.

## What is an ADR?

An ADR is a document that captures an important architectural decision made along with its context and consequences. ADRs help:

- **Preserve context** for why decisions were made
- **Onboard new team members** faster
- **Avoid repeating discussions** about past decisions
- **Document trade-offs** considered during design

## Format

Each ADR follows this format:

```markdown
# ADR-NNNN: Title

## Status
[Proposed | Accepted | Deprecated | Superseded by ADR-XXXX]

## Context
What is the issue that we're seeing that is motivating this decision?

## Decision
What is the change that we're proposing and/or doing?

## Consequences
What becomes easier or more difficult because of this change?
```

## Index

| ADR | Title | Status |
|-----|-------|--------|
| [0001](0001-webview-playback.md) | WebView-Based Playback | Accepted |
| [0002](0002-protocol-based-services.md) | Protocol-Based Service Design | Accepted |
| [0003](0003-modular-api-parsers.md) | Modular API Response Parsers | Accepted |
| [0004](0004-streaming-foundation-models.md) | Streaming Responses for Foundation Models | Accepted |
| [0005](0005-foundation-models-architecture.md) | Foundation Models Architecture | Accepted |
| [0006](0006-swift-testing-migration.md) | Swift Testing Migration | Accepted |
| [0007](0007-sparkle-auto-updates.md) | Sparkle Auto-Updates | Accepted |
| [0008](0008-nonisolated-network-helpers.md) | Nonisolated Network Helpers for MainActor Classes | Accepted |
| [0009](0009-prompt-request-workflow.md) | Prompt Request Workflow | Accepted |
| [0010](0010-airplay-fix.md) | Fix AirPlay for WebView-Based Playback | Superseded by ADR-0015 |
| [0011](0011-scrobbling-support.md) | Scrobbling Support (Last.fm) | Accepted |
| [0012](0012-synced-lyrics-architecture.md) | Synced Lyrics Provider Architecture | Accepted |
| [0013](0013-like-status-coalescing.md) | Coalesced, Cancellable Like/Dislike Rating Pipeline | Accepted |
| [0014](0014-playlist-scroll-performance.md) | Playlist Scroll Performance | Accepted |
| [0015](0015-chromecast-audio-casting.md) | Google Cast Support via Local Audio Streaming | Accepted |
| [0016](0016-strings-files-as-localization-source-of-truth.md) | `.lproj` String Files as the Localization Source of Truth | Accepted |
| [0017](0017-podcast-fullscreen-transcript.md) | Fullscreen Podcast Experience with YouTube Transcript | Accepted |
| [0018](0018-karaoke-lyrics-animation.md) | Karaoke Lyrics Animation (Word-by-Word Fill) | Accepted |
| [0019](0019-release-pipeline-and-appcast-publication.md) | Release Pipeline and Appcast Publication | Accepted |
| [0020](0020-queue-automix-tuning-chips.md) | Server-Driven Automix Tuning Row in the Queue | Accepted |
| [0021](0021-betterlyrics-provider.md) | BetterLyrics Provider and Shared TTML Parser | Accepted |
| [0022](0022-per-provider-lyrics-settings.md) | Per-Provider Lyrics Settings with Priority and Status | Accepted |
| [0023](0023-playlist-search-and-sort.md) | Whole-Playlist Search and Server-Synced Playlist Sorting | Accepted |
| [0024](0024-unison-provider.md) | Unison Community Lyrics Provider | Accepted |
| [0025](0025-background-vocals.md) | Background Vocals in the Shared Lyrics Model | Accepted |
| [0026](0026-fullscreen-key-routing.md) | Fullscreen Player Key Routing | Accepted |
| [0027](0027-stable-code-signing-identity.md) | Stable Code Signing Identity for Distributed Builds | Accepted |
| [0028](0028-song-video-variant-matching.md) | Song/Video Variant Matching | Accepted |
| [0029](0029-now-playing-sidebar.md) | Now Playing Sidebar (Artwork-First Right Sidebar) | Accepted |
| [0030](0030-appkit-window-shell.md) | AppKit Window Shell (Split View + App-Owned Toolbar) | Accepted |
| [0031](0031-window-model-and-player-surface-ownership.md) | Window Model and Single-Owner Player Surface | Partially superseded by ADR-0065 |
| [0032](0032-two-singer-lyrics.md) | Two Singers in Synced Lyrics (Opposite Turns) | Accepted |
| [0033](0033-playlist-header-action-row.md) | Playlist/Album Header Action Row (Primary Actions + One Overflow Menu) | Accepted |
| [0034](0034-shell-owned-window-title.md) | Shell-Owned Window Title (No `navigationTitle` in the Shell) | Accepted |
| [0035](0035-standard-window-chrome.md) | System-Owned Window Chrome (Opaque Window, Transparent Titlebar) | Accepted |
| [0036](0036-lyrics-word-animation-styles.md) | Selectable Word-by-Word Lyrics Animations | Accepted |
| [0037](0037-in-page-track-changes.md) | In-Page Track Changes Instead of Watch-Page Navigations | Accepted |
| [0038](0038-pinned-media-session-actions.md) | Pinned Media Session Actions (and No Native Now Playing Claim) | Accepted |
| [0039](0039-discord-rich-presence.md) | Discord Rich Presence | Accepted |
| [0041](0041-hand-queued-run.md) | The Hand-Queued Run (Spotify-Style Two-Tier Queue) | Accepted |
| [0042](0042-like-status-authority.md) | One Authority per Question: Where the Transport's Like Status Comes From | Accepted |
| [0043](0043-playlist-page-cache.md) | A Stored Page per Playlist, Shown Before the Network Answers | Accepted |
| [0044](0044-unison-voting.md) | Voting on Unison Lyrics | Accepted |
| [0045](0045-horizontal-row-edge-fade.md) | Softened Horizontal Row Edges (Masked Edge Fade) | Accepted |
| [0046](0046-home-native-shelf-feed.md) | Native Shelf Feed (NSCollectionView) | Card layout superseded by ADR-0084 |
| [0047](0047-apple-artist-logos.md) | Artist Wordmark Logos from Apple Music | Accepted |
| [0048](0048-search-result-ranking.md) | Search Results Follow YouTube Music's Order | Accepted |
| [0049](0049-window-content-sizing.md) | The Window and Its Panes Never Size Themselves from Content | Accepted |
| [0051](0051-now-playing-card-expansion.md) | A Card Opens into a Page by Growing | Accepted |
| [0052](0052-delta-updates.md) | Delta Updates in the Appcast Feed | Accepted |
| [0054](0054-search-suggestion-list.md) | The Search Suggestion List | Accepted |
| [0055](0055-page-push-pop-slide.md) | The Page Push/Pop Slide (and the Bar That Left the Pages) | Accepted |
| [0056](0056-overlapping-word-timed-lines.md) | Overlapping Word-by-Word Lines | Accepted |
| [0057](0057-album-a-now-playing-track-opens.md) | The Album a Now-Playing Track Opens | Accepted |
| [0058](0058-now-playing-overview-scrolls-over-its-cover.md) | The Now Playing Overview Scrolls Over Its Cover | Accepted |
| [0059](0059-lyrics-match-identity.md) | A Lyrics Match Must Be the Same Recording | Accepted |

| [0061](0061-localization-strategy.md) | Localization Strategy (String Catalogs) | Superseded by ADR-0016 |
| [0062](0062-musixmatch-rich-sync-lyrics.md) | Musixmatch Rich-Sync Lyrics Provider | Accepted |
| [0063](0063-album-canvas.md) | Album Canvas in Fullscreen Now Playing | Accepted |
| [0064](0064-player-webview-preload-and-loading-strip.md) | Player WebView Preload and the Player Bar Loading Strip | Accepted |
| [0065](0065-sidebar-video-replaces-mini-player.md) | Sidebar Video Replaces the Mini Player | Accepted |
| [0066](0066-offscreen-app-harness.md) | The App as an Offscreen Value (`KasetHarness` and `--probe`) | Accepted |
| [0068](0068-comments-in-the-now-playing-sidebar.md) | Comments Belong to the Video, and the Column Reads Them Lazily | Accepted |
| [0069](0069-observation-read-list-crash.md) | The Observation Read-List Crash (`_AccessList.addAccess`) | Accepted |
| [0071](0071-player-page-always-has-a-host.md) | The Player Page Always Has a Host | Accepted |
| [0072](0072-fullscreen-player-in-the-window.md) | The Fullscreen Player Is a View in the Window, Under Its Titlebar | Accepted |
| [0073](0073-a-hidden-window-is-still-the-players-window.md) | A Hidden Window Is Still the Player's Window | Accepted |
| [0074](0074-the-podcast-player-takes-the-bar-off.md) | The Podcast Player Takes the Bar Off by the Music Player's Rule | Accepted |
| [0075](0075-comment-writes-and-gifs.md) | Comment Writes and Read-Only GIFs Stay on the Music Host | Accepted |
| [0076](0076-lyrics-pause-when-window-is-hidden.md) | Lyrics Pause When Their Window Is Hidden or Occluded | Accepted |
| [0077](0077-playlist-header-artwork-cache.md) | The Playlist Header Cover Reads from the Cache | Accepted |
| [0078](0078-fullscreen-player-window-drag.md) | The Fullscreen Player Drags the Window Through the App's Own Titlebar Drag | Accepted |
| [0079](0079-core-animation-karaoke-renderer.md) | The Classic Karaoke Wipe on Core Animation Layers | Accepted |
| [0080](0080-share-popover-anchors.md) | Share Popovers Align to Their Row or Card | Accepted |
| [0081](0081-vocal-separation.md) | Vocal Separation for the Fullscreen Lyrics | Accepted |
| [0082](0082-fullscreen-track-artwork-swap.md) | The Fullscreen Artwork Swap Is One Two-Cover Sequence | Accepted |
| [0084](0084-home-appkit-card-grid.md) | Home Cards as Pure AppKit Collection-View Items | Accepted |
| [0085](0085-sidebar-update-banner.md) | Sidebar Update Card | Accepted |
