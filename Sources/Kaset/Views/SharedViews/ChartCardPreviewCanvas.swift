import SwiftUI

// MARK: - ChartCardPreviewCanvas

/// The ranked chart card shelf over the window background, at the feed's own slot size.
///
/// Xcode Canvas only: see the `#Preview` blocks at the bottom of this file. A chart shelf only
/// reaches Home when YouTube Music serves one, so this canvas is the place to look at the numbered
/// cards while they are being designed. It needs no service, no account and no network.
@available(macOS 26.0, *)
struct ChartCardPreviewCanvas: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Chart cards")
                    .font(.system(size: 22, weight: .semibold))
                Text("The rank is the page's own background colour, cut into the artwork.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            self.shelf(title: "Trending now", ranks: [1, 2, 3, 4])
            self.shelf(title: "Two-digit ranks", ranks: [9, 10, 24, 42])
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func shelf(title: String, ranks: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 22, weight: .semibold))
                .padding(.bottom, 10)

            HStack(spacing: 0) {
                ForEach(ranks, id: \.self) { rank in
                    HomeSectionItemCard(item: .song(Self.song(rank)), rank: rank) {}
                        .padding(HomeCardLayout.bleed)
                }
            }
        }
    }

    private static func song(_ rank: Int) -> Song {
        Song(
            id: "preview-\(rank)",
            title: "Sample Track \(rank)",
            artists: [Artist(id: "preview-artist-\(rank)", name: "Sample Artist")],
            videoId: "preview-\(rank)"
        )
    }
}

// MARK: - Preview

@available(macOS 26.0, *)
#Preview("Chart cards · Light") {
    ChartCardPreviewCanvas()
        .preferredColorScheme(.light)
        .frame(width: 768, height: 700)
}

@available(macOS 26.0, *)
#Preview("Chart cards · Dark") {
    ChartCardPreviewCanvas()
        .preferredColorScheme(.dark)
        .frame(width: 768, height: 700)
}
