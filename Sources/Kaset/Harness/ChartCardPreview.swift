#if DEBUG
import AppKit
import SwiftUI

// MARK: - ChartCardPreview

/// The ranked card, on screen, without a feed.
///
/// A chart shelf only reaches Home when YouTube Music serves one, which makes the numbered cards the
/// least visible part of the feed to look at while it is being designed. `Kaset --preview-charts` opens a
/// small window of the app's own `HomeSectionItemCard`s at the feed's own slot size, and builds no
/// service, no account and no network: it exits before `KasetApp.main()` creates any of them.
///
/// Debug builds only, like `--probe`: `main.swift` compiles the branch out of a release app.
@MainActor
enum ChartCardPreview {
    nonisolated static var isRequested: Bool {
        CommandLine.arguments.contains("--preview-charts")
    }

    static func run() -> Never {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        let delegate = ChartCardPreviewDelegate()
        Self.delegate = delegate
        application.delegate = delegate
        application.run()
        exit(0)
    }

    /// `NSApplication.delegate` is weak, so the delegate is kept here.
    private static var delegate: ChartCardPreviewDelegate?
}

// MARK: - ChartCardPreviewDelegate

@MainActor
private final class ChartCardPreviewDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 768, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Chart cards"
        window.contentView = NSHostingView(rootView: ChartCardPreviewContent())
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        self.window = window
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

// MARK: - ChartCardPreviewContent

private struct ChartCardPreviewContent: View {
    @State private var isDark =
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chart cards")
                        .font(.system(size: 22, weight: .semibold))
                    Text("The rank is the page's own background colour, cut into the artwork.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Dark", isOn: self.$isDark)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            self.shelf(title: "Trending now", ranks: [1, 2, 3, 4])
            self.shelf(title: "Two-digit ranks", ranks: [9, 10, 24, 42])
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: self.isDark) { _, dark in
            // `Color(nsColor: .windowBackgroundColor)` resolves through the app's appearance, so the page
            // behind the cards and the rank's own fill have to change with it.
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        }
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
#endif
