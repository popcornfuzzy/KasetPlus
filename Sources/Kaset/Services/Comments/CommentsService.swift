import Foundation
import Observation
import os

// MARK: - CommentsService

/// The comments of the playing track, as the Now Playing sidebar shows them.
///
/// One request per track until the page is opened, its pages kept for the session, and results for a
/// track that is no longer current discarded by generation — the same shape as
/// ``PodcastTranscriptService``. Everything the card and the page draw is read from here, so a track
/// change cannot leave one of them showing another track's conversation.
@MainActor
@Observable
final class CommentsService {
    /// The threads of ``videoId`` in the chosen order, or an empty list while loading.
    private(set) var comments: [VideoComment] = []

    /// The comment total as the page words it ("2.4M"), once a page has said so.
    private(set) var totalCount: String?

    /// The track these comments belong to.
    private(set) var videoId: String?

    /// Whether the first page is in flight.
    private(set) var isLoading = false

    /// Whether a further page is in flight.
    private(set) var isLoadingMore = false

    /// Whether the section exists at all. A track whose comments are turned off says so instead of
    /// showing an empty list that looks like a failure.
    private(set) var commentsAreTurnedOff = false

    /// Why the last request failed, in the reader's words.
    private(set) var errorMessage: String?

    /// The order the page was asked for.
    private(set) var sort: CommentSort = .top

    /// The orders this track's page offers. Empty when the header named none, in which case no picker
    /// is drawn at all.
    private(set) var availableSorts: [CommentSort] = []

    /// Whether another page of comments can be loaded.
    private(set) var canLoadMore = false

    /// Threads whose replies are being fetched, so a row can show it is working.
    private(set) var loadingReplyIds: Set<String> = []

    /// The comment box the page offered, once a page has loaded.
    private(set) var composer: CommentComposer?

    /// Whether the viewer can write a comment here: the page offered a box and a session is what it
    /// offered. Reading is never gated on this.
    var canPostComment: Bool {
        self.composer?.canPost ?? false
    }

    private let client: any YouTubeCommentsClientProtocol
    private var continuation: String?
    private var sortTokens: [CommentSort: String] = [:]
    private var cache: [String: CommentPage] = [:]
    private var generation = 0

    private static let logger = DiagnosticsLogger.api

    init(client: any YouTubeCommentsClientProtocol) {
        self.client = client
    }

    // MARK: - Reading

    /// The count the card shows for a track: the page's own wording once a page has loaded, or `nil`
    /// while nothing has been asked for.
    func countText(for videoId: String?) -> String? {
        guard let videoId, videoId == self.videoId else { return nil }
        return self.totalCount
    }

    /// The top comment the card previews, once the page has loaded.
    func previewComment(for videoId: String?) -> VideoComment? {
        guard let videoId, videoId == self.videoId else { return nil }
        return self.comments.first
    }

    /// Whether any comments are on hand for a track, which is what the card's preview needs.
    func hasComments(for videoId: String?) -> Bool {
        self.previewComment(for: videoId) != nil
    }

    // MARK: - Loading

    /// Loads the track's first page unless it is already on screen.
    func loadIfNeeded(videoId: String) async {
        guard !videoId.isEmpty else { return }
        // Already on this track, with a page on screen or a request in flight: nothing to do.
        if self.videoId == videoId,
           self.isLoading || !self.comments.isEmpty || self.commentsAreTurnedOff
        {
            return
        }
        await self.load(videoId: videoId)
    }

    /// Loads the track's first page in the chosen order, from the session cache when it can.
    func load(videoId: String, forceRefresh: Bool = false) async {
        guard !videoId.isEmpty else { return }

        let key = Self.cacheKey(videoId: videoId, sort: self.sort)
        if !forceRefresh, let cached = self.cache[key] {
            self.generation += 1
            self.apply(cached, videoId: videoId, requestID: self.generation)
            return
        }

        self.generation += 1
        let requestID = self.generation

        // A different track starts from its own blank page; the same track keeps what it has while a
        // refresh runs, so the reader does not watch their comments disappear.
        if self.videoId != videoId {
            self.comments = []
            self.totalCount = nil
            self.availableSorts = []
            self.sortTokens = [:]
            self.composer = nil
        }
        self.videoId = videoId
        self.continuation = nil
        self.canLoadMore = false
        self.commentsAreTurnedOff = false
        self.errorMessage = nil
        self.isLoading = true

        do {
            let page = try await self.client.comments(videoId: videoId)
            guard !Task.isCancelled, requestID == self.generation else { return }
            self.cache[key] = page
            self.apply(page, videoId: videoId, requestID: requestID)
        } catch is CancellationError {
            guard requestID == self.generation else { return }
            self.isLoading = false
        } catch {
            guard !Task.isCancelled, requestID == self.generation else { return }
            self.isLoading = false
            if case CommentsError.commentsTurnedOff = error {
                self.commentsAreTurnedOff = true
                self.errorMessage = nil
                Self.logger.info("Comments are turned off for \(videoId)")
            } else {
                self.errorMessage = Self.message(for: error)
                Self.logger.error("Comments failed for \(videoId): \(error.localizedDescription)")
            }
        }
    }

    /// Loads more of the same conversation.
    func loadMore() async {
        guard let continuation, !self.isLoading, !self.isLoadingMore, let videoId = self.videoId else { return }
        let requestID = self.generation
        self.isLoadingMore = true
        defer { self.isLoadingMore = false }

        do {
            let page = try await self.client.comments(continuation: continuation)
            guard !Task.isCancelled, requestID == self.generation else { return }
            self.continuation = page.continuation
            self.canLoadMore = page.continuation != nil
            if let total = page.totalCount { self.totalCount = total }
            let known = Set(self.comments.map(\.id))
            self.comments.append(contentsOf: page.comments.filter { !known.contains($0.id) })
            self.cacheSelf(videoId: videoId)
        } catch {
            guard requestID == self.generation else { return }
            self.errorMessage = Self.message(for: error)
            Self.logger.error("Loading more comments failed: \(error.localizedDescription)")
        }
    }

    /// Switches the conversation's order, when the page offers the one asked for.
    func select(sort: CommentSort) async {
        guard sort != self.sort, let videoId = self.videoId, let token = self.sortTokens[sort] else { return }
        self.sort = sort
        self.generation += 1
        let requestID = self.generation

        let key = Self.cacheKey(videoId: videoId, sort: sort)
        if let cached = self.cache[key] {
            self.apply(cached, videoId: videoId, requestID: requestID)
            return
        }

        self.isLoading = true
        self.errorMessage = nil

        do {
            let page = try await self.client.comments(continuation: token)
            guard !Task.isCancelled, requestID == self.generation else { return }
            self.cache[key] = page
            self.apply(page, videoId: videoId, requestID: requestID)
        } catch {
            guard requestID == self.generation else { return }
            self.isLoading = false
            self.errorMessage = Self.message(for: error)
        }
    }

    /// Loads a thread's replies, once, when the reader opens it.
    func loadReplies(for commentId: String) async {
        guard let index = self.comments.firstIndex(where: { $0.id == commentId }),
              let token = self.comments[index].repliesContinuation,
              !self.loadingReplyIds.contains(commentId)
        else { return }

        let requestID = self.generation
        self.loadingReplyIds.insert(commentId)
        defer { self.loadingReplyIds.remove(commentId) }

        do {
            let page = try await self.client.comments(continuation: token)
            guard !Task.isCancelled, requestID == self.generation,
                  let index = self.comments.firstIndex(where: { $0.id == commentId })
            else { return }

            let known = Set(self.comments[index].replies.map(\.id))
            self.comments[index].replies.append(contentsOf: page.comments.filter { !known.contains($0.id) })
            self.comments[index].repliesContinuation = page.continuation
        } catch {
            guard requestID == self.generation else { return }
            self.errorMessage = Self.message(for: error)
            Self.logger.error("Loading replies failed: \(error.localizedDescription)")
        }
    }

    /// Clears what is on screen for a track that is no longer playing. The session cache is kept:
    /// coming back to a track must not fetch it again.
    func reset() {
        self.generation += 1
        self.comments = []
        self.totalCount = nil
        self.videoId = nil
        self.isLoading = false
        self.isLoadingMore = false
        self.commentsAreTurnedOff = false
        self.errorMessage = nil
        self.availableSorts = []
        self.sortTokens = [:]
        self.continuation = nil
        self.canLoadMore = false
        self.loadingReplyIds = []
        self.composer = nil
    }

    // MARK: - Applying

    private func apply(_ page: CommentPage, videoId: String, requestID: Int) {
        guard requestID == self.generation else { return }

        self.videoId = videoId
        self.comments = page.comments
        if let total = page.totalCount {
            self.totalCount = total
        }
        if !page.sortTokens.isEmpty {
            self.sortTokens = page.sortTokens
            self.availableSorts = CommentSort.allCases.filter { page.sortTokens[$0] != nil }
        }
        if let composer = page.composer {
            self.composer = composer
        }
        self.continuation = page.continuation
        self.canLoadMore = page.continuation != nil
        self.errorMessage = nil
        self.isLoading = false
    }

    private func cacheSelf(videoId: String) {
        var page = CommentPage()
        page.comments = self.comments
        page.totalCount = self.totalCount
        page.continuation = self.continuation
        page.sortTokens = self.sortTokens
        page.composer = self.composer
        self.cache[Self.cacheKey(videoId: videoId, sort: self.sort)] = page
    }

    private static func cacheKey(videoId: String, sort: CommentSort) -> String {
        "\(videoId)#\(sort.rawValue)"
    }

    private static func message(for error: Error) -> String {
        if let commentsError = error as? CommentsError {
            return commentsError.errorDescription ?? String(localized: "Couldn't load comments.")
        }
        if let ytMusicError = error as? YTMusicError {
            return ytMusicError.userFriendlyMessage
        }
        return error.localizedDescription
    }
}
