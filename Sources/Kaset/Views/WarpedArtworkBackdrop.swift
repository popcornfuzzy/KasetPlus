import AppKit
import MetalKit
import SwiftUI

/// The fullscreen player's animated backdrop, a Metal port of Kawarp (better-lyrics/kawarp, MIT):
/// the cover is tinted and Kawase-blurred once on a 128×128 texture, then every frame simplex-noise
/// domain warping moves those large blurred colour fields. The artwork's own colours are kept.
/// Rendering pauses while the player is closed; Reduce Motion shows one still frame.
///
/// Portions derived from Kawarp (Copyright (c) 2026 Better Lyrics) and webgl-noise
/// (Copyright (C) 2011 Ashima Arts; Copyright (C) 2011-2016 Stefan Gustavson), both MIT.
/// The full license texts are in THIRD-PARTY-NOTICES.md.
@available(macOS 26.0, *)
struct WarpedArtworkBackdrop: View {
    let url: URL?
    let fallbackURL: URL?
    let identity: String?
    let targetSize: CGSize
    let isPresented: Bool
    let reduceMotion: Bool
    /// Non-zero while the fullscreen cover slide runs. The crossfade to a new cover waits for the
    /// slide and then follows its pace, so backdrop and covers change together.
    let slideToken: Int

    @State private var artwork: CGImage?

    var body: some View {
        WarpedArtworkMetalView(
            artwork: self.artwork,
            isAnimating: self.isPresented && !self.reduceMotion,
            slideToken: self.slideToken
        )
        .task(id: "\(self.url?.absoluteString ?? "nil")|\(self.identity ?? "nil")") {
            await self.loadArtwork()
        }
    }

    @MainActor
    private func loadArtwork() async {
        for candidate in Self.candidates(url: self.url, fallbackURL: self.fallbackURL) {
            guard !Task.isCancelled else { return }
            guard let image = await ImageCache.shared.image(for: candidate, targetSize: self.targetSize) else { continue }
            guard !Task.isCancelled else { return }
            if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                self.artwork = cgImage
                return
            }
        }
    }

    private static func candidates(url: URL?, fallbackURL: URL?) -> [URL] {
        var candidates: [URL] = []
        if let url {
            candidates.append(contentsOf: url.highQualityThumbnailCandidates)
            candidates.append(url)
        }
        if let fallbackURL {
            candidates.append(contentsOf: fallbackURL.highQualityThumbnailCandidates)
            candidates.append(fallbackURL)
        }
        var seen: Set<String> = []
        return candidates.filter { seen.insert($0.absoluteString).inserted }
    }
}

// MARK: - Metal view

@available(macOS 26.0, *)
private struct WarpedArtworkMetalView: NSViewRepresentable {
    let artwork: CGImage?
    let isAnimating: Bool
    let slideToken: Int

    func makeCoordinator() -> KawarpRenderer {
        KawarpRenderer()
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 30
        view.enableSetNeedsDisplay = false
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isPaused = true
        context.coordinator.configure(view)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.update(
            view: view,
            artwork: self.artwork,
            isAnimating: self.isAnimating,
            slideToken: self.slideToken
        )
    }
}

/// Port of Kawarp's pipeline: tint → 8 Kawase blur passes on a 128×128 texture when the image
/// changes, then per frame domain warp → output (vignette, saturation, dithering).
@available(macOS 26.0, *)
@MainActor
private final class KawarpRenderer: NSObject, MTKViewDelegate {
    private static let blurSize = 128
    private static let blurPasses = 8
    /// The cover slide's duration and ease: the backdrop's crossfade to a new cover uses the same
    /// ones, so both arrive at the same beat.
    private static let transitionDuration: CFTimeInterval = 0.55
    /// How long a ready new cover waits for a slide to start before the backdrop changes on its own.
    private static let slideWaitGrace: CFTimeInterval = 0.15

    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var samplerState: MTLSamplerState?

    private var tintPipeline: MTLRenderPipelineState?
    private var blurPipeline: MTLRenderPipelineState?
    private var warpPipeline: MTLRenderPipelineState?
    private var outputPipeline: MTLRenderPipelineState?

    private var blurA: MTLTexture?
    private var blurB: MTLTexture?
    private var albumA: MTLTexture?
    private var albumB: MTLTexture?
    private var warpTexture: MTLTexture?

    private var uploadedImage: CGImage?
    private var hasAlbum = false
    private var currentAlbumIndex = 0
    private var previousAlbumIndex = 0
    private var transitionStart: CFTimeInterval = 0
    private var isTransitioning = false
    /// A new cover that is uploaded but not shown yet.
    private var pendingAlbumSince: CFTimeInterval?
    /// The slide token last seen, and when the running slide started.
    private var lastSlideToken = 0
    private var slideStartTime: CFTimeInterval = 0

    private var isAnimating = false
    private var startTime = CACurrentMediaTime()

    func configure(_ view: MTKView) {
        guard let device = view.device else { return }
        self.device = device
        self.commandQueue = device.makeCommandQueue()

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        self.samplerState = device.makeSamplerState(descriptor: samplerDescriptor)

        guard let library = try? device.makeLibrary(source: Self.shaderSource, options: nil) else { return }
        self.tintPipeline = Self.makePipeline(device: device, library: library, fragment: "kawarpTint", format: .rgba8Unorm)
        self.blurPipeline = Self.makePipeline(device: device, library: library, fragment: "kawarpBlur", format: .rgba8Unorm)
        self.warpPipeline = Self.makePipeline(device: device, library: library, fragment: "kawarpWarp", format: .rgba8Unorm)
        self.outputPipeline = Self.makePipeline(device: device, library: library, fragment: "kawarpOutput", format: view.colorPixelFormat)

        self.blurA = Self.makeTexture(device: device, width: Self.blurSize, height: Self.blurSize)
        self.blurB = Self.makeTexture(device: device, width: Self.blurSize, height: Self.blurSize)
        self.albumA = Self.makeTexture(device: device, width: Self.blurSize, height: Self.blurSize)
        self.albumB = Self.makeTexture(device: device, width: Self.blurSize, height: Self.blurSize)
    }

    private static func makePipeline(
        device: MTLDevice,
        library: MTLLibrary,
        fragment: String,
        format: MTLPixelFormat
    ) -> MTLRenderPipelineState? {
        guard let vertexFunction = library.makeFunction(name: "kawarpVertex"),
              let fragmentFunction = library.makeFunction(name: fragment)
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFunction
        descriptor.fragmentFunction = fragmentFunction
        descriptor.colorAttachments[0].pixelFormat = format
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    private static func makeTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }

    func update(view: MTKView, artwork: CGImage?, isAnimating: Bool, slideToken: Int) {
        if slideToken != self.lastSlideToken {
            self.lastSlideToken = slideToken
            if slideToken != 0 {
                self.slideStartTime = CACurrentMediaTime()
            }
        }
        if let artwork, artwork !== self.uploadedImage {
            self.uploadedImage = artwork
            self.processNewImage(artwork)
        }
        let wasAnimating = self.isAnimating
        self.isAnimating = isAnimating
        if isAnimating {
            if !wasAnimating { self.startTime = CACurrentMediaTime() }
            view.isPaused = false
        } else {
            view.isPaused = true
            view.draw()
        }
    }

    /// Tint and Kawase-blur a new cover into the next album texture, then crossfade to it.
    private func processNewImage(_ image: CGImage) {
        guard let commandQueue = self.commandQueue,
              let sampler = self.samplerState,
              let tintPipeline = self.tintPipeline,
              let blurPipeline = self.blurPipeline,
              let blurA = self.blurA,
              let blurB = self.blurB,
              let albumA = self.albumA,
              let albumB = self.albumB,
              let source = self.makeSourceTexture(from: image)
        else { return }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        let blurSize = Float(Self.blurSize)

        // Step 1: tint dark areas of the source into blurA.
        self.encodePass(commandBuffer: commandBuffer, target: blurA) { encoder in
            encoder.setRenderPipelineState(tintPipeline)
            var uniforms = TintUniforms(
                tintColor: SIMD3<Float>(0.157, 0.157, 0.235),
                tintIntensity: 0.15
            )
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<TintUniforms>.stride, index: 0)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        // Step 2: Kawase blur passes, ping-ponging between blurA and blurB.
        var read = blurA
        var write = blurB
        for pass in 0 ..< Self.blurPasses {
            self.encodePass(commandBuffer: commandBuffer, target: write) { encoder in
                encoder.setRenderPipelineState(blurPipeline)
                var uniforms = BlurUniforms(
                    resolution: SIMD2<Float>(blurSize, blurSize),
                    offset: Float(pass) + 0.5
                )
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<BlurUniforms>.stride, index: 0)
                encoder.setFragmentTexture(read, index: 0)
                encoder.setFragmentSamplerState(sampler, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            swap(&read, &write)
        }

        // Step 3: copy the blurred result into the next album texture.
        let nextIndex = self.hasAlbum ? 1 - self.currentAlbumIndex : 0
        let nextAlbum = nextIndex == 0 ? albumA : albumB
        self.encodePass(commandBuffer: commandBuffer, target: nextAlbum) { encoder in
            encoder.setRenderPipelineState(blurPipeline)
            var uniforms = BlurUniforms(
                resolution: SIMD2<Float>(blurSize, blurSize),
                offset: 0
            )
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<BlurUniforms>.stride, index: 0)
            encoder.setFragmentTexture(read, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        commandBuffer.commit()

        if self.hasAlbum {
            self.previousAlbumIndex = self.currentAlbumIndex
            self.currentAlbumIndex = nextIndex
            // The crossfade starts when the slide runs, or shortly after the cover is ready if no
            // slide comes; see `draw(in:)`.
            self.pendingAlbumSince = CACurrentMediaTime()
            self.isTransitioning = false
        } else {
            self.currentAlbumIndex = nextIndex
            self.previousAlbumIndex = nextIndex
            self.hasAlbum = true
            self.isTransitioning = false
            self.pendingAlbumSince = nil
        }
    }

    /// Converts any CGImage (8-bit, 16-bit, wide gamut) into an 8-bit RGBA texture of at most
    /// 512pt. Core Graphics does the conversion, so the upload works for every decode ImageCache hands
    /// over; MTKTextureLoader rejected 16-bit images with "Image decoding failed".
    private func makeSourceTexture(from image: CGImage) -> MTLTexture? {
        guard let device = self.device else { return nil }
        let originalWidth = image.width
        let originalHeight = image.height
        guard originalWidth > 0, originalHeight > 0 else { return nil }
        let maxSide = 512
        let scale = min(1.0, Double(maxSide) / Double(max(originalWidth, originalHeight)))
        let width = max(1, Int(Double(originalWidth) * scale))
        let height = max(1, Int(Double(originalHeight) * scale))
        let bytesPerRow = width * 4
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: data,
            bytesPerRow: bytesPerRow
        )
        return texture
    }

    private func encodePass(
        commandBuffer: MTLCommandBuffer,
        target: MTLTexture,
        body: (MTLRenderCommandEncoder) -> Void
    ) {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        body(encoder)
        encoder.endEncoding()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if view.isPaused {
            view.draw()
        }
    }

    func draw(in view: MTKView) {
        guard let device = self.device,
              let commandQueue = self.commandQueue,
              let sampler = self.samplerState,
              let warpPipeline = self.warpPipeline,
              let outputPipeline = self.outputPipeline,
              let albumA = self.albumA,
              let albumB = self.albumB,
              self.hasAlbum
        else { return }

        let width = max(Int(view.drawableSize.width), 1)
        let height = max(Int(view.drawableSize.height), 1)
        if self.warpTexture?.width != width || self.warpTexture?.height != height {
            self.warpTexture = Self.makeTexture(device: device, width: width, height: height)
        }
        guard let warpTexture = self.warpTexture,
              let drawable = view.currentDrawable,
              let passDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        let now = CACurrentMediaTime()
        let time: Float = self.isAnimating ? Float(now - self.startTime) : 12.0
        var blend: Float = 1
        if !self.isAnimating {
            // A still backdrop (Reduce Motion, or a player that is closed) shows the new cover at
            // once: a paused view does not draw again, so a crossfade would never finish.
            self.pendingAlbumSince = nil
            self.isTransitioning = false
        } else {
            if let pending = self.pendingAlbumSince {
                if self.lastSlideToken != 0 {
                    // The slide is running: follow its clock, so backdrop and covers change over the
                    // same time with the same ease.
                    self.pendingAlbumSince = nil
                    self.transitionStart = self.slideStartTime
                    self.isTransitioning = true
                } else if now - pending >= Self.slideWaitGrace {
                    // No slide came (for example the slide could not run): change on our own.
                    self.pendingAlbumSince = nil
                    self.transitionStart = pending
                    self.isTransitioning = true
                }
            }
            if self.isTransitioning {
                let elapsed = max(0, now - self.transitionStart)
                let factor = min(1.0, elapsed / Self.transitionDuration)
                blend = Float(Self.slideEase(factor))
                if factor >= 1.0 { self.isTransitioning = false }
            }
        }

        let previousAlbum = self.previousAlbumIndex == 0 ? albumA : albumB
        let currentAlbum = self.currentAlbumIndex == 0 ? albumA : albumB

        // Warp the blurred album to full resolution.
        self.encodePass(commandBuffer: commandBuffer, target: warpTexture) { encoder in
            encoder.setRenderPipelineState(warpPipeline)
            var uniforms = WarpUniforms(time: time, intensity: 1.0, blend: blend)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<WarpUniforms>.stride, index: 0)
            encoder.setFragmentTexture(previousAlbum, index: 0)
            encoder.setFragmentTexture(currentAlbum, index: 1)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        // Output: vignette, saturation, dithering.
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else { return }
        encoder.setRenderPipelineState(outputPipeline)
        var outputUniforms = OutputUniforms(
            saturation: 1.5,
            dithering: 0.008,
            time: time,
            scale: 1.0,
            resolution: SIMD2<Float>(Float(width), Float(height))
        )
        encoder.setFragmentBytes(&outputUniforms, length: MemoryLayout<OutputUniforms>.stride, index: 0)
        encoder.setFragmentTexture(warpTexture, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        commandBuffer.present(drawable)

        commandBuffer.commit()
    }

    /// The cover slide's ease curve (cubic-bezier 0.32, 0, 0.18, 1): solves the curve's x for the
    /// parameter t, then returns its y, so the blend follows the slide's pace.
    private static func slideEase(_ x: Double) -> Double {
        let target = min(max(x, 0), 1)
        var lower = 0.0
        var upper = 1.0
        var t = target
        for _ in 0 ..< 20 {
            let inverse = 1 - t
            let value = 3 * inverse * inverse * t * 0.32 + 3 * inverse * t * t * 0.18 + t * t * t
            if abs(value - target) < 1e-6 { break }
            if value < target { lower = t } else { upper = t }
            t = (lower + upper) / 2
        }
        let inverse = 1 - t
        return 3 * inverse * t * t + t * t * t
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut kawarpVertex(uint vertexID [[vertex_id]]) {
        const float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        const float2 uvs[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
        VertexOut out;
        out.position = float4(positions[vertexID], 0.0, 1.0);
        out.uv = uvs[vertexID];
        return out;
    }

    struct TintUniforms {
        float3 tintColor;
        float tintIntensity;
    };

    fragment float4 kawarpTint(
        VertexOut in [[stage_in]],
        constant TintUniforms& u [[buffer(0)]],
        texture2d<float> tex [[texture(0)]],
        sampler s [[sampler(0)]]
    ) {
        float4 color = tex.sample(s, in.uv);
        float luma = dot(color.rgb, float3(0.299, 0.587, 0.114));
        float darkMask = 1.0 - smoothstep(0.0, 0.5, luma);
        color.rgb = mix(color.rgb, u.tintColor, darkMask * u.tintIntensity);
        return color;
    }

    struct BlurUniforms {
        float2 resolution;
        float offset;
    };

    fragment float4 kawarpBlur(
        VertexOut in [[stage_in]],
        constant BlurUniforms& u [[buffer(0)]],
        texture2d<float> tex [[texture(0)]],
        sampler s [[sampler(0)]]
    ) {
        float2 texelSize = 1.0 / u.resolution;
        float4 color = float4(0.0);
        color += tex.sample(s, in.uv + float2(-u.offset, -u.offset) * texelSize);
        color += tex.sample(s, in.uv + float2(u.offset, -u.offset) * texelSize);
        color += tex.sample(s, in.uv + float2(-u.offset, u.offset) * texelSize);
        color += tex.sample(s, in.uv + float2(u.offset, u.offset) * texelSize);
        return color * 0.25;
    }

    static float3 mod289(float3 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
    static float2 mod289(float2 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
    static float3 permute(float3 x) { return mod289(((x * 34.0) + 1.0) * x); }

    static float snoise(float2 v) {
        const float4 C = float4(0.211324865405187, 0.366025403784439,
                                -0.577350269189626, 0.024390243902439);
        float2 i = floor(v + dot(v, C.yy));
        float2 x0 = v - i + dot(i, C.xx);
        float2 i1 = (x0.x > x0.y) ? float2(1.0, 0.0) : float2(0.0, 1.0);
        float4 x12 = float4(x0.x, x0.y, x0.x, x0.y) + C.xxzz;
        x12.xy -= i1;
        i = mod289(i);
        float3 p = permute(permute(i.y + float3(0.0, i1.y, 1.0)) + i.x + float3(0.0, i1.x, 1.0));
        float3 m = max(0.5 - float3(dot(x0, x0), dot(x12.xy, x12.xy), dot(x12.zw, x12.zw)), 0.0);
        m = m * m;
        m = m * m;
        float3 x = 2.0 * fract(p * C.www) - 1.0;
        float3 h = abs(x) - 0.5;
        float3 ox = floor(x + 0.5);
        float3 a0 = x - ox;
        m *= 1.79284291400159 - 0.85373472095314 * (a0 * a0 + h * h);
        float3 g;
        g.x = a0.x * x0.x + h.x * x0.y;
        g.yz = a0.yz * x12.xz + h.yz * x12.yw;
        return 130.0 * dot(m, g);
    }

    struct WarpUniforms {
        float time;
        float intensity;
        float blend;
    };

    fragment float4 kawarpWarp(
        VertexOut in [[stage_in]],
        constant WarpUniforms& u [[buffer(0)]],
        texture2d<float> previousTex [[texture(0)]],
        texture2d<float> currentTex [[texture(1)]],
        sampler s [[sampler(0)]]
    ) {
        float2 uv = in.uv;
        float t = u.time * 0.05;

        float2 center = uv - 0.5;
        float centerWeight = 1.0 - smoothstep(0.0, 0.7, length(center));

        // Large-scale movement (slow, big blobs).
        float n1 = snoise(uv * 0.35 + float2(t, t * 0.7));
        float n2 = snoise(uv * 0.35 + float2(-t * 0.8, t * 0.5) + float2(50.0, 50.0));

        // Medium-scale detail (adds organic movement).
        float n3 = snoise(uv * 0.9 + float2(t * 1.2, -t) + float2(100.0, 0.0));
        float n4 = snoise(uv * 0.9 + float2(-t, t * 1.1) + float2(0.0, 100.0));

        float2 warp = float2(
            n1 * 0.65 + n3 * 0.35,
            n2 * 0.65 + n4 * 0.35
        ) * centerWeight;

        float2 warpedUV = clamp(uv + warp * u.intensity, 0.0, 1.0);
        float4 a = previousTex.sample(s, warpedUV);
        float4 b = currentTex.sample(s, warpedUV);
        return mix(a, b, u.blend);
    }

    struct OutputUniforms {
        float saturation;
        float dithering;
        float time;
        float scale;
        float2 resolution;
    };

    static float hash(float3 p) {
        p = fract(p * 0.1031);
        p += dot(p, p.zyx + 31.32);
        return fract((p.x + p.y) * p.z);
    }

    fragment float4 kawarpOutput(
        VertexOut in [[stage_in]],
        constant OutputUniforms& u [[buffer(0)]],
        texture2d<float> tex [[texture(0)]],
        sampler s [[sampler(0)]]
    ) {
        float2 uv = (in.uv - 0.5) / u.scale + 0.5;
        uv = clamp(uv, 0.0, 1.0);

        float4 color = tex.sample(s, uv);

        float2 center = in.uv - 0.5;
        float vignette = 1.0 - dot(center, center) * 0.3;
        color.rgb *= vignette;

        float gray = dot(color.rgb, float3(0.299, 0.587, 0.114));
        color.rgb = mix(float3(gray), color.rgb, u.saturation);

        float2 pixelPos = floor(in.uv * u.resolution);
        float noise = hash(float3(pixelPos, floor(u.time * 60.0)));
        color.rgb += (noise - 0.5) * u.dithering;

        return float4(color.rgb, 1.0);
    }
    """
}

private struct TintUniforms {
    var tintColor: SIMD3<Float>
    var tintIntensity: Float
}

private struct BlurUniforms {
    var resolution: SIMD2<Float>
    var offset: Float
}

private struct WarpUniforms {
    var time: Float
    var intensity: Float
    var blend: Float
}

private struct OutputUniforms {
    var saturation: Float
    var dithering: Float
    var time: Float
    var scale: Float
    var resolution: SIMD2<Float>
}
