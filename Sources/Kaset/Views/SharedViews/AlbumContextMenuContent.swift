import SwiftUI

// MARK: - AlbumContextMenuContent

/// The menu an album offers on a right-click: the same items in search's top-result card and on the
/// album page's header, with the page-specific items left out where they do not apply.
@available(macOS 26.0, *)
struct AlbumContextMenuContent: View {
    let album: Album
    let client: any YTMusicClientProtocol
    let playerService: PlayerService
    /// Omitted on the album's own page, where the album is already open.
    var showsViewAlbum: Bool = false
    /// Omitted where the album has no library target.
    var library: LibraryAction?
    /// The card or row the share popover aligns to.
    var shareAnchor: ShareAnchor?

    struct LibraryAction {
        let isInLibrary: Bool
        let toggle: () -> Void
    }

    var body: some View {
        if self.showsViewAlbum {
            NavigationLink(value: Playlist(album: self.album)) {
                Label("View Album", systemImage: "square.stack")
            }

            Divider()
        }

        // Play / Play Next / Add to Queue for albums
        Button {
            SongActionsHelper.playAlbum(
                self.album,
                client: self.client,
                playerService: self.playerService
            )
        } label: {
            Label("Play", systemImage: "play.fill")
        }

        Button {
            SongActionsHelper.addAlbumToQueueNext(
                self.album,
                client: self.client,
                playerService: self.playerService
            )
        } label: {
            Label("Play Next", systemImage: "text.insert")
        }

        Button {
            SongActionsHelper.addAlbumToQueueLast(
                self.album,
                client: self.client,
                playerService: self.playerService
            )
        } label: {
            Label("Add to Queue", systemImage: "text.append")
        }

        if let library {
            Divider()

            Button {
                library.toggle()
            } label: {
                if library.isInLibrary {
                    Label("Remove from Library", systemImage: "minus.circle")
                } else {
                    Label("Add to Library", systemImage: "plus.circle")
                }
            }
        }

        Divider()

        ShareContextMenu.menuItem(for: album, anchor: self.shareAnchor)
    }
}
