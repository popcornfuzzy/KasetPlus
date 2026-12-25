# Kaset+

<img src="docs/logo-reveal-banner.webp" alt="Kaset Logo Reveal Banner" width="100%"> 

A native macOS YouTube Music client built with Swift and SwiftUI.

This is a fork of [Kaset made by sozercan](https://github.com/sozercan/kaset) that removes the option to watch YouTube videos completely, focusing solely on music playback and also add some additional features like the add to playlist button in the player bar and a fullscreen view for lyrics.

<img src="docs/screenshot.webp" alt="Kaset Screenshot" width="100%">

<img src="docs/lyrics-animation.webp" alt="Lyrics Animation" width="100%">

## Features

| Feature | What it does |
| --- | --- |
| **Song ↔ video matching** | A music video plays as its song-only version with proper album art; the video is one click away in the miniplayer or Picture in Picture. |
| **Karaoke lyrics** | Line- and word-synced lyrics, cached after the first play, plus a fullscreen lyrics player. |
| **Queue** | View, reorder, shuffle, and clear it from the side panel. |
| **Add to playlist** | Add the current track to any playlist straight from the player bar. |
| **Background audio & sleep timer** | Keeps playing with the window closed; pauses after 5–60 minutes from the Playback menu. |
| **Explore, Radios, Library, History** | New releases, moods & genres, and stations built from any song or artist; your playlists, liked songs, and everything you played. |
| **Podcasts** | Episodes with progress, transcripts, and a fullscreen episode player. |
| **System integration** | Now Playing in Control Center, media keys, Force Touch feedback on the player controls. |
| **Discord Rich Presence** | Track, artists, artwork, progress, and buttons on your profile. |
| **Google Cast** | Send audio to Chromecast and other Cast devices. |
| **Last.fm** | Scrobbles with an offline queue, so dropped connections lose nothing. |

## Requirements

- macOS 26.0 or later
- [Google](https://accounts.google.com) account

## Installation

### Download

Download the latest release from the [Releases](https://github.com/popcornfuzzy/KasetPlus/releases) page.


**Note:** The app is not signed.
If you downloaded the app manually, you can clear extended attributes (including quarantine) with:
> ```bash
> xattr -cr /Applications/Kaset.app
> ```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup, architecture, and coding guidelines.

We welcome AI-assisted contributions! You can submit traditional PRs or **prompt requests** — share the AI prompt that generates your changes, and maintainers can review the intent before running the code. See the [AI-Assisted Contributions](CONTRIBUTING.md#ai-assisted-contributions--prompt-requests) section for details.

## License

Kaset+ is licensed under the [GNU General Public License v3.0](LICENSE) (or any later version). It is a fork of [Kaset](https://github.com/sozercan/kaset); the original MIT notice for the code inherited from it is retained at the end of the [LICENSE](LICENSE) file, and the fork's own copyright is stated at the top of it.

Third-party code included under its own license is listed in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md), including the MIT-licensed [Kawarp](https://github.com/better-lyrics/kawarp) shader pipeline ported for the fullscreen player's animated backdrop and the MIT-licensed [Braccato](https://github.com/better-lyrics/braccato) word renderer ported for the Better Lyrics and Braccato lyrics animation styles.

The optional vocal separation feature ports the signal processing of Meta's [Demucs](https://github.com/facebookresearch/demucs) (MIT) and downloads a Core ML conversion of its HTDemucs model on demand. The model weights are not part of the app or this repository; the Demucs author states they are provided for scientific purposes only. See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md#model-weights) for the details.

## Disclaimer
Kaset is an unofficial application and not affiliated with YouTube or Google Inc. in any way. "YouTube", "YouTube Music" and the "YouTube Logo" are registered trademarks of Google Inc.

Kaset does not host, upload, or distribute any music, videos, or other media. It plays streams directly from YouTube Music, just like the official website. It does not bypass DRM, and Premium-only features like higher audio quality still require your own YouTube Music Premium subscription.
