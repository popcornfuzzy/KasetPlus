#if DEBUG
import AppKit
import Testing

@testable import Kaset

/// The offscreen harness: the app's own window, mounted where nobody can see it.
///
/// These assert on what the harness reports rather than on a screenshot. The PNG it can draw is
/// evidence for a failure to read — "why is this clipped" — not the pass/fail signal, which would
/// make a machine's judgement the test.
@Suite("Offscreen app harness", .serialized, .tags(.viewModel), .timeLimit(.minutes(1)))
@MainActor
struct KasetHarnessTests {
    private func mounted() -> KasetHarness {
        let harness = KasetHarness()
        harness.mount()
        return harness
    }

    @Test("The real window mounts, signed in, on Home, without appearing")
    func mountsWithoutAppearing() {
        let harness = mounted()
        defer { harness.close() }

        let state = harness.state()
        #expect((state["alpha"] as? Double ?? 1) == 0, "the harness window was not fully transparent")
        #expect(state["appActive"] as? Bool == false, "the harness activated the app")
        #expect(state["windowKey"] as? Bool == false)
        #expect(state["signedIn"] as? Bool == true)
        #expect(state["route"] as? String == "home")
    }

    @Test("The window paints the page, not an empty shell")
    func paintsThePage() throws {
        let harness = mounted()
        defer { harness.close() }

        let lit = try harness.litFraction()
        #expect(lit > 0.08, "only \(Int(lit * 100))% of the window was drawn")
    }

    @Test("Every sidebar destination resolves to a page")
    func everyDestinationResolves() {
        let harness = mounted()
        defer { harness.close() }

        for route in ["home", "explore", "library", "search", "radios", "moods", "newReleases", "podcasts", "likedMusic"] {
            harness.open(route)
            #expect(harness.state()["route"] as? String == route, "\(route) did not become the window's page")
        }
    }

    @Test("The window draws to a PNG offscreen")
    func drawsToPNG() throws {
        let harness = mounted()
        defer { harness.close() }

        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "kaset-harness-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        try harness.renderPNG(to: url)
        let bytes = try #require(
            try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
        )
        #expect(bytes > 10_000, "the render was \(bytes) bytes, too small to be a window")
    }
}
#endif
