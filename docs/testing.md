# Testing Guide

This document covers testing strategies, commands, and best practices for Kaset.

## Test Commands

### Unit Tests

The full unit suite is held to **two minutes**. Measured on a 10-core Mac: **~57s** for 2461 tests,
serial, with the three opt-in environment suites skipped. Past that, the problem is a test waiting on
something it should have been told, not the machine. There is one rule behind the budget: **a test whose
result depends on the machine is opt-in.**
The ways this went wrong are worth knowing, because each one reads as "the suite is slow" rather than as
a test that needs a gate or a fix:

- **A test that waits on a gate that never opens.** `CanvasServiceTests` used to read the animated-canvas
  setting from `SettingsManager`, which persists in `UserDefaults` across runs: with it off, a test that
  waited for a provider never resumed and the suite hung for good. The setting is injected now
  (`CanvasService(isEnabled:)`), so tests state it instead of inheriting it.
- **An environment-dependent suite paying its real-world timeout in a plain run.**
  `CanvasVideoViewTests` drives real AVFoundation; when the decode pipeline does not start, each test
  waits out its 60s readiness deadline. It is behind the same opt-in gate as the on-device model suite.
- **A test that inherited the machine's display settings.** `PageSlideTransitionTests` checked the page
  slide while `PageSlideTransition.perform` read Reduce Motion from `NSWorkspace`, and GitHub's macOS
  runner image turns Reduce Motion on — so the slide was correctly suppressed there and every test of it
  failed on CI (v0.9.3's release, both attempts) while passing locally. The setting is now an input: the
  view reads the SwiftUI environment's value, and `perform` and the stack take a stated one, so the tests
  say what the setting is instead of inheriting the machine's.
- **A benchmark measuring the machine and calling it a regression.** `KaraokeLyricsPerformanceTests`
  times real frame rasterization against an absolute 12 ms budget. Run beside two thousand other tests
  on a busy laptop, the same duet row that costs 8 ms on a quiet runner cost 16 ms and failed a run in
  which no karaoke code had changed. Wall-clock budgets are the machine's answer, so the suite is opt-in
  too, and the nightly job runs it on an idle runner where the number means something.

Run the suites a change touches while iterating — names are suite/test IDs, not tags:

```bash
# while iterating: only what the change touches
swift test --skip KasetUITests --filter "WindowShellTitleTests|PageNavigationOpenTests"

# the full unit suite: serial; the environment-dependent suites skip themselves (IntegrationTestGate)
swift test -q --no-parallel --skip KasetUITests
```

The parallel run is faster (~79s) but the timing-sensitive suites flake under its load, which is why CI
and the budget use the serial command. The build is a separate cost: a warm build is a few seconds, a
cold one is minutes.

### The App Itself, Offscreen

`swift test` mounts the app's **real window** through `KasetHarness`: the root view `KasetApp` hands
to its window, the real services, the real pages. The window is transparent, ordered in beyond the
display, never key, in a `.prohibited` process — nothing appears and nothing takes focus. See
[ADR-0066](adr/0066-offscreen-app-harness.md).

```bash
# structural + rendering facts about the app, in-process
swift test --skip KasetUITests --filter "KasetHarnessTests"

# the same harness in a launched app process, from a shell (JSON out, non-zero on failure)
Scripts/kaset-probe.sh state
Scripts/kaset-probe.sh open library
Scripts/kaset-probe.sh render /tmp/kaset.png      # draw the window offscreen
Scripts/kaset-probe.sh scenario feed              # content check: exits non-zero on failure
```

What each layer can and cannot see — worth knowing before writing an assertion:

- **In-process** (`swift test`): mounting, layout, drawing, navigation by `AppWindowState`,
  `litFraction()`, `renderPNG`. The window's pages never get `onAppear`, so their view models stay on
  their skeletons — do not assert on loaded content here.
- **`--probe`** (app process, still invisible): everything above **and** content, because the panes'
  tasks run. `scenario feed` is the shape a gate takes: exit 0 or 1.
- **There is no accessibility tree to read offscreen.** SwiftUI builds it for an attached client, so
  an unattended process sees only anonymous groups with no identifiers. Content is asserted through
  the client the window drove (`getHomeCalled`) or the render.
- **A PNG is evidence, not a verdict.** `renderPNG` is for "why is this clipped"; a pass/fail claim
  about a look needs a golden comparison, which is not built yet.

### Window Tests Are Opt-In

Suites that host a real window are troubleshooting tools: they measure a frame, a pixel, an animation
trace or AppKit's own toolbar layout, and they **appear on the reader's screen** while they run. They
are behind `WindowTestGate`, so a plain run skips them with that as the stated reason.

```bash
KASET_WINDOW_TESTS=1 swift test --skip KasetUITests --filter WindowShellTitleTests
KASET_WINDOW_TESTS=1 swift test --skip KasetUITests --filter "WindowToolbarTests|WindowShellDividerTests"
```

Anything that has to run on every change belongs in `KasetHarnessTests` (invisible, always on) rather
than in one of these. `--probe` reaches the same window from a shell when a reader is reporting what
they see.

**In CI they run in `macos_window_tests`**, which sets `KASET_WINDOW_TESTS=1` and runs `Scripts/test.sh`
on a macOS runner. It is `workflow_dispatch` and the nightly `schedule` only — never `push`, never
`pull_request` — and it is not part of branch protection: a red window run is a signal, not a blocked
merge. It has its own job name so it cannot block `macos_tests`, and a 30-minute timeout because a
suite waiting on a window that never appears would otherwise occupy the runner for the full job limit.

To run them locally, ask for them: `KASET_WINDOW_TESTS=1 Scripts/test.sh` for all of them, or the
filtered form below for the two suites a change touches. They open windows on your screen; that is
expected.

**What the job found on its first run:** `LyricsEmphasisAnimationTests` fails one assertion — *"The line
the sheet has travelled past starts to shrink while it is still being sung"*, `endOfLead.peak <=
trace.fullPeak * 3 / 4`, the departing row still mid-fade at 205 of 233 alpha where the neighbour's
0.60 is 140. It fails identically at `main` (`6a0ba203`, before this branch), so it is not a regression.

It is also **intermittent**: a probe showed the model is right (while the sheet travels, the departing
row is drawn at 0.60 with the anchor on the next line) and the fade converges — 232 → 218 → 174 → 150 →
140 across the 600 ms window — in most runs, while roughly one run in three freezes it part-way at 205.
Adding the probe changed the cadence enough that it passed every time, which is why the number repeats
while the failure does not. The emphasis animation is therefore not landing reliably inside the scroll
lead, and that is unresolved: it is the first thing to look at with a second instrument, not a test to
loosen. `KASET_WINDOW_TESTS=1` will be red on those runs, which is what the job is for.

### Build Only

```bash
swift build
```

### Package App

```bash
Scripts/build-app.sh
```

### Dev Loop (Build + Run)

```bash
Scripts/compile_and_run.sh
```

## Test Structure

```
Tests/KasetTests/
├── Helpers/
│   ├── MockURLProtocol.swift    # Network mocking
│   ├── MockYTMusicClient.swift  # API client mock
│   └── TestFixtures.swift       # Fixture loading utilities
├── Fixtures/
│   ├── artist_lofi_girl.json             # Artist-page snapshots the parser is held to
│   ├── artist_lofi_girl_episodes_more.json
│   ├── artist_nirvana_discography.json
│   ├── home_response.json                # Smaller sample responses
│   ├── search_response.json
│   └── playlist_detail.json
├── *Tests.swift                 # Unit test files (Swift Testing)
└── MusicIntentIntegrationTests.swift  # AI integration tests
```

## Unit Test Requirements

New code in `Sources/Kaset/` (Services, Models, ViewModels, Utilities) must include unit tests.

### Creating a Test File

1. Create test file in `Tests/KasetTests/` matching the source file name
   - Example: `YTMusicClient.swift` → `YTMusicClientTests.swift`
2. Add the test file to the Xcode project
3. Run tests to verify

### Test File Template (Swift Testing)

> **Note:** This project uses Swift Testing (not XCTest). See [ADR-0006](adr/0006-swift-testing-migration.md) for migration details.

```swift
import Testing
@testable import Kaset

@Suite("MyService", .serialized)
@MainActor
struct MyServiceTests {
    let sut: MyService
    let mockClient: MockYTMusicClient

    init() {
        mockClient = MockYTMusicClient()
        sut = MyService(client: mockClient)
    }

    @Test("Does something correctly")
    func doesSomething() async throws {
        // Arrange
        mockClient.homeResponse = HomeResponse(sections: [], continuationToken: nil)

        // Act
        let result = try await sut.doSomething()

        // Assert
        #expect(result != nil)
    }
}
```

### Key Swift Testing Patterns

| XCTest | Swift Testing |
|--------|---------------|
| `import XCTest` | `import Testing` |
| `class ... : XCTestCase` | `@Suite struct ...` |
| `func testFoo()` | `@Test func foo()` |
| `XCTAssertEqual(a, b)` | `#expect(a == b)` |
| `XCTAssertTrue(x)` | `#expect(x)` |
| `XCTAssertNil(x)` | `#expect(x == nil)` |
| `XCTAssertThrowsError` | `#expect(throws:)` |
| `setUp()` / `tearDown()` | `init()` (ARC handles cleanup) |

### @MainActor Test Suites

For tests of `@MainActor` classes (most services), use `.serialized`:

```swift
@Suite("PlayerService", .serialized)
@MainActor
struct PlayerServiceTests {
    let sut: PlayerService

    init() {
        sut = PlayerService()
    }

    @Test("Initial state is idle")
    func initialStateIsIdle() {
        #expect(sut.isPlaying == false)
    }
}
```

**Why `.serialized`?** `@MainActor` tests must run serially to avoid race conditions. Swift Testing runs tests in parallel by default.

**`.serialized` only orders tests *within* a suite.** Suites still run concurrently with each other, so two suites that touch the same `@MainActor` singleton still interleave at `await` points — one suite's `init()`/setup can clear state in the middle of another's test. That is why CI runs the whole bundle with `--no-parallel` (see [CI](#ci-configuration)): the suite is written for serial execution, and this makes the run deterministic instead of depending on which suites happen to overlap.

Keep tests independent of that too, when you can: prefer asserting on objects the test owns over app-wide singletons, and wait for the condition you assert on rather than sleeping a fixed amount.

### Waiting for async work

`Task.sleep(for: .milliseconds(200))` encodes an assumption about how fast the machine is. When the thing being tested is asynchronous end to end — a spawned task, a coalescing burst, a retry loop — wait for an event the code emits instead:

```swift
await waitUntil("the rating request to be sent") { self.mockClient.rateSongCalled }
```

`waitUntil` (`Tests/KasetTests/SwiftTestingHelpers/AsyncTestWait.swift`) polls the condition on the main actor, yields between checks, and records an issue if the timeout passes.

This matters most where a test has to *interleave* two async actions — a coalescing burst is defined by the second intent arriving while the first is still waiting out its debounce. Sleeping a fixed amount there does not guarantee the first task has even started, so the burst is not coalesced and the test fails on a slow machine while passing locally. Rendezvous on an observable event instead (the optimistic cache write, or the request reaching the mock client):

```swift
let first = Task { await manager.like(song, accountID: accountID, client: mockClient, debounce: window) }
await waitUntil("the like to be cached") { manager.status(for: song.videoId, accountID: nil) == .like }
let second = Task { await manager.unlike(song, accountID: accountID, client: mockClient, debounce: window) }
```

When the work runs in a task of its own — the artist library reconciliation does, since it waits out backend propagation — wait for *that* to finish rather than for a duration. `SongActionsHelper.isReconcilingArtistLibrary` exists for exactly this, and the suites that drive the reconciliation wait on it (`ArtistDetailViewModelTests.awaitArtistReconciliation`, `SongActionsHelperTests.awaitArtistReconciliation`) instead of the 50ms sleep that used to let a loaded machine fail the test on timing.

A sleep is still the right tool for asserting that something *did not* happen — `#expect(self.mockClient.rateSongCalled == false)` has no event to wait for. Say so in a comment, so it is not mistaken for a rendezvous.

### Test Tags

Apply tags to categorize tests for filtering:

```swift
@Suite("HomeViewModel", .timeLimit(.minutes(1)))
```

Available tags: `.api`, `.parser`, `.viewModel`, `.service`, `.model`, `.slow`, `.integration`

**Run by tag:**

`swift test --filter`/`--skip` match against test IDs (target, suite and test names), **not** tags, so `swift test --skip integration` selects nothing. Use the suite names in the pattern, and the `--test-tag` / `--skip-test-tag` flags when driving the suite through `xcodebuild`:

```bash
# SwiftPM: select / exclude by name (the environment suites need the opt-in gate)
KASET_INTEGRATION_TESTS=1 swift test --filter "CanvasVideoViewTests|MusicIntentIntegrationTests"
swift test --skip "KasetUITests|MusicIntentIntegrationTests"

# xcodebuild: select / exclude by tag
xcodebuild test -scheme Kaset -only-testing:KasetTests --test-iterations 1 -skip-test-tag .slow
```

### Time Limits

Add `.timeLimit()` to async tests to prevent hangs:

```swift
@Suite("SearchViewModel", .serialized, .timeLimit(.minutes(1)))
```

## Environment Isolation

### Using MockURLProtocol

For network testing without real API calls:

```swift
// In test setup
let config = URLSessionConfiguration.ephemeral
config.protocolClasses = [MockURLProtocol.self]
let session = URLSession(configuration: config)

// Set response handler
MockURLProtocol.requestHandler = { request in
    let json = """
    {"id": "123", "data": [...]}
    """
    let response = HTTPURLResponse(
        url: request.url!,
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
    )!
    return (response, json.data(using: .utf8)!)
}
```

## Test Categories

### Service Tests

Test business logic in isolation:

```swift
@Test("Login state transitions correctly")
func authServiceLoginState() async {
    let authService = AuthService()

    authService.startLogin()

    #expect(authService.state == .loggingIn)
}
```

### Model Tests

Test parsing and computed properties:

```swift
@Test("Song parses duration from seconds field")
func songDurationParsing() throws {
    let data: [String: Any] = [
        "videoId": "abc123",
        "title": "Test Song",
        "duration_seconds": 185.0,
    ]

    let song = try #require(Song(from: data))

    #expect(song.videoId == "abc123")
    #expect(song.duration == 185.0)
    #expect(song.durationDisplay == "3:05")
}
```

### ViewModel Tests

Test state management and loading:

```swift
@Test("Home loads sections from API")
func homeViewModelLoading() async throws {
    let mockClient = MockYTMusicClient()
    mockClient.homeResponse = HomeResponse(sections: [makeSection()], continuationToken: nil)
    let viewModel = HomeViewModel(client: mockClient)

    await viewModel.load()

    #expect(!viewModel.isLoading)
    #expect(!viewModel.sections.isEmpty)
}
```

### Parser Tests

Test API response parsing with mock data:

```swift
@Test("Parses home response with sections")
func parseHomeResponse() {
    let data = makeHomeResponseData(sectionCount: 3)

    let (sections, token) = HomeResponseParser.parse(data)

    #expect(sections.count == 3)
}
```

### Parameterized Tests

Test multiple inputs efficiently:

```swift
@Test("Duration formatting", arguments: [
    (0.0, "0:00"),
    (65.0, "1:05"),
    (3661.0, "1:01:01"),
])
func durationFormatting(seconds: Double, expected: String) {
    let song = makeSong(duration: seconds)
    #expect(song.durationDisplay == expected)
}
```

## Mocking Guidelines

### MockYTMusicClient

The project includes a ready-to-use mock client:

```swift
// Tests/KasetTests/Helpers/MockYTMusicClient.swift
final class MockYTMusicClient: YTMusicClientProtocol, @unchecked Sendable {
    var homeResponse: HomeResponse?
    var searchResponse: SearchResponse?
    var error: Error?

    func getHome() async throws -> HomeResponse {
        if let error { throw error }
        return homeResponse ?? HomeResponse(sections: [], continuationToken: nil)
    }
    // ... other methods
}
```

**Usage in tests**:
```swift
func testHomeViewModelLoading() async throws {
    let mockClient = MockYTMusicClient()
    mockClient.homeResponse = HomeResponse(sections: [...], continuationToken: nil)

    let viewModel = HomeViewModel(client: mockClient)
    await viewModel.load()

    XCTAssertFalse(viewModel.sections.isEmpty)
}
```

### MockURLProtocol

For lower-level network testing:

```swift
// Tests/KasetTests/Helpers/MockURLProtocol.swift
MockURLProtocol.requestHandler = { request in
    let data = TestFixtures.loadJSON("home_response")
    let response = HTTPURLResponse(url: request.url!, statusCode: 200, ...)
    return (response, data)
}
```

### TestFixtures

Load JSON fixtures from the `Fixtures/` directory:

```swift
// Tests/KasetTests/Helpers/TestFixtures.swift
let data = TestFixtures.loadJSON("home_response")  // Loads home_response.json
let dict = TestFixtures.loadJSONDict("search_response")
```

## Accessibility Testing

### VoiceOver

Test with VoiceOver enabled:

1. Enable: System Settings → Accessibility → VoiceOver
2. Navigate app using keyboard (Tab, Cmd+arrows)
3. Verify all controls have labels

### Required Labels

All icon-only buttons must have accessibility labels:

```swift
Button {
    playerService.playPause()
} label: {
    Image(systemName: "play.fill")
}
.accessibilityLabel("Play")
```

## Integration Testing

### AI Integration Tests (Apple Intelligence)

The `MusicIntentIntegrationTests` suite validates LLM parsing of natural language commands into `MusicIntent` structs.

#### Requirements

- macOS 26+ with Apple Intelligence enabled
- **Opt-in**: `KASET_INTEGRATION_TESTS=1`, because each test costs seconds of on-device model calls. A plain
  `swift test` skips the suite with that as its stated reason (`IntegrationTestGate`), which is part of what
  keeps the full unit suite under its two-minute budget (see [Unit Tests](#unit-tests)) — and the model load
  itself is what used to make timing-sensitive suites
  elsewhere in the same run flake (the local Cast stream server, the artist library reconciliation)
- Tests also skip themselves when AI is unavailable (`.enabled(if: SystemLanguageModel.default.availability == .available, ...)`)

#### Flakiness Mitigation

LLM outputs are inherently non-deterministic. These tests mitigate flakiness by:

1. **Retry logic**: Each test retries up to 3 times before failing (with 500ms delays)
2. **Relaxed matching**: Checks multiple fields (e.g., `mood` OR `query`) for expected content
3. **Case-insensitive**: All string comparisons are lowercased
4. **Fresh sessions**: Each attempt uses a new `LanguageModelSession` to avoid context drift
5. **The app's own prompt**: the session is given `MusicIntent.systemInstructions` — the instructions the
   command bar ships — rather than a copy. The copy had drifted: it told the model to put the search text in
   `query` only when it was a song or artist name, where the app tells it to keep the *whole* request there. So
   two assertions failed against a model that was doing exactly what the app asks for; they are the reason this
   is one string in `MusicIntent.swift` rather than one in the app and one in the suite
6. **Excluded from CI**: the unit-test jobs skip this suite by name (see [CI Configuration](#ci-configuration))

#### CI Configuration

Non-deterministic or environment-dependent tests never gate a pull request or a release. `.github/workflows/tests.yml` and `release.yml` run:

```bash
# Stable unit tests: serial, without the environment-dependent suites (spelled out so a suite that
# lost its gate still cannot gate a merge)
swift test -q --no-parallel --skip "KasetUITests|MusicIntentIntegrationTests|CanvasVideoViewTests|KaraokeLyricsPerformanceTests"
```

The window-hosting suites run in `macos_window_tests`, also nightly and on `workflow_dispatch` only. They are gated the same way, so the job sets the variable and the ordinary run picks every gated suite up — a suite added later cannot be forgotten by the job:

```bash
KASET_WINDOW_TESTS=1 Scripts/test.sh
```

The Apple Intelligence suite runs in the scheduled `macos_integration_tests` job (nightly and on `workflow_dispatch`), where a failure is a signal to investigate rather than a blocked merge. The job sets the gate, since the suite is opt-in:

```bash
KASET_INTEGRATION_TESTS=1 swift test -q --no-parallel --filter "MusicIntentIntegrationTests"
```

Other environment-dependent suites to keep out of the merge gate:

| Suite | Depends on |
|-------|------------|
| `MusicIntentIntegrationTests` | Apple Intelligence; non-deterministic output |
| `CanvasVideoViewTests` | Real AVFoundation playback; the first item in a process can take many seconds to start on a busy or paravirtualized runner, so its readiness wait is generous |
| `KaraokeLyricsPerformanceTests` | The machine's frame rate; an absolute 12 ms/frame budget that a loaded machine misses. Run nightly on an idle runner, where the number means something |

All three are opt-in behind `KASET_INTEGRATION_TESTS=1` (`IntegrationTestGate`), so a plain `swift test`
skips them with that as the stated reason.

#### What's Tested

| Category         | Test Count | Example Prompts                              |
| ---------------- | ---------- | -------------------------------------------- |
| Basic Actions    | 5          | "Play music", "Skip", "Pause", "Like this"   |
| Mood Queries     | 5          | "Play something chill", "Play upbeat music"  |
| Genre Queries    | 5          | "Play jazz", "Play rock", "Play electronic"  |
| Era Queries      | 4          | "Play 80s hits", "Play 90s top songs"        |
| Artist Queries   | 3          | "Play Beatles", "Play Taylor Swift"          |
| Activity Queries | 4          | "Music for studying", "Workout songs"        |
| Complex Queries  | 3          | "Chill jazz from the 80s", "Acoustic covers" |
| Queue Action     | 1          | "Add jazz to the queue"                      |
| **Total**        | **~30**    |                                              |

#### Run Commands

```bash
# Run ONLY integration tests (requires Apple Intelligence)
KASET_INTEGRATION_TESTS=1 swift test --skip KasetUITests --filter "MusicIntentIntegrationTests"

# Run ONLY the canvas player tests (real AVFoundation playback)
KASET_INTEGRATION_TESTS=1 swift test --skip KasetUITests --filter "CanvasVideoViewTests"

# Run ONLY the karaoke frame budget, on a quiet machine
KASET_INTEGRATION_TESTS=1 swift test --skip KasetUITests --filter "KaraokeLyricsPerformanceTests"

# Run the full unit suite: serial, environment-dependent suites skip themselves
swift test -q --no-parallel --skip KasetUITests
```

#### Test Characteristics

- **Tagged**: `.integration` and `.slow` for easy filtering
- **Opt-in**: `KASET_INTEGRATION_TESTS=1`; the suite is skipped otherwise, with that as its stated reason
- **Auto-skip**: Uses `.enabled(if:)` to skip entire suite when AI unavailable
- **Parameterized**: Efficient coverage with Swift Testing's `arguments:`
- **Retry-enabled**: Up to 3 attempts per test to handle LLM non-determinism
- **Relaxed validation**: Checks multiple fields to accommodate LLM output variance

### Manual Test Checklist

Before releasing:

- [ ] Fresh login works (delete app data first)
- [ ] Home page loads with content
- [ ] Search returns results
- [ ] Playback starts on click
- [ ] Track changes work
- [ ] Background audio works (close window)
- [ ] Media keys work
- [ ] Re-opening window doesn't duplicate audio
- [ ] Sign out and re-login works

### Simulating Auth Expiry

To test auth recovery:

1. Open Safari → Develop → Show Web Inspector (for any WebView)
2. Storage → Cookies → Delete `__Secure-3PAPISID`
3. Trigger an API call → should show login sheet

## Debugging

### Console Logging

Use Xcode's Console to filter logs:

```
subsystem:com.popcornfuzzy.Kaset category:Player
subsystem:com.popcornfuzzy.Kaset category:Auth
```

For the live stream (`Scripts/stream-logs.sh`), `log show`, the redaction rules and the diagnostics
left in the window and player code, see [debugging.md](debugging.md).

### WebView Debugging

Enable Web Inspector for debug builds:

```swift
#if DEBUG
    webView.isInspectable = true
#endif
```

Right-click WebView → Inspect Element

### Running UI Tests Locally

UI tests drive a real build of the app, so the bundle has to be installed first, no other instance
may be running, and the runner has to survive launch. `Scripts/run-ui-tests.sh` does all of it:

```bash
Scripts/run-ui-tests.sh                                  # every UI test
Scripts/run-ui-tests.sh KasetUITests/MyUITests           # one class
Scripts/run-ui-tests.sh KasetUITests/MyUITests/testFoo   # one test
```

Run one class while iterating — the whole suite launches the app dozens of times.

> ⚠️ **Ask permission before running UI tests** — they launch the app and can be disruptive.

The script exists because each missing step fails with an error that reads like a different problem:

| Symptom | Cause |
|---------|-------|
| `Test crashed with signal kill before establishing connection` | Runner was built unsigned (`CODE_SIGNING_ALLOWED=NO`). The script signs it ad-hoc. |
| `Application 'com.popcornfuzzy.Kaset' does not have a process ID` | A Kaset instance with the same bundle ID was already running. The script quits it first. |
| `open() failed, errno=1 (Operation not permitted)` while linking the runner | A previously signed runner bundle cannot be re-linked in place. The script deletes it before building. |
| Tests behave as if mock data were absent | See below. |
| macOS asks to use the Keychain in "Kaset" on every launch | The run was not in mock mode, so the app read its real cookie and scrobble items. An ad-hoc signed build's code hash is not in the items' ACL — `securityd` logs `displaying keychain prompt` and asks. Mock mode never touches the Keychain at all, and certificate-signed builds do not hit this at all (see [adr/0027](adr/0027-stable-code-signing-identity.md)). |

**Mock mode needs the marker file.** The runner is sandboxed and launches the app through
`NSWorkspace`, so macOS drops the `-UITestMode` argument and the `UI_TEST_MODE` environment variable
it passes; even signing the runner properly does not change that (Xcode 27 logs exactly this). The
app therefore starts out speaking to the real service, with whatever account is signed in on the
machine. `UITestConfig.isUITestMode` additionally accepts a marker file in the app's
`Application Support/Kaset/` directory, which is what the script creates for the duration of a run
and removes afterwards (also on failure).

Write UI tests so they pass either way: assert on the app's own behaviour — an element appears, a
frame does not overlap another, a pixel stays unchanged — instead of hard-coding mock values such as
a playlist title or an artist ID.

**Confirm the run really was in mock mode.** A Keychain prompt, your own playlists, or a login sheet
all mean it was not, and the failure then looks like a test-data bug. The app writes
`UITestModeSeen` next to the marker file whenever it starts in UI test mode, and the script removes
that file before a run and warns if it is missing afterwards.

```bash
ls "$HOME/Library/Application Support/Kaset/UITestModeSeen"   # exists ⇢ the last run was mock
```

The app also logs `App launched in UI Test mode`, but that is not usable as a check: a freshly built
app's info-level entries reach the log store minutes later, so a `log show --start <run>` query right
after a run reports nothing even when the run was in mock mode.

### Measuring layout from a UI test

`XCUIElement.frame` is in screen coordinates, and for these windows the `windows.firstMatch` frame is
the *content* area, below the toolbar. An element that reports a `minY` above it is not merely
misaligned: the page is taller than the window and SwiftUI is centring the overflow, which slides the
top of the page — toolbar controls included — out of the window. `testHeaderActionRowSitsOnTheArtworkBottomEdge`
asserts exactly that containment, and prints the relevant frames as a test activity.

For sizes the accessibility tree cannot show (a container's height, what a `List` decided to take),
have the app log them with a temporary `onGeometryChange` probe and read them back:

```bash
log show --last 3m --info --debug --predicate 'process == "Kaset"' | grep LayoutProbe
```

## Continuous Integration

Four workflows, each with a single responsibility:

| Workflow | Trigger | Runs |
|----------|---------|------|
| `tests.yml` | push/PR to `main`, nightly | Unit + UI tests; integration suites nightly |
| `dev-build.yml` | push/PR touching Swift sources | Builds a dev DMG |
| `release.yml` | tag push `v*` | Gated build, draft GitHub release |
| `appcast.yml` | release published | Signs the DMG and its deltas, uploads them, commits `appcast.xml` |

### Unit Test Gate

`tests.yml` and `release.yml` run the same command, so a pull request and a release are gated
identically:

```bash
swift test -q --no-parallel --skip "KasetUITests|MusicIntentIntegrationTests|CanvasVideoViewTests"
```

The command is retried once. The suite is timing-sensitive, and a paravirtualized runner is slower
than a developer machine, so a single retry absorbs a residual flake instead of failing a release;
a real failure still fails both attempts. Do not treat the retry as licence to leave a suite with
fixed sleeps in the gate — wait for the condition instead (see [Waiting for async work](#waiting-for-async-work)).

`swift test` takes `--skip`/`--filter` patterns that match test IDs (target, suite, and test
names), **not** tags, which is why the suites above are named explicitly. Android-style tag
filtering (`--skip-test-tag`) only applies when driving the suite through `xcodebuild`.

### CI Job Layout

```yaml
jobs:
  macos_unit_tests:
    runs-on: macos-26
    steps:
      - uses: actions/checkout@v6

      - name: Select Xcode
        run: sudo xcode-select -s /Applications/Xcode_26.2.app/Contents/Developer

      - name: Run unit tests        # retried once, see above
        run: swift test -q --no-parallel --skip "KasetUITests|MusicIntentIntegrationTests|CanvasVideoViewTests"

  macos_integration_tests:          # nightly and on demand only
    if: github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'
    steps:
      - run: swift test -q --no-parallel --filter "MusicIntentIntegrationTests"

  macos_window_tests:               # nightly and on demand only; never a merge gate
    if: github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'
    timeout-minutes: 30
    steps:
      - run: Scripts/test.sh         # KASET_WINDOW_TESTS=1
```

### Update Installation (Sparkle)

No unit test can tell whether an update installs. Sparkle downloads inside the app but installs
from *outside* the app's sandbox, so a missing entitlement or `Info.plist` key only surfaces after
the download has already succeeded - as an error the user sees, not a failing test.
`Scripts/test-update-flow.sh` covers that path end to end:

```bash
Scripts/test-update-flow.sh          # non-zero exit, printing Sparkle's reason, on failure
```

It builds two versions of Kaset under a throwaway bundle identifier (`…updatetest`, so your real
preferences and sandbox container are untouched), packages **both** as signed DMGs - which is what
makes the feed carry a delta from the old build to the new one - serves them plus the generated
appcast over `http://localhost`, installs the older build from its own DMG (a delta is generated
against exactly what is on disk, and that is also how a user receives it), launches it, waits for
its updater to report the extracted background download, quits it the way a reader does so Sparkle
installs what it staged, then opens the app again and checks that the installed build reports the new
version from its own process. It passes only if the installed
build reaches the new one, a new process starts from it, **and** the served request was the
`.delta`: a run that silently fell back to the full archive would only re-test the path releases
already cover. The entitlements and signing
come from `Scripts/build-app.sh`, because those are what is under test; the test-only overrides are
a one second `SUScheduledCheckInterval` and an ATS exception for loopback. Automatic downloads
(`SUAutomaticallyUpdate`) are the shipped default, not an override. The script writes `version.env` while it runs and restores it afterwards.

The appcast job's own selection - which release is published, which asset is signed, which archives
are staged as delta bases - lives in `Scripts/appcast-release.sh`, so it can be checked without
publishing anything:

```bash
Scripts/appcast-release.sh --dry-run                 # what the next 'Update Appcast' run would do
Scripts/appcast-release.sh --dry-run --tag v0.9.3    # a tag about to be pushed
```

It reads the real releases through `gh`, prints the plan (or says the release would be skipped as a
prerelease), and downloads and writes nothing. The job runs the same script with `--download-dir`, so
a misconfigured base set, a draft, or an asset that is named differently shows up here rather than
after the release is public.

Expect the update test to launch the app briefly (with `open -g`, so it stays in the background),
fetch a few megabytes, and take a couple of minutes - most of it building. Pass `--keep-work-dir` to keep
`.build/update-e2e/`, which holds the captured Sparkle log, the server log and both app bundles.

The test app is launched with `-UITestMode`, which keeps it away from the login Keychain: Kaset's
Last.fm credentials were written by another code signature, so asking for them raises a password
prompt that parks `KasetApp.init` in `SecItemCopyMatching` - the app never reaches its run loop, and
its update cycle never starts. If an update never starts anyway, check `sample <pid>` for main-thread
Keychain work before blaming Sparkle (see [common-bug-patterns.md](common-bug-patterns.md)).

Release mechanics are covered by
[adr/0019-release-pipeline-and-appcast-publication.md](adr/0019-release-pipeline-and-appcast-publication.md),
the delta part of the feed by [adr/0052-delta-updates.md](adr/0052-delta-updates.md), and the update
configuration itself by [adr/0007-sparkle-auto-updates.md](adr/0007-sparkle-auto-updates.md#sandboxed-installation).
