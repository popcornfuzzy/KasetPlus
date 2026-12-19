import Foundation
import Observation
import os

/// View model for the Radios view.
@MainActor
@Observable
final class RadiosViewModel {
    /// Current loading state.
    private(set) var loadingState: LoadingState = .idle

    /// Radio sections to display.
    private(set) var sections: [HomeSection] = []

    /// The API client (exposed for navigation to detail views).
    let client: any YTMusicClientProtocol
    /// The account whose mixes and radios are on screen.
    private(set) var accountID: String?
    private let logger = DiagnosticsLogger.api
    /// Persisted copy of this page, so the page opens on its sections while the fresh copy loads.
    private let cache: FeedPageCache?

    /// Bumped by every refresh. A response requested before the bump belongs to the account the
    /// reader has already left behind and must not land once the new request has started.
    private var loadGeneration: UInt64 = 0

    init(client: any YTMusicClientProtocol, cache: FeedPageCache? = .shared) {
        self.client = client
        self.cache = cache
    }

    /// Points the page at the account whose radios it should show, loading them the first time.
    ///
    /// Mixes are made from the account's listening history, so the page belongs to one account: a
    /// change of account discards what is displayed rather than letting the other channel's mixes stand.
    func activate(accountID: String?) async {
        if self.accountID == accountID {
            if self.loadingState == .idle { await self.load() }
            return
        }

        self.accountID = accountID
        self.loadGeneration &+= 1
        self.sections = []
        self.loadingState = .idle
        if let stored = self.cache?.load(page: "radios", accountID: accountID), !stored.isEmpty {
            self.sections = stored
            self.loadingState = .loaded
        }
        await self.load()
    }

    /// Loads the account's mixes and artist radios.
    func load() async {
        guard self.loadingState != .loading else { return }

        let generation = self.loadGeneration
        // A feed already on screen stays there while a refresh is out; only the first load shows the
        // skeleton.
        if self.sections.isEmpty {
            self.loadingState = .loading
        }
        self.logger.info("Loading radios content")

        do {
            let response = try await client.getRadios()
            guard generation == self.loadGeneration else {
                self.logger.debug("Discarding radios content requested before the latest refresh")
                return
            }
            self.sections = response.sections
            self.loadingState = .loaded
            self.cache?.save(response.sections, page: "radios", accountID: self.accountID)
            let sectionCount = self.sections.count
            self.logger.info("Radios content loaded: \(sectionCount) sections")
        } catch is CancellationError {
            guard generation == self.loadGeneration else { return }
            self.logger.debug("Radios load cancelled")
            if self.sections.isEmpty { self.loadingState = .idle }
        } catch {
            guard generation == self.loadGeneration else { return }
            self.logger.error("Failed to load radios: \(error.localizedDescription)")
            // Radios already on screen stay there instead of being replaced by an error page.
            if self.sections.isEmpty {
                self.loadingState = .error(LoadingError(from: error))
            }
        }
    }

    /// Refreshes the page.
    func refresh() async {
        self.loadGeneration &+= 1
        // The feed stays on screen while the new one is fetched.
        if self.sections.isEmpty { self.loadingState = .idle }
        await self.load()
    }
}
