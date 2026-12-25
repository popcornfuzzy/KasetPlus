import AppKit
import SwiftUI

// MARK: - ShareAnchor

/// The view a share popover aligns to.
///
/// A share action runs after the user clicks "Share" in a context menu, when the pointer is over
/// the menu item rather than the row or card the menu opened on. The row or card therefore owns a
/// `ShareAnchor` and hands it to its share menu item; the picker aligns to that view's bounds.
@available(macOS 26.0, *)
@MainActor
final class ShareAnchor {
    weak var view: NSView?

    init(view: NSView? = nil) {
        self.view = view
    }

    /// The view and rect the picker aligns to, or `nil` when the anchor is not in a window.
    func resolve() -> (view: NSView, rect: NSRect)? {
        guard let view, view.window != nil else { return nil }
        let bounds = view.bounds
        guard !bounds.isEmpty else { return nil }
        return (view, bounds)
    }
}

/// An AppKit row or cell that can be the target of a share popover.
@available(macOS 26.0, *)
@MainActor
protocol ShareAnchorProviding {
    var shareAnchor: ShareAnchor { get }
}

/// The invisible AppKit view behind a SwiftUI row or card that the share picker aligns to.
@available(macOS 26.0, *)
@MainActor
final class ShareAnchorNSView: NSView {
    /// Matches SwiftUI's hosted view, so the preferred edge means the same edge here.
    override var isFlipped: Bool { true }

    /// Never takes a click: it only marks the bounds of the view it sits behind.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Places a share anchor behind a SwiftUI row or card.
@available(macOS 26.0, *)
@MainActor
struct ShareAnchorView: NSViewRepresentable {
    let anchor: ShareAnchor

    func makeNSView(context: Context) -> ShareAnchorNSView {
        let view = ShareAnchorNSView()
        self.anchor.view = view
        return view
    }

    func updateNSView(_ nsView: ShareAnchorNSView, context: Context) {
        if self.anchor.view !== nsView {
            self.anchor.view = nsView
        }
    }
}

/// A SwiftUI row or card that owns a share anchor and hands it to its context menu.
@available(macOS 26.0, *)
@MainActor
struct ShareAnchorHost<Content: View>: View {
    @State private var anchor = ShareAnchor()
    private let content: (ShareAnchor) -> Content

    init(@ViewBuilder content: @escaping (ShareAnchor) -> Content) {
        self.content = content
    }

    var body: some View {
        self.content(self.anchor)
            .background(ShareAnchorView(anchor: self.anchor))
    }
}

// MARK: - ShareContextMenu

/// Shared context menu items for sharing items via NSSharingServicePicker.
@available(macOS 26.0, *)
@MainActor
enum ShareContextMenu {
    /// Shows the share picker aligned to the row or card that owns the action.
    ///
    /// The picker never follows the pointer: a menu item action fires with the pointer over the
    /// menu, not over the thing the menu was opened on. If the anchor is gone, the key window's
    /// centre is the last resort.
    static func showSharePicker(for url: URL, anchor: ShareAnchor?) {
        let picker = NSSharingServicePicker(items: [url])

        if let target = anchor?.resolve() {
            picker.show(relativeTo: target.rect, of: target.view, preferredEdge: .minY)
            return
        }

        guard let keyWindow = NSApp.keyWindow ?? NSApp.mainWindow,
              let contentView = keyWindow.contentView
        else { return }
        let bounds = contentView.bounds
        let rect = NSRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
        picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
    }

    /// Creates a share menu item for a song.
    @ViewBuilder
    static func menuItem(for song: Song, anchor: ShareAnchor?) -> some View {
        if let url = song.shareURL {
            Button {
                self.showSharePicker(for: url, anchor: anchor)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    /// Creates a share menu item for a playlist.
    @ViewBuilder
    static func menuItem(for playlist: Playlist, anchor: ShareAnchor?) -> some View {
        if let url = playlist.shareURL {
            Button {
                self.showSharePicker(for: url, anchor: anchor)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    /// Creates a share menu item for an album.
    /// Only shows if the album has a navigable ID.
    @ViewBuilder
    static func menuItem(for album: Album, anchor: ShareAnchor?) -> some View {
        if let url = album.shareURL {
            Button {
                self.showSharePicker(for: url, anchor: anchor)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    /// Creates a share menu item for an artist.
    /// Only shows if the artist has a valid YouTube channel ID.
    @ViewBuilder
    static func menuItem(for artist: Artist, anchor: ShareAnchor?) -> some View {
        if let url = artist.shareURL {
            Button {
                self.showSharePicker(for: url, anchor: anchor)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    /// Creates a share menu item for a podcast show.
    /// Only shows if the show has a navigable ID.
    @ViewBuilder
    static func menuItem(for podcastShow: PodcastShow, anchor: ShareAnchor?) -> some View {
        if let url = podcastShow.shareURL {
            Button {
                self.showSharePicker(for: url, anchor: anchor)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    /// Creates a share menu item for a HomeSectionItem.
    @ViewBuilder
    static func menuItem(for item: HomeSectionItem, anchor: ShareAnchor?) -> some View {
        switch item {
        case let .song(song):
            Self.menuItem(for: song, anchor: anchor)
        case let .album(album):
            Self.menuItem(for: album, anchor: anchor)
        case let .playlist(playlist):
            Self.menuItem(for: playlist, anchor: anchor)
        case let .artist(artist):
            Self.menuItem(for: artist, anchor: anchor)
        }
    }

    /// Creates a share menu item for a SearchResultItem.
    @ViewBuilder
    static func menuItem(for item: SearchResultItem, anchor: ShareAnchor?) -> some View {
        switch item {
        case let .song(song):
            Self.menuItem(for: song, anchor: anchor)
        case let .album(album):
            Self.menuItem(for: album, anchor: anchor)
        case let .playlist(playlist):
            Self.menuItem(for: playlist, anchor: anchor)
        case let .artist(artist):
            Self.menuItem(for: artist, anchor: anchor)
        case let .podcastShow(show):
            Self.menuItem(for: show, anchor: anchor)
        }
    }
}
