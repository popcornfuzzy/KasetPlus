import AppKit
import Testing

@testable import Kaset

/// What a top-songs row does with the width it is given and the content the artist has.
///
/// Each column is measured from the listed songs, then the row's spare width is shared out so the columns
/// fill the page rather than hugging the left. At the page's narrow widths the row still gives something
/// up: the album goes first, the play count stays at every width, and below that the title and artist
/// shrink together. The page is 765 pt at the app's narrowest window and 500 pt while a divider is dragged
/// to its floor (`MainWindow.Layout.pageSqueezeWidth`), which is 452 pt of row.
@Suite("Artist top songs row columns")
struct ArtistTopSongRowColumnsTests {
    private static let content = ArtistTopSongLayout.Natural(title: 120, artist: 90, album: 160, playCount: 70)

    @Test("Columns grow into the spare width, the title taking the largest share")
    func spareWidthIsSharedByRole() {
        let natural = ArtistTopSongLayout.Natural(title: 90, artist: 70, album: 120, playCount: 60)
        let layout = ArtistTopSongLayout.fitting(natural: natural, in: 900)

        // Every column grows, and the row fills the page: nothing but rounding is left over.
        #expect(layout.title > 90)
        #expect(layout.artist > 70)
        #expect((layout.album ?? 0) > 120)
        #expect((layout.playCount ?? 0) > 60)
        #expect(layout.requiredWidth <= 900)
        #expect(900 - layout.requiredWidth < 8)

        // The title leads, the brief play count follows.
        let titleGrowth = layout.title - 90
        let artistGrowth = layout.artist - 70
        let playCountGrowth = (layout.playCount ?? 0) - 60
        #expect(titleGrowth > artistGrowth)
        #expect(artistGrowth > playCountGrowth)
    }

    @Test("A column with no content is not drawn")
    func emptyColumnsAreDropped() {
        let withoutAlbum = ArtistTopSongLayout.Natural(title: 90, artist: 70, album: nil, playCount: 60)
        let albumless = ArtistTopSongLayout.fitting(natural: withoutAlbum, in: 900)
        #expect(albumless.album == nil)
        #expect(albumless.playCount != nil)

        let withoutPlayCount = ArtistTopSongLayout.Natural(title: 90, artist: 70, album: 120, playCount: nil)
        let countless = ArtistTopSongLayout.fitting(natural: withoutPlayCount, in: 900)
        #expect(countless.album != nil)
        #expect(countless.playCount == nil)
    }

    @Test("One unusually long row is capped, not spread")
    func longContentIsCapped() {
        let natural = ArtistTopSongLayout.Natural(title: 900, artist: 500, album: 400, playCount: 300)
        let hugged = ArtistTopSongLayout(
            title: ArtistTopSongLayout.maxTitleWidth,
            artist: ArtistTopSongLayout.maxArtistWidth,
            album: ArtistTopSongLayout.maxAlbumWidth,
            playCount: ArtistTopSongLayout.maxPlayCountWidth
        )

        // Handed exactly the width the capped columns need, there is nothing to share out.
        let layout = ArtistTopSongLayout.fitting(natural: natural, in: hugged.requiredWidth)

        #expect(layout.title == ArtistTopSongLayout.maxTitleWidth)
        #expect(layout.artist == ArtistTopSongLayout.maxArtistWidth)
        #expect(layout.album == ArtistTopSongLayout.maxAlbumWidth)
        #expect(layout.playCount == ArtistTopSongLayout.maxPlayCountWidth)
    }

    @Test("The album goes before the play count as the row narrows")
    func ladderDropsColumnsAsTheRowNarrows() {
        let natural = ArtistTopSongLayout.Natural(title: 200, artist: 100, album: 150, playCount: 70)
        let huggedAll = ArtistTopSongLayout(title: 200, artist: 100, album: 150, playCount: 70)

        let playsOnly = ArtistTopSongLayout.fitting(natural: natural, in: huggedAll.requiredWidth - 1)
        #expect(playsOnly.album == nil)
        #expect(playsOnly.playCount != nil)
    }

    @Test("The play count stays visible at every width")
    func playCountIsAlwaysVisible() {
        // The page's narrowest window, its squeeze floor, and narrower still: the count the page added is
        // never the column that gives way.
        let natural = ArtistTopSongLayout.Natural(title: 200, artist: 100, album: 150, playCount: 70)
        // 500 and 572 sit in the band where a row with no count would fit but a row with one would not.
        for width: CGFloat in [300, 452, 500, 572, 620, 717, 952, 1242] {
            let layout = ArtistTopSongLayout.fitting(natural: natural, in: width)
            #expect(layout.playCount != nil, "the play count was dropped at \(width)pt")
            #expect(layout.requiredWidth <= width, "\(layout) needed \(layout.requiredWidth) of \(width)pt")
        }
    }

    @Test("Below the album, the text columns shrink together instead of overflowing")
    func narrowRowShrinksTheTextColumns() {
        let natural = ArtistTopSongLayout.Natural(title: 200, artist: 100, album: 150, playCount: 70)
        let layout = ArtistTopSongLayout.fitting(natural: natural, in: 400)

        #expect(layout.album == nil)
        #expect(layout.playCount != nil)
        #expect(layout.title < 200)
        #expect(layout.artist < 100)
        #expect(layout.requiredWidth <= 400)
    }

    @Test("Every page width is filled without asking for more than it has")
    func rowFillsTheWidthItIsGiven() {
        for width: CGFloat in [452, 717, 952, 1242] {
            let layout = ArtistTopSongLayout.fitting(natural: Self.content, in: width)
            #expect(
                layout.requiredWidth <= width,
                "\(layout) needed \(layout.requiredWidth) of \(width)pt"
            )
            #expect(
                width - layout.requiredWidth < 8,
                "\(layout) left \(width - layout.requiredWidth)pt of a \(width)pt row empty"
            )
        }
    }

    @Test("Columns are measured from the songs the section lists")
    func naturalWidthsComeFromTheSongs() {
        func song(_ title: String, album: String?, plays: String?) -> Song {
            Song(
                id: title,
                title: title,
                artists: [Artist(id: "UC-artist", name: "Sophia Stel")],
                album: album.map {
                    Album(id: "MPREalbum", title: $0, artists: nil, thumbnailURL: nil, year: nil, trackCount: nil)
                },
                duration: 200,
                thumbnailURL: nil,
                videoId: title,
                playCount: plays
            )
        }

        let short = ArtistTopSongLayout.Natural(songs: [song("I Do", album: nil, plays: nil)])
        let long = ArtistTopSongLayout.Natural(
            songs: [song("Molly In The Club At Midnight", album: "the greatest album of all time", plays: "1.6M plays")]
        )

        #expect(long.title > short.title)
        #expect(short.album == nil)
        #expect(short.playCount == nil)
        #expect(long.album != nil)
        #expect(long.playCount != nil)
    }
}
