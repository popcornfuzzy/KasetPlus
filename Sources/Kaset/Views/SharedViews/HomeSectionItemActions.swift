import SwiftUI

// MARK: - HomeSectionItem actions

extension HomeSectionItem {
    /// What a card does when it is activated.
    ///
    /// A song starts a radio queue in the background; everything else opens its page. The caller says
    /// how a page is opened, because each page owns its own navigation path.
    @MainActor
    func performDefaultAction(
        playerService: PlayerService,
        openPlaylist: (Playlist) -> Void,
        openArtist: (Artist) -> Void
    ) {
        switch self {
        case let .song(song):
            // Play the song and fetch similar songs (radio queue) in the background.
            Task {
                await playerService.playWithRadio(song: song)
            }
        case let .playlist(playlist):
            openPlaylist(playlist)
        case let .album(album):
            // An album page and a playlist page share one shape.
            openPlaylist(Playlist(album: album))
        case let .artist(artist):
            openArtist(artist)
        }
    }
}
