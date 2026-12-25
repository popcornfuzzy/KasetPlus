# ADR-0081: Vocal Separation for the Fullscreen Lyrics

## Status

Accepted

## Context

Better Lyrics Composer separates the vocals from the music in the browser with Meta's HTDemucs
model (`facebookresearch/demucs`, MIT), run through ONNX Runtime Web, and lets the reader balance
the two stems while syncing lyrics. Kaset's fullscreen lyrics should offer the same: a button in
the lyrics panel with a slider that balances music against vocals.

Four things shape the design:

1. **The model is not shipped.** HTDemucs is about 200 MB and is a one-time tool, so it is
   downloaded on demand and cached in `Application Support/Kaset/VocalSeparation/Models`.
2. **The Browser stack does not carry over.** Composer's model host
   (`models.composer.betterlyrics.org`) does not resolve, and Microsoft's ONNX Runtime Swift
   package is currently removed from GitHub. Core ML is native, needs no third-party dependency,
   and runs the same model.
3. **Kaset has no audio file of its own.** Playback is DRM-protected inside the hidden WebView.
4. **The WebView owns the clock.** Lyrics, seek, queue and the progress bar all follow the page.

## Decision

### Model: HTDemucs on Core ML, downloaded on demand

Use the MIT-licensed Core ML conversion of HTDemucs (`TrevorJS/htdemucs-CoreML`), pinned to one
revision. Its graph is the real-valued core of Demucs: one 7.8 s stereo segment at 44.1 kHz in
(`mix [1,2,343980]`, `spec [1,4,2048,336]`), the time and frequency branches of all four stems out
(`time [1,8,343980]`, `freq [1,16,2048,336]`). The model runs on the CPU and GPU (`.cpuAndGPU`):
HTDemucs is unstable on the Neural Engine.

The package is three files (manifest, model program, weights). They are downloaded one by one from
Hugging Face into an `.mlpackage` directory, the weights are checked against their pinned SHA-256,
and Core ML compiles the package once to a sibling `.mlmodelc`. The first press of the button asks
for the download; it is never part of the app bundle.

The host-side maths (`HTDemucsDSP`) is our own Swift port of what Demucs does around the network —
`_spec` (reflect-padded, normalized 4096-point STFT, periodic Hann, hop 1024, bins 0..<2048),
`_ispec` of the frequency branch added to the time branch, and `apply_model`'s overlapping
segments (a quarter overlap, triangular crossfades, centred zero padding of short edges). It follows
the same constants and layout as Composer's `demucs-spec.ts`, `stft.ts`, `chunker.ts` and
`demucs-postprocess.ts`. The instrumental is the song less the vocals stem, so at balance 0.5 the
sum of both stems is the song itself.

Core ML is one chunk at a time (about 0.4 s per segment on an Apple Silicon Mac after warm-up).

### Audio: the `player` endpoint, decoded natively

Kaset asks the `player` endpoint for the highest-bitrate `audio/mp4` format (`itag 140`) and decodes
it with `AVAssetReader` straight to 44.1 kHz stereo `Float32`. This needs no extra permission and no
waiting for the song to play.

Since 2026 YouTube requires a proof-of-origin (GVS PO) token for the mobile clients' URLs: without
one, `googlevideo` serves only the first ~1 MB (about a minute of audio) and answers HTTP 403 past
that point. The `visionOS` client (`VISIONOS`, client id 101) needs no token and answers with plain
`url` formats that serve the whole file; it needs the visitor data from the first (`ANDROID`)
response. `YTMusicClient.getAudioStreamURL(videoId:)` therefore asks `ANDROID` first for the visitor
data and the fallback URL, then `VISIONOS` for the stream, and falls back to the mobile URL if the
visionOS response has no format (for example a video it cannot play). Parsing lives in
`VocalSeparationAudioSource`; `swift run api-explorer stream <videoId>` shows the formats each
client offers and whether ranges past 1 MB answer.

The stream is fetched in 1 MB pieces with the `range` query parameter (what the web player itself
uses) and the visionOS user agent. A refused piece asks `getAudioStreamURL` for a fresh stream URL
and is tried again (up to four times); when the stream still refuses, the bytes already received are
kept, so a track cut short separates as far as it goes instead of failing outright.

### Separation: segments as they finish

HTDemucs is not causal: it needs whole 7.8 s segments. But its segments overlap by a quarter, so the
moment one segment is done, every sample before the next segment's start is final. `HTDemucsDSP`
hands each finished range to the service, which appends it to the track's in-memory stem stream, so
the mix starts playing after about two segments instead of after the whole track; separation runs
about 20× faster than real time and finishes in the background while the song plays.

### Playback: engine stems on the WebView's clock

While vocal balance is on:

- the hidden WebView keeps playing, muted with `setVolume(0)`, so its position, queue, lyrics and
  the system Now Playing stay authoritative;
- the two stems live in one `VocalStemStream` — locked `[Float]` buffers filled range by range —
  rendered by an `AVAudioSourceNode` on one `AVAudioEngine`, with the balance gains applied per
  sample and the main mixer for the app's volume;
- a 150 ms loop (`VocalSeparationService.syncPlayback`) compares the engine's position with
  `PlayerService.currentTimeMs`, follows play/pause, re-seeks the stems when they drift by more
  than 180 ms, and mirrors app-volume changes onto the engine while keeping the WebView silent;
- if the play position moves ahead of the separated range (a seek during background separation),
  the WebView is unmuted and the engine pauses until the stems reach that position again; the
  WebView is muted again when they do;
- leaving the fullscreen player or changing the track turns the balance off and restores the
  WebView's volume; a failure on the engine's side also restores it.

The slider runs from 0 (music only) through 0.5 (original mix) to 1 (vocals only): on each side of
the centre one stem stays at full level while the other fades (`VocalBalanceGains`).

### Cache

When separation completes, the stems are written once per track to
`Application Support/Kaset/VocalSeparation/Stems/<videoId>/` as stereo 44.1 kHz Apple Lossless
(`vocals.caf`, `instrumental.caf`), so revisiting a track turns the balance on at once (the files
are read back into a stem stream whose samples are all available).

## Consequences

### Positive

- No new dependency: Core ML and `AVAudioEngine` are system frameworks.
- The model is fetched once, verified, and reused; the download prompt is the only first-run step.
- The balance turns on after the first segments, not after the whole track; separation finishes in
  the background and seeking ahead falls back to the original WebView sound until the stems arrive.
- DRM playback stays untouched: the WebView remains the single clock and queue owner.

### Negative

- Audio is fetched from YouTube's `player` endpoint outside the WebView, so a future change to the
  client formats or the proof-of-origin rules can break or shorten separation; the
  `api-explorer stream` probe is the first check.
- The unauthenticated stream can still be cut short (HTTP 403 after ~1 MB); the received part is
  separated as far as it goes, and the rest of the song falls back to the WebView's sound.
- Only the `audio/mp4` (AAC) formats are accepted; a response offering only opus/webm would need a
  different decoder.
- The audio is fetched unauthenticated, so a track that requires sign-in to stream cannot be
  separated (the WebView still plays it).
- Stems and audio live in memory while vocal balance is on (four `Float` buffers for the stems, plus
  the separation working set), a few hundred megabytes for a long track.
- Stems are cached without a size cap (about 30–40 MB per track), and the model is about 200 MB
  on disk plus its compiled copy.
- While the balance is on, audible playback comes from the engine, not the WebView; a very large
  drift between the two or a failed engine start falls back to the WebView's own sound.
