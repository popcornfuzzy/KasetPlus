import Foundation
import Observation

/// View model for the Podcasts view.
@MainActor
@Observable
final class PodcastsViewModel {
    /// Current loading state.
    private(set) var loadingState: LoadingState = .idle

    /// Podcasts sections to display.
    private(set) var sections: [PodcastSection] = []

    /// Whether more sections are available to load.
    private(set) var hasMoreSections: Bool = true

    /// The API client (exposed for navigation to detail views).
    let client: any YTMusicClientProtocol
    /// The account whose feed is on screen.
    private(set) var accountID: String?
    private let logger = DiagnosticsLogger.api
    /// Task for background loading, cancelled in deinit.
    /// nonisolated(unsafe) required for deinit access; Swift 6.2 warning is expected.
    nonisolated(unsafe) private var backgroundLoadTask: Task<Void, Never>?

    /// Bumped by every refresh. A response requested before the bump belongs to the feed the
    /// reader has already left behind — after an account switch, the previous channel's — and
    /// must not be able to land on screen once the new request has started.
    private var loadGeneration: UInt64 = 0

    /// Number of background continuations loaded.
    private var continuationsLoaded = 0

    /// Maximum continuations to load in background.
    private static let maxContinuations = 4

    init(client: any YTMusicClientProtocol) {
        self.client = client
    }

    deinit {
        self.backgroundLoadTask?.cancel()
    }

    /// Points the page at the account whose feed it should show, loading it the first time.
    ///
    /// The shelf feed follows the account, so a change of account discards what is displayed rather
    /// than letting the other channel's feed stand while the new request is out.
    func activate(accountID: String?) async {
        if self.accountID == accountID {
            if self.loadingState == .idle { await self.load() }
            return
        }

        self.accountID = accountID
        self.loadGeneration &+= 1
        self.backgroundLoadTask?.cancel()
        self.sections = []
        self.hasMoreSections = true
        self.continuationsLoaded = 0
        self.loadingState = .idle
        await self.load()
    }

    /// Loads podcasts content with fast initial load.
    func load() async {
        guard self.loadingState != .loading else { return }

        let generation = self.loadGeneration
        self.loadingState = .loading
        self.logger.info("Loading podcasts content")

        do {
            let sections = try await self.client.getPodcasts()
            guard generation == self.loadGeneration else {
                self.logger.debug("Discarding podcasts content requested before the latest refresh")
                return
            }
            self.sections = sections
            self.hasMoreSections = self.client.hasMorePodcastsSections
            self.loadingState = .loaded
            self.continuationsLoaded = 0
            let sectionCount = self.sections.count
            self.logger.info("Podcasts content loaded: \(sectionCount) sections")

            // Start background loading of additional sections
            self.startBackgroundLoading(generation: generation)
        } catch is CancellationError {
            // Task was cancelled (e.g., user navigated away) — reset to idle so it can retry
            guard generation == self.loadGeneration else { return }
            self.logger.debug("Podcasts load cancelled")
            self.loadingState = .idle
        } catch {
            guard generation == self.loadGeneration else { return }
            self.logger.error("Failed to load podcasts: \(error.localizedDescription)")
            self.loadingState = .error(LoadingError(from: error))
        }
    }

    /// Loads more sections in the background progressively.
    private func startBackgroundLoading(generation: UInt64) {
        self.backgroundLoadTask?.cancel()
        self.backgroundLoadTask = Task { [weak self] in
            guard let self else { return }

            // Brief delay to let the UI settle
            try? await Task.sleep(for: .milliseconds(300))

            guard !Task.isCancelled else { return }

            await self.loadMoreSections(generation: generation)
        }
    }

    /// Loads additional sections from continuations progressively.
    private func loadMoreSections(generation: UInt64) async {
        while self.hasMoreSections, self.continuationsLoaded < Self.maxContinuations {
            guard self.loadingState == .loaded, generation == self.loadGeneration else { break }

            do {
                if let additionalSections = try await client.getPodcastsContinuation() {
                    // A continuation requested under one account continues that account's feed.
                    guard generation == self.loadGeneration else { break }
                    self.sections.append(contentsOf: additionalSections)
                    self.continuationsLoaded += 1
                    self.hasMoreSections = self.client.hasMorePodcastsSections
                    let continuationNum = self.continuationsLoaded
                    self.logger.info("Background loaded \(additionalSections.count) more podcasts sections (continuation \(continuationNum))")
                } else {
                    self.hasMoreSections = false
                    break
                }
            } catch is CancellationError {
                self.logger.debug("Background loading cancelled")
                break
            } catch {
                self.logger.warning("Background section load failed: \(error.localizedDescription)")
                break
            }
        }

        let totalCount = self.sections.count
        self.logger.info("Background section loading completed, total sections: \(totalCount)")
    }

    /// Refreshes podcasts content.
    func refresh() async {
        self.loadGeneration &+= 1
        self.backgroundLoadTask?.cancel()
        self.sections = []
        self.hasMoreSections = true
        self.continuationsLoaded = 0
        await self.load()
    }
}
