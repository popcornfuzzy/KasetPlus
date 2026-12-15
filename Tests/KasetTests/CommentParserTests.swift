import Foundation
import Testing

@testable import Kaset

/// The shapes YouTube's comments endpoint actually answers with.
///
/// A comment page is not a list of comments: the renderers name entity keys, and the words, author,
/// counts and face are in `frameworkUpdates`. These fixtures state that shape, the older inline
/// `commentRenderer` shape beside it, and the tokens that page and sort the conversation.
struct CommentParserTests {
    // MARK: - Fixtures

    /// A page with two threads, a header that names the total and both sort orders, and a token for
    /// the next page.
    private static func page() -> [String: Any] {
        [
            "onResponseReceivedEndpoints": [
                [
                    "reloadContinuationItemsCommand": [
                        "continuationItems": [
                            [
                                "commentsHeaderRenderer": [
                                    "commentsCount": ["runs": [["text": "2.4M"]]],
                                    "sortMenu": [
                                        "sortFilterSubMenuRenderer": [
                                            "subMenuItems": [
                                                [
                                                    "title": "Top comments",
                                                    "serviceEndpoint": [
                                                        "continuationCommand": ["token": "sort-top"],
                                                    ],
                                                ],
                                                [
                                                    "title": "Newest first",
                                                    "serviceEndpoint": [
                                                        "continuationCommand": ["token": "sort-newest"],
                                                    ],
                                                ],
                                            ],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
                [
                    "reloadContinuationItemsCommand": [
                        "continuationItems": [
                            Self.thread(
                                commentId: "c1",
                                key: "e1",
                                surface: "s1",
                                text: "My algebra teacher said this was a link to the test answers",
                                author: "@bdr8823",
                                likes: "74K",
                                replies: 751
                            ),
                            Self.thread(
                                commentId: "c2",
                                key: "e2",
                                surface: "s2",
                                text: "Gonna flag this for nudity",
                                author: "@Oatman69",
                                likes: "572K",
                                replies: 0
                            ),
                            [
                                "continuationItemRenderer": [
                                    "continuationEndpoint": [
                                        "continuationCommand": ["token": "next-page"],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
            "frameworkUpdates": [
                "entityBatchUpdate": [
                    "mutations": [
                        ["payload": ["commentEntityPayload": Self.entity(
                            commentId: "c1",
                            key: "e1",
                            text: "My algebra teacher said this was a link to the test answers",
                            author: "@bdr8823",
                            likes: "74K",
                            replies: "751"
                        )]],
                        ["payload": ["commentSurfaceEntityPayload": Self.surface(key: "s1", avatar: "https://example.com/a1.jpg")]],
                        ["payload": ["commentEntityPayload": Self.entity(
                            commentId: "c2",
                            key: "e2",
                            text: "Gonna flag this for nudity",
                            author: "@Oatman69",
                            likes: "572K",
                            replies: "0"
                        )]],
                        ["payload": ["commentSurfaceEntityPayload": Self.surface(key: "s2", avatar: "https://example.com/a2.jpg")]],
                    ],
                ],
            ],
        ]
    }

    private static func thread(
        commentId: String,
        key: String,
        surface: String,
        text _: String,
        author _: String,
        likes _: String,
        replies: Int
    ) -> [String: Any] {
        var thread: [String: Any] = [
            "commentViewModel": [
                "commentViewModel": [
                    "commentId": commentId,
                    "commentKey": key,
                    "commentSurfaceKey": surface,
                ],
            ],
        ]

        if replies > 0 {
            thread["replies"] = [
                "commentRepliesRenderer": [
                    "contents": [
                        [
                            "continuationItemRenderer": [
                                "continuationEndpoint": [
                                    "continuationCommand": ["token": "replies-\(commentId)"],
                                ],
                            ],
                        ],
                    ],
                ],
            ]
        }
        return ["commentThreadRenderer": thread]
    }

    private static func entity(
        commentId: String,
        key: String,
        text: String,
        author: String,
        likes: String,
        replies: String
    ) -> [String: Any] {
        [
            "key": key,
            "properties": [
                "commentId": commentId,
                "content": ["content": text],
                "publishedTime": "7 years ago",
            ],
            "author": ["displayName": author, "channelId": "UC-\(commentId)"],
            "toolbar": ["likeCountNotliked": likes, "replyCount": replies],
        ]
    }

    private static func surface(key: String, avatar: String) -> [String: Any] {
        [
            "key": key,
            "avatar": [
                "avatarViewModel": [
                    "image": [
                        "sources": [
                            ["url": "https://example.com/small.jpg", "width": 32, "height": 32],
                            ["url": avatar, "width": 88, "height": 88],
                        ],
                    ],
                ],
            ],
        ]
    }

    // MARK: - Tests

    @Test("A page reads its threads, entities and tokens")
    func pageReadsThreadsAndTokens() {
        let page = CommentParser.parse(Self.page())

        #expect(page.comments.count == 2)
        #expect(page.totalCount == "2.4M")
        #expect(page.continuation == "next-page")
        #expect(page.sortTokens[.top] == "sort-top")
        #expect(page.sortTokens[.newest] == "sort-newest")

        let first = page.comments[0]
        #expect(first.id == "c1")
        #expect(first.authorName == "@bdr8823")
        #expect(first.authorChannelId == "UC-c1")
        #expect(first.text == "My algebra teacher said this was a link to the test answers")
        #expect(first.publishedTime == "7 years ago")
        #expect(first.likeCount == "74K")
        #expect(first.replyCount == 751)
        #expect(first.repliesContinuation == "replies-c1")
        #expect(first.hasReplies)
        // The largest avatar the page offers is the one a row draws.
        #expect(first.avatarURL?.absoluteString == "https://example.com/a1.jpg")

        let second = page.comments[1]
        #expect(second.repliesContinuation == nil)
        #expect(!second.hasReplies)
    }

    @Test("A thread's replies page reads its comments and its own next token")
    func repliesPageReadsComments() {
        let replies: [String: Any] = [
            "onResponseReceivedEndpoints": [
                [
                    "appendContinuationItemsAction": [
                        "continuationItems": [
                            [
                                "commentViewModel": [
                                    "commentViewModel": [
                                        "commentId": "r1",
                                        "commentKey": "er1",
                                        "commentSurfaceKey": "sr1",
                                    ],
                                ],
                            ],
                            [
                                "continuationItemRenderer": [
                                    "continuationEndpoint": [
                                        "continuationCommand": ["token": "more-replies"],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
            "frameworkUpdates": [
                "entityBatchUpdate": [
                    "mutations": [
                        ["payload": ["commentEntityPayload": Self.entity(
                            commentId: "r1",
                            key: "er1",
                            text: "A reply",
                            author: "@replier",
                            likes: "3",
                            replies: "0"
                        )]],
                    ],
                ],
            ],
        ]

        let page = CommentParser.parse(replies)
        #expect(page.comments.map(\.id) == ["r1"])
        #expect(page.comments.first?.text == "A reply")
        #expect(page.continuation == "more-replies")
    }

    @Test("The inline commentRenderer shape still reads")
    func legacyRendererReads() {
        let legacy: [String: Any] = [
            "onResponseReceivedEndpoints": [
                [
                    "appendContinuationItemsAction": [
                        "continuationItems": [
                            [
                                "commentThreadRenderer": [
                                    "comment": [
                                        "commentRenderer": [
                                            "commentId": "old-1",
                                            "authorText": ["simpleText": "@legacy"],
                                            "contentText": ["runs": [["text": "An old-style comment"]]],
                                            "publishedTimeText": ["runs": [["text": "1 year ago"]]],
                                            "voteCount": ["simpleText": "12"],
                                            "replyCount": 2,
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]

        let page = CommentParser.parse(legacy)
        #expect(page.comments.count == 1)
        #expect(page.comments.first?.id == "old-1")
        #expect(page.comments.first?.authorName == "@legacy")
        #expect(page.comments.first?.text == "An old-style comment")
        #expect(page.comments.first?.likeCount == "12")
        #expect(page.comments.first?.hasReplies == true)
    }

    @Test("The watch page's comment section names the token that opens it")
    func sectionTokenIsFound() {
        let watchPage: [String: Any] = [
            "contents": [
                "twoColumnWatchNextResults": [
                    "results": [
                        "results": [
                            "contents": [
                                ["itemSectionRenderer": ["sectionIdentifier": "video-item-section", "contents": []]],
                                [
                                    "itemSectionRenderer": [
                                        "sectionIdentifier": "comment-item-section",
                                        "contents": [
                                            [
                                                "continuationItemRenderer": [
                                                    "continuationEndpoint": [
                                                        "continuationCommand": ["token": "comments-token"],
                                                    ],
                                                ],
                                            ],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]

        #expect(CommentParser.sectionTokens(in: watchPage).first == "comments-token")
    }

    @Test("A watch page without a comment section has no token")
    func missingSectionHasNoToken() {
        let watchPage: [String: Any] = [
            "contents": [
                "singleColumnMusicWatchNextResultsRenderer": [
                    "tabbedRenderer": ["watchNextTabbedResultsRenderer": ["tabs": []]],
                ],
            ],
        ]

        #expect(CommentParser.sectionTokens(in: watchPage).isEmpty)
    }

    @Test("A watch page that names the section twice offers both tokens once each")
    func sectionTokensAreDeduped() {
        func section(_ token: String) -> [String: Any] {
            [
                "itemSectionRenderer": [
                    "sectionIdentifier": "comment-item-section",
                    "contents": [
                        [
                            "continuationItemRenderer": [
                                "continuationEndpoint": [
                                    "continuationCommand": ["token": token],
                                ],
                            ],
                        ],
                    ],
                ],
            ]
        }

        let watchPage: [String: Any] = [
            "contents": [
                "twoColumnWatchNextResults": ["results": ["results": ["contents": [section("first")]]]],
            ],
            "engagementPanels": [
                "engagementPanelSectionListRenderer": ["content": ["sectionListRenderer": ["contents": [section("second")]]]],
                "anotherPanel": ["sectionListRenderer": ["contents": [section("first")]]],
            ],
        ]

        let tokens = CommentParser.sectionTokens(in: watchPage)
        #expect(tokens.count == 2)
        #expect(Set(tokens) == ["first", "second"])
    }

    @Test("A signed-in page says what the viewer did to a comment, and whose it is")
    func viewerStateIsRead() {
        func page(likeState: String) -> [String: Any] {
            [
                "onResponseReceivedEndpoints": [
                    [
                        "reloadContinuationItemsCommand": [
                            "continuationItems": [
                                [
                                    "commentThreadRenderer": [
                                        "commentViewModel": [
                                            "commentViewModel": ["commentId": "c1", "commentKey": "e1"],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
                "frameworkUpdates": [
                    "entityBatchUpdate": [
                        "mutations": [
                            ["payload": ["commentEntityPayload": [
                                "key": "e1",
                                "properties": [
                                    "commentId": "c1",
                                    "content": ["content": "Mine, and I stand by it"],
                                    "toolbarStateKey": "t1",
                                ],
                                "author": ["displayName": "@me", "isCurrentUser": true],
                                "toolbar": ["likeCountNotliked": "1", "likeCountLiked": "2", "replyCount": "0"],
                            ]]],
                            ["payload": ["engagementToolbarStateEntityPayload": ["key": "t1", "likeState": likeState]]],
                        ],
                    ],
                ],
            ]
        }

        let liked = CommentParser.parse(page(likeState: "TOOLBAR_LIKE_STATE_LIKED")).comments.first
        #expect(liked?.isByViewer == true)
        #expect(liked?.rating == .like)

        let disliked = CommentParser.parse(page(likeState: "TOOLBAR_LIKE_STATE_DISLIKED")).comments.first
        #expect(disliked?.rating == .dislike)

        let untouched = CommentParser.parse(page(likeState: "TOOLBAR_LIKE_STATE_INDIFFERENT")).comments.first
        #expect(untouched?.rating == CommentRating.unrated)
    }

    @Test("An image or GIF attachment is read from the comment's surface")
    func attachmentIsRead() {
        let page: [String: Any] = [
            "onResponseReceivedEndpoints": [
                [
                    "reloadContinuationItemsCommand": [
                        "continuationItems": [
                            [
                                "commentThreadRenderer": [
                                    "commentViewModel": [
                                        "commentViewModel": [
                                            "commentId": "c1",
                                            "commentKey": "e1",
                                            "commentSurfaceKey": "s1",
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
            "frameworkUpdates": [
                "entityBatchUpdate": [
                    "mutations": [
                        ["payload": ["commentEntityPayload": [
                            "key": "e1",
                            "properties": ["commentId": "c1", "content": ["content": ""]],
                            "author": ["displayName": "@gif"],
                            "toolbar": ["likeCountNotliked": "1", "replyCount": "0"],
                        ]]],
                        ["payload": ["commentSurfaceEntityPayload": [
                            "key": "s1",
                            "imageAttachmentViewModel": [
                                "commentImageAttachmentViewModel": [
                                    "width": 480,
                                    "height": 270,
                                    "imageFormatHint": "IMAGE_FORMAT_ANIMATED_WEBP",
                                    "image": [
                                        "sources": [
                                            ["url": "https://example.com/cat.webp", "width": 480, "height": 270],
                                        ],
                                    ],
                                ],
                            ],
                        ]]],
                    ],
                ],
            ],
        ]

        let comment = CommentParser.parse(page).comments.first
        #expect(comment?.attachment?.url.absoluteString == "https://example.com/cat.webp")
        #expect(comment?.attachment?.isGIF == true)
        #expect(comment?.attachment?.width == 480)
        #expect(comment?.attachment?.height == 270)
    }

    @Test("A comment's toolbar commands are read")
    func actionsAreRead() {
        let page: [String: Any] = [
            "onResponseReceivedEndpoints": [
                [
                    "reloadContinuationItemsCommand": [
                        "continuationItems": [
                            [
                                "commentThreadRenderer": [
                                    "commentViewModel": [
                                        "commentViewModel": [
                                            "commentId": "c1",
                                            "commentKey": "e1",
                                            "toolbarSurfaceKey": "t1",
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
            "frameworkUpdates": [
                "entityBatchUpdate": [
                    "mutations": [
                        ["payload": ["commentEntityPayload": [
                            "key": "e1",
                            "properties": ["commentId": "c1", "content": ["content": "Hi"]],
                            "author": ["displayName": "@me"],
                            "toolbar": [
                                "likeCountNotliked": "1",
                                "likeCountLiked": "2",
                                "replyCount": "0",
                            ],
                        ]]],
                        ["payload": ["engagementToolbarSurfaceEntityPayload": [
                            "key": "t1",
                            "likeCommand": [
                                "innertubeCommand": [
                                    "performCommentActionEndpoint": ["action": "like-token"],
                                ],
                            ],
                            "unlikeCommand": [
                                "innertubeCommand": [
                                    "performCommentActionEndpoint": ["action": "unlike-token"],
                                ],
                            ],
                            "replyCommand": [
                                "innertubeCommand": [
                                    "createCommentReplyDialogEndpoint": [
                                        "dialog": [
                                            "commentReplyDialogRenderer": [
                                                "replyButton": [
                                                    "buttonRenderer": [
                                                        "serviceEndpoint": [
                                                            "createCommentReplyEndpoint": [
                                                                "createReplyParams": "reply-token",
                                                            ],
                                                        ],
                                                    ],
                                                ],
                                            ],
                                        ],
                                    ],
                                ],
                            ],
                        ]]],
                    ],
                ],
            ],
        ]

        let comment = CommentParser.parse(page).comments.first
        #expect(comment?.actions.like == "like-token")
        #expect(comment?.actions.unlike == "unlike-token")
        #expect(comment?.actions.replyParams == "reply-token")
        #expect(comment?.actions.canLike == true)
        #expect(comment?.actions.canReply == true)
        #expect(comment?.likeCountLiked == "2")
    }

    @Test("The comment box reads the submit button's parameters")
    func composerReadsSubmitButton() {
        let page: [String: Any] = [
            "onResponseReceivedEndpoints": [
                [
                    "reloadContinuationItemsCommand": [
                        "continuationItems": [
                            [
                                "commentsHeaderRenderer": [
                                    "commentsCount": ["runs": [["text": "3"]]],
                                    "createRenderer": [
                                        "commentSimpleboxRenderer": [
                                            "submitButton": [
                                                "buttonRenderer": [
                                                    "serviceEndpoint": [
                                                        "createCommentEndpoint": [
                                                            "createCommentParams": "params-token",
                                                        ],
                                                    ],
                                                ],
                                            ],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]

        let composer = CommentParser.parse(page).composer
        #expect(composer?.canPost == true)
        #expect(composer?.createParams == "params-token")
    }

    @Test("The comment box says whether the viewer can write, and with what")
    func composerIsRead() {
        func page(_ box: [String: Any]) -> [String: Any] {
            [
                "onResponseReceivedEndpoints": [
                    [
                        "reloadContinuationItemsCommand": [
                            "continuationItems": [
                                [
                                    "commentsHeaderRenderer": [
                                        "commentsCount": ["runs": [["text": "3"]]],
                                        "createRenderer": ["commentSimpleboxRenderer": box],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ]
        }

        let signedOut = CommentParser.parse(page(["prepareAccountEndpoint": ["modalEndpoint": [:]]])).composer
        #expect(signedOut?.canPost == false)
        #expect(signedOut?.createParams == nil)

        let signedIn = CommentParser.parse(page([
            "submitEndpoint": ["createCommentEndpoint": ["createCommentParams": "params-token"]],
        ])).composer
        #expect(signedIn?.canPost == true)
        #expect(signedIn?.createParams == "params-token")
    }
}
