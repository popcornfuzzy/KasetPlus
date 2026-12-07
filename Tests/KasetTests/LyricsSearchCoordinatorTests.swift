import Foundation
import Testing
@testable import Kaset

/// The lyric-search state machine the three lyric surfaces share.
///
/// These pin the two paths that used to be three copies of themselves and that no surface test can
/// reach: a search that is still waiting for the WebView's metadata when the reader moves on, and the
/// retry a refined title earns when the first search found nothing.
@Suite(.serialized)
@MainActor
struct LyricsSearchCoordinatorTests {
    /// A provider that answers from a script and records what it was asked.
    private final class ScriptedProvider: LyricsProvider, @unchecked Sendable {
        let name = "Scripted"
        let capability: LyricsCapability = .line

        private let log: SearchLog
        private let script: [LyricResult]

        init(script: [LyricResult], log: SearchLog) {
            self.script = script
            self.log = log
        }

        func search(info: LyricsSearchInfo) async -> LyricResult {
            let index = await self.log.record(title: info.title)
            guard index < self.script.count else { return .unavailable }
            return self.script[index]
        }
    }

    private actor SearchLog {
        private(set) var titles: [String] = []

        func record(title: String) -> Int {
            self.titles.append(title)
            return self.titles.count - 1
        }
    }

    private static func synced(_ text: String) -> LyricResult {
        .synced(SyncedLyrics(
            lines: [SyncedLyricLine(timeInMs: 0, duration: 5000, text: text, words: nil)],
            source: "Scripted"
        ))
    }

    private func makeService(_ script: [LyricResult]) -> (SyncedLyricsService, SearchLog) {
        let log = SearchLog()
        let provider = ScriptedProvider(script: script, log: log)
        return (SyncedLyricsService(providers: [provider], cacheStore: nil), log)
    }

    @Test("A search still waiting for metadata is dropped when the track is replaced")
    func replacingTheTrackCancelsTheWaitingSearch() async {
        // A test process starts with synced lyrics off, so every search would be skipped.
        let settings = SettingsManager.shared
        let previousSyncedLyrics = settings.syncedLyricsEnabled
        settings.syncedLyricsEnabled = true
        defer { settings.syncedLyricsEnabled = previousSyncedLyrics }
        let (service, log) = self.makeService([Self.synced("B's lyrics")])
        let player = PlayerService()

        // The first track is still a placeholder: no observed metadata, so its search waits rather
        // than searching with a title the providers would match to nothing.
        let first = TestFixtures.makeSong(id: "track-a", title: "Loading...", artistName: "Artist A")
        player.currentTrack = first
        let firstTask = service.search.searchTask(for: first.videoId, player: player)
        #expect(firstTask != nil)
        await Task.yield()
        #expect(await log.titles.isEmpty, "a waiting search must not have asked a provider yet")

        // The reader moves on before that metadata ever arrives. The surface cancels its own task, as
        // the track-change handler does, and the next track's search is the one that runs.
        firstTask?.cancel()
        let second = TestFixtures.makeSong(id: "track-b", title: "Song B", artistName: "Artist B")
        player.currentTrack = second
        player.observedWebMetadata = PlayerService.ObservedWebMetadata(
            videoId: second.videoId,
            title: "Song B",
            artist: "Artist B"
        )

        let secondTask = service.search.searchTask(for: second.videoId, player: player)
        #expect(secondTask != nil)
        await secondTask?.value

        #expect(service.currentLyricsVideoId == second.videoId)
        #expect(await log.titles == ["Song B"], "only the track that stayed on screen is searched")
    }

    @Test("Refined metadata re-runs a search that found nothing")
    func improvedMetadataRetriesTheSearch() async {
        // A test process starts with synced lyrics off, so every search would be skipped.
        let settings = SettingsManager.shared
        let previousSyncedLyrics = settings.syncedLyricsEnabled
        settings.syncedLyricsEnabled = true
        defer { settings.syncedLyricsEnabled = previousSyncedLyrics }
        let (service, log) = self.makeService([.unavailable, Self.synced("Found later")])
        let player = PlayerService()

        let song = TestFixtures.makeSong(id: "track-a", title: "Song A", artistName: "Artist A")
        player.currentTrack = song
        player.observedWebMetadata = PlayerService.ObservedWebMetadata(
            videoId: song.videoId,
            title: "Song A",
            artist: "Artist A"
        )

        await service.search.searchTask(for: song.videoId, player: player)?.value
        #expect(service.currentLyrics.isAvailable == false)
        #expect(await log.titles == ["Song A"])

        // The WebView reports the byline it reads from the page: the words the search ran with have
        // changed, which is what makes this a new search rather than a repeated one.
        player.observedWebMetadata = PlayerService.ObservedWebMetadata(
            videoId: song.videoId,
            title: "Song A (Remastered)",
            artist: "Artist A"
        )

        let retry = service.search.retryTaskIfMetadataImproved(player: player)
        #expect(retry != nil, "an improved signature with nothing on screen earns a retry")
        await retry?.value

        #expect(await log.titles == ["Song A", "Song A (Remastered)"])
        #expect(service.currentLyrics.isAvailable)
    }

    @Test("A result already on screen is not re-searched when the metadata settles")
    func displayedLyricsAreNotResearched() async {
        // A test process starts with synced lyrics off, so every search would be skipped.
        let settings = SettingsManager.shared
        let previousSyncedLyrics = settings.syncedLyricsEnabled
        settings.syncedLyricsEnabled = true
        defer { settings.syncedLyricsEnabled = previousSyncedLyrics }
        let (service, log) = self.makeService([Self.synced("On screen")])
        let player = PlayerService()

        let song = TestFixtures.makeSong(id: "track-a", title: "Song A", artistName: "Artist A")
        player.currentTrack = song
        player.observedWebMetadata = PlayerService.ObservedWebMetadata(
            videoId: song.videoId,
            title: "Song A",
            artist: "Artist A"
        )
        await service.search.searchTask(for: song.videoId, player: player)?.value
        #expect(service.currentLyrics.isAvailable)

        player.observedWebMetadata = PlayerService.ObservedWebMetadata(
            videoId: song.videoId,
            title: "Song A (Remastered)",
            artist: "Artist A"
        )

        #expect(service.search.retryTaskIfMetadataImproved(player: player) == nil)
        #expect(await log.titles == ["Song A"])
    }

    @Test("A second surface does not search an entry the first already answered")
    func aSecondSurfaceDoesNotResearch() async {
        // A test process starts with synced lyrics off, so every search would be skipped.
        let settings = SettingsManager.shared
        let previousSyncedLyrics = settings.syncedLyricsEnabled
        settings.syncedLyricsEnabled = true
        defer { settings.syncedLyricsEnabled = previousSyncedLyrics }
        let (service, log) = self.makeService([Self.synced("On screen")])
        let player = PlayerService()

        let song = TestFixtures.makeSong(id: "track-a", title: "Song A", artistName: "Artist A")
        player.currentTrack = song
        player.observedWebMetadata = PlayerService.ObservedWebMetadata(
            videoId: song.videoId,
            title: "Song A",
            artist: "Artist A"
        )
        await service.search.searchTask(for: song.videoId, player: player)?.value

        // Opening fullscreen over a loaded column asks the same question of the same state.
        #expect(service.search.searchTask(for: song.videoId, player: player) == nil)
        #expect(await log.titles == ["Song A"])
    }
}
