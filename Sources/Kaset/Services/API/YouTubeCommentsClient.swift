import CryptoKit
import Foundation

// MARK: - YouTubeCommentsClientProtocol

/// Reads a video's comments.
///
/// Its own protocol because its host is its own: comments are served by `www.youtube.com`, not by the
/// Music API `YTMusicClient` talks to, and nothing about reading them needs the signed-in session.
@MainActor
protocol YouTubeCommentsClientProtocol: Sendable {
    /// Opens a video's comment section: the watch page's token, then the first page of threads.
    func comments(videoId: String) async throws -> CommentPage

    /// Asks for a page with a token: the next page, another sort order, or a thread's replies.
    func comments(continuation: String) async throws -> CommentPage
}

// MARK: - CommentsError

/// Why a video has no comments to show.
enum CommentsError: LocalizedError {
    /// The video's watch page carries no comment section: the owner turned them off, or the video is
    /// not one comments can be left on.
    case commentsTurnedOff

    var errorDescription: String? {
        switch self {
        case .commentsTurnedOff:
            String(localized: "Comments are turned off for this track.")
        }
    }
}

// MARK: - YouTubeCommentsClient

/// The comments of the playing track, read from YouTube's web client.
///
/// Comments are not part of the Music API: `music.youtube.com`'s `next` carries no comment section at
/// all, for a song, an art track or a podcast episode. The comments belong to the YouTube video the
/// track is backed by, and that host answers the same `next` endpoint the app already speaks — with a
/// `WEB` client identity and the key the app already holds (`YTMusicClient.apiKey`), which the host
/// accepts as its own.
///
/// The viewer's session goes with every request when the app has one, hashed for the web host's own
/// origin. Signed out the pages still read; signed in they carry the viewer's own like state, their
/// own comments, and the endpoints a like, reply or post would call.
@MainActor
final class YouTubeCommentsClient: YouTubeCommentsClientProtocol {
    /// The web client's API host. Not `music.youtube.com`: its `next` has no comment section.
    private static let baseURL = "https://www.youtube.com/youtubei/v1"
    /// The web host's origin. The SAPISID hash is computed over it, and the request must name it.
    static let origin = "https://www.youtube.com"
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

    // MARK: - Public

    func comments(videoId: String) async throws -> CommentPage {
        guard !videoId.isEmpty else { throw YTMusicError.invalidInput("A video id is required") }

        // The watch page's `next` names the comment section's token; the threads themselves are the
        // page that token opens.
        let watchPage = try await self.request(body: ["videoId": videoId])
        let tokens = CommentParser.sectionTokens(in: watchPage)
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
            page.totalCount = CommentParser.parse(watchPage).totalCount
        }
        self.logger.info("Comments for \(videoId): \(page.comments.count) threads, total: \(page.totalCount ?? "-")")
        return page
    }

    func comments(continuation: String) async throws -> CommentPage {
        guard !continuation.isEmpty else { throw YTMusicError.invalidInput("A continuation is required") }
        let page = try await self.request(body: ["continuation": continuation])
        return CommentParser.parse(page)
    }

    // MARK: - Transport

    /// The viewer's session, when there is one, in the shape the web host checks: the cookies it was
    /// signed in with, and `SAPISIDHASH` over the web origin. Signed out, the request still names the
    /// origin and nothing more.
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

    private func request(body: [String: Any]) async throws -> [String: Any] {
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

        guard let url = URL(string: "\(Self.baseURL)/next?key=\(YTMusicClient.apiKey)&prettyPrint=false") else {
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
}
