import AppKit
import Testing
@testable import Kaset

/// Coverage for suspending card hover while the Home feed scrolls.
@Suite(.serialized)
@MainActor
struct HomeFeedScrollActivityTests {
    @Test("The feed scrolls from the first live scroll until the last one ends")
    func activityTracksEveryLiveScroll() {
        let activity = HomeFeedScrollActivity()
        let page = NSScrollView()
        let shelf = NSScrollView()

        activity.begin(page)
        #expect(activity.isScrolling)

        // A shelf starting while the page is still in flight keeps the feed scrolling.
        activity.begin(shelf)
        activity.end(page)
        #expect(activity.isScrolling)

        activity.end(shelf)
        #expect(!activity.isScrolling)
    }

    @Test("The home feed reports scrolling for its page and shelf scroll views only")
    func controllerObservesItsOwnScrollViews() throws {
        let controller = HomeFeedCollectionViewController(
            client: MockYTMusicClient(),
            playerService: PlayerService(),
            likeStatusManager: SongLikeStatusManager(),
            libraryViewModel: nil
        )
        _ = controller.view

        let pageScrollView = try #require(controller.view as? NSScrollView)
        let collectionView = try #require(pageScrollView.documentView as? NSCollectionView)
        // The orthogonal layout gives every shelf its own scroll view under the collection view.
        let shelfScrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        collectionView.addSubview(shelfScrollView)

        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: shelfScrollView)
        #expect(controller.scrollActivity.isScrolling)

        center.post(name: NSScrollView.didEndLiveScrollNotification, object: shelfScrollView)
        #expect(!controller.scrollActivity.isScrolling)

        // The page's own vertical scroll suspends hover too.
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: pageScrollView)
        #expect(controller.scrollActivity.isScrolling)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: pageScrollView)
        #expect(!controller.scrollActivity.isScrolling)

        // A scroll somewhere else on the page is none of this feed's business.
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: NSScrollView())
        #expect(!controller.scrollActivity.isScrolling)
    }
}
