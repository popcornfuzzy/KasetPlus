import Foundation
import Testing

@testable import Kaset

/// What the comments client sends: the viewer's session when the app has one, the Music host's own
/// origin either way, and the endpoint and token the page named for a write.
@MainActor
@Suite(.serialized)
struct CommentClientAuthTests {
    /// One request's headers, URL and JSON body, captured off the wire.
    private final class Captured: @unchecked Sendable {
        var headers: [String: String] = [:]
        var requests: [(url: URL, body: [String: Any])] = []
    }

    private static func requestHeaders(webKitManager: any WebKitManagerProtocol) async throws -> [String: String] {
        defer { MockURLProtocol.reset() }

        let captured = Captured()
        MockURLProtocol.requestHandler = { request in
            captured.headers = request.allHTTPHeaderFields ?? [:]
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"onResponseReceivedEndpoints":[]}"#.utf8))
        }

        let client = YouTubeCommentsClient(
            session: MockURLProtocol.makeMockSession(),
            webKitManager: webKitManager
        )
        _ = try await client.comments(continuation: "page-token")
        return captured.headers
    }

    /// The request body, whether URLSession kept it as data or turned it into a stream.
    nonisolated private static func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    private static func makeWriteClient(_ captured: Captured) -> YouTubeCommentsClient {
        MockURLProtocol.requestHandler = { request in
            let body = Self.bodyData(from: request)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            captured.requests.append((request.url!, body))
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data("{}".utf8))
        }
        return YouTubeCommentsClient(session: MockURLProtocol.makeMockSession())
    }

    @Test("A signed-in request carries the cookies and a SAPISID hash for the Music origin")
    func signedInRequestCarriesSession() async throws {
        let webKitManager = MockWebKitManager()
        webKitManager.allCookies = [
            HTTPCookie(properties: [
                .domain: "youtube.com",
                .path: "/",
                .name: "SAPISID",
                .value: "test-cookie-value",
            ])!,
        ]
        webKitManager.sapisidValue = "test-sapisid"

        let headers = try await Self.requestHeaders(webKitManager: webKitManager)

        #expect(headers["Cookie"]?.contains("SAPISID=test-cookie-value") == true)
        #expect(headers["X-Origin"] == "https://music.youtube.com")
        #expect(headers["X-Goog-AuthUser"] == "0")
        #expect(headers["Origin"] == "https://music.youtube.com")

        let authorization = try #require(headers["Authorization"])
        #expect(authorization.hasPrefix("SAPISIDHASH "))
        let digest = authorization.dropFirst("SAPISIDHASH ".count)
        let parts = digest.split(separator: "_")
        #expect(parts.count == 2)
        #expect(Int(parts[0]) != nil)
        #expect(parts[1].count == 40)
        #expect(parts[1].allSatisfy { $0.isHexDigit })
    }

    @Test("A signed-out request names the origin and sends no session")
    func signedOutRequestIsAnonymous() async throws {
        let headers = try await Self.requestHeaders(webKitManager: MockWebKitManager())

        #expect(headers["Origin"] == "https://music.youtube.com")
        #expect(headers["Authorization"] == nil)
        #expect(headers["Cookie"] == nil)
        #expect(headers["X-Goog-AuthUser"] == nil)
        #expect(headers["X-Origin"] == nil)
    }

    @Test("A request with no WebKit manager reads anonymously rather than failing")
    func noManagerReadsAnonymously() async throws {
        defer { MockURLProtocol.reset() }

        let captured = Captured()
        MockURLProtocol.requestHandler = { request in
            captured.headers = request.allHTTPHeaderFields ?? [:]
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"onResponseReceivedEndpoints":[]}"#.utf8))
        }

        let client = YouTubeCommentsClient(session: MockURLProtocol.makeMockSession())
        _ = try await client.comments(continuation: "page-token")
        #expect(captured.headers["Authorization"] == nil)
    }

    @Test("A like posts its action to the Music host")
    func likePostsAction() async throws {
        defer { MockURLProtocol.reset() }
        let captured = Captured()
        let client = Self.makeWriteClient(captured)

        try await client.performCommentAction(action: "like-token")

        let request = try #require(captured.requests.first)
        #expect(request.url.host == "music.youtube.com")
        #expect(request.url.path == "/youtubei/v1/comment/perform_comment_action")
        #expect(request.body["actions"] as? [String] == ["like-token"])
    }

    @Test("A comment posts its parameters and text")
    func postCommentSendsParameters() async throws {
        defer { MockURLProtocol.reset() }
        let captured = Captured()
        let client = Self.makeWriteClient(captured)

        try await client.postComment(text: "  Hello  ", createParams: "params-token")

        let request = try #require(captured.requests.first)
        #expect(request.url.host == "music.youtube.com")
        #expect(request.url.path == "/youtubei/v1/comment/create_comment")
        #expect(request.body["createCommentParams"] as? String == "params-token")
        #expect(request.body["commentText"] as? String == "Hello")
    }

    @Test("A reply posts its reply parameters and text")
    func replySendsReplyParameters() async throws {
        defer { MockURLProtocol.reset() }
        let captured = Captured()
        let client = Self.makeWriteClient(captured)

        try await client.reply(text: "Hi", replyParams: "reply-token")

        let request = try #require(captured.requests.first)
        #expect(request.url.host == "music.youtube.com")
        #expect(request.url.path == "/youtubei/v1/comment/create_comment_reply")
        #expect(request.body["createReplyParams"] as? String == "reply-token")
        #expect(request.body["commentText"] as? String == "Hi")
    }

    @Test("A rejected write reports an expired session")
    func rejectedWriteReportsExpiredSession() async throws {
        defer { MockURLProtocol.reset() }
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 401,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data("{}".utf8))
        }
        let client = YouTubeCommentsClient(session: MockURLProtocol.makeMockSession())

        await #expect(throws: YTMusicError.self) {
            try await client.performCommentAction(action: "like-token")
        }
    }
}
