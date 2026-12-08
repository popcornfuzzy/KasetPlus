import Foundation
import Testing

@testable import Kaset

/// What the comments client sends: the viewer's session when the app has one, and the web host's own
/// origin either way.
@MainActor
@Suite(.serialized)
struct CommentClientAuthTests {
    /// One request's headers, captured off the wire.
    private final class Captured: @unchecked Sendable {
        var headers: [String: String] = [:]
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

    @Test("A signed-in request carries the cookies and a SAPISID hash for the web origin")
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
        #expect(headers["X-Origin"] == "https://www.youtube.com")
        #expect(headers["X-Goog-AuthUser"] == "0")
        #expect(headers["Origin"] == "https://www.youtube.com")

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

        #expect(headers["Origin"] == "https://www.youtube.com")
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
}
