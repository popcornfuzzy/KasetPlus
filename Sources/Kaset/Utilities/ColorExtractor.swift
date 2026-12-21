import AppKit
import CoreGraphics
import ImageIO
import SwiftUI

/// Extracts dominant colors from images for UI accent backgrounds.
enum ColorExtractor {
    /// Represents extracted color palette from an image.
    struct ColorPalette: Equatable, Sendable {
        /// Dark mode primary color (darker, saturated).
        let primary: Color
        /// Dark mode secondary color (even darker).
        let secondary: Color
        /// Light mode tint color (lighter, pastel).
        let lightTint: Color

        /// Default adaptive palette when no image is available.
        static let `default` = ColorPalette(
            primary: Color(nsColor: NSColor(white: 0.15, alpha: 1)),
            secondary: Color(nsColor: NSColor(white: 0.08, alpha: 1)),
            lightTint: Color(nsColor: NSColor.controlAccentColor).opacity(0.3)
        )
    }

    /// Palettes already extracted, keyed by the cover URL they came from, so a page opened again
    /// paints its backdrop without sampling the image again. `NSCache` needs class values and sheds
    /// entries under memory pressure.
    /// `NSCache` is thread-safe but not `Sendable`, so the static reference is held as
    /// `nonisolated(unsafe)` on purpose.
    nonisolated(unsafe) private static let paletteCache: NSCache<NSURL, PaletteBox> = {
        let cache = NSCache<NSURL, PaletteBox>()
        cache.countLimit = 512
        return cache
    }()

    private final class PaletteBox: @unchecked Sendable {
        let palette: ColorPalette

        init(_ palette: ColorPalette) {
            self.palette = palette
        }
    }

    /// The palette extracted earlier for `url`, if one is cached.
    static func cachedPalette(for url: URL) -> ColorPalette? {
        Self.paletteCache.object(forKey: url as NSURL)?.palette
    }

    /// Remembers the palette extracted for `url`.
    static func storePalette(_ palette: ColorPalette, for url: URL) {
        Self.paletteCache.setObject(PaletteBox(palette), forKey: url as NSURL)
    }

    /// Drops every remembered palette.
    static func clearPaletteCache() {
        Self.paletteCache.removeAllObjects()
    }

    /// Extracts a color palette from an NSImage.
    /// - Parameter image: The source image.
    /// - Returns: A ColorPalette with primary and secondary colors.
    static func extractPalette(from image: NSImage) -> ColorPalette {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return .default
        }
        return Self.extractPalette(from: cgImage)
    }

    private static func extractPalette(from cgImage: CGImage) -> ColorPalette {
        // Downsample for performance (8x8 is enough for dominant color)
        let sampleSize = 8
        guard let context = createBitmapContext(width: sampleSize, height: sampleSize) else {
            return .default
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        guard let data = context.data else {
            return .default
        }

        let pixelCount = sampleSize * sampleSize
        let pointer = data.bindMemory(to: UInt8.self, capacity: pixelCount * 4)

        var totalWeight: CGFloat = 0
        var weightedR: CGFloat = 0
        var weightedG: CGFloat = 0
        var weightedB: CGFloat = 0

        // Single-pass weighted average without intermediate array allocation
        for index in 0 ..< pixelCount {
            let offset = index * 4
            let red = CGFloat(pointer[offset]) / 255.0
            let green = CGFloat(pointer[offset + 1]) / 255.0
            let blue = CGFloat(pointer[offset + 2]) / 255.0

            // Weight by saturation and avoid near-black/white pixels
            let maxC = max(red, green, blue)
            let minC = min(red, green, blue)
            let brightness = maxC

            // Skip very dark or very light pixels
            if brightness > 0.1, brightness < 0.95 {
                let saturation = maxC > 0 ? (maxC - minC) / maxC : 0
                let weight = saturation * 0.7 + 0.3
                totalWeight += weight
                weightedR += red * weight
                weightedG += green * weight
                weightedB += blue * weight
            }
        }

        guard totalWeight > 0 else {
            return .default
        }

        let avgR = weightedR / totalWeight
        let avgG = weightedG / totalWeight
        let avgB = weightedB / totalWeight

        // Create primary color (saturated and darker for dark mode background)
        let primary = self.adjustColorForDarkMode(r: avgR, g: avgG, b: avgB, darken: 0.4)

        // Create secondary color (even darker for gradient end)
        let secondary = self.adjustColorForDarkMode(r: avgR, g: avgG, b: avgB, darken: 0.7)

        // Create light tint (brighter, less saturated for light mode)
        let lightTint = self.adjustColorForLightMode(r: avgR, g: avgG, b: avgB)

        return ColorPalette(
            primary: Color(nsColor: primary),
            secondary: Color(nsColor: secondary),
            lightTint: Color(nsColor: lightTint)
        )
    }

    /// Extracts palette from image data off the main actor.
    /// - Parameter data: Raw image data.
    /// - Returns: Extracted color palette.
    static func extractPalette(from data: Data) async -> ColorPalette {
        // Detached so callers on @MainActor genuinely step off the main actor for decoding.
        await Task.detached(priority: .userInitiated) {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
                let thumbOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceShouldCacheImmediately: false,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 32,
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                    return Self.extractPalette(from: cgImage)
                }
            }
            guard let image = NSImage(data: data) else {
                return ColorPalette.default
            }
            return Self.extractPalette(from: image)
        }.value
    }

    // MARK: - Private Helpers

    private static func createBitmapContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    private static func adjustColorForDarkMode(
        r: CGFloat,
        g: CGFloat,
        b: CGFloat,
        darken: CGFloat
    ) -> NSColor {
        // Convert to HSB for easier manipulation
        let nsColor = NSColor(red: r, green: g, blue: b, alpha: 1.0)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0

        nsColor.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        // Increase saturation slightly and darken significantly
        let adjustedSaturation = min(saturation * 1.2, 1.0)
        let adjustedBrightness = brightness * (1 - darken)

        return NSColor(
            hue: hue,
            saturation: adjustedSaturation,
            brightness: max(adjustedBrightness, 0.05),
            alpha: 1.0
        )
    }

    private static func adjustColorForLightMode(
        r: CGFloat,
        g: CGFloat,
        b: CGFloat
    ) -> NSColor {
        // Convert to HSB for easier manipulation
        let nsColor = NSColor(red: r, green: g, blue: b, alpha: 1.0)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0

        nsColor.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        // Create a lighter, less saturated pastel version
        // Reduce saturation significantly and increase brightness
        let adjustedSaturation = saturation * 0.4
        let adjustedBrightness = min(brightness * 1.3 + 0.4, 1.0)

        return NSColor(
            hue: hue,
            saturation: adjustedSaturation,
            brightness: adjustedBrightness,
            alpha: 1.0
        )
    }
}
