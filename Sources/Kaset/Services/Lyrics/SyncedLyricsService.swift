import Foundation

@MainActor
@Observable
final class SyncedLyricsService {
    private struct InFlightSearch {
        let id: UUID
        let flight: SearchFlight
    }

    var currentLyrics: LyricResult = .unavailable
    var activeProvider: String?
    /// Provider currently being attempted; useful for loading-state feedback.
    var loadingProvider: String?
    var currentLyricsVideoId: String?
    var isLoading = false
    /// True while a lower-fidelity result is on screen but a higher-fidelity
    /// provider is still searching (drives the "Still searching for lyrics"
    /// shimmer). Cleared when the search completes or the best possible
    /// capability has already arrived.
    var searchingForBetterLyrics = false
    var errorMessage: String?

    /// Alternative versions for the current track, best-ranked first. Populated
    /// only when the displayed lyrics came from a provider that can list them
    /// (currently Unison), and kept in memory only — the chosen version is what
    /// the per-song cache stores.
    private(set) var availableLyricsVariants: [LyricsVariant] = []
    /// Identifier of the variant on screen, when a variant list is available.
    private(set) var selectedLyricsVariantID: String?

    /// Community standing of the version on screen — its count and this
    /// listener's own vote — when the provider that supplied it lets listeners
    /// vote (Unison). `nil` for every catalog provider.
    private(set) var currentVote: LyricsVoteState?
    /// True while a vote is being written, so the footer's buttons can settle.
    private(set) var isVoting = false
    /// Set when the last vote could not be recorded; the footer explains it.
    private(set) var voteErrorMessage: String?

    private var providers: [LyricsProvider]
    /// Whether the provider list was handed in rather than built from settings (tests, previews).
    /// An injected set is authoritative: reloading settings never replaces it.
    private let usesInjectedProviders: Bool
    private var cache: [String: LyricResult] = [:]
    private let cacheStore: LyricsCacheStore?
    private var fetchGeneration = 0
    private var inFlightSearches: [String: InFlightSearch] = [:]
    /// The search the track on screen was last asked for, so a provider change can run it again.
    private var lastSearchInfo: LyricsSearchInfo?
    /// The search a provider reload restarted, awaitable by tests.
    private(set) var providerReloadTask: Task<Void, Never>?

    /// The search state every lyric surface shares (see ``LyricsSearchCoordinator``).
    @ObservationIgnored private(set) var search: LyricsSearchCoordinator!

    /// The title and byline each result was searched with.
    ///
    /// A result is only as good as the words it was found with: a search that ran against a card's or
    /// an earlier track's text can return another song's lyrics, and serving that result forever because
    /// it is keyed by video id is how wrong lyrics stay on screen. Remembering the words is what lets a
    /// refined title re-run the search instead of keeping the miss.
    private var searchedTexts: [String: String] = [:]

    init(providers: [LyricsProvider]? = nil, cacheStore: LyricsCacheStore? = nil) {
        self.providers = providers ?? Self.providersForCurrentSettings()
        self.usesInjectedProviders = providers != nil
        self.cacheStore = cacheStore
        self.search = LyricsSearchCoordinator(service: self)
    }

    private static func providersForCurrentSettings() -> [LyricsProvider] {
        SettingsManager.shared.enabledLyricsProviders.map(Self.makeProvider)
    }

    private static func makeProvider(for id: SettingsManager.LyricsProviderID) -> LyricsProvider {
        switch id {
        case .betterLyrics: BetterLyricsProvider()
        case .paxsenix: PaxsenixProvider()
        case .unison: UnisonProvider()
        case .kugou: KuGoProvider()
        case .lrclib: LRCLibProvider()
        }
    }

    /// Rebuilds the provider set after one is enabled, disabled or reordered, and re-runs the
    /// search for the track on screen.
    ///
    /// The result on display is dropped: it came from the old set, and `applySearchResult` only swaps
    /// in a *strictly better* result, so keeping it would let a reorder never take effect. The search
    /// itself has to be restarted here — the lyric surfaces re-search only when the track or its words
    /// change, and a provider change is neither, so they were left on their loading state until the
    /// song changed.
    ///
    /// Called by the settings pane once an edit settles, so a burst of reorders costs one search
    /// rather than one per step.
    func reloadProviderFromSettings() {
        if !self.usesInjectedProviders {
            self.providers = Self.providersForCurrentSettings()
        }
        self.fetchGeneration += 1
        self.providerReloadTask?.cancel()
        self.providerReloadTask = nil
        for flight in self.inFlightSearches.values {
            Task { await flight.flight.cancel() }
        }
        self.inFlightSearches.removeAll()
        self.cache.removeAll()
        self.cacheStore?.removeAll(except: nil)
        self.currentLyrics = .unavailable
        self.activeProvider = nil
        self.loadingProvider = nil
        self.currentLyricsVideoId = nil
        self.errorMessage = nil
        self.isLoading = false
        self.searchingForBetterLyrics = false
        self.searchedTexts.removeAll()
        self.resetVariants()

        guard let info = self.lastSearchInfo, SettingsManager.shared.syncedLyricsEnabled else { return }
        self.providerReloadTask = Task { await self.fetchLyrics(for: info, forceRefresh: true) }
    }

    func clearCache(keepCurrent: Bool = true) {
        self.cache.removeAll()
        for flight in self.inFlightSearches.values {
            Task { await flight.flight.cancel() }
        }
        self.inFlightSearches.removeAll()
        self.cacheStore?.removeAll(except: keepCurrent ? self.currentLyricsVideoId : nil)
        if !keepCurrent {
            self.currentLyrics = .unavailable
            self.activeProvider = nil
            self.loadingProvider = nil
            self.currentLyricsVideoId = nil
            self.isLoading = false
            self.searchingForBetterLyrics = false
            self.searchedTexts.removeAll()
            self.resetVariants()
        }
    }

    func fetchLyrics(for info: LyricsSearchInfo, forceRefresh: Bool = false) async {
        self.lastSearchInfo = info

        guard !self.providers.isEmpty else {
            self.currentLyrics = .unavailable
            self.activeProvider = nil
            self.loadingProvider = nil
            self.currentLyricsVideoId = info.videoId
            self.errorMessage = String(localized: "No lyrics providers are enabled.")
            self.isLoading = false
            self.searchingForBetterLyrics = false
            self.resetVariants()
            return
        }

        let searchText = Self.searchText(for: info)
        // The words a result was found with changed (a card's byline replaced by the page's, an artist
        // YouTube refined): the result on screen or in the cache may be another song's.
        let textChanged = self.searchedTexts[info.videoId].map { $0 != searchText } ?? false

        // A presentation transition can make fullscreen and sidebar request the
        // same track at nearly the same time. Share that search rather than
        // letting one view invalidate the other with a second request — unless the
        // search in flight was started with other words, whose result would be another song's.
        if !forceRefresh,
           let inFlight = self.inFlightSearches[info.videoId],
           self.searchedTexts[info.videoId] == searchText
        {
            // A lower-fidelity sheet already on screen stays there while the shared search
            // finishes — it is what the "still searching" caption sits over. Only a surface
            // with no sheet yet waits on its skeleton.
            let hasSheet = self.currentLyricsVideoId == info.videoId && self.currentLyrics.isAvailable
            if !hasSheet {
                self.isLoading = true
                self.loadingProvider = self.providers.first?.name
            }
            let resolved = await inFlight.flight.value()
            self.finishSearch(resolved, for: info.videoId, requestID: self.fetchGeneration, flightID: inFlight.id)
            return
        }

        // Lyrics are already loaded for this track, from these same words. Serve them immediately
        // instead of searching again — opening fullscreen (or re-opening the sidebar) must not re-run
        // the provider pipeline.
        if !forceRefresh,
           !textChanged,
           self.currentLyricsVideoId == info.videoId,
           self.currentLyrics.isAvailable
        {
            self.activeProvider = Self.source(of: self.currentLyrics)
            self.isLoading = false
            self.searchingForBetterLyrics = false
            return
        }

        self.fetchGeneration += 1
        let requestID = self.fetchGeneration
        let cached = forceRefresh || textChanged ? nil : self.cachedResult(for: info.videoId, searchText: searchText)

        if let cached {
            self.searchedTexts[info.videoId] = self.searchedTexts[info.videoId] ?? searchText
            self.apply(cached, provider: Self.source(of: cached), videoId: info.videoId, requestID: requestID)
            await self.loadVariants(for: info)
            return
        }

        self.isLoading = true
        self.loadingProvider = self.providers.first?.name
        self.errorMessage = nil
        self.searchingForBetterLyrics = false
        if forceRefresh {
            self.cache.removeValue(forKey: info.videoId)
            self.cacheStore?.remove(for: info.videoId)
            // Treat a refresh like a fresh load: clear the displayed result so
            // the concurrent search behaves exactly like opening the lyrics
            // panel on a new song — the first result appears immediately and
            // better results swap in with the shimmer.
            self.currentLyrics = .unavailable
            self.currentLyricsVideoId = nil
        }

        let flightID = UUID()
        let flight = SearchFlight()
        let providers = self.providers
        self.searchedTexts[info.videoId] = searchText
        self.inFlightSearches[info.videoId] = InFlightSearch(id: flightID, flight: flight)

        // The search runs directly in the caller's task; the shared flight lets
        // a concurrent caller for the same track await the same result instead
        // of launching a second search.
        let resolved = await Self.searchProviders(providers: providers, info: info) { [weak self] resolved, remainingCapability in
            self?.applySearchResult(
                resolved,
                remainingCapability: remainingCapability,
                videoId: info.videoId,
                requestID: requestID
            )
        }
        await flight.fulfill(resolved)
        self.finishSearch(resolved, for: info.videoId, requestID: requestID, flightID: flightID)
        // Only the caller that ran the search loads the variant list; a caller
        // that shared the flight returns above and reads what this one stored.
        await self.loadVariants(for: info)
    }

    // MARK: - Variants

    /// Swaps the displayed lyrics for one of the listed community versions and
    /// makes that choice the song's cached result, so the next play opens on it.
    func selectLyricsVariant(id: String) {
        guard let variant = self.availableLyricsVariants.first(where: { $0.id == id }),
              let videoId = self.currentLyricsVideoId
        else { return }

        self.selectedLyricsVariantID = id
        self.store(variant.result, for: videoId)
        self.apply(
            variant.result,
            provider: Self.source(of: variant.result),
            videoId: videoId,
            requestID: self.fetchGeneration
        )
        guard let provider = self.activeVoteProvider else {
            self.currentVote = nil
            return
        }
        self.installVoteState(recordID: id)
        if let lyricsID = self.currentVote?.lyricsID {
            Task { await self.refreshVoteState(lyricsID: lyricsID, provider: provider, videoId: videoId) }
        }
    }

    // MARK: - Voting

    /// Records the listener's vote on the version on screen, or takes it back
    /// when they press the direction they already chose.
    ///
    /// The count moves immediately — a vote is one tap, and waiting on the
    /// network to show it reads as a broken button — and the server's own
    /// number replaces it once the write lands.
    func toggleVote(_ direction: LyricsVoteDirection) async {
        guard let previous = self.currentVote,
              !self.isVoting,
              let provider = self.activeVoteProvider
        else { return }

        let target: LyricsVoteDirection? = previous.direction == direction ? nil : direction
        self.isVoting = true
        self.voteErrorMessage = nil
        self.currentVote = previous.applying(target)

        do {
            try await provider.vote(target, lyricsID: previous.lyricsID)
            if let state = try? await provider.voteState(lyricsID: previous.lyricsID),
               self.currentVote?.lyricsID == previous.lyricsID
            {
                self.currentVote = state
            }
        } catch {
            // The track may have changed while the write was in flight: undo
            // only the state this vote changed.
            if self.currentVote?.lyricsID == previous.lyricsID {
                self.currentVote = previous
            }
            self.voteErrorMessage = String(localized: "Your vote wasn't saved.")
            DiagnosticsLogger.api.warning("Unison vote failed: \(error.localizedDescription)")
        }

        self.isVoting = false
    }

    /// The provider that lets listeners vote on the lyrics it supplied.
    private var activeVoteProvider: (any LyricsVoteProvider)? {
        guard let providerName = self.activeProvider else { return nil }
        return self.providers.first(where: { $0.name == providerName }) as? any LyricsVoteProvider
    }

    /// Seeds the vote state from the variant list, so the count is on screen
    /// before the record is read back.
    private func installVoteState(recordID: String?) {
        guard let recordID, let lyricsID = Int(recordID) else {
            self.currentVote = nil
            return
        }
        let variant = self.availableLyricsVariants.first(where: { $0.id == recordID })
        self.currentVote = LyricsVoteState(
            lyricsID: lyricsID,
            count: variant?.voteCount,
            direction: variant?.userVote
        )
    }

    /// Reads the record back with this listener's key for the authoritative
    /// count and their own vote.
    private func refreshVoteState(
        lyricsID: Int,
        provider: any LyricsVoteProvider,
        videoId: String
    ) async {
        guard let state = try? await provider.voteState(lyricsID: lyricsID) else { return }
        guard self.currentLyricsVideoId == videoId, self.currentVote?.lyricsID == lyricsID else { return }
        self.currentVote = state
    }

    /// Asks the provider that produced the displayed result for its other
    /// versions. Providers without alternatives clear the picker.
    private func loadVariants(for info: LyricsSearchInfo) async {
        guard let providerName = self.activeProvider,
              let provider = self.providers.first(where: { $0.name == providerName }) as? any LyricsVariantProvider
        else {
            self.resetVariants()
            return
        }

        let variants = await provider.variants(for: info)
        // A track change or provider reload while the list was in flight must
        // not install another song's versions.
        guard self.currentLyricsVideoId == info.videoId, self.activeProvider == providerName else { return }
        self.availableLyricsVariants = variants

        // The record on screen decides the vote, and a fallback lookup can
        // serve one that is not this video's best-ranked version.
        let shownRecordID = Self.recordID(of: self.currentLyrics) ?? variants.first?.id
        self.selectedLyricsVariantID = variants.contains(where: { $0.id == shownRecordID })
            ? shownRecordID
            : variants.first?.id

        // Only a provider that takes votes gets a vote control; a version
        // list on its own is not something to vote on.
        guard let voteProvider = provider as? any LyricsVoteProvider else {
            self.currentVote = nil
            return
        }
        self.installVoteState(recordID: shownRecordID)

        guard let lyricsID = self.currentVote?.lyricsID else { return }
        await self.refreshVoteState(lyricsID: lyricsID, provider: voteProvider, videoId: info.videoId)
    }

    private func resetVariants() {
        self.availableLyricsVariants = []
        self.selectedLyricsVariantID = nil
        self.currentVote = nil
        self.voteErrorMessage = nil
    }

    private func finishSearch(
        _ resolved: ResolvedLyrics,
        for videoId: String,
        requestID: Int,
        flightID: UUID
    ) {
        if self.inFlightSearches[videoId]?.id == flightID {
            self.inFlightSearches.removeValue(forKey: videoId)
        }

        guard requestID == self.fetchGeneration else { return }
        // A cancelled search was cut short by a track change or by a caller that moved on; the
        // providers were cancelled with it, so what came back is not the answer. Storing it would
        // cache a miss that the next play reads as "this song has no lyrics".
        guard !Task.isCancelled else { return }
        if !resolved.result.isAvailable {
            self.errorMessage = "No lyrics were found from the selected sources."
        }

        // The best result across all providers is what future plays should read.
        self.searchingForBetterLyrics = false
        self.store(resolved.result, for: videoId)
        self.apply(
            resolved.result,
            provider: resolved.providerName,
            videoId: videoId,
            requestID: requestID
        )
    }

    /// Applies a provider result the moment it arrives during a concurrent
    /// search. The first valid result is displayed immediately; a later result
    /// replaces it only when it is strictly better (word > line > plain).
    ///
    /// Runs on every provider completion, not only on upgrades: the caption
    /// depends on which providers are still running, so it has to drop when the
    /// last provider that could beat the shown result answers.
    private func applySearchResult(
        _ resolved: ResolvedLyrics,
        remainingCapability: LyricsCapability?,
        videoId: String,
        requestID: Int
    ) {
        guard requestID == self.fetchGeneration else { return }

        if resolved.result.isAvailable {
            let displayedRank = self.currentLyricsVideoId == videoId ? self.currentLyrics.capabilityRank : -1
            if resolved.capability.rawValue > displayedRank {
                self.apply(resolved.result, provider: resolved.providerName, videoId: videoId, requestID: requestID)
            }
        }

        // The caption means a still-running provider can answer with higher
        // fidelity than what is on screen. A pending line-only provider cannot
        // replace a line result, and a missing answer cannot replace anything.
        guard self.currentLyricsVideoId == videoId, self.currentLyrics.isAvailable else {
            self.searchingForBetterLyrics = false
            return
        }
        let displayedRank = self.currentLyrics.capabilityRank
        self.searchingForBetterLyrics = remainingCapability.map { $0.rawValue > displayedRank } ?? false
    }

    /// Searches every provider concurrently. Valid results are reported as they
    /// arrive so the first one can be displayed immediately; the returned value
    /// is the highest-fidelity result found across all providers.
    ///
    /// The callback also receives the highest declared capability among the
    /// providers that have not answered yet, so the caller can tell whether a
    /// higher-fidelity result is still possible.
    @MainActor
    private static func searchProviders(
        providers: [LyricsProvider],
        info: LyricsSearchInfo,
        onResult: @MainActor (ResolvedLyrics, LyricsCapability?) -> Void
    ) async -> ResolvedLyrics {
        var best: ResolvedLyrics?
        var pendingCapabilities: [LyricsCapability: Int] = [:]
        for provider in providers {
            pendingCapabilities[provider.capability, default: 0] += 1
        }
        let maxCapability = providers.map(\.capability).max() ?? .plain

        await withTaskGroup(of: (capability: LyricsCapability, resolved: ResolvedLyrics).self) { group in
            for provider in providers {
                group.addTask {
                    let result = await provider.search(info: info)
                    return (
                        capability: provider.capability,
                        resolved: ResolvedLyrics(
                            result: result,
                            providerName: provider.name,
                            capability: result.capability
                        )
                    )
                }
            }

            for await (capability, resolved) in group {
                if let count = pendingCapabilities[capability] {
                    if count > 1 {
                        pendingCapabilities[capability] = count - 1
                    } else {
                        pendingCapabilities.removeValue(forKey: capability)
                    }
                }
                onResult(resolved, pendingCapabilities.keys.max())

                guard resolved.result.isAvailable else { continue }
                if let currentBest = best {
                    if resolved.capability > currentBest.capability {
                        best = resolved
                    }
                } else {
                    best = resolved
                }

                // No remaining provider can strictly outrank the highest possible capability.
                // Cancel lingering slower HTTP requests immediately.
                if let currentBest = best, currentBest.capability >= maxCapability {
                    group.cancelAll()
                    break
                }
            }
        }

        guard let best else {
            return ResolvedLyrics(result: .unavailable, providerName: nil, capability: .plain)
        }
        return best
    }

    func fallbackToPlainLyrics(_ lyrics: Lyrics, videoId: String) {
        guard !self.currentLyrics.isAvailable || self.currentLyricsVideoId != videoId else { return }
        let result: LyricResult = lyrics.isAvailable ? .plain(lyrics) : .unavailable
        self.store(result, for: videoId)
        self.apply(result, provider: lyrics.source, videoId: videoId, requestID: self.fetchGeneration)
    }

    /// Maximum entries kept in the in-memory lyrics dictionary (disk cache retains older songs).
    private static let maxMemoryCacheEntries = 200

    private func cachedResult(for videoId: String, searchText: String) -> LyricResult? {
        let result = self.cache[videoId] ?? self.cacheStore?.load(for: videoId, searchText: searchText)
        guard let result else { return nil }
        self.pruneMemoryCacheIfNeeded(keeping: videoId)
        self.cache[videoId] = result
        return result
    }

    /// The identity of the text a search would run with, normalized the way the providers match.
    private static func searchText(for info: LyricsSearchInfo) -> String {
        let title = LyricsArtistNormalizer.normalizeTitleForSearch(info.title)
        let artist = LyricsArtistNormalizer.normalizeForSearch(info.artist)
        return "\(title)|\(artist)"
    }

    private func store(_ result: LyricResult, for videoId: String) {
        self.pruneMemoryCacheIfNeeded(keeping: videoId)
        self.cache[videoId] = result
        self.cacheStore?.save(result, for: videoId, searchText: self.searchedTexts[videoId])
    }

    private func pruneMemoryCacheIfNeeded(keeping videoId: String) {
        guard self.cache.count >= Self.maxMemoryCacheEntries else { return }
        let currentId = self.currentLyricsVideoId
        self.cache = self.cache.filter { $0.key == videoId || $0.key == currentId }
        self.searchedTexts = self.searchedTexts.filter { $0.key == videoId || $0.key == currentId }
    }

    private func apply(_ result: LyricResult, provider: String?, videoId: String, requestID: Int) {
        guard requestID == self.fetchGeneration else { return }
        // A result for another track invalidates the variant list: it belongs to
        // the song that was on screen. Selecting from it would swap in the wrong
        // lyrics before the new track's own list has loaded.
        if self.currentLyricsVideoId != videoId {
            self.resetVariants()
        }
        self.currentLyrics = Self.forDisplay(result)
        self.activeProvider = provider ?? Self.source(of: result)
        self.loadingProvider = nil
        self.currentLyricsVideoId = videoId
        self.isLoading = false
        if case .synced = result {
            SingletonPlayerWebView.shared.startLyricsPoll()
            SingletonPlayerWebView.shared.sendCurrentLyricsTime()
        } else {
            SingletonPlayerWebView.shared.stopLyricsPoll()
        }
    }

    /// The result as the display wants it: a backing vocal its source wrote in parentheses
    /// moves onto the line's backing row (see `LyricsBackingParentheses`), and a synced sheet
    /// gains a pause row for every interlude its provider left as a gap in the timeline (see
    /// `SyncedLyrics.withPauseInterludes`).
    ///
    /// Done here rather than in the parsers because both are properties of the sheet, not of
    /// any one format — every provider's payload spells backing vocals and interludes its own
    /// way, and a word-synced TTML and a line-synced one both leave their interludes implicit
    /// — and rather than in the views, because what the dots need is a line: every index the
    /// display works with has to agree on it. Backing vocals are resolved first, because a line
    /// left holding only a backing row has something to sing and is not an interlude. The
    /// cached result is left as parsed, so the rows are not written to disk twice over and a
    /// cache written before either pass existed still gets them.
    private static func forDisplay(_ result: LyricResult) -> LyricResult {
        switch result {
        case let .synced(lyrics):
            .synced(lyrics.convertingParenthesizedBackingVocals().withPauseInterludes())
        case let .plain(lyrics):
            .plain(lyrics.removingParenthesizedBackingVocals())
        case .unavailable:
            result
        }
    }

    private static func source(of result: LyricResult) -> String? {
        switch result {
        case let .synced(lyrics): lyrics.source
        case let .plain(lyrics): lyrics.source
        case .unavailable: nil
        }
    }

    /// The provider's identifier for the record these lyrics came from.
    private static func recordID(of result: LyricResult) -> String? {
        switch result {
        case let .synced(lyrics): lyrics.attribution?.recordID
        case let .plain(lyrics): lyrics.attribution?.recordID
        case .unavailable: nil
        }
    }

    func migrateLegacyCacheIfNeeded() async {
        guard let cacheStore else { return }
        _ = await Task.detached(priority: .utility) {
            cacheStore.migrateLegacyCacheIfNeeded()
        }.value
    }
}

// MARK: - SearchFlight

/// The outcome of a finished search: the best result found across providers
/// plus the provider that produced it.
private struct ResolvedLyrics: Sendable {
    let result: LyricResult
    let providerName: String?
    let capability: LyricsCapability
}

/// A single shared in-flight search. The first caller runs the search and
/// fulfills the flight; concurrent callers for the same track await the same
/// result instead of launching a second search.
private actor SearchFlight {
    private var result: ResolvedLyrics?
    private var isCancelled = false
    private var waiters: [CheckedContinuation<ResolvedLyrics, Never>] = []

    func value() async -> ResolvedLyrics {
        if let result { return result }
        if self.isCancelled {
            return ResolvedLyrics(result: LyricResult.unavailable, providerName: nil, capability: LyricsCapability.plain)
        }
        return await withCheckedContinuation { continuation in
            self.waiters.append(continuation)
        }
    }

    func fulfill(_ value: ResolvedLyrics) {
        guard self.result == nil, !self.isCancelled else { return }
        self.result = value
        let waiters = self.waiters
        self.waiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: value)
        }
    }

    /// Marks the flight cancelled so waiting callers resolve to `.unavailable`
    /// instead of hanging (e.g. when the provider set is reloaded).
    func cancel() {
        guard self.result == nil, !self.isCancelled else { return }
        self.isCancelled = true
        let waiters = self.waiters
        self.waiters.removeAll()
        let unavailable = ResolvedLyrics(result: LyricResult.unavailable, providerName: nil, capability: LyricsCapability.plain)
        for waiter in waiters {
            waiter.resume(returning: unavailable)
        }
    }
}
