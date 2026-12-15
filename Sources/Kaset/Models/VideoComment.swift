import CoreGraphics
import Foundation

// MARK: - VideoComment

/// One comment on the playing item, as YouTube's web comments endpoint renders it.
///
/// Comments are not a YouTube Music API concept: `music.youtube.com`'s `next` carries no comment
/// section with the `WEB_REMIX` client. They belong to the YouTube video every track is backed by —
/// an art track for album audio, a music video, a podcast episode — and are read from
/// `music.youtube.com` with the `WEB` client (`YouTubeCommentsClient`). See
/// [ADR-0068](../adr/0068-comments-in-the-now-playing-sidebar.md).
struct VideoComment: Identifiable, Hashable, Sendable {
    /// The comment's own id, stable across the pages a thread arrives on.
    let id: String
    /// The author's handle, e.g. `@name`.
    let authorName: String
    /// The author's channel id, when the page names one.
    let authorChannelId: String?
    /// The author's avatar.
    let avatarURL: URL?
    /// The comment's text, as YouTube renders it.
    let text: String
    /// The age in the page's own words ("7 years ago"). Kept as words rather than turned into a
    /// date: the server never sends one, and a date computed here would be a guess.
    let publishedTime: String
    /// Likes as YouTube abbreviates them ("74K"), or `nil` when it sends none.
    let likeCount: String?
    /// Likes as YouTube words them once the viewer has liked the comment.
    let likeCountLiked: String?
    /// Replies the thread says it has, whether or not they are loaded.
    var replyCount: Int
    /// Whether the viewer wrote this comment. The page says so for the signed-in viewer only.
    var isByViewer: Bool = false
    /// What the viewer has already said about it, when they are signed in.
    var rating: CommentRating = .unrated
    /// The image or GIF attached to the comment, when it has one.
    var attachment: CommentAttachment?
    /// The endpoints the page offers for this comment: like and reply.
    var actions = CommentActions()
    /// Replies loaded on demand; empty until the thread is opened.
    var replies: [VideoComment] = []
    /// Token that pages the rest of a thread's replies, or `nil` when none are left.
    var repliesContinuation: String?

    /// Whether the thread has replies that are not on screen yet.
    var hasUnloadedReplies: Bool {
        self.repliesContinuation != nil
    }

    /// Whether the thread has any replies to open.
    var hasReplies: Bool {
        self.replyCount > 0 || self.hasUnloadedReplies || !self.replies.isEmpty
    }

    /// The like count to draw for the viewer's current rating.
    var displayLikeCount: String? {
        self.rating == .like ? (self.likeCountLiked ?? self.likeCount) : self.likeCount
    }
}

// MARK: - CommentAttachment

/// An image or animated GIF attached to a comment.
///
/// YouTube sends the attachment as a view model on the comment's surface entity, not as text in
/// the comment. The URL is a signed link with a short life, so the model keeps the URL the page
/// sent instead of copying the image.
struct CommentAttachment: Hashable, Sendable {
    let url: URL
    let width: Int?
    let height: Int?
    /// Whether the attachment is animated. YouTube sends a GIF as an animated WebP, so the
    /// `imageFormatHint` and the URL both say so; a `.gif` extension is the fallback.
    let isGIF: Bool

    /// The attachment's shape, when the page states both sides.
    var aspectRatio: CGFloat? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGFloat(width) / CGFloat(height)
    }
}

// MARK: - CommentActions

/// The commands a comment's toolbar carries. Each is an opaque token the page issued for this
/// viewer and this comment; the app sends it back unchanged.
struct CommentActions: Hashable, Sendable {
    var like: String?
    var unlike: String?
    /// The parameters `comment/create_comment_reply` takes for a reply to this comment.
    var replyParams: String?

    /// Whether the page offers a like or an unlike for this comment.
    var canLike: Bool {
        self.like != nil || self.unlike != nil
    }

    /// Whether the page offers a reply box for this comment.
    var canReply: Bool {
        self.replyParams != nil
    }
}

// MARK: - CommentRating

/// What the signed-in viewer has said about a comment. Signed out, every comment reads `.unrated`.
enum CommentRating: String, Sendable, CaseIterable {
    case unrated
    case like
    case dislike
}

// MARK: - CommentComposer

/// The comment box a page offers: whether the viewer can write in it, and what posting needs.
///
/// Signed out, the box is a sign-in prompt and says so. Signed in, it carries the parameters
/// `comment/create_comment` takes, which is what a post is: those parameters and the text.
struct CommentComposer: Sendable, Equatable {
    /// Whether the page offers a box the viewer can write in.
    let canPost: Bool
    /// The parameters a post needs, when the page carries them.
    let createParams: String?
}

// MARK: - CommentPage

/// One page of a video's comments: the threads, the total the page states, and how to page on.
struct CommentPage: Sendable {
    var comments: [VideoComment] = []
    /// The comment count as the header words it ("2.4M", "281"), when the page carries one.
    var totalCount: String?
    /// Token that pages the next comments, or `nil` at the end.
    var continuation: String?
    /// The sort orders the header offers, each with the token that asks for it.
    var sortTokens: [CommentSort: String] = [:]
    /// The comment box, when the page carries one.
    var composer: CommentComposer?
}

// MARK: - CommentSort

/// The order YouTube's comments are read in.
///
/// The tokens are the page's own: each sort is a continuation request, so the header's menu is what
/// says which orders exist. A page that offers none leaves ``CommentsService/availableSorts`` empty
/// and the column draws no picker rather than faking an order.
enum CommentSort: String, CaseIterable, Identifiable, Sendable {
    case top
    case newest

    var id: String {
        self.rawValue
    }

    var title: String {
        switch self {
        case .top: String(localized: "Top")
        case .newest: String(localized: "Newest")
        }
    }

    /// The sort a menu entry names, matched against the labels the header writes ("Top comments",
    /// "Newest first", "Top", "Newest").
    static func matching(title: String) -> CommentSort? {
        let lowercased = title.lowercased()
        if lowercased.hasPrefix("newest") { return .newest }
        if lowercased.hasPrefix("top") { return .top }
        return nil
    }
}

