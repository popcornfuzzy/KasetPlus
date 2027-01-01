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

While the model downloads the working pill has a round Pause icon button (`pause.fill`). Pause
cancels the file download with URLSession resume data (`cancel(byProducingResumeData:)`); the service
keeps the resume data and the progress in memory, moves to
`VocalSeparationService.Phase.modelDownloadPaused`, and the pill shows "Download paused", the held
percentage and a round Resume icon button (`play.fill`). Resume calls
`VocalSeparationModelStore.download` again with that resume data, which continues the first file
still missing through `downloadTask(withResumeData:)`; files already on disk are skipped after their
checksum check. When URLSession gives no resume data the file starts again from zero. Stopping with
the vocal button or quitting deletes the resume data (the finished files stay on disk). A file on
disk whose checksum fails is deleted and downloaded again, so a quit in the middle of a download
cannot leave a bad model behind.

The model lives in a folder named after its whole spec — the pinned revision plus a digest of the
repository, file paths, sizes and checksums (`VocalSeparationModelStore.versionName`). After an
app update that changes the model in any way, the new folder is not installed yet, so the app asks
to download again, and `VocalSeparationModelStore.removeOutdated()` (called at start-up and before
a download) deletes every other folder under `Models`, so the old ~200 MB model does not stay on
disk. An install from the older unversioned layout is adopted only when its weights match the
pinned checksum; otherwise it is deleted too.

The model is loaded into memory on the first press of the button, from the cached `.mlmodelc`, and
is never loaded at start-up. After separation stops the service holds it in memory for 10 minutes
(`VocalSeparationService.modelRetentionSeconds`), so turning the balance back on within that time
skips the load; a button press during the hold cancels it. The hold ends sooner — at once — when
macOS reports elevated memory pressure (`kern.memorystatus_vm_pressure_level` is warning or
critical; checked every 2 s). The hold starts when the balance stops, on cancel or error, on a
track change during live capture, and on the downloaded-stream path as soon as the whole track is
separated. No timer runs when the button was never pressed. Measured on
a 10-core Apple Silicon laptop: a load from the cached `.mlmodelc` takes 0.10–0.11 s (0.05 s warm)
and adds ~205 MB resident; the first inference adds ~215 MB more and takes ~0.6 s (0.3 s after
that). Releasing the model frees its object and drops resident memory from ~595 MB to ~310 MB with
a ~174 MB baseline. Because a load is about a tenth of a second, there is no separate "loading"
state: the wait the pill already shows is the first segment's inference, which takes about 2 s.

The host-side maths (`HTDemucsDSP`) is a Swift port of what Demucs does around the network —
`_spec` (reflect-padded, normalized 4096-point STFT, periodic Hann, hop 1024, bins 0..<2048),
`_ispec` of the frequency branch added to the time branch, and `apply_model`'s overlapping
segments (a quarter overlap, triangular crossfades, centred zero padding of short edges) — taken
from Demucs's own MIT source (`demucs/htdemucs.py`, `demucs/spec.py`, `demucs/apply.py`). The
instrumental is the song less the vocals stem, so at balance 0.5 the sum of both stems is the song
itself.

### Licensing

The separation code must be redistributable with Kaset+ (GPL-3.0-or-later). The Swift DSP port
is based only on Meta's Demucs source (MIT); the notices are in `THIRD-PARTY-NOTICES.md`. The
Core ML conversion is fetched at runtime and not distributed with the app; its Hugging Face card
labels it MIT. The weights themselves come from Meta's Demucs, and the Demucs author has stated
that the pretrained weights are not covered by the MIT license and are for scientific purposes
(`facebookresearch/demucs` issue #327). That position is recorded in `THIRD-PARTY-NOTICES.md` and
the README; the app never bundles the weights, and users download them explicitly.

Core ML is one chunk at a time (about 0.4 s per segment on an Apple Silicon Mac after warm-up).

### Live capture (default): the WebView's own audio, with a delay

The default source is now a prototype that takes the audio from the WebView itself, with no
network request: `VocalSeparationLive` starts a `AudioProcessTap` over WebKit's helper processes
(the same tap the Cast feature uses, without muting them), resamples the tap's 48 kHz stereo float
buffers to 44.1 kHz with a band-limited windowed-sinc chunk resampler (`VocalLiveResampler`),
and streams overlapping
HTDemucs segments from `VocalLivePCMBuffer` into the track's `VocalStemStream` as soon as the page
has played the audio each segment needs. Page Web Audio capture was tried first and gives only
zeros in WKWebView (`createMediaElementSource` on the MSE video), so the process tap is the
working route. While the page plays audibly the samples are scaled by 1 / app volume; once
element volume is the inaudible 0.001, they are scaled by 1000. A muted tap stops delivering audio,
so `muteWhenTapped` stays false and the WebView's tiny volume is what silences it.

HTDemucs needs a whole 7.8 s segment before it can output anything, and inference takes about
2.4 s on the test Mac, so the separated audio can never be at the live position: it trails the page
by `VocalSeparationService.liveDelaySeconds` (12 s: one segment, inference and margin). The page's
clock and progress are moved back by that delay while the live mix plays: `PlayerService` has a
`webViewClockOffsetMs` that the lyric poll (`LYRICS_TIME`) subtracts from `currentTimeMs` and
`applyObservedPlaybackState` subtracts from `progress`, so the lyrics, progress bar and engine clock
all describe the delayed audio. The page has to keep playing for the tap to capture it, so it is
made inaudible the moment live capture starts: the listener hears nothing while the first delayed
segment fills, and the visible clock, lyrics and progress are held at the stop position with a
clock offset that grows from zero to `liveDelaySeconds` (no run ahead and no jump back). The working pill says so ("Starting vocal balance…" — the song is paused and starts again in about 12
seconds). The fill never holds the song silent on a capture that cannot produce audio: a paused page is
not captured at all, and a capture that delivers no frames for `liveCaptureStallSeconds` (2.5 s) or only
digital silence for `liveSilenceWindowSeconds` (3 s, the signature of a tap without the system audio
recording permission) or still has no usable stems after `liveFillTimeoutSeconds` (30 s) is stopped, the
page gets its own sound and clock back, and the downloaded-stream path takes over. The fill follows the
page through the lyric poll, which a surface with no synced lyrics stops, so the fill starts the poll
again whenever reports stop for 500 ms; and only a fresh report can count as a seek, because a stopped
poll repeats the last position while the song plays. When the first segment and the delay are ready the offset is the full delay, capture gain
is the 0.001 level and the engine starts at capture frame 0 from the stop position, so the song
continues where it stopped. Live separation writes the stem cache when a capture that began at the
start of the track stops, once it has separated (nearly) the whole track: a capture that ended
early or began mid-song is not saved, so the cache never holds a partial song. The next play of
that track then takes the cached-stems path and starts without the 12-second fill. A tap that cannot start
falls back to the download path; a seek at any time, while live capture waits or while the mix
plays, stops the current capture, clears the clock offset to the new page position and starts a
new capture from there; the page stays inaudible and the clock holds at the seek position until
that capture has its first delayed segment ready, then the mix takes over with the offset and the
listener's balance. Live separation that falls behind the clock holds the mix for up to two
seconds while it catches up, and only then turns the balance off and restores the WebView's sound
(its clock offset is removed). Changing track stops the live mix early (the page ends while the
delayed mix is still playing the last seconds). The mode is a Settings > Lyrics choice ("Vocal Balance Audio"):
`SettingsManager.vocalSeparationAudioSource` defaults to live capture, and `.download` restores
the downloaded-stream path below; that path and the stem cache are unchanged. The setting is read
when vocal balance starts, so a change applies to the next activation without a restart.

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

- the hidden WebView keeps playing, silenced to an inaudible element volume of `0.001` (not
  muted and not zero), so its position, queue, lyrics and the system Now Playing stay
  authoritative. WebKit pauses media it sees as silent when the app is inactive, which stopped the
  song the moment the window lost focus; at `0.001` the page counts as audible and nothing is heard.
  YouTube's volume API is not called in that mode (it rounds the level to zero); the observer's
  volume enforcement holds the element at the tiny level;
- the two stems live in one `VocalStemStream` — locked `[Float]` buffers filled range by range —
  rendered by an `AVAudioSourceNode` on one `AVAudioEngine`, with the balance gains applied per
  sample and the main mixer for the app's volume;
- a 150 ms loop (`VocalSeparationService.syncPlayback`) compares the engine's position with
  `PlayerService.currentTimeMs`, follows play/pause, and mirrors app-volume changes onto the engine
  while keeping the WebView silent. The WebView reports time about ten times a second, so
  `VocalPlaybackClock` extrapolates from the last report instead of using the stale number (a late
  report looked like drift and made the stems jump). The stems are only re-seeked when the error
  stays above 400 ms on two ticks in a row, and the loop restarts the lyrics poll if a lyrics view
  stopped it, because the poll is the clock;
- if the play position moves ahead of the separated range (a seek during background separation),
  the WebView is unmuted and the engine pauses until the stems reach that position again; the
  WebView is muted again when they do;
- leaving the fullscreen player or changing the track turns the balance off and restores the
  WebView's volume; a failure on the engine's side also restores it.

The UI is the right-edge pill of the fullscreen player (`VocalBalanceControl`): a vertical liquid
Glass capsule holding the vocal balance button and the exit button. It hides after three still
seconds and comes back on any pointer movement; it stays while separation is working. When the
balance is on, the slider opens to the left of the pill, drawn like the iOS Control Center volume
slider (a vertical capsule that fills from the bottom, masked by its track capsule so the fill
never sticks out past the rounded ends). It runs from 0 (music only, bottom) through 0.5
(original mix) to 1 (vocals only, top): on each side of the centre one stem stays at full level
while the other fades (`VocalBalanceGains`). The centre snaps within ±0.04 and is marked by a small
semi-transparent white dot (no shadow) that hides while the slider rests on it; a double-click
snaps the slider back to the original mix. Crossing the edge of the snap zone in either direction,
or double-clicking back onto it, gives one `HapticService.sliderSnap()` tap through the Force Touch
trackpad. A new song resets the balance to the centre, because the
slider belongs to one song. The pill and the slider sit in one `GlassEffectContainer` with a 5 pt
seam between them, and the slider materialises in place rather than sliding across the pill.

The download question is not a system alert: it is an inline glass notice beside the pill, built
like the other notices (error, working), with the text on top and the two capsule buttons under
it filling its width. The notice's corners are concentric with the buttons': the 28 pt buttons
have 14 pt corners, so with a 12 pt padding the notice's corner is 26 pt. The pill holds the close
button above the vocal button. While the model downloads (and while the song separates) the
working pill itself is the progress bar: a white fill sweeps its capsule from the leading end
with the percentage beside the label. The fill is the pill's background under the label, so the
glass shows it; the part not filled is clear, so the working pill keeps the same dark glass
background as every other pill. (An overlay over `.glassEffect` sits under the glass and is not
visible; a non-clear background on the whole pill lights the glass all over.)

The control can be looked at on its own in the Xcode Canvas: the `#Preview` in
`Views/SharedViews/VocalBalancePreviewCanvas.swift` shows the real `VocalBalanceView` over a
blurred backdrop with a driver for every phase (off, downloading, paused, preparing, separating,
active, error), a “Model installed” switch for the inline download notice (its Download button
runs a simulated download that fills the pill, and Pause and Resume hold and continue it), and a
stem-gain readout. It needs no model, stems or network, and its slider is the real one (drag,
double-click).

### Cache

When separation completes, the stems are written once per track to
`Application Support/Kaset/VocalSeparation/Stems/<modelVersion>/<videoId>/` as stereo 44.1 kHz
Apple Lossless (`vocals.caf`, `instrumental.caf`), so revisiting a track turns the balance on at
once (the files are read back into a stem stream whose samples are all available). The folder is
keyed by `VocalSeparationModelStore.versionName`, so a changed model never plays the old model's
stems; at start-up `VocalSeparationStemCache.removeOutdated()` deletes stem folders of other model
versions (and the unversioned layout from before) the same way the model store deletes outdated
models.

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
