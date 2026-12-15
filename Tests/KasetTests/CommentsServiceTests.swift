import Foundation
import Testing

@testable import Kaset

/// What the comments service does with the page's tokens: sends the one the viewer asked for, and
/// folds the answer back into the page.
@MainActor
@Suite
struct CommentsServiceTests {
    private final class MockCommentsClient: YouTubeCommentsClientProtocol {
        var pages: [String: CommentPage]
        var actions: [String] = []
        var posts: [(text: String, params: String)] = []
        var replies: [(text: String, params: String)] = []
        var requests: [String] = []

        init(page: CommentPage) {
            self.pages = ["v1": page]
        }

        init(pages: [String: CommentPage]) {
            self.pages = pages
        }

        func comments(videoId: String) async throws -> CommentPage {
            self.requests.append(videoId)
            return self.pages[videoId] ?? CommentPage()
        }

        func comments(continuation: String) async throws -> CommentPage {
            self.requests.append(continuation)
            return CommentPage()
        }

        func performCommentAction(action: String) async throws {
            self.actions.append(action)
        }

        func postComment(text: String, createParams: String) async throws {
            self.posts.append((text, createParams))
        }

        func reply(text: String, replyParams: String) async throws {
            self.replies.append((text, replyParams))
        }
    }

    private static func page() -> CommentPage {
        let comment = VideoComment(
            id: "c1",
            authorName: "@me",
            authorChannelId: "UC-me",
            avatarURL: nil,
            text: "Hi",
            publishedTime: "now",
            likeCount: "1",
            likeCountLiked: "2",
            replyCount: 0,
            attachment: nil,
            actions: CommentActions(
                like: "like-token",
                unlike: "unlike-token",
                replyParams: "reply-token"
            )
        )

        var page = CommentPage()
        page.comments = [comment]
        page.composer = CommentComposer(canPost: true, createParams: "params-token")
        return page
    }

    @Test("A like sends the page's action and flips the rating")
    func likeFlipsRating() async {
        let client = MockCommentsClient(page: Self.page())
        let service = CommentsService(client: client)
        await service.load(videoId: "v1")

        await service.toggleLike(commentId: "c1")

        #expect(client.actions == ["like-token"])
        #expect(service.comments.first?.rating == .like)
        #expect(service.comments.first?.displayLikeCount == "2")

        await service.toggleLike(commentId: "c1")

        #expect(client.actions == ["like-token", "unlike-token"])
        #expect(service.comments.first?.rating == CommentRating.unrated)
    }

    @Test("A comment posts the composer's parameters and reloads the page")
    func postCommentSendsParameters() async {
        let client = MockCommentsClient(page: Self.page())
        let service = CommentsService(client: client)
        await service.load(videoId: "v1")

        let posted = await service.postComment(text: "  Hello  ")

        #expect(posted)
        #expect(client.posts.count == 1)
        #expect(client.posts.first?.text == "Hello")
        #expect(client.posts.first?.params == "params-token")
        // The first load, then the reload that shows the new comment.
        #expect(client.requests == ["v1", "v1"])
    }

    @Test("A reply posts the comment's reply parameters")
    func replySendsParameters() async {
        let client = MockCommentsClient(page: Self.page())
        let service = CommentsService(client: client)
        await service.load(videoId: "v1")

        let posted = await service.reply(to: "c1", text: "Hi")

        #expect(posted)
        #expect(client.replies.count == 1)
        #expect(client.replies.first?.text == "Hi")
        #expect(client.replies.first?.params == "reply-token")
    }

    @Test("A post without a comment box reports the sign-in message")
    func postWithoutComposerFails() async {
        var page = Self.page()
        page.composer = nil
        let client = MockCommentsClient(page: page)
        let service = CommentsService(client: client)
        await service.load(videoId: "v1")

        let posted = await service.postComment(text: "Hi")

        #expect(!posted)
        #expect(service.postingError == "Sign in to comment.")
        #expect(client.posts.isEmpty)
    }

    @Test("A cached track does not keep the previous track's comment box, sort or total")
    func cachedTrackResetsPerTrackState() async {
        var first = Self.page()
        first.sortTokens = [.top: "top-token", .newest: "newest-token"]
        var other = CommentPage()
        other.comments = first.comments
        other.totalCount = "1"
        let client = MockCommentsClient(pages: ["a": first, "b": other])
        let service = CommentsService(client: client)

        await service.load(videoId: "a")
        #expect(service.canPostComment)
        #expect(service.availableSorts.count == 2)

        await service.load(videoId: "b")
        #expect(!service.canPostComment)
        #expect(service.availableSorts.isEmpty)

        // Both tracks are cached now; coming back to either must use its own page.
        await service.load(videoId: "a")
        #expect(service.canPostComment)
        #expect(service.availableSorts.count == 2)

        await service.load(videoId: "b")
        #expect(!service.canPostComment)
        #expect(service.availableSorts.isEmpty)
        #expect(service.totalCount == "1")

        let posted = await service.postComment(text: "Hi")
        #expect(!posted)
        #expect(client.posts.isEmpty)
        #expect(service.postingError == "Sign in to comment.")
    }
}
