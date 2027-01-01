import Testing

@testable import Kaset

/// The subscriber line on the sidebar's "About the artist" card.
struct NowPlayingSidebarArtistCardTests {
    @Test("A count that already names subscribers is kept as stated")
    func fullSubscriberCountIsKept() {
        #expect(NowPlayingSidebarArtistCard.subscriberText("1.5M subscribers") == "1.5M subscribers")
    }

    @Test("A bare short count gains its noun")
    func shortSubscriberCountGainsNoun() {
        let text = NowPlayingSidebarArtistCard.subscriberText("9.41K")
        #expect(text?.hasPrefix("9.41K") == true)
        #expect(text?.count ?? 0 > "9.41K".count)
    }

    @Test("No count means no line")
    func emptySubscriberCountIsNil() {
        #expect(NowPlayingSidebarArtistCard.subscriberText(nil) == nil)
        #expect(NowPlayingSidebarArtistCard.subscriberText("   ") == nil)
    }
}
