import SwiftUI

// MARK: - AccentBackground

/// A background view that displays a gradient based on colors extracted from an image.
/// Creates an effect similar to Apple Music/YouTube Music album backgrounds.
/// In light mode, uses a subtle tint; in dark mode, uses a rich gradient.
@available(macOS 26.0, *)
struct AccentBackground: View {
    let imageURL: URL?
    @Environment(\.colorScheme) private var colorScheme
    @State private var palette: ColorExtractor.ColorPalette = .default
    @State private var isLoaded = false

    init(imageURL: URL?) {
        self.imageURL = imageURL
        // Paint a palette extracted earlier on the first frame, without waiting for `.task`.
        if let url = imageURL, let cached = ColorExtractor.cachedPalette(for: url) {
            _palette = State(initialValue: cached)
            _isLoaded = State(initialValue: true)
        }
    }

    var body: some View {
        Group {
            if self.colorScheme == .dark {
                self.darkModeBackground
            } else {
                self.lightModeBackground
            }
        }
        .animation(.easeInOut(duration: 0.5), value: self.isLoaded)
        .animation(.easeInOut(duration: 0.3), value: self.colorScheme)
        .task(id: self.imageURL) {
            await self.loadPalette()
        }
    }

    /// Rich gradient background for dark mode.
    private var darkModeBackground: some View {
        ZStack {
            // Base gradient from extracted colors
            LinearGradient(
                colors: [self.palette.primary, self.palette.secondary, Color(nsColor: .windowBackgroundColor).opacity(0.95)],
                startPoint: .top,
                endPoint: .bottom
            )

            // Subtle radial overlay for depth
            RadialGradient(
                colors: [
                    self.palette.primary.opacity(0.3),
                    Color.clear,
                ],
                center: .topLeading,
                startRadius: 0,
                endRadius: 500
            )
        }
    }

    /// Subtle tinted background for light mode - just a hint of color at the top.
    private var lightModeBackground: some View {
        ZStack {
            // Base window background
            Color(nsColor: .windowBackgroundColor)

            // Very subtle tint at the top from extracted color
            LinearGradient(
                colors: [
                    self.palette.lightTint.opacity(0.4),
                    self.palette.lightTint.opacity(0.15),
                    Color.clear,
                ],
                startPoint: .top,
                endPoint: .center
            )
        }
    }

    /// Size the palette is sampled from. `ColorExtractor` draws its sample at 8×8, so a small copy of
    /// the artwork is all this needs — and it is a size the image cache already keeps.
    private static let paletteSampleSize = CGSize(width: 64, height: 64)

    private func loadPalette() async {
        guard let url = imageURL else {
            self.palette = .default
            self.isLoaded = true
            return
        }

        // The palette depends only on the cover URL, so an earlier extraction is reused instead of
        // sampling the image again on every open.
        if let cached = ColorExtractor.cachedPalette(for: url) {
            self.palette = cached
            self.isLoaded = true
            return
        }

        // Through the image cache, never straight to the network: a page opened before has its artwork
        // on disk, so a stored page opens with its own background instead of starting a request for a
        // colour — which is what kept the page visibly settling for about a second after a cached open.
        // On a first open the cache fetches the picture exactly as before.
        let image = await ImageCache.shared.image(for: url, targetSize: Self.paletteSampleSize)
        guard !Task.isCancelled else { return }
        if let image {
            let palette = ColorExtractor.extractPalette(from: image)
            ColorExtractor.storePalette(palette, for: url)
            self.palette = palette
        } else {
            self.palette = .default
        }
        self.isLoaded = true
    }
}

// MARK: - AccentBackgroundModifier

/// View modifier to apply accent background based on album art.
@available(macOS 26.0, *)
struct AccentBackgroundModifier: ViewModifier {
    let imageURL: URL?

    func body(content: Content) -> some View {
        content
            .background {
                AccentBackground(imageURL: self.imageURL)
                    .ignoresSafeArea()
            }
    }
}

@available(macOS 26.0, *)
extension View {
    /// Applies an accent color background gradient extracted from the given image URL.
    /// - Parameter imageURL: The URL of the image to extract colors from.
    /// - Returns: A view with the accent background applied.
    func accentBackground(from imageURL: URL?) -> some View {
        modifier(AccentBackgroundModifier(imageURL: imageURL))
    }
}

#Preview {
    VStack {
        Text("Accent Background Preview")
            .font(.largeTitle)
            .foregroundStyle(.primary)
    }
    .frame(width: 400, height: 600)
    .accentBackground(from: nil)
}
