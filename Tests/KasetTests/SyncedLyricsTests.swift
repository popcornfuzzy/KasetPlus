import Foundation
import Testing
@testable import Kaset

// MARK: - SyncedLyricsTests

@Suite
struct SyncedLyricsTests {
    @Test("Line statuses computation")
    func lineStatuses() {
        let lines = [
            SyncedLyricLine(timeInMs: 0, duration: 10000, text: "Wait for it...", words: nil),
            SyncedLyricLine(timeInMs: 10000, duration: 5000, text: "Line 1", words: nil),
            SyncedLyricLine(timeInMs: 15000, duration: 5000, text: "Line 2", words: nil),
        ]
        let lyrics = SyncedLyrics(lines: lines, source: "Test")

        let statuses1 = lyrics.lineStatuses(at: 5000)
        #expect(statuses1 == [.current, .upcoming, .upcoming])

        let statuses2 = lyrics.lineStatuses(at: 12000)
        #expect(statuses2 == [.previous, .current, .upcoming])

        let statuses3 = lyrics.lineStatuses(at: 16000)
        #expect(statuses3 == [.previous, .previous, .current])

        let currentIdx = lyrics.currentLineIndex(at: 12000)
        #expect(currentIdx == 1)
    }
}

// MARK: - SyncedLyricsServiceTests

@Suite(.serialized)
@MainActor
struct SyncedLyricsServiceTests {
    @Test("fetchLyrics prefers synced results over plain results")
    func fetchLyricsPrefersSyncedResults() async {
        let plain = Lyrics(text: "Plain lyrics", source: "Plain Source")
        let synced = Self.makeSyncedLyrics(source: "Synced Source", lineText: "Synced line")
        let service = SyncedLyricsService(providers: [
            MockLyricsProvider(name: "PlainProvider", result: .plain(plain)),
            MockLyricsProvider(name: "SyncedProvider", result: .synced(synced)),
        ])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-synced"))

        #expect(service.currentLyrics == .synced(synced))
        #expect(service.activeProvider == "SyncedProvider")
        #expect(service.isLoading == false)
    }

    /// The display reads `currentLyrics`, so this is the seam the pause rows have to cross:
    /// a provider that leaves its interlude as a gap in the timeline must still reach the
    /// panel with a row for the dots, in either mode and whatever produced it.
    @Test("an interlude a provider left as a gap reaches the display as a pause row")
    func interludeGapReachesTheDisplay() async {
        let sheet = SyncedLyrics(
            lines: [
                SyncedLyricLine(timeInMs: 0, duration: 2_000, text: "First", words: nil),
                SyncedLyricLine(timeInMs: 9_000, duration: 2_000, text: "Second", words: nil),
            ],
            source: "Unison"
        )
        let service = SyncedLyricsService(providers: [
            MockLyricsProvider(name: "Unison", result: .synced(sheet)),
        ])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-interlude"))

        guard case let .synced(displayed) = service.currentLyrics else {
            Issue.record("no synced lyrics were installed")
            return
        }
        #expect(displayed.lines.count == 3)
        #expect(displayed.lines[1].timeInMs == 2_000)
        #expect(displayed.lines[1].duration == 7_000)
        #expect(displayed.isPauseLine(at: 1))
        #expect(displayed.currentLineIndex(at: 5_000) == 1)
        // The rows are the display's business, not the cache's: what was fetched is what
        // was already on disk and what stays there.
        #expect(service.currentLyrics != .synced(sheet))
    }

    /// The same seam for a parenthesized backing vocal, whichever provider spelled it that
    /// way: what the panel holds is the phrase on the backing row, not the parentheses — and,
    /// since a line-synced provider timed nothing but the line, without word timings the
    /// renderer would have to invent.
    @Test("a provider's parenthesized backing vocal reaches the display as an untimed backing row")
    func parenthesizedBackingVocalReachesTheDisplay() async {
        let sheet = SyncedLyrics(
            lines: [
                SyncedLyricLine(timeInMs: 0, duration: 4_000, text: "You smart (you smart)", words: nil),
                SyncedLyricLine(timeInMs: 4_000, duration: 4_000, text: "(Oh-oh-oh-oh-oh)", words: nil),
            ],
            source: "KuGo"
        )
        let service = SyncedLyricsService(providers: [
            MockLyricsProvider(name: "KuGo", result: .synced(sheet)),
        ])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-parentheses"))

        guard case let .synced(displayed) = service.currentLyrics else {
            Issue.record("no synced lyrics were installed")
            return
        }
        #expect(displayed.lines[0].text == "You smart")
        #expect(displayed.lines[0].backgroundText == "you smart")
        // The ad-lib line keeps its own row and is not turned into a pause by the pass that
        // fills the sheet's gaps.
        #expect(displayed.lines[1].text == "")
        #expect(displayed.lines[1].backgroundText == "Oh-oh-oh-oh-oh")
        #expect(displayed.isPauseLine(at: 1) == false)
        #expect(displayed.hasBackgroundVocals)

        // Neither row is given a word timing for its phrase, and the layout the panel measures
        // for a backing row is the line-synced one: revealed whole, never wiped word by word.
        let layoutCache = KaraokeLayoutCache()
        for (index, line) in displayed.lines.enumerated() {
            let phrase = index == 0 ? "you smart" : "Oh-oh-oh-oh-oh"
            #expect(line.backgroundWords == nil)
            #expect(line.untimedBackgroundText == phrase)
            guard let backing = layoutCache.backgroundLayout(for: line, fontSize: 14) else {
                Issue.record("row \(index) has no backing layout")
                return
            }
            #expect(backing.isLineSynced)
            #expect(backing.words.map(\.text) == [phrase])
        }
    }

    @Test("a variant provider's alternatives are listed and the first is selected")
    func variantProviderListsAlternatives() async {
        let first = Self.makeWordSyncedLyrics(source: "Unison", lineText: "First version")
        let second = Self.makeSyncedLyrics(source: "Unison", lineText: "Second version")
        let provider = MockVariantLyricsProvider(
            name: "Unison",
            result: .synced(first),
            variants: [
                LyricsVariant(id: "10", label: "Word-synced", result: .synced(first)),
                LyricsVariant(id: "11", label: "Line-synced", result: .synced(second)),
            ]
        )
        let service = SyncedLyricsService(providers: [provider])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-variants"))

        #expect(service.currentLyrics == .synced(first))
        #expect(service.availableLyricsVariants.map(\.id) == ["10", "11"])
        #expect(service.selectedLyricsVariantID == "10")
    }

    @Test("selecting a variant swaps the displayed lyrics")
    func selectsVariant() async {
        let first = Self.makeWordSyncedLyrics(source: "Unison", lineText: "First version")
        let second = Self.makeSyncedLyrics(source: "Unison", lineText: "Second version")
        let provider = MockVariantLyricsProvider(
            name: "Unison",
            result: .synced(first),
            variants: [
                LyricsVariant(id: "10", label: "Word-synced", result: .synced(first)),
                LyricsVariant(id: "11", label: "Line-synced", result: .synced(second)),
            ]
        )
        let service = SyncedLyricsService(providers: [provider])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-swap"))
        service.selectLyricsVariant(id: "11")

        #expect(service.currentLyrics == .synced(second))
        #expect(service.selectedLyricsVariantID == "11")
        #expect(service.activeProvider == "Unison")
    }

    @Test("providers without alternatives leave the variant picker empty")
    func standardProviderHasNoVariants() async {
        let synced = Self.makeSyncedLyrics(source: "Standard", lineText: "Line")
        let service = SyncedLyricsService(providers: [
            MockLyricsProvider(name: "Standard", result: .synced(synced)),
        ])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-no-variants"))

        #expect(service.availableLyricsVariants.isEmpty)
        #expect(service.selectedLyricsVariantID == nil)
    }

    @Test("a variant list that lands after a track change is discarded")
    func lateVariantListIsDiscarded() async {
        let lyrics = Self.makeWordSyncedLyrics(source: "Unison", lineText: "Version")
        let provider = GatedVariantLyricsProvider(result: .synced(lyrics)) { videoId in
            [LyricsVariant(id: videoId, label: videoId, result: .synced(lyrics))]
        }
        let service = SyncedLyricsService(providers: [provider])

        let first = Task { @MainActor in
            await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-a"))
        }
        // The first track's variant request is in flight when the track changes.
        await provider.waitUntilStarted()
        let second = Task { @MainActor in
            await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-b"))
        }
        // Wait for the second track's lyrics to land; its variant request then
        // blocks on the same gate as the first one.
        for _ in 0 ..< 200 {
            if service.currentLyricsVideoId == "video-b" { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(service.currentLyricsVideoId == "video-b")

        await provider.release()
        await second.value
        await first.value

        #expect(service.availableLyricsVariants.map(\.id) == ["video-b"])
        #expect(service.selectedLyricsVariantID == "video-b")
    }

    @Test("selecting an unknown variant id is a no-op")
    func unknownVariantIsIgnored() async {
        let first = Self.makeWordSyncedLyrics(source: "Unison", lineText: "First version")
        let provider = MockVariantLyricsProvider(
            name: "Unison",
            result: .synced(first),
            variants: [LyricsVariant(id: "10", label: "Word-synced", result: .synced(first))]
        )
        let service = SyncedLyricsService(providers: [provider])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-unknown-variant"))
        service.selectLyricsVariant(id: "nope")

        #expect(service.currentLyrics == .synced(first))
        #expect(service.selectedLyricsVariantID == "10")
    }

    @Test("equal-fidelity plain results keep the first arrival without replacement")
    func equalFidelityKeepsFirstArrival() async {
        let gate = SearchGate()
        let ytMusicPlain = Lyrics(text: "YTMusic lyrics", source: "YTMusic Source")
        let geniusPlain = Lyrics(text: "Genius lyrics", source: "Genius")
        let service = SyncedLyricsService(providers: [
            MockLyricsProvider(name: "Genius", result: .plain(geniusPlain), gate: gate),
            MockLyricsProvider(name: "YTMusic", result: .plain(ytMusicPlain)),
        ])
        let info = Self.makeSearchInfo(videoId: "video-equal-fidelity")

        let task = Task { @MainActor in
            await service.fetchLyrics(for: info)
        }

        // YTMusic returns instantly while Genius is still pending.
        await gate.waitUntilStarted()
        while !service.currentLyrics.isAvailable { await Task.yield() }

        #expect(service.currentLyrics == .plain(ytMusicPlain))
        #expect(service.activeProvider == "YTMusic")
        #expect(service.isLoading == false)

        // Same capability: the later Genius result does not replace it.
        await gate.release()
        await task.value

        #expect(service.currentLyrics == .plain(ytMusicPlain))
        #expect(service.activeProvider == "YTMusic")
    }

    @Test("word-synced Paxsenix result beats an LRCLIB line-synced result")
    func combinedModePrioritizesPaxsenix() async {
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "Line-only result")
        let paxsenixLyrics = Self.makeWordSyncedLyrics(source: "Paxsenix", lineText: "Word-synced result")
        let service = SyncedLyricsService(providers: [
            MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics)),
            MockLyricsProvider(name: "Paxsenix", result: .synced(paxsenixLyrics)),
        ])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-provider-priority"), forceRefresh: true)

        #expect(service.currentLyrics == .synced(paxsenixLyrics))
        #expect(service.activeProvider == "Paxsenix")
    }

    @Test("fetchLyrics caches results and derives activeProvider from cached source")
    func fetchLyricsCachesResults() async {
        let synced = Self.makeSyncedLyrics(source: "Cached Source", lineText: "Cached line")
        let provider = MockLyricsProvider(name: "MockProvider", result: .synced(synced))
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-cache")

        await service.fetchLyrics(for: info)

        #expect(await provider.callCount() == 1)
        #expect(service.currentLyrics == .synced(synced))
        #expect(service.activeProvider == "MockProvider")

        await service.fetchLyrics(for: info)

        #expect(await provider.callCount() == 1)
        #expect(service.currentLyrics == .synced(synced))
        #expect(service.activeProvider == "Cached Source")
    }

    @Test("fetchLyrics returns cached unavailable results without refetching")
    func fetchLyricsReturnsCachedUnavailableWithoutRefetching() async {
        let provider = MockLyricsProvider(name: "UnavailableProvider", result: .unavailable)
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-unavailable")

        await service.fetchLyrics(for: info)

        #expect(service.currentLyrics == .unavailable)
        #expect(service.activeProvider == nil)
        #expect(service.isLoading == false)
        #expect(await provider.callCount() == 1)

        await service.fetchLyrics(for: info)

        #expect(service.currentLyrics == .unavailable)
        #expect(service.activeProvider == nil)
        #expect(await provider.callCount() == 1)
    }

    @Test("fetchLyrics updates loading state while a search is in flight")
    func fetchLyricsUpdatesLoadingState() async {
        let gate = SearchGate()
        let synced = Self.makeSyncedLyrics(source: "Delayed Source", lineText: "Delayed line")
        let provider = MockLyricsProvider(name: "SlowProvider", result: .synced(synced), gate: gate)
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-loading")

        let task = Task { @MainActor in
            await service.fetchLyrics(for: info)
        }

        await gate.waitUntilStarted()

        #expect(service.isLoading)
        #expect(service.currentLyrics == .unavailable)

        await gate.release()
        await task.value

        #expect(service.isLoading == false)
        #expect(service.currentLyrics == .synced(synced))
        #expect(service.activeProvider == "SlowProvider")
    }

    @Test("concurrent requests for the same video share one provider search")
    func concurrentRequestsShareProviderSearch() async {
        let gate = SearchGate()
        let synced = Self.makeSyncedLyrics(source: "Shared Source", lineText: "Shared line")
        let provider = MockLyricsProvider(name: "SharedProvider", result: .synced(synced), gate: gate)
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-shared")

        let firstTask = Task { @MainActor in
            await service.fetchLyrics(for: info)
        }
        await gate.waitUntilStarted()

        let secondTask = Task { @MainActor in
            await service.fetchLyrics(for: info)
        }

        await gate.release()
        await firstTask.value
        await secondTask.value

        #expect(await provider.callCount() == 1)
        #expect(service.currentLyrics == .synced(synced))
        #expect(service.currentLyricsVideoId == info.videoId)
        #expect(service.isLoading == false)
    }

    @Test("a second surface joining a shared search keeps the displayed sheet and caption")
    func sharedSearchKeepsDisplayedSheet() async {
        let gate = SearchGate()
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "Line-only result")
        let paxsenixLyrics = Self.makeWordSyncedLyrics(source: "Paxsenix", lineText: "Word-synced result")
        let lrclib = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let paxsenix = MockLyricsProvider(name: "Paxsenix", result: .synced(paxsenixLyrics), gate: gate)
        let service = SyncedLyricsService(providers: [lrclib, paxsenix])
        let info = Self.makeSearchInfo(videoId: "video-shared-sheet")

        let first = Task { @MainActor in await service.fetchLyrics(for: info) }
        await gate.waitUntilStarted()
        while !service.currentLyrics.isAvailable { await Task.yield() }

        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.searchingForBetterLyrics)
        #expect(service.isLoading == false)

        // Opening fullscreen joins the in-flight search: the line-synced sheet and
        // its caption stay on screen instead of dropping to the loading skeleton.
        let second = Task { @MainActor in await service.fetchLyrics(for: info) }
        try? await Task.sleep(for: .milliseconds(20))

        #expect(service.isLoading == false)
        #expect(service.searchingForBetterLyrics)
        #expect(service.currentLyrics == .synced(lrclibLyrics))

        await gate.release()
        await first.value
        await second.value

        #expect(service.currentLyrics == .synced(paxsenixLyrics))
        #expect(service.isLoading == false)
        #expect(service.searchingForBetterLyrics == false)
        #expect(await paxsenix.callCount() == 1)
    }

    @Test("fetchLyrics can upgrade cached plain lyrics to synced results")
    func fetchLyricsUpgradesCachedPlainLyricsToSyncedResults() async {
        let plain = Lyrics(text: "Fallback lyrics", source: "Lyrics by LyricFind")
        let synced = Self.makeSyncedLyrics(source: "Synced Source", lineText: "Synced line")
        let provider = MockLyricsProvider(
            name: "SyncedProvider",
            result: .synced(synced)
        )
        let service = SyncedLyricsService(providers: [provider])
        let videoId = "video-fallback"

        service.fallbackToPlainLyrics(plain, videoId: videoId)

        #expect(service.currentLyrics == .plain(plain))
        #expect(service.activeProvider == "Lyrics by LyricFind")

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: videoId), forceRefresh: true)

        #expect(service.currentLyrics == .synced(synced))
        #expect(service.activeProvider == "SyncedProvider")
        #expect(await provider.callCount() == 1)
    }

    @Test("fetchLyrics keeps cached plain lyrics when no synced result is found")
    func fetchLyricsKeepsCachedPlainLyricsWhenProvidersStillFail() async {
        let plain = Lyrics(text: "Fallback lyrics", source: "Lyrics by LyricFind")
        let provider = MockLyricsProvider(name: "UnavailableProvider", result: .unavailable)
        let service = SyncedLyricsService(providers: [provider])
        let videoId = "video-fallback-plain"

        service.fallbackToPlainLyrics(plain, videoId: videoId)

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: videoId))

        #expect(service.currentLyrics == .plain(plain))
        #expect(service.activeProvider == "Lyrics by LyricFind")
        #expect(await provider.callCount() == 0)
    }

    @Test("fetchLyrics forceRefresh retries after cached unavailable result")
    func fetchLyricsForceRefreshRetriesAfterCachedUnavailableResult() async {
        let provider = MockLyricsProvider(name: "UnavailableProvider", result: .unavailable)
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-unavailable-refresh")

        await service.fetchLyrics(for: info)
        #expect(await provider.callCount() == 1)

        await service.fetchLyrics(for: info, forceRefresh: true)

        #expect(service.currentLyrics == .unavailable)
        #expect(service.activeProvider == nil)
        #expect(await provider.callCount() == 2)
    }

    @Test("stale in-flight fetches do not overwrite a newer result")
    func staleFetchesDoNotOverwriteNewerResults() async {
        let staleGate = SearchGate()
        let staleLyrics = Self.makeSyncedLyrics(source: "Stale Source", lineText: "Stale line")
        let freshLyrics = Self.makeSyncedLyrics(source: "Fresh Source", lineText: "Fresh line")
        let provider = MockLyricsProvider(name: "RacingProvider") { info in
            if info.videoId == "video-stale" {
                await staleGate.markStarted()
                await staleGate.waitUntilReleased()
                return .synced(staleLyrics)
            }

            return .synced(freshLyrics)
        }
        let service = SyncedLyricsService(providers: [provider])

        let staleTask = Task { @MainActor in
            await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-stale"))
        }

        await staleGate.waitUntilStarted()
        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-fresh"))

        #expect(service.currentLyrics == .synced(freshLyrics))
        #expect(service.activeProvider == "RacingProvider")

        await staleGate.release()
        await staleTask.value

        #expect(service.currentLyrics == .synced(freshLyrics))
        #expect(service.activeProvider == "RacingProvider")
        #expect(await provider.callCount() == 2)
    }

    @Test("fallbackToPlainLyrics does not overwrite synced lyrics")
    func fallbackToPlainLyricsDoesNotOverwriteSyncedLyrics() async {
        let synced = Self.makeSyncedLyrics(source: "Primary Synced Source", lineText: "Primary line")
        let service = SyncedLyricsService(providers: [
            MockLyricsProvider(name: "SyncedProvider", result: .synced(synced)),
        ])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-keep-synced"))
        service.fallbackToPlainLyrics(
            Lyrics(text: "Fallback lyrics", source: "Lyrics by YouTube Music"),
            videoId: "video-keep-synced"
        )

        #expect(service.currentLyrics == .synced(synced))
        #expect(service.activeProvider == "SyncedProvider")
    }

    @Test("all providers are searched concurrently")
    func allProvidersAreSearchedConcurrently() async {
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "Line-only result")
        let paxsenixLyrics = Self.makeWordSyncedLyrics(source: "Paxsenix", lineText: "Word-synced result")
        let lrclib = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let paxsenix = MockLyricsProvider(name: "Paxsenix", result: .synced(paxsenixLyrics))
        let service = SyncedLyricsService(providers: [lrclib, paxsenix])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-concurrent"))

        // Both providers are invoked, and the word-synced result wins.
        #expect(await lrclib.callCount() == 1)
        #expect(await paxsenix.callCount() == 1)
        #expect(service.currentLyrics == .synced(paxsenixLyrics))
        #expect(service.activeProvider == "Paxsenix")
    }

    @Test("combined mode falls back to LRCLIB when Paxsenix has no result")
    func paxsenixUnavailableFallsBackToLRCLIB() async {
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "Line-only result")
        let paxsenix = MockLyricsProvider(name: "Paxsenix", result: .unavailable)
        let lrclib = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let service = SyncedLyricsService(providers: [paxsenix, lrclib])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-fallback-lrclib"))

        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.activeProvider == "LRCLIB")
        #expect(await paxsenix.callCount() == 1)
        #expect(await lrclib.callCount() == 1)
    }

    @Test("a word-synced result replaces an earlier line-synced result, shows the shimmer, and is cached")
    func wordSyncedResultReplacesEarlierLineResult() async throws {
        let dir = try FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncedLyricsReplacementTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LyricsCacheStore(directory: dir, legacyFileURL: dir.appendingPathComponent("legacy.json"))
        let gate = SearchGate()
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "Line-only result")
        let paxsenixLyrics = Self.makeWordSyncedLyrics(source: "Paxsenix", lineText: "Word-synced result")
        let lrclib = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let paxsenix = MockLyricsProvider(name: "Paxsenix", result: .synced(paxsenixLyrics), gate: gate)
        let service = SyncedLyricsService(providers: [lrclib, paxsenix], cacheStore: store)
        let info = Self.makeSearchInfo(videoId: "video-replacement")

        let task = Task { @MainActor in
            await service.fetchLyrics(for: info)
        }

        // LRCLIB resolves first while Paxsenix is still pending: its line
        // result is displayed immediately and the shimmer appears.
        await gate.waitUntilStarted()
        while !service.currentLyrics.isAvailable { await Task.yield() }

        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.activeProvider == "LRCLIB")
        #expect(service.isLoading == false)
        #expect(service.searchingForBetterLyrics)

        // Paxsenix's word-synced result replaces the line-synced one.
        await gate.release()
        await task.value

        #expect(service.currentLyrics == .synced(paxsenixLyrics))
        #expect(service.activeProvider == "Paxsenix")
        #expect(service.searchingForBetterLyrics == false)
        #expect(await lrclib.callCount() == 1)
        #expect(await paxsenix.callCount() == 1)

        // The better result is what future plays read from the cache.
        #expect(store.load(for: "video-replacement") == .synced(paxsenixLyrics))
    }

    @Test("word-synced Paxsenix beats both line-synced KuGo and LRCLIB results")
    func wordSyncedBeatsTwoLineProviders() async {
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "LRCLIB line")
        let kugouLyrics = Self.makeSyncedLyrics(source: "KuGo", lineText: "KuGo line")
        let paxsenixLyrics = Self.makeWordSyncedLyrics(source: "Paxsenix", lineText: "Word line")
        let lrclib = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let kugou = MockLyricsProvider(name: "KuGo", result: .synced(kugouLyrics))
        let paxsenix = MockLyricsProvider(name: "Paxsenix", result: .synced(paxsenixLyrics))
        let service = SyncedLyricsService(providers: [lrclib, kugou, paxsenix])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-three-provider"))

        // All three are searched concurrently; the word-synced result wins.
        #expect(await lrclib.callCount() == 1)
        #expect(await kugou.callCount() == 1)
        #expect(await paxsenix.callCount() == 1)
        #expect(service.currentLyrics == .synced(paxsenixLyrics))
        #expect(service.activeProvider == "Paxsenix")
        #expect(service.searchingForBetterLyrics == false)
    }

    @Test("a cached result is dropped when the words a search runs with change")
    func cachedResultIsDroppedWhenWordsChange() async throws {
        let dir = try FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncedLyricsWordsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LyricsCacheStore(directory: dir, legacyFileURL: dir.appendingPathComponent("legacy.json"))
        let lyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "A line")
        let provider = MockLyricsProvider(name: "LRCLIB", result: .synced(lyrics))

        // One play searched with the card's words and cached what it found under the video.
        let first = SyncedLyricsService(providers: [provider], cacheStore: store)
        await first.fetchLyrics(for: LyricsSearchInfo(
            title: "Card Title", artist: "An Artist", album: nil, duration: 180, videoId: "video-words"
        ))
        #expect(await provider.callCount() == 1)
        #expect(store.load(for: "video-words") != nil)

        // A later play has the page's words for the same video. Serving that entry would put another
        // song's lyrics under the right id.
        let second = SyncedLyricsService(providers: [provider], cacheStore: store)
        await second.fetchLyrics(for: LyricsSearchInfo(
            title: "Page Title", artist: "An Artist", album: nil, duration: 180, videoId: "video-words"
        ))

        #expect(await provider.callCount() == 2, "the words changed, so the search runs again")
        #expect(second.currentLyrics == .synced(lyrics))
    }

    @Test("a cancelled search does not cache its miss")
    func cancelledSearchCachesNothing() async throws {
        let dir = try FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncedLyricsCancelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LyricsCacheStore(directory: dir, legacyFileURL: dir.appendingPathComponent("legacy.json"))
        // A provider that is still thinking when the caller is cancelled, and answers "nothing" because
        // its own work was cancelled — which is not an answer about the song.
        let provider = MockLyricsProvider(name: "Slow", capability: .plain) { _ in
            try? await Task.sleep(for: .seconds(5))
            return .unavailable
        }
        let service = SyncedLyricsService(providers: [provider], cacheStore: store)
        let info = LyricsSearchInfo(
            title: "Test Song", artist: "Test Artist", album: nil, duration: 180, videoId: "video-cancelled"
        )

        let search = Task { @MainActor in await service.fetchLyrics(for: info) }
        while await provider.callCount() == 0 { await Task.yield() }
        search.cancel()
        await search.value

        #expect(store.load(for: "video-cancelled") == nil, "a cancelled search is not a miss to remember")
    }

    @Test("a pending line-only provider does not keep the still-searching caption up")
    func lineOnlyPendingProviderHidesShimmer() async {
        let gate = SearchGate()
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "LRCLIB line")
        let kugouLyrics = Self.makeSyncedLyrics(source: "KuGo", lineText: "KuGo line")
        let lrclib = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let kugou = MockLyricsProvider(name: "KuGo", result: .synced(kugouLyrics), gate: gate)
        let service = SyncedLyricsService(providers: [lrclib, kugou])

        let task = Task { @MainActor in
            await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-line-only-pending"))
        }

        // LRCLIB's line result is on screen while KuGo is still pending. KuGo
        // can only return line-synced lyrics, so it cannot upgrade the sheet.
        await gate.waitUntilStarted()
        while !service.currentLyrics.isAvailable { await Task.yield() }

        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.searchingForBetterLyrics == false)

        await gate.release()
        await task.value

        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.searchingForBetterLyrics == false)
    }

    @Test("the still-searching caption drops when the last word-capable provider answers with nothing")
    func shimmerDropsWhenWordCapableProviderMisses() async {
        let betterGate = SearchGate()
        let kugoGate = SearchGate()
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "LRCLIB line")
        let kugouLyrics = Self.makeSyncedLyrics(source: "KuGo", lineText: "KuGo line")
        let lrclib = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        // BetterLyrics can produce word-synced lyrics, but this search comes back empty.
        let betterLyrics = MockLyricsProvider(name: "BetterLyrics", capability: .word) { _ in
            await betterGate.markStarted()
            await betterGate.waitUntilReleased()
            return .unavailable
        }
        let kugou = MockLyricsProvider(name: "KuGo", result: .synced(kugouLyrics), gate: kugoGate)
        let service = SyncedLyricsService(providers: [lrclib, betterLyrics, kugou])

        let task = Task { @MainActor in
            await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-word-miss"))
        }

        // The line result is shown while a word-capable provider is still running.
        await betterGate.waitUntilStarted()
        await kugoGate.waitUntilStarted()
        while !service.currentLyrics.isAvailable { await Task.yield() }

        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.searchingForBetterLyrics)

        // BetterLyrics answers with nothing. Only line-only KuGo is left, so the
        // caption drops even though the search is not finished yet.
        await betterGate.release()
        for _ in 0 ..< 200 {
            if !service.searchingForBetterLyrics { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.searchingForBetterLyrics == false)

        await kugoGate.release()
        await task.value

        #expect(service.searchingForBetterLyrics == false)
    }

    @Test("a single provider never shows the still-searching shimmer")
    func singleProviderHasNoShimmer() async {
        let synced = Self.makeSyncedLyrics(source: "Only Source", lineText: "Only line")
        let service = SyncedLyricsService(providers: [
            MockLyricsProvider(name: "OnlyProvider", result: .synced(synced)),
        ])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-single"))

        #expect(service.currentLyrics == .synced(synced))
        #expect(service.searchingForBetterLyrics == false)
    }

    @Test("opening another view for the same track does not re-search an LRCLIB result")
    func loadedLRCLIBResultIsNotResearched() async {
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "Line-only result")
        let paxsenixLyrics = Self.makeWordSyncedLyrics(source: "Paxsenix", lineText: "Word-synced result")
        let paxsenixState = LyricResultBox(.unavailable)
        let paxsenix = MockLyricsProvider(name: "Paxsenix") { _ in
            await paxsenixState.get()
        }
        let lrclib = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let service = SyncedLyricsService(providers: [paxsenix, lrclib])
        let info = Self.makeSearchInfo(videoId: "video-panel-reopen")

        // Sidebar loads lyrics: Paxsenix has nothing, LRCLIB supplies them.
        await service.fetchLyrics(for: info)
        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.activeProvider == "LRCLIB")

        // Paxsenix would now succeed, but opening the fullscreen view must
        // not trigger a search — the already-loaded result is served as-is.
        await paxsenixState.set(.synced(paxsenixLyrics))
        await service.fetchLyrics(for: info)

        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(service.activeProvider == "LRCLIB")
        #expect(await paxsenix.callCount() == 1)
        #expect(await lrclib.callCount() == 1)

        // The explicit refresh path still upgrades to Paxsenix word-sync.
        await service.fetchLyrics(for: info, forceRefresh: true)

        #expect(service.currentLyrics == .synced(paxsenixLyrics))
        #expect(service.activeProvider == "Paxsenix")
        #expect(await paxsenix.callCount() == 2)
    }

    @Test("combined mode serves a cached LRCLIB result from disk without re-searching")
    func combinedModeServesCachedLRCLIBResultFromDisk() async throws {
        let dir = try FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncedLyricsCombinedCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LyricsCacheStore(directory: dir, legacyFileURL: dir.appendingPathComponent("legacy.json"))
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "Line-only result")

        // First service: Paxsenix empty, LRCLIB supplies lyrics. Persisted to disk.
        let firstPaxsenix = MockLyricsProvider(name: "Paxsenix", result: .unavailable)
        let firstLRCLIB = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let first = SyncedLyricsService(providers: [firstPaxsenix, firstLRCLIB], cacheStore: store)
        await first.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-disk-cache"))
        #expect(first.currentLyrics == .synced(lrclibLyrics))
        #expect(store.load(for: "video-disk-cache") != nil)

        // A fresh service backed by the same disk cache must serve the LRCLIB
        // record without calling any provider, even in combined mode.
        let secondPaxsenix = MockLyricsProvider(name: "Paxsenix", result: .synced(lrclibLyrics))
        let secondLRCLIB = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let second = SyncedLyricsService(providers: [secondPaxsenix, secondLRCLIB], cacheStore: store)
        await second.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-disk-cache"))

        #expect(second.currentLyrics == .synced(lrclibLyrics))
        #expect(second.activeProvider == "LRCLIB")
        #expect(await secondPaxsenix.callCount() == 0)
        #expect(await secondLRCLIB.callCount() == 0)
    }

    @Test("LRCLIB-only mode serves a cached LRCLIB result without refetching")
    func lrclibOnlyModeServesCachedResult() async {
        let lrclibLyrics = Self.makeSyncedLyrics(source: "LRCLIB", lineText: "Line-only result")
        let provider = MockLyricsProvider(name: "LRCLIB", result: .synced(lrclibLyrics))
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-lrclib-only")

        await service.fetchLyrics(for: info)
        #expect(service.currentLyrics == .synced(lrclibLyrics))

        await service.fetchLyrics(for: info)
        #expect(service.currentLyrics == .synced(lrclibLyrics))
        #expect(await provider.callCount() == 1)
    }

    @Test("forceRefresh refetches even when an available result is cached")
    func forceRefreshRefetchesCachedAvailableResult() async {
        let first = Self.makeSyncedLyrics(source: "First Source", lineText: "First line")
        let second = Self.makeSyncedLyrics(source: "Second Source", lineText: "Second line")
        let state = LyricResultBox(.synced(first))
        let provider = MockLyricsProvider(name: "StatefulProvider") { _ in
            await state.get()
        }
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-force-refresh")

        await service.fetchLyrics(for: info)
        #expect(service.currentLyrics == .synced(first))
        #expect(await provider.callCount() == 1)

        await state.set(.synced(second))
        await service.fetchLyrics(for: info, forceRefresh: true)

        #expect(service.currentLyrics == .synced(second))
        #expect(await provider.callCount() == 2)
    }

    @Test("forceRefresh resets the displayed result like a fresh load")
    func forceRefreshResetsDisplayedResultLikeFreshLoad() async {
        let first = Self.makeSyncedLyrics(source: "First Source", lineText: "First line")
        let second = Self.makeSyncedLyrics(source: "Second Source", lineText: "Second line")
        let gate = SearchGate()
        let gateSwitch = GateSwitch()
        let state = LyricResultBox(.synced(first))
        let provider = MockLyricsProvider(name: "StatefulProvider") { _ in
            await gate.markStarted()
            if await gateSwitch.isEnabled() {
                await gate.waitUntilReleased()
            }
            return await state.get()
        }
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-refresh-reset")

        // The first fetch is not gated; only the refresh below is held so the
        // mid-flight state can be asserted deterministically.
        await service.fetchLyrics(for: info)
        #expect(service.currentLyrics == .synced(first))

        // Refreshing behaves exactly like opening the panel on a new song:
        // the old result is cleared while the concurrent search is in flight,
        // so the first-arrival + shimmer + swap-in flow can play out again.
        await gateSwitch.enable()
        await state.set(.synced(second))
        let task = Task { @MainActor in
            await service.fetchLyrics(for: info, forceRefresh: true)
        }
        await gate.waitUntilStarted()

        #expect(service.isLoading)
        #expect(service.currentLyrics == .unavailable)
        #expect(service.currentLyricsVideoId == nil)

        await gate.release()
        await task.value

        #expect(service.currentLyrics == .synced(second))
        #expect(await provider.callCount() == 2)
    }

    @Test("clearCache(keepCurrent: false) resets state and forces a refetch")
    func clearCacheResetsState() async {
        let synced = Self.makeSyncedLyrics(source: "Clear Source", lineText: "Clear line")
        let provider = MockLyricsProvider(name: "ClearProvider", result: .synced(synced))
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-clear")

        await service.fetchLyrics(for: info)
        #expect(service.currentLyrics == .synced(synced))

        service.clearCache(keepCurrent: false)

        #expect(service.currentLyrics == .unavailable)
        #expect(service.currentLyricsVideoId == nil)
        #expect(service.activeProvider == nil)
        #expect(service.isLoading == false)

        await service.fetchLyrics(for: info)
        #expect(service.currentLyrics == .synced(synced))
        #expect(await provider.callCount() == 2)
    }

    @Test("Refined metadata re-runs a search instead of keeping lyrics found with the old words")
    func refinedMetadataReplacesTheSearch() async {
        let correct = Self.makeSyncedLyrics(source: "Correct Source", lineText: "Correct line")
        let provider = MockLyricsProvider(name: "RefiningProvider", capability: .line) { info in
            // Only the search that used the right words finds the right song.
            info.title == "Real Title" ? .synced(correct) : .unavailable
        }
        let service = SyncedLyricsService(providers: [provider])

        // A search that ran before the title was corrected finds nothing, and the miss is cached for
        // the track — the failure mode behind wrong (or missing) lyrics after a start from a card.
        await service.fetchLyrics(for: LyricsSearchInfo(
            title: "Song, Artist",
            artist: "Song, Artist",
            album: nil,
            duration: 180,
            videoId: "video-refined"
        ))
        #expect(service.currentLyrics == .unavailable)

        // The page reports how the track is really spelled; the same video id is searched again.
        await service.fetchLyrics(for: LyricsSearchInfo(
            title: "Real Title",
            artist: "Real Artist",
            album: nil,
            duration: 180,
            videoId: "video-refined"
        ))

        #expect(service.currentLyrics == .synced(correct))
        #expect(await provider.callCount() == 2)
    }

    @Test("An unchanged title is served from the cache without searching again")
    func unchangedTextDoesNotResearch() async {
        let synced = Self.makeSyncedLyrics(source: "Same Source", lineText: "Same line")
        let provider = MockLyricsProvider(name: "SameTextProvider", result: .synced(synced))
        let service = SyncedLyricsService(providers: [provider])

        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-same"))
        await service.fetchLyrics(for: Self.makeSearchInfo(videoId: "video-same"))

        #expect(service.currentLyrics == .synced(synced))
        #expect(await provider.callCount() == 1)
    }

    @Test("reloading providers re-searches the track on screen instead of leaving it loading")
    func providerReloadRefreshesCurrentTrack() async {
        let settings = SettingsManager.shared
        let previousSynced = settings.syncedLyricsEnabled
        settings.syncedLyricsEnabled = true
        defer { settings.syncedLyricsEnabled = previousSynced }

        let synced = Self.makeSyncedLyrics(source: "Reloaded Source", lineText: "Reloaded line")
        let provider = MockLyricsProvider(name: "ReloadedProvider", result: .synced(synced))
        let service = SyncedLyricsService(providers: [provider])
        let info = Self.makeSearchInfo(videoId: "video-provider-reload")

        await service.fetchLyrics(for: info)
        #expect(await provider.callCount() == 1)

        service.reloadProviderFromSettings()
        await service.providerReloadTask?.value

        // The old set's result is dropped, and the search the reload restarted is what puts a sheet back:
        // without it the surface stayed on its loading state until the song changed.
        #expect(await provider.callCount() == 2)
        #expect(service.currentLyrics == .synced(synced))
        #expect(service.currentLyricsVideoId == info.videoId)
        #expect(service.isLoading == false)
    }

    @Test("reloading providers before any search leaves nothing loading")
    func providerReloadWithoutSearchStaysQuiet() async {
        let provider = MockLyricsProvider(name: "UnusedProvider", result: .unavailable)
        let service = SyncedLyricsService(providers: [provider])

        service.reloadProviderFromSettings()
        await service.providerReloadTask?.value

        #expect(service.providerReloadTask == nil)
        #expect(service.isLoading == false)
        #expect(service.currentLyrics == .unavailable)
        #expect(await provider.callCount() == 0)
    }

    private static func makeSearchInfo(videoId: String) -> LyricsSearchInfo {
        LyricsSearchInfo(
            title: "Test Song",
            artist: "Test Artist",
            album: "Test Album",
            duration: 180,
            videoId: videoId
        )
    }

    private static func makeSyncedLyrics(source: String, lineText: String) -> SyncedLyrics {
        SyncedLyrics(
            lines: [
                SyncedLyricLine(timeInMs: 0, duration: 5000, text: lineText, words: nil),
            ],
            source: source
        )
    }

    private static func makeWordSyncedLyrics(source: String, lineText: String) -> SyncedLyrics {
        SyncedLyrics(
            lines: [
                SyncedLyricLine(
                    timeInMs: 0,
                    duration: 5000,
                    text: lineText,
                    words: [TimedWord(timeInMs: 0, word: "Word")]
                ),
            ],
            source: source
        )
    }
}

// MARK: - MockLyricsProvider

private final class MockLyricsProvider: LyricsProvider, @unchecked Sendable {
    let name: String
    let capability: LyricsCapability

    private let searchHandler: (LyricsSearchInfo) async -> LyricResult
    private let counter = SearchCounter()

    init(name: String, result: LyricResult, capability: LyricsCapability? = nil, gate: SearchGate? = nil) {
        self.name = name
        self.capability = capability ?? result.capability
        self.searchHandler = { _ in
            if let gate {
                await gate.markStarted()
                await gate.waitUntilReleased()
            }

            return result
        }
    }

    init(name: String, capability: LyricsCapability = .word, searchHandler: @escaping (LyricsSearchInfo) async -> LyricResult) {
        self.name = name
        self.capability = capability
        self.searchHandler = searchHandler
    }

    func search(info: LyricsSearchInfo) async -> LyricResult {
        await self.counter.increment()
        return await self.searchHandler(info)
    }

    func callCount() async -> Int {
        await self.counter.value()
    }
}

// MARK: - MockVariantLyricsProvider

/// A provider that returns one result and advertises a list of alternatives.
private final class MockVariantLyricsProvider: LyricsProvider, LyricsVariantProvider, @unchecked Sendable {
    let name: String
    let capability: LyricsCapability

    private let result: LyricResult
    private let variantList: [LyricsVariant]

    init(name: String, result: LyricResult, variants: [LyricsVariant]) {
        self.name = name
        self.capability = result.capability
        self.result = result
        self.variantList = variants
    }

    func search(info: LyricsSearchInfo) async -> LyricResult {
        self.result
    }

    func variants(for info: LyricsSearchInfo) async -> [LyricsVariant] {
        self.variantList
    }
}

// MARK: - GatedVariantLyricsProvider

/// A variant provider whose variant list can be held open, so a test can change
/// tracks while the previous track's list is still in flight.
private final class GatedVariantLyricsProvider: LyricsProvider, LyricsVariantProvider, @unchecked Sendable {
    let name = "Unison"
    let capability: LyricsCapability = .word

    private let result: LyricResult
    private let listForVideo: @Sendable (String) -> [LyricsVariant]
    private let gate = SearchGate()

    init(result: LyricResult, listForVideo: @escaping @Sendable (String) -> [LyricsVariant]) {
        self.result = result
        self.listForVideo = listForVideo
    }

    func search(info: LyricsSearchInfo) async -> LyricResult {
        self.result
    }

    func variants(for info: LyricsSearchInfo) async -> [LyricsVariant] {
        await self.gate.markStarted()
        await self.gate.waitUntilReleased()
        return self.listForVideo(info.videoId)
    }

    func waitUntilStarted() async {
        await self.gate.waitUntilStarted()
    }

    func release() async {
        await self.gate.release()
    }
}

// MARK: - SearchCounter

private actor SearchCounter {
    private var count = 0

    func increment() {
        self.count += 1
    }

    func value() -> Int {
        self.count
    }
}

// MARK: - SearchGate

private actor SearchGate {
    private var didStart = false
    private var isReleased = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        guard !self.didStart else { return }

        self.didStart = true
        let waiters = self.startWaiters
        self.startWaiters.removeAll()

        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitUntilStarted() async {
        if self.didStart {
            return
        }

        await withCheckedContinuation { continuation in
            self.startWaiters.append(continuation)
        }
    }

    func waitUntilReleased() async {
        if self.isReleased {
            return
        }

        await withCheckedContinuation { continuation in
            self.releaseWaiters.append(continuation)
        }
    }

    func release() {
        guard !self.isReleased else { return }

        self.isReleased = true
        let waiters = self.releaseWaiters
        self.releaseWaiters.removeAll()

        for waiter in waiters {
            waiter.resume()
        }
    }
}

// MARK: - GateSwitch

/// Lets a provider mock gate only some of its invocations. The gate's
/// `markStarted` is always called so tests can wait for the search to begin;
/// `waitUntilReleased` only blocks while the switch is enabled.
private actor GateSwitch {
    private var enabled = false

    func enable() {
        self.enabled = true
    }

    func isEnabled() -> Bool {
        self.enabled
    }
}

// MARK: - LyricResultBox

/// Mutable `LyricResult` storage shared with a provider mock so a test can
/// change what a provider returns between fetches.
private actor LyricResultBox {
    private var stored: LyricResult

    init(_ result: LyricResult) {
        self.stored = result
    }

    func set(_ result: LyricResult) {
        self.stored = result
    }

    func get() -> LyricResult {
        self.stored
    }
}
