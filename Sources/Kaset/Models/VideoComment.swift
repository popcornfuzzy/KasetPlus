import Foundation

// MARK: - VideoComment

/// One comment on the playing item, as YouTube's web comments endpoint renders it.
///
/// Comments are not a YouTube Music concept: `music.youtube.com`'s `next` carries no comment
/// section at all. They belong to the YouTube video every track is backed by — an art track for
/// album audio, a music video, a podcast episode — and are read from `www.youtube.com`
/// (`YouTubeCommentsClient`). See [ADR-0068](../adr/0068-comments-in-now-playing-sidebar.md).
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
    /// Replies the thread says it has, whether or not they are loaded.
    let replyCount: Int
    /// Whether the viewer wrote this comment. The page says so for the signed-in viewer only.
    var isByViewer: Bool = false
    /// What the viewer has already said about it, when they are signed in.
    var rating: CommentRating = .unrated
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
}

// MARK: - CommentRating

/// What the signed-in viewer has said about a comment. Signed out, every comment reads `.none`.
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
