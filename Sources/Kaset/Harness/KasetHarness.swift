#if DEBUG
import AppKit
import SwiftUI

// MARK: - KasetHarness

/// One instance of the app's real window, mounted offscreen and readable.
///
/// Debug builds only: a release app carries no test machinery.
///
/// It builds the same `KasetRootView` the app hands to its window, from fixtures, with the player
/// WebView off and no Keychain read — so mounting it neither reaches the network nor the account.
///
/// The window is ordered in but cannot be seen or focused: fully transparent, beyond every display,
/// never made key, in a process that `--probe` marks `.prohibited`. That is what lets tests and a
/// shell look at the app without taking the reader's screen.
///
/// What it can see, measured rather than assumed:
///
/// - layout, drawing and `renderPNG` — yes;
/// - navigation and the state the window publishes — yes;
/// - the pages' own `onAppear`/`.task` — only in a launched process (`--probe`), never in
///   `swift test`; that is why `feedRequested` exists and why content is a probe scenario;
/// - the accessibility tree — not at all offscreen, so there is no API for it here.
@MainActor
final class KasetHarness {
    enum HarnessError: Error, CustomStringConvertible {
        case notMounted
        case noDrawing

        var description: String {
            switch self {
            case .notMounted: "the harness was not mounted"
            case .noDrawing: "the mounted window produced no layer to draw"
            }
        }
    }

    /// The app's own opening size.
    static let width: CGFloat = 1280
    static let height: CGFloat = 820

    let services: KasetServices
    let windowState = AppWindowState()
    private(set) var window: NSWindow?
    private var hosting: NSHostingView<AnyView>?

    /// - Parameter client: The API fixture the window reads. Defaults to the app's own UI-test fake,
    ///   so the harness and the UI suites describe the same world.
    init(client: (any YTMusicClientProtocol)? = nil) {
        let client = client ?? MockUITestYTMusicClient()
        let webKit = WebKitManager.makingIsolated()
        let auth = AuthService(webKitManager: webKit, initialState: .loggedIn(sapisid: "test-cookie"))
        let player = PlayerService()

        self.services = KasetServices(
            authService: auth,
            webKitManager: webKit,
            playerService: player,
            client: client,
            accountService: AccountService(ytMusicClient: client, authService: auth),
            likeStatusManager: .shared,
            scrobblingCoordinator: ScrobblingCoordinator(playerService: player, services: []),
            discordPresenceService: DiscordPresenceService(),
            syncedLyricsService: SyncedLyricsService(cacheStore: LyricsCacheStore()),
            podcastTranscriptService: PodcastTranscriptService(client: client),
            // The harness reaches nothing: comments stay empty rather than asking the web host.
            commentsService: CommentsService(client: CommentsClientStub()),
            canvasService: CanvasService(),
            castService: nil,
            updaterService: nil,
            playerSurfaceEnabled: false
        )
    }

    // MARK: - Mounting

    func mount() {
        guard self.window == nil else { return }

        let hosting = NSHostingView(
            rootView: AnyView(KasetRootView(services: self.services, windowState: self.windowState))
        )
        hosting.frame = NSRect(x: 0, y: 0, width: Self.width, height: Self.height)
        hosting.wantsLayer = true

        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.contentMinSize = NSSize(width: 900, height: 600)
        window.contentView = hosting

        // Invisible before it is ordered in, so no frame of it is ever drawn: zero alpha, placed past
        // every display, ordered without activating, never made key.
        //
        // Ordered in at all because SwiftUI realizes its content for a window that is on screen; an
        // unordered window laid out and painted, but its pages stayed empty. Nothing here touches the
        // process (activation policy, `finishLaunching`): those are process-wide, and a suite that
        // states them changes every suite after it.
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        self.pump(0.3)

        self.window = window
        self.hosting = hosting
    }

    func close() {
        self.window?.orderOut(nil)
        self.window = nil
        self.hosting = nil
    }

    // MARK: - Driving

    /// Navigates the window the way the app's sidebar and ⌘ shortcuts do.
    func open(_ route: String) {
        switch route {
        case "home": self.windowState.navigationSelection = .navigation(.home)
        case "explore": self.windowState.navigationSelection = .navigation(.explore)
        case "library": self.windowState.navigationSelection = .navigation(.library)
        case "search": self.windowState.navigationSelection = .navigation(.search)
        case "radios": self.windowState.navigationSelection = .navigation(.radios)
        case "moods": self.windowState.navigationSelection = .navigation(.moodsAndGenres)
        case "newReleases": self.windowState.navigationSelection = .navigation(.newReleases)
        case "podcasts": self.windowState.navigationSelection = .navigation(.podcasts)
        case "likedMusic": self.windowState.navigationSelection = .navigation(.likedMusic)
        default: break
        }
        // The selection is observable state; only the layout that follows it needs a turn.
        self.pump(0.12)
    }

    // MARK: - Reading

    /// What the window is showing, as facts a test can assert on.
    func state() -> [String: Any] {
        [
            "route": Self.routeName(self.windowState.navigationSelection),
            "signedIn": self.services.authService.state.isLoggedIn,
            "player": String(describing: self.services.playerService.state),
            "alpha": Double(self.window?.alphaValue ?? 1),
            "windowKey": self.window?.isKeyWindow ?? false,
            "appActive": NSApp?.isActive ?? false,
            "width": Int(self.window?.frame.width ?? 0),
            "height": Int(self.window?.frame.height ?? 0),
        ]
    }

    /// Whether the window asked Home for its feed.
    ///
    /// Only meaningful in a launched process (`--probe`): in a plain `swift test` process SwiftUI never
    /// delivers `onAppear` to the pages, so their tasks do not run and the feed stays on its skeleton.
    var feedRequested: Bool {
        (self.services.client as? MockUITestYTMusicClient)?.getHomeCalled ?? false
    }

    /// Waits for a condition instead of sleeping a fixed amount, so a loaded machine does not fail it.
    @discardableResult
    func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            self.pump(0.02)
        }
        return condition()
    }

    /// How much of the window is actually drawn.
    ///
    /// The cheapest honest answer to "did anything render": an empty window is almost entirely its own
    /// background, a page with artwork and text is not. It says the window painted, not that it painted
    /// the right thing — that is what a golden comparison would be for.
    func litFraction() throws -> Double {
        let drawing = try self.drawWindow(scale: 1)
        guard !drawing.pixels.isEmpty else { return 0 }
        var lit = 0
        var index = 0
        while index + 3 < drawing.pixels.count {
            let brightness = Int(drawing.pixels[index])
                + Int(drawing.pixels[index + 1])
                + Int(drawing.pixels[index + 2])
            if brightness > 180 { lit += 1 }
            index += 4
        }
        return Double(lit) / Double(drawing.pixels.count / 4)
    }

    /// Draws the mounted window's layer tree to a PNG.
    ///
    /// Through `CALayer.render(in:)`, never `cacheDisplay`: SwiftUI draws into layers, and
    /// `cacheDisplay` comes back with the text missing. See the `macos-ui-debugging` skill.
    func renderPNG(to url: URL, scale: CGFloat = 2) throws {
        let drawing = try self.drawWindow(scale: scale)
        guard let provider = CGDataProvider(data: Data(drawing.pixels) as CFData),
              let image = CGImage(
                  width: drawing.width,
                  height: drawing.height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: drawing.width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw HarnessError.noDrawing }

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url)
    }

    // MARK: - Helpers

    private struct Drawing {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    private func drawWindow(scale: CGFloat) throws -> Drawing {
        guard let window = self.window, let content = window.contentView else {
            throw HarnessError.notMounted
        }
        window.layoutIfNeeded()
        self.pump(0.25)
        content.layoutSubtreeIfNeeded()
        if content.layer == nil { content.wantsLayer = true }
        guard let layer = content.layer else { throw HarnessError.noDrawing }

        let width = Int(content.bounds.width * scale)
        let height = Int(content.bounds.height * scale)
        guard width > 1, height > 1 else { throw HarnessError.noDrawing }

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // Layers draw bottom-up; a PNG is top-down. Without the flip the window comes out upside
            // down and anchored to the wrong edge.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            layer.render(in: context)
            return true
        }
        guard drawn else { throw HarnessError.noDrawing }
        return Drawing(width: width, height: height, pixels: pixels)
    }

    /// Advances the run loop, so the hosted tree lays out, draws and runs its own tasks.
    private func pump(_ seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
    }

    private static func routeName(_ selection: SidebarSelection?) -> String {
        switch selection {
        case .none: "none"
        case let .navigation(item): Self.slug(item)
        case let .playlist(playlistId): "playlist:\(playlistId)"
        case let .album(playlist): "album:\(playlist.id)"
        case let .artist(artist): "artist:\(artist.id)"
        }
    }

    /// The name `open(_:)` takes, so a scenario and its report use the same word.
    private static func slug(_ item: NavigationItem) -> String {
        switch item {
        case .home: "home"
        case .explore: "explore"
        case .library: "library"
        case .search: "search"
        case .radios: "radios"
        case .moodsAndGenres: "moods"
        case .newReleases: "newReleases"
        case .podcasts: "podcasts"
        case .likedMusic: "likedMusic"
        @unknown default: String(describing: item)
        }
    }
}
#endif
