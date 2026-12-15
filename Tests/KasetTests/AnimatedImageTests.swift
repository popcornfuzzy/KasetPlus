import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Kaset

@Suite("Animated images")
struct AnimatedImageTests {
    /// A 16×16 animated WebP: red, then blue, 100 ms each.
    private static let animatedWebPBase64 = "UklGRsAAAABXRUJQVlA4WAoAAAACAAAADwAADwAAQU5JTQYAAAD/////AABBTk1GSAAAAAAAAAAAAA8AAA8AAGQAAABWUDggMAAAANABAJ0BKhAAEAACADQloAJ0ugH4AAOwAP7w6Pf/ILlhdcjX/yA/5Af8gP/48gAAAEFOTUZEAAAAAAAAAAAADwAADwAAZAAAAFZQOCAsAAAAkAEAnQEqEAAQAAIANCWgAnS6AAOYAP75k2//kB//kB//kB//ID/iF3sgMAA="

    @Test("An animated WebP decodes every frame with its delay")
    func decodesAnimatedWebP() throws {
        let data = try #require(Data(base64Encoded: Self.animatedWebPBase64))
        let image = try #require(AnimatedImage.decode(data))

        #expect(image.frames.count == 2)
        #expect(image.frames[0].image.width == 16)
        #expect(image.frames[0].image.height == 16)
        #expect(abs(image.frames[0].duration - 0.1) < 0.001)
        #expect(abs(image.frames[1].duration - 0.1) < 0.001)
    }

    @Test("A still image decodes as one frame")
    func decodesStillImage() throws {
        let data = try #require(Self.pngData())
        let image = try #require(AnimatedImage.decode(data))

        #expect(image.frames.count == 1)
    }

    @Test("Data that is not an image does not decode")
    func rejectsInvalidData() {
        #expect(AnimatedImage.decode(Data("not an image".utf8)) == nil)
    }

    @Test("The player shows the first frame at once and then cycles the frames")
    @MainActor
    func playerCyclesFrames() async throws {
        let red = try #require(Self.solidImage(red: 1, green: 0, blue: 0))
        let blue = try #require(Self.solidImage(red: 0, green: 0, blue: 1))
        let image = AnimatedImage(frames: [
            AnimatedImage.Frame(image: red, duration: 0.02),
            AnimatedImage.Frame(image: blue, duration: 0.02),
        ])

        var shown: [CGImage] = []
        let player = AnimatedImagePlayer { shown.append($0) }
        player.play(image)
        #expect(shown.count == 1)
        #expect(shown.first === red)

        try await Task.sleep(for: .milliseconds(150))
        player.stop()

        #expect(shown.count >= 3)
        #expect(shown[0] === red)
        #expect(shown[1] === blue)
        #expect(shown[2] === red)

        let countAfterStop = shown.count
        try await Task.sleep(for: .milliseconds(80))
        #expect(shown.count == countAfterStop)
    }

    private static func solidImage(red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return context.makeImage()
    }

    private static func pngData() -> Data? {
        guard let image = Self.solidImage(red: 1, green: 0, blue: 0) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
