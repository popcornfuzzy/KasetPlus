import Testing
@testable import Kaset

@Suite(.tags(.service))
struct LyricsArtistNormalizerTests {
    @Test("normalizes localized conjunctions")
    func normalizesLocalizedConjunctions() {
        let normalizedGerman = LyricsArtistNormalizer.normalizeForSearch("Artist A und Artist B")
        let normalizedFrench = LyricsArtistNormalizer.normalizeForSearch("Artist A et Artist B")
        let normalizedSpanish = LyricsArtistNormalizer.normalizeForSearch("Artist A y Artist B")
        let normalizedAmpersand = LyricsArtistNormalizer.normalizeForSearch("Artist A & Artist B")

        #expect(normalizedGerman == "artist a and artist b")
        #expect(normalizedFrench == "artist a and artist b")
        #expect(normalizedSpanish == "artist a and artist b")
        #expect(normalizedAmpersand == "artist a and artist b")
    }

    @Test("removes year in parentheses from artist")
    func removesYearSuffix() {
        let normalized = LyricsArtistNormalizer.normalizeForSearch("The Beatles (1967)")
        #expect(normalized == "the beatles")
    }

    @Test("extracts normalized artist components")
    func extractsArtistComponents() {
        let components = LyricsArtistNormalizer.artistComponents("Artist A und Artist B, Artist C")
        #expect(components == ["artist a", "artist b", "artist c"])
    }

    @Test("removes official video labels from title")
    func removesOfficialVideoLabelsFromTitle() {
        #expect(LyricsArtistNormalizer.normalizeTitleForSearch("Song Name (Official Video)") == "song name")
        #expect(LyricsArtistNormalizer.normalizeTitleForSearch("Song Name (Video)") == "song name")
        #expect(LyricsArtistNormalizer.normalizeTitleForSearch("Song Name (Official Lyric Video)") == "song name")
        #expect(LyricsArtistNormalizer.normalizeTitleForSearch("Song Name (Official Visualizer)") == "song name")
        #expect(LyricsArtistNormalizer.normalizeTitleForSearch("Song Name [OFFICIAL VIDEO]") == "song name")
        #expect(LyricsArtistNormalizer.normalizeTitleForSearch("Song Name [Official Video]") == "song name")
    }

    @Test("strips credit and release decorations from a title's identity")
    func stripsTitleDecorationsForMatching() {
        #expect(LyricsArtistNormalizer.normalizeTitleForMatching("Song (feat. Artist B)") == "song")
        #expect(LyricsArtistNormalizer.normalizeTitleForMatching("Song [ft. Artist B]") == "song")
        #expect(LyricsArtistNormalizer.normalizeTitleForMatching("Song - Remastered 2011") == "song")
        #expect(LyricsArtistNormalizer.normalizeTitleForMatching("Song – Radio Edit") == "song")
        #expect(LyricsArtistNormalizer.normalizeTitleForMatching("Song (Live at the Roundhouse)") == "song")
        #expect(LyricsArtistNormalizer.normalizeTitleForMatching("HoMe boy (feat. LeeHi)") == "home boy")
    }

    @Test("keeps a subtitle that names a different song")
    func keepsMeaningfulSubtitlesForMatching() {
        #expect(LyricsArtistNormalizer.normalizeTitleForMatching("Song (Pt. 2)") == "song (pt. 2)")
        #expect(LyricsArtistNormalizer.normalizeTitleForMatching("Home") == "home")
    }
}

@Suite(.tags(.service))
struct LRCLibProviderSelectionTests {
    @Test("prefers better artist match over slightly closer duration")
    func prefersArtistMatchBeforeDurationTieBreaker() {
        let info = LyricsSearchInfo(
            title: "Song",
            artist: "Artist A und Artist B",
            album: nil,
            duration: 180,
            videoId: "video-id"
        )

        let closerDurationWrongArtist = LRCLibModel(
            id: 1,
            trackName: "Song",
            artistName: "Different Artist",
            albumName: nil,
            duration: 180,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: nil
        )

        let slightlyOffDurationCorrectArtist = LRCLibModel(
            id: 2,
            trackName: "Song",
            artistName: "Artist A and Artist B",
            albumName: nil,
            duration: 185,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: "[00:00.00]Line"
        )

        let selected = LRCLibProvider.selectBestMatch(
            from: [closerDurationWrongArtist, slightlyOffDurationCorrectArtist],
            info: info
        )

        #expect(selected?.id == 2)
    }

    @Test("keeps duration behavior when artist data is empty")
    func fallsBackToDurationWhenArtistUnavailable() {
        let info = LyricsSearchInfo(
            title: "Song",
            artist: "",
            album: nil,
            duration: 180,
            videoId: "video-id"
        )

        let farDuration = LRCLibModel(
            id: 1,
            trackName: "Song",
            artistName: nil,
            albumName: nil,
            duration: 210,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: nil
        )

        let closeDuration = LRCLibModel(
            id: 2,
            trackName: "Song",
            artistName: nil,
            albumName: nil,
            duration: 181,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: nil
        )

        let selected = LRCLibProvider.selectBestMatch(from: [farDuration, closeDuration], info: info)

        #expect(selected?.id == 2)
    }

    @Test("prefers normalized title match when one candidate uses official video suffix")
    func prefersNormalizedTitleMatch() {
        let info = LyricsSearchInfo(
            title: "Song Name (Official Video)",
            artist: "Artist A",
            album: nil,
            duration: 180,
            videoId: "video-id"
        )

        let wrongTitle = LRCLibModel(
            id: 1,
            trackName: "Different Song",
            artistName: "Artist A",
            albumName: nil,
            duration: 180,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: nil
        )

        let correctTitle = LRCLibModel(
            id: 2,
            trackName: "Song Name",
            artistName: "Artist A",
            albumName: nil,
            duration: 184,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: "[00:00.00]Line"
        )

        let selected = LRCLibProvider.selectBestMatch(from: [wrongTitle, correctTitle], info: info)

        #expect(selected?.id == 2)
    }

    @Test("rejects another song whose title only starts with the searched one")
    func rejectsAnotherSongWithTheSearchedTitleAsItsPrefix() {
        // "Home" by CODE KUNST (2:38) is not in LRCLib; its full-text search answers with the
        // artist's "HoMe boy (feat. LeeHi)" (4:06), which is another song.
        let info = LyricsSearchInfo(
            title: "Home",
            artist: "CODE KUNST",
            album: "Remember Archive",
            duration: 158,
            videoId: "video-id"
        )

        let otherSong = LRCLibModel(
            id: 5_732_673,
            trackName: "HoMe boy (feat. LeeHi)",
            artistName: "CODE KUNST",
            albumName: "Remember Archive",
            duration: 246,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: "[00:20.99]Line"
        )

        #expect(LRCLibProvider.selectBestMatch(from: [otherSong], info: info) == nil)
    }

    @Test("rejects the same title at another length")
    func rejectsSameTitleWithAnotherLength() {
        let info = LyricsSearchInfo(
            title: "Home",
            artist: "CODE KUNST",
            album: nil,
            duration: 158,
            videoId: "video-id"
        )

        let longerRecording = LRCLibModel(
            id: 1,
            trackName: "Home",
            artistName: "CODE KUNST",
            albumName: nil,
            duration: 246,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: "[00:20.99]Line"
        )

        #expect(LRCLibProvider.selectBestMatch(from: [longerRecording], info: info) == nil)
    }

    @Test("accepts a submission that only adds a featured credit")
    func acceptsFeaturedCreditDecoration() {
        let info = LyricsSearchInfo(
            title: "Song (feat. Artist B)",
            artist: "Artist A",
            album: nil,
            duration: 180,
            videoId: "video-id"
        )

        let submission = LRCLibModel(
            id: 7,
            trackName: "Song",
            artistName: "Artist A feat. Artist B",
            albumName: nil,
            duration: 182,
            instrumental: false,
            plainLyrics: "Plain",
            syncedLyrics: "[00:00.00]Line"
        )

        #expect(LRCLibProvider.selectBestMatch(from: [submission], info: info)?.id == 7)
    }
}
