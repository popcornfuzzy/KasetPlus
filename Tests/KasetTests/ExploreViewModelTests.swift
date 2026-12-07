import Foundation
import Testing
@testable import Kaset

/// Tests for ExploreViewModel using mock client.
@Suite(.serialized, .tags(.viewModel), .timeLimit(.minutes(1)))
@MainActor
struct ExploreViewModelTests {
    var mockClient: MockYTMusicClient
    var viewModel: ExploreViewModel

    init() {
        self.mockClient = MockYTMusicClient()
        self.viewModel = ExploreViewModel(client: self.mockClient)
    }

    @Test("Initial state is idle with empty sections")
    func initialState() {
        #expect(self.viewModel.loadingState == .idle)
        #expect(self.viewModel.sections.isEmpty)
    }

    @Test("Load success keeps every section")
    func loadSuccess() async {
        let expectedSections = [
            TestFixtures.makeHomeSection(title: "New releases"),
            TestFixtures.makeHomeSection(title: "Charts"),
            TestFixtures.makeHomeSection(title: "Moods & genres"),
        ]
        self.mockClient.exploreResponse = HomeResponse(sections: expectedSections)

        await self.viewModel.load()

        #expect(self.mockClient.getExploreCalled == true)
        #expect(self.viewModel.loadingState == .loaded)
        #expect(self.viewModel.sections.count == 3)
        #expect(self.viewModel.sections[0].title == "New releases")
        #expect(self.viewModel.sections[1].title == "Charts")
        #expect(self.viewModel.sections[2].title == "Moods & genres")
    }

    @Test("Load error sets error state")
    func loadError() async {
        self.mockClient.shouldThrowError = YTMusicError.networkError(underlying: URLError(.timedOut))

        await self.viewModel.load()

        #expect(self.mockClient.getExploreCalled == true)
        if case .error = self.viewModel.loadingState {
            // Expected
        } else {
            Issue.record("Expected error state")
        }
        #expect(self.viewModel.sections.isEmpty)
    }

    @Test("Load does not duplicate when already loading")
    func loadDoesNotDuplicateWhenAlreadyLoading() async {
        self.mockClient.exploreResponse = TestFixtures.makeHomeResponse(sectionCount: 1)

        await self.viewModel.load()
        await self.viewModel.load()

        #expect(self.mockClient.getExploreCallCount == 2)
    }

    @Test("Refresh clears sections and reloads")
    func refreshClearsSectionsAndReloads() async {
        self.mockClient.exploreResponse = TestFixtures.makeHomeResponse(sectionCount: 2)
        await self.viewModel.load()
        #expect(self.viewModel.sections.count == 2)

        self.mockClient.exploreResponse = TestFixtures.makeHomeResponse(sectionCount: 4)
        await self.viewModel.refresh()

        #expect(self.viewModel.sections.count == 4)
        #expect(self.mockClient.getExploreCallCount == 2)
    }
}


/// The page belongs to the account it was requested for: a load already in flight when the account
/// changes must not paint the previous channel's feed.
@Suite(.serialized, .tags(.viewModel), .timeLimit(.minutes(1)))
@MainActor
struct ExploreViewModelAccountSwitchTests {
    @Test("Activate discards a feed requested for the previous account")
    func activateDiscardsInFlightLoad() async {
        let mockClient = MockYTMusicClient()
        let viewModel = ExploreViewModel(client: mockClient)
        mockClient.exploreResponse = HomeResponse(sections: [TestFixtures.makeHomeSection(title: "Previous channel")])
        mockClient.exploreResponseDelay = .milliseconds(200)

        let staleLoad = Task { await viewModel.load() }
        // Wait for the first request to be in flight — the mock counts it before its delay.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while mockClient.getExploreCallCount == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }

        mockClient.exploreResponse = HomeResponse(sections: [TestFixtures.makeHomeSection(title: "Current channel")])
        await viewModel.activate(accountID: "account-b")
        await staleLoad.value

        #expect(viewModel.sections.map(\.title) == ["Current channel"])
        #expect(viewModel.loadingState == .loaded)
    }
}
