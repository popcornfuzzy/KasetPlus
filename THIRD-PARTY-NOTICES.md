# Third-Party Notices

Kaset+ is licensed under the GNU General Public License v3.0 or later. This
file lists the third-party works included in it, under their own licenses.

## Braccato

The Better Lyrics and Braccato word animation styles in
`Sources/Kaset/Models/RichLyricsAnimation.swift`,
`Sources/Kaset/Models/LyricsAnimationStyle.swift`,
`Sources/Kaset/Models/KaraokeFillModel.swift`,
`Sources/Kaset/Models/LyricsPlaybackClock.swift`,
`Sources/Kaset/Views/SharedViews/RichLyricsWordView.swift`,
`Sources/Kaset/Views/SharedViews/KaraokeLyricsLineView.swift` and
`Sources/Kaset/Views/SyncedLyricsDisplayView.swift` are Swift ports of
Braccato's word renderer (`@braccato/core` 1.22.0) and the Braccato demo's
styles and timing. The constants, curves, timing offsets and long-word rules
come from that project.

- Project: https://github.com/better-lyrics/braccato
- Demo: https://braccato.boidu.dev
- License: MIT

```
MIT License

Copyright (c) 2025 Better Lyrics

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Kawarp

The animated fullscreen backdrop in `Sources/Kaset/Views/WarpedArtworkBackdrop.swift`
is a Metal port of Kawarp's rendering pipeline and shaders (tint, Kawase blur,
domain warp and output passes).

- Project: https://github.com/better-lyrics/kawarp
- License: MIT

```
MIT License

Copyright (c) 2026 Better Lyrics

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.
THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## webgl-noise (simplex noise)

Kawarp's domain-warp shader uses the 2D simplex noise function from Ashima
Arts' `webgl-noise`, which is also included in the port above.

- Project: https://github.com/ashima/webgl-noise
- License: MIT

```
Copyright (C) 2011 by Ashima Arts (Simplex noise)
Copyright (C) 2011-2016 by Stefan Gustavson (Classic noise and others)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:
The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

## HTDemucs (vocal separation model)

The optional vocal separation feature downloads and runs the HTDemucs source-separation
model: Hybrid Transformer Demucs by Simon Rouard, Francisco Massa and Alexandre Défossez
(Meta AI), https://github.com/facebookresearch/demucs, MIT. The Core ML conversion is
`TrevorJS/htdemucs-CoreML` (MIT), fetched on demand from Hugging Face and pinned to a
revision and a SHA-256 checksum (see `VocalSeparationModelStore`). The signal processing
around the model follows the same STFT, magnitude and segment-overlap maths published in
Meta's Demucs (MIT) and, for the browser pipeline, Better Lyrics Composer.

```
MIT License

Copyright (c) Meta Platforms, Inc. and affiliates.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
