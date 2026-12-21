import AppKit
import Foundation
import Testing
@testable import Kaset

/// The backdrop palette depends only on the cover URL, so a page opened again reuses the palette
/// extracted the first time instead of sampling the image on every open.
@Suite(.serialized)
@MainActor
struct AccentBackgroundPaletteCacheTests {
    @Test("An extracted palette is reused for the same cover URL")
    func paletteCacheRoundTrip() {
        defer { ColorExtractor.clearPaletteCache() }
        ColorExtractor.clearPaletteCache()

        let url = URL(string: "https://example.com/playlist-cover.jpg")!
        let otherURL = URL(string: "https://example.com/other-cover.jpg")!
        #expect(ColorExtractor.cachedPalette(for: url) == nil)

        let palette = ColorExtractor.extractPalette(from: Self.solidImage())
        ColorExtractor.storePalette(palette, for: url)

        #expect(ColorExtractor.cachedPalette(for: url) == palette)
        #expect(ColorExtractor.cachedPalette(for: otherURL) == nil)
    }

    private static func solidImage() -> NSImage {
        let context = CGContext(
            data: nil,
            width: 16,
            height: 16,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let cgImage = context.makeImage()!
        return NSImage(cgImage: cgImage, size: NSSize(width: 16, height: 16))
    }
}
