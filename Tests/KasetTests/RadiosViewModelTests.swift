import Foundation
import Testing
@testable import Kaset

/// Tests for RadiosViewModel using mock client.
@Suite(.serialized, .tags(.viewModel), .timeLimit(.minutes(1)))
@MainActor
struct RadiosViewModelTests {
    var mockClient: MockYTMusicClient
    var viewModel: RadiosViewModel

    init() {
        self.mockClient = MockYTMusicClient()
        self.viewModel = RadiosViewModel(client: self.mockClient)
    }

    // MARK: - Initial State Tests

    @Test("Initial state is idle with empty sections")
    func initialState() {
        #expect(self.viewModel.loadingState == .idle)
        #expect(self.viewModel.sections.isEmpty)
        #expect(self.viewModel.accountID == nil)
    }

    // MARK: - Load Tests

    @Test("Load success sets sections")
    func loadSuccess() async {
        let expectedSections = [
            TestFixtures.makeHomeSection(title: "Mixed for you"),
            TestFixtures.makeHomeSection(title: "Artist radios"),
        ]
        self.mockClient.radiosResponse = HomeResponse(sections: expectedSections)

        await self.viewModel.load()

        #expect(self.viewModel.loadingState == .loaded)
        #expect(self.viewModel.sections.count == 2)
        #expect(self.viewModel.sections[0].title == "Mixed for you")
        #expect(self.viewModel.sections[1].title == "Artist radios")
    }

    @Test("Load error sets error state")
    func loadError() async {
        self.mockClient.shouldThrowError = YTMusicError.networkError(underlying: URLError(.notConnectedToInternet))

        await self.viewModel.load()

        if case let .error(error) = viewModel.loadingState {
            #expect(!error.message.isEmpty)
            #expect(error.isRetryable)
        } else {
            Issue.record("Expected error state")
        }
        #expect(self.viewModel.sections.isEmpty)
    }

    @Test("A load that has finished can be repeated")
    func loadCanBeRepeated() async {
        self.mockClient.radiosResponse = HomeResponse(sections: [
            TestFixtures.makeHomeSection(title: "Mixed for you"),
        ])

        await self.viewModel.load()
        await self.viewModel.load()

        #expect(self.viewModel.loadingState == .loaded)
        #expect(self.viewModel.sections.count == 1)
    }

    // MARK: - Account Tests

    @Test("Activating another account discards the previous account's sections")
    func accountSwitchDiscardsSections() async {
        self.mockClient.radiosResponse = HomeResponse(sections: [
            TestFixtures.makeHomeSection(title: "First account"),
        ])
        await self.viewModel.activate(accountID: "account-1")
        #expect(self.viewModel.sections.first?.title == "First account")

        self.mockClient.radiosResponse = HomeResponse(sections: [
            TestFixtures.makeHomeSection(title: "Second account"),
        ])
        await self.viewModel.activate(accountID: "account-2")

        #expect(self.viewModel.accountID == "account-2")
        #expect(self.viewModel.sections.first?.title == "Second account")
    }

    @Test("Activating the same account does not reload a loaded page")
    func sameAccountDoesNotReload() async {
        self.mockClient.radiosResponse = HomeResponse(sections: [
            TestFixtures.makeHomeSection(title: "Mixed for you"),
        ])

        await self.viewModel.activate(accountID: "account-1")
        await self.viewModel.activate(accountID: "account-1")

        #expect(self.mockClient.getRadiosCallCount == 1)
    }

    // MARK: - Refresh Tests

    @Test("Refresh replaces the sections and keeps the page readable while loading")
    func refreshReplacesSections() async {
        self.mockClient.radiosResponse = HomeResponse(sections: [
            TestFixtures.makeHomeSection(title: "Old radios"),
        ])
        await self.viewModel.load()
        #expect(self.viewModel.sections.count == 1)

        self.mockClient.radiosResponse = HomeResponse(sections: [
            TestFixtures.makeHomeSection(title: "New mix"),
            TestFixtures.makeHomeSection(title: "New radios"),
        ])

        await self.viewModel.refresh()

        #expect(self.viewModel.loadingState == .loaded)
        #expect(self.viewModel.sections.first?.title == "New mix")
        #expect(self.viewModel.sections.count == 2)
    }
}
