import CryptoKit
import Foundation

// MARK: - YouTubeCommentsClientProtocol

/// Reads and writes a video's comments.
///
/// Its own protocol because its host is its own: comments are served by `music.youtube.com` with
/// the `WEB` client, not by the Music API `YTMusicClient` talks to with `WEB_REMIX`, and nothing
/// about reading them needs the signed-in session.
@MainActor
protocol YouTubeCommentsClientProtocol: Sendable {
    /// Opens a video's comment section: the watch page's token, then the first page of threads.
    func comments(videoId: String) async throws -> CommentPage

    /// Asks for a page with a token: the next page, another sort order, or a thread's replies.
    func comments(continuation: String) async throws -> CommentPage

    /// Sends one of the toolbar's comment actions (like or unlike).
    func performCommentAction(action: String) async throws

    /// Posts a text comment on a video.
    func postComment(text: String, createParams: String) async throws

    /// Posts a text reply to a comment.
    func reply(text: String, replyParams: String) async throws
}

// MARK: - CommentsError

/// Why a video has no comments to show, or why a comment could not be written.
enum CommentsError: LocalizedError {
    /// The video's watch page carries no comment section: the owner turned them off, or the video is
    /// not one comments can be left on.
    case commentsTurnedOff
    /// The page offers no comment box for this viewer.
    case notSignedIn

    var errorDescription: String? {
        switch self {
        case .commentsTurnedOff:
            String(localized: "Comments are turned off for this track.")
        case .notSignedIn:
            String(localized: "Sign in to comment.")
        }
    }
}

// MARK: - YouTubeCommentsClient

/// The comments of the playing track, read from YouTube Music's web client.
///
/// Comments are not part of the Music API: `music.youtube.com`'s `next` carries no comment section
/// with the `WEB_REMIX` client. The same host answers the same `next` endpoint with the `WEB`
/// client identity, and that page carries the comments, their toolbar commands and the comment
/// box. The host accepts the key the app already holds (`YTMusicClient.apiKey`).
///
/// The viewer's session goes with every request when the app has one, hashed for the Music host's
/// own origin. Signed out the pages still read; signed in they carry the viewer's own like state,
/// their own comments, and the endpoints a like, reply or post calls.
@MainActor
final class YouTubeCommentsClient: YouTubeCommentsClientProtocol {
    /// The Music host. Its `next` carries comments with the `WEB` client.
    private static let baseURL = "https://music.youtube.com/youtubei/v1"
    /// The Music host's origin. The SAPISID hash is computed over it, and the request must name it.
    static let origin = "https://music.youtube.com"
    private static let clientVersion = "2.20250310.01.00"
    private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    private let session: URLSession
    /// The viewer's cookies and `SAPISID`, when the app is signed in. Injected so tests do not need
    /// WebKit, and optional so reading comments never requires a session.
    private let webKitManager: (any WebKitManagerProtocol)?
    private let logger = DiagnosticsLogger.api

    init(session: URLSession? = nil, webKitManager: (any WebKitManagerProtocol)? = nil) {
        self.webKitManager = webKitManager
        if let session {
            self.session = session
            return
        }

        let configuration = URLSessionConfiguration.default
        configuration.httpAdditionalHeaders = [
            "User-Agent": Self.browserUserAgent,
            "Accept-Encoding": "gzip, deflate, br",
        ]
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: configuration)
    }

    // MARK: - Reading

    func comments(videoId: String) async throws -> CommentPage {
        guard !videoId.isEmpty else { throw YTMusicError.invalidInput("A video id is required") }

        // The watch page's `next` names the comment section's token; the threads themselves are the
        // page that token opens.
        let watchPage = try await self.request(endpoint: "next", body: ["videoId": videoId])
        let tokens = await JSONPayload(value: watchPage).parseOffMain { payload in
            CommentParser.sectionTokens(in: payload)
        }
        guard !tokens.isEmpty else {
            self.logger.info("No comment section for \(videoId): comments are turned off")
            throw CommentsError.commentsTurnedOff
        }

        // A watch page names the section more than once — in the watch results and again in its
        // engagement panels — and only one of those tokens opens the page carrying the header, its
        // count and the sort orders. Ask each until one answers with a header, keeping the last page
        // read as the fallback, because the walk that finds them promises no order.
        var page: CommentPage?
        for token in tokens {
            let candidate = try await self.comments(continuation: token)
            page = candidate
            if candidate.sortTokens.isEmpty == false || candidate.totalCount != nil { break }
        }

        guard var page else { throw CommentsError.commentsTurnedOff }
        if page.totalCount == nil {
            page.totalCount = await JSONPayload(value: watchPage).parseOffMain { payload in
                CommentParser.parse(payload).totalCount
            }
        }
        self.logger.info("Comments for \(videoId): \(page.comments.count) threads, total: \(page.totalCount ?? "-")")
        return page
    }

    func comments(continuation: String) async throws -> CommentPage {
        guard !continuation.isEmpty else { throw YTMusicError.invalidInput("A continuation is required") }
        let page = try await self.request(endpoint: "next", body: ["continuation": continuation])
        return await JSONPayload(value: page).parseOffMain { payload in
            CommentParser.parse(payload)
        }
    }

    // MARK: - Writing

    func performCommentAction(action: String) async throws {
        guard !action.isEmpty else { throw YTMusicError.invalidInput("A comment action is required") }
        // The endpoint takes the toolbar's token as a one-item `actions` array, not as `action`.
        _ = try await self.request(
            endpoint: "comment/perform_comment_action",
            body: ["actions": [action]]
        )
    }

    func postComment(text: String, createParams: String) async throws {
        guard !createParams.isEmpty else { throw CommentsError.notSignedIn }
        let body: [String: Any] = [
            "createCommentParams": createParams,
            "commentText": text.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        _ = try await self.request(endpoint: "comment/create_comment", body: body)
    }

    func reply(text: String, replyParams: String) async throws {
        guard !replyParams.isEmpty else { throw CommentsError.notSignedIn }
        let body: [String: Any] = [
            "createReplyParams": replyParams,
            "commentText": text.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        _ = try await self.request(endpoint: "comment/create_comment_reply", body: body)
    }

    // MARK: - Transport

    /// The viewer's session, when there is one, in the shape the Music host checks: the cookies it
    /// was signed in with, and `SAPISIDHASH` over the Music origin. Signed out, the request still
    /// names the origin and nothing more.
    private func authHeaders() async -> [String: String] {
        var headers = [
            "Origin": Self.origin,
            "Referer": Self.origin + "/",
        ]

        guard let webKitManager,
              let cookies = await webKitManager.cookieHeader(for: "youtube.com"),
              let sapisid = await webKitManager.getSAPISID()
        else { return headers }

        let timestamp = Int(Date().timeIntervalSince1970)
        let digest = Insecure.SHA1.hash(data: Data("\(timestamp) \(sapisid) \(Self.origin)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()

        headers["Cookie"] = cookies
        headers["Authorization"] = "SAPISIDHASH \(timestamp)_\(digest)"
        headers["X-Goog-AuthUser"] = "0"
        headers["X-Origin"] = Self.origin
        return headers
    }

    private func request(endpoint: String, body: [String: Any]) async throws -> [String: Any] {
        var fullBody = body
        fullBody["context"] = [
            "client": [
                "clientName": "WEB",
                "clientVersion": Self.clientVersion,
                "hl": "en",
                "gl": "US",
            ],
            "user": ["lockedSafetyMode": false],
        ]

        guard let url = URL(string: "\(Self.baseURL)/\(endpoint)?key=\(YTMusicClient.apiKey)&prettyPrint=false") else {
            throw YTMusicError.unknown(message: "Invalid comments URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in await self.authHeaders() {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: fullBody)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await self.session.data(for: request)
        } catch {
            throw YTMusicError.networkError(underlying: error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw YTMusicError.networkError(underlying: URLError(.badServerResponse))
        }
        guard (200 ... 299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw YTMusicError.authExpired
            }
            throw YTMusicError.apiError(
                message: YTMusicClient.serverErrorMessage(from: data),
                code: http.statusCode
            )
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YTMusicError.parseError(message: "Comments response is not a JSON object")
        }
        return json
    }
}

// MARK: - CommentsClientStub

/// A comments client with nothing to say, for the app's UI-test mode and the offscreen harness:
/// mounting the window must not reach the network.
struct CommentsClientStub: YouTubeCommentsClientProtocol {
    func comments(videoId _: String) async throws -> CommentPage {
        throw CommentsError.commentsTurnedOff
    }

    func comments(continuation _: String) async throws -> CommentPage {
        throw CommentsError.commentsTurnedOff
    }

    func performCommentAction(action _: String) async throws {
        throw CommentsError.commentsTurnedOff
    }

    func postComment(text _: String, createParams _: String) async throws {
        throw CommentsError.commentsTurnedOff
    }

    func reply(text _: String, replyParams _: String) async throws {
        throw CommentsError.commentsTurnedOff
    }
}
