#if DEBUG
import AppKit
import ImageIO
import SwiftUI

/// The launch screen, offscreen, without the app.
///
/// Hosts `LaunchScreenView` alone in an offscreen window and draws it to a PNG: no harness, no
/// services, no account, no network. Debug builds only, like the other probes.
@MainActor
enum LaunchScreenProbe {
    enum ProbeError: Error {
        case noDrawing
        case writeFailed
    }

    static func render(
        to url: URL,
        width: CGFloat = 1000,
        height: CGFloat = 700,
        scale: CGFloat = 2
    ) throws {
        let hosting = NSHostingView(rootView: LaunchScreenView())
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        hosting.wantsLayer = true

        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        // Invisible and parked off every display: nothing appears on screen.
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.contentView = hosting
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        // Let the first paint and the mark's fade-in settle.
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        guard let layer = hosting.layer else { throw ProbeError.noDrawing }
        let pixelWidth = Int(width * scale)
        let pixelHeight = Int(height * scale)
        guard pixelWidth > 1, pixelHeight > 1 else { throw ProbeError.noDrawing }

        var pixels = [UInt8](repeating: 0, count: pixelWidth * pixelHeight * 4)
        let wrote = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: pixelWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // Layers draw bottom-up; a PNG is top-down.
            context.translateBy(x: 0, y: CGFloat(pixelHeight))
            context.scaleBy(x: scale, y: -scale)
            layer.render(in: context)

            guard let image = context.makeImage(),
                  let destination = CGImageDestinationCreateWithURL(
                      url as CFURL,
                      "public.png" as CFString,
                      1,
                      nil
                  )
            else { return false }
            CGImageDestinationAddImage(destination, image, nil)
            return CGImageDestinationFinalize(destination)
        }
        guard wrote else { throw ProbeError.writeFailed }

        window.orderOut(nil)
        window.contentView = nil
    }
}
#endif
