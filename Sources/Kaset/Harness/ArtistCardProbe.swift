#if DEBUG
import AppKit
import ImageIO
import SwiftUI

/// The sidebar's artist card alone, offscreen, without the app or its services.
///
/// Hosts the real `NowPlayingSidebarArtistCard` in a column with a sample artist photo and draws
/// it to a PNG. Debug builds only, like the other probes.
@MainActor
enum ArtistCardProbe {
    enum ProbeError: Error {
        case noDrawing
        case writeFailed
        case photoUnreadable
    }

    private static let width: CGFloat = 352
    private static let height: CGFloat = NowPlayingSidebarLayout.artistCardHeight + 20

    private static var retainedWindow: NSWindow?

    /// - Parameters:
    ///   - url: the PNG to write.
    ///   - appearance: `"light"` or `"dark"`.
    ///   - photoURL: an optional photo file to draw; a generated sample is used otherwise.
    static func render(
        to url: URL,
        appearance: String = "light",
        photoURL: URL? = nil,
        scale: CGFloat = 2
    ) throws {
        let root = try Self.makeRoot(photoURL: photoURL)
        let width = Self.width
        let height = Self.height
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        hosting.wantsLayer = true

        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.contentView = hosting
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        guard let layer = hosting.layer else { throw ProbeError.noDrawing }
        let pixelWidth = Int(width * scale)
        let pixelHeight = Int(height * scale)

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

    /// Shows the card in a small interactive, resizable window so the system glass effect renders.
    /// With no appearance (or `system`), the window follows the device appearance live.
    static func show(appearance: String? = nil, photoURL: URL? = nil) throws {
        let root = try Self.makeRoot(photoURL: photoURL)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: Self.width, height: Self.height)
        hosting.autoresizingMask = [.width, .height]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Artist Card Probe"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 290, height: Self.height)
        if appearance == "light" {
            window.appearance = NSAppearance(named: .aqua)
        } else if appearance == "dark" {
            window.appearance = NSAppearance(named: .darkAqua)
        } else {
            window.appearance = nil
        }
        window.contentView = hosting
        window.delegate = Self.windowDelegate
        window.center()
        window.makeKeyAndOrderFront(nil)

        Self.retainedWindow = window
        NSApp.activate(ignoringOtherApps: true)
        NSApp.run()
    }

    private static let windowDelegate = ProbeWindowDelegate()

    /// The card in a sidebar-width column over the sidebar's background.
    private static func makeRoot(photoURL: URL?) throws -> some View {
        let photo: NSImage
        if let photoURL {
            guard let loaded = NSImage(contentsOf: photoURL) else {
                throw ProbeError.photoUnreadable
            }
            photo = loaded
        } else {
            photo = Self.samplePhoto()
        }

        let photoSource = URL(string: "https://probe.invalid/artist-photo.png") ?? URL(fileURLWithPath: "/dev/null")
        ImageCache.shared.storeForHarness(photo, for: photoSource)

        let artist = Artist(id: "UCprobe", name: "Emma Who?", thumbnailURL: photoSource)
        let detail = ArtistDetail(
            artist: artist,
            description: nil,
            songs: [],
            albums: [],
            thumbnailURL: photoSource,
            channelId: "UCprobe",
            isSubscribed: false,
            subscriberCount: "5.2K subscribers"
        )

        let card = NowPlayingSidebarArtistCard(
            artist: artist,
            client: nil,
            initialDetail: detail,
            onToggleSubscription: {
                // Preview only: a short wait shows the button's progress state.
                try await Task.sleep(for: .milliseconds(250))
            }
        )
        .padding(.horizontal, NowPlayingSidebarLayout.padding)

        return ZStack(alignment: .top) {
            Color(nsColor: .underPageBackgroundColor)
            card.padding(.top, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private final class ProbeWindowDelegate: NSObject, NSWindowDelegate {
        func windowWillClose(_: Notification) {
            NSApp.terminate(nil)
        }
    }

    /// A generated sample "photo" with warm light and detail, so blur and edge effects are visible.
    private static func samplePhoto() -> NSImage {
        let size = NSSize(width: 1024, height: 640)
        let image = NSImage(size: size)
        image.lockFocus()
        if let context = NSGraphicsContext.current?.cgContext {
            let colors = [
                NSColor(calibratedRed: 0.95, green: 0.55, blue: 0.2, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.25, green: 0.35, blue: 0.25, alpha: 1).cgColor,
                NSColor(calibratedRed: 0.05, green: 0.08, blue: 0.07, alpha: 1).cgColor,
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 640),
                    end: CGPoint(x: 1024, y: 0),
                    options: []
                )
            }
            context.setFillColor(NSColor(calibratedRed: 1, green: 0.85, blue: 0.55, alpha: 0.9).cgColor)
            context.fillEllipse(in: CGRect(x: 690, y: 360, width: 150, height: 150))
            context.setFillColor(NSColor(calibratedRed: 0.08, green: 0.15, blue: 0.1, alpha: 0.8).cgColor)
            for index in 0 ..< 12 {
                let x = CGFloat(index) * 100 - 20
                let height = CGFloat(120 + (index * 67) % 260)
                context.fill(CGRect(x: x, y: 0, width: 60, height: height))
            }
        }
        image.unlockFocus()
        return image
    }
}
#endif
