import Foundation
import Testing
@testable import Kaset

/// Tests for SettingsManager.
@Suite(.serialized)
@MainActor
struct SettingsManagerTests {
    // Note: These tests use a fresh UserDefaults domain to avoid affecting real settings

    // MARK: - LaunchPage Tests

    @Test("LaunchPage has correct display names")
    func launchPageDisplayNames() {
        #expect(SettingsManager.LaunchPage.home.displayName == "Home")
        #expect(SettingsManager.LaunchPage.explore.displayName == "Explore")
        #expect(SettingsManager.LaunchPage.radios.displayName == "Radios")
        #expect(SettingsManager.LaunchPage.moodsAndGenres.displayName == "Moods & Genres")
        #expect(SettingsManager.LaunchPage.newReleases.displayName == "New Releases")
        #expect(SettingsManager.LaunchPage.likedMusic.displayName == "Liked Music")
        #expect(SettingsManager.LaunchPage.playlists.displayName == "Playlists")
        #expect(SettingsManager.LaunchPage.lastUsed.displayName == "Last Used")
    }

    @Test("LaunchPage rawValues are valid")
    func launchPageRawValues() {
        for page in SettingsManager.LaunchPage.allCases {
            // Verify roundtrip through rawValue
            let restored = SettingsManager.LaunchPage(rawValue: page.rawValue)
            #expect(restored == page)
        }
    }

    @Test("LaunchPage identifiers are unique")
    func launchPageIdentifiersUnique() {
        let ids = SettingsManager.LaunchPage.allCases.map(\.id)
        let uniqueIds = Set(ids)
        #expect(ids.count == uniqueIds.count)
    }

    @Test("LaunchPage converts to NavigationItem")
    func launchPageNavigationItem() {
        #expect(SettingsManager.LaunchPage.home.navigationItem == .home)
        #expect(SettingsManager.LaunchPage.explore.navigationItem == .explore)
        #expect(SettingsManager.LaunchPage.radios.navigationItem == .radios)
        #expect(SettingsManager.LaunchPage.moodsAndGenres.navigationItem == .moodsAndGenres)
        #expect(SettingsManager.LaunchPage.newReleases.navigationItem == .newReleases)
        #expect(SettingsManager.LaunchPage.likedMusic.navigationItem == .likedMusic)
        #expect(SettingsManager.LaunchPage.playlists.navigationItem == .library)
        #expect(SettingsManager.LaunchPage.lastUsed.navigationItem == .home) // Fallback
    }

    // MARK: - Default Values Tests

    @Test("Default showNowPlayingNotifications is true")
    func defaultShowNowPlayingNotifications() {
        // Access the shared instance to check its default
        // Note: This tests the expected default value. May fail if user has modified UserDefaults.
        let manager = SettingsManager.shared
        #expect(manager.showNowPlayingNotifications == true)
    }

    @Test("Default hapticFeedbackEnabled is true")
    func defaultHapticFeedbackEnabled() {
        let manager = SettingsManager.shared
        #expect(manager.hapticFeedbackEnabled == true)
    }

    @Test("Default rememberPlaybackSettings is false")
    func defaultRememberPlaybackSettings() {
        let manager = SettingsManager.shared
        #expect(manager.rememberPlaybackSettings == false)
    }

    @Test("Default preferAudioVersionsEnabled is true")
    func defaultPreferAudioVersionsEnabled() {
        let manager = SettingsManager.shared
        #expect(manager.preferAudioVersionsEnabled == true)
    }

    @Test("Vocal balance audio defaults to live capture and persists the download choice")
    func vocalSeparationAudioSourceDefaultsAndPersists() {
        let suiteName = "SettingsManagerTests.vocalAudio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = SettingsManager(defaults: defaults)
        #expect(manager.vocalSeparationAudioSource == .liveCapture)

        manager.vocalSeparationAudioSource = .download
        #expect(defaults.string(forKey: "settings.vocalSeparationAudioSource") == "download")

        let reloaded = SettingsManager(defaults: defaults)
        #expect(reloaded.vocalSeparationAudioSource == .download)
    }

    @Test("Word animation defaults to Braccato and is stored by its raw value")
    func lyricsAnimationStyleDefaultsAndPersists() {
        let suiteName = "SettingsManagerTests.lyricsStyle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }
        #expect(SettingsManager(defaults: defaults).lyricsAnimationStyle == .braccato)
        #expect(LyricsAnimationStyle.standard == .braccato)
        let manager = SettingsManager.shared

        let previous = manager.lyricsAnimationStyle
        defer { manager.lyricsAnimationStyle = previous }

        manager.lyricsAnimationStyle = .appleMusic
        // The key is the one `SettingsManager.Keys.lyricsAnimationStyle` persists under.
        #expect(UserDefaults.standard.string(forKey: "settings.lyricsAnimationStyle") == "appleMusic")

        manager.lyricsAnimationStyle = .betterLyrics
        #expect(UserDefaults.standard.string(forKey: "settings.lyricsAnimationStyle") == "betterLyrics")
        #expect(manager.lyricsAnimationStyle == .betterLyrics)

        manager.lyricsAnimationStyle = .braccato
        #expect(UserDefaults.standard.string(forKey: "settings.lyricsAnimationStyle") == "braccato")
        #expect(manager.lyricsAnimationStyle == .braccato)
        #expect(manager.lyricsAnimationStyle.karaokeTiming == .braccato)
    }

    @Test("Word animation migrates saved styles to Braccato once and keeps other settings")
    func lyricsAnimationStyleMigratesToBraccato() {
        let suiteName = "SettingsManagerTests.lyricsStyleMigration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("betterLyrics", forKey: "settings.lyricsAnimationStyle")
        defaults.set(false, forKey: "settings.lyricsWordSlideEnabled")
        defaults.set(25.0, forKey: "settings.nowPlayingSidebarLyricsFontSize")

        let migrated = SettingsManager(defaults: defaults)
        #expect(migrated.lyricsAnimationStyle == .braccato)
        #expect(defaults.string(forKey: "settings.lyricsAnimationStyle") == "braccato")
        #expect(migrated.lyricsWordSlideEnabled == false)
        #expect(migrated.nowPlayingSidebarLyricsFontSize == 25.0)

        // A later choice is kept on the next launch.
        migrated.lyricsAnimationStyle = .appleMusic
        let reloaded = SettingsManager(defaults: defaults)
        #expect(reloaded.lyricsAnimationStyle == .appleMusic)

        let appleSuite = "SettingsManagerTests.lyricsStyleApple.\(UUID().uuidString)"
        let appleDefaults = UserDefaults(suiteName: appleSuite) ?? .standard
        defer { appleDefaults.removePersistentDomain(forName: appleSuite) }
        appleDefaults.set("appleMusic", forKey: "settings.lyricsAnimationStyle")
        #expect(SettingsManager(defaults: appleDefaults).lyricsAnimationStyle == .braccato)
    }

    @Test("Word slide is off by default and is stored when switched on")
    func wordSlideDefaultsAndPersists() {
        let manager = SettingsManager.shared
        #expect(manager.lyricsWordSlideEnabled == false)

        let previous = manager.lyricsWordSlideEnabled
        defer { manager.lyricsWordSlideEnabled = previous }

        manager.lyricsWordSlideEnabled = true
        #expect(UserDefaults.standard.object(forKey: "settings.lyricsWordSlideEnabled") as? Bool == true)

        manager.lyricsWordSlideEnabled = false
        #expect(UserDefaults.standard.object(forKey: "settings.lyricsWordSlideEnabled") as? Bool == false)
    }

    @Test("The word slide setting is the only thing that decides the rows' timing")
    func wordSlideDecidesTheRichTiming() {
        let manager = SettingsManager.shared
        let previous = manager.lyricsWordSlideEnabled
        defer { manager.lyricsWordSlideEnabled = previous }

        // Off is the animation without the sideways travel — not a smaller one.
        manager.lyricsWordSlideEnabled = false
        #expect(manager.richLyricsTiming == RichLyricsTiming.standard)
        #expect(manager.richLyricsTiming.wobbleTravelEm == 0)

        manager.lyricsWordSlideEnabled = true
        #expect(manager.richLyricsTiming == RichLyricsTiming.withWordSlide)
        #expect(manager.richLyricsTiming.wobbleTravelEm == 0.05)
    }

    @Test("Default nowPlayingSidebarEnabled is true")
    func defaultNowPlayingSidebarEnabled() {
        // The Now Playing sidebar is the default right-sidebar design; the classic lyrics/queue
        // panels are the opt-out. Like the other default tests, this expects an unmodified
        // UserDefaults.

        let manager = SettingsManager.shared
        #expect(manager.nowPlayingSidebarEnabled == true)
    }

    @Test("nowPlayingSidebarEnabled persists to UserDefaults")
    func nowPlayingSidebarEnabledPersists() {
        let manager = SettingsManager.shared
        let original = manager.nowPlayingSidebarEnabled
        // Leave UserDefaults exactly as it was found: a machine that has never stored this key must
        // not gain one from a test run, or the "default is ..." test above would read the test's
        // leftovers instead of the reader's real state.
        let hadStoredValue = UserDefaults.standard.object(forKey: "settings.nowPlayingSidebarEnabled") != nil
        defer {
            manager.nowPlayingSidebarEnabled = original
            if !hadStoredValue {
                UserDefaults.standard.removeObject(forKey: "settings.nowPlayingSidebarEnabled")
            }
        }

        manager.nowPlayingSidebarEnabled = false

        #expect(UserDefaults.standard.bool(forKey: "settings.nowPlayingSidebarEnabled") == false)

        manager.nowPlayingSidebarEnabled = original
    }

    @Test("nowPlayingSidebarLyricsFontSize defaults to 20 and persists to UserDefaults")
    func nowPlayingSidebarLyricsFontSizePersists() {
        let suiteName = "SettingsManagerTests.sidebarLyricsSize.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = SettingsManager(defaults: defaults)
        #expect(manager.nowPlayingSidebarLyricsFontSize == 20)

        manager.nowPlayingSidebarLyricsFontSize = 24
        #expect(defaults.double(forKey: "settings.nowPlayingSidebarLyricsFontSize") == 24)

        let reloaded = SettingsManager(defaults: defaults)
        #expect(reloaded.nowPlayingSidebarLyricsFontSize == 24)

        // Out-of-range writes and saved values are clamped and stored clamped.
        reloaded.nowPlayingSidebarLyricsFontSize = 999
        #expect(reloaded.nowPlayingSidebarLyricsFontSize == 32)
        #expect(defaults.double(forKey: "settings.nowPlayingSidebarLyricsFontSize") == 32)
        reloaded.nowPlayingSidebarLyricsFontSize = 1
        #expect(reloaded.nowPlayingSidebarLyricsFontSize == 14)

        defaults.set(999.0, forKey: "settings.nowPlayingSidebarLyricsFontSize")
        let repaired = SettingsManager(defaults: defaults)
        #expect(repaired.nowPlayingSidebarLyricsFontSize == 32)
        #expect(defaults.double(forKey: "settings.nowPlayingSidebarLyricsFontSize") == 32)
    }

    @Test("nowPlayingSidebarWidth persists to UserDefaults")
    func nowPlayingSidebarWidthPersists() {
        let manager = SettingsManager.shared
        let original = manager.nowPlayingSidebarWidth
        defer { manager.nowPlayingSidebarWidth = original }

        manager.nowPlayingSidebarWidth = 452

        #expect(UserDefaults.standard.double(forKey: "settings.nowPlayingSidebarWidth") == 452)

        manager.nowPlayingSidebarWidth = original
    }

    @Test("Disabling rememberPlaybackSettings clears persisted values")
    func disablingRememberPlaybackSettingsClearsValues() {
        let manager = SettingsManager.shared
        let shuffleKey = "playerShuffleEnabled"
        let repeatKey = "playerRepeatMode"

        // Set up some persisted values
        UserDefaults.standard.set(true, forKey: shuffleKey)
        UserDefaults.standard.set("all", forKey: repeatKey)

        // Enable then disable the setting
        manager.rememberPlaybackSettings = true
        manager.rememberPlaybackSettings = false

        // Verify values are cleared
        #expect(UserDefaults.standard.object(forKey: shuffleKey) == nil)
        #expect(UserDefaults.standard.object(forKey: repeatKey) == nil)
    }

    // MARK: - launchPage Computed Property Tests

    @Test("launchPage returns defaultLaunchPage for non-lastUsed")
    func launchPageReturnsDefault() {
        let manager = SettingsManager.shared
        let originalPage = manager.defaultLaunchPage

        manager.defaultLaunchPage = .explore

        #expect(manager.launchPage == .explore)

        // Restore
        manager.defaultLaunchPage = originalPage
    }

    @Test("launchPage returns lastUsedPage when set to lastUsed")
    func launchPageReturnsLastUsed() {
        let manager = SettingsManager.shared
        let originalPage = manager.defaultLaunchPage
        let originalLastUsed = manager.lastUsedPage

        manager.defaultLaunchPage = .lastUsed
        manager.lastUsedPage = .radios

        #expect(manager.launchPage == .radios)

        // Restore
        manager.defaultLaunchPage = originalPage
        manager.lastUsedPage = originalLastUsed
    }

    // MARK: - launchNavigationItem Tests

    @Test("launchNavigationItem returns correct item")
    func launchNavigationItemReturnsCorrect() {
        let manager = SettingsManager.shared
        let originalPage = manager.defaultLaunchPage

        manager.defaultLaunchPage = .likedMusic

        #expect(manager.launchNavigationItem == .likedMusic)

        // Restore
        manager.defaultLaunchPage = originalPage
    }

    // MARK: - MediaControlStyle Tests

    @Test("MediaControlStyle has correct display names")
    func mediaControlStyleDisplayNames() {
        #expect(SettingsManager.MediaControlStyle.skipForwardBackward.displayName == "Skip Forward/Backward")
        #expect(SettingsManager.MediaControlStyle.nextPreviousTrack.displayName == "Next/Previous Track")
    }

    @Test("MediaControlStyle rawValues roundtrip correctly")
    func mediaControlStyleRawValues() {
        for style in SettingsManager.MediaControlStyle.allCases {
            let restored = SettingsManager.MediaControlStyle(rawValue: style.rawValue)
            #expect(restored == style)
        }
    }

    @Test("MediaControlStyle identifiers are unique")
    func mediaControlStyleIdentifiersUnique() {
        let ids = SettingsManager.MediaControlStyle.allCases.map(\.id)
        let uniqueIds = Set(ids)
        #expect(ids.count == uniqueIds.count)
    }

    @Test("Default mediaControlStyle is nextPreviousTrack")
    func defaultMediaControlStyle() {
        let manager = SettingsManager.shared
        #expect(manager.mediaControlStyle == .nextPreviousTrack)
    }

    // MARK: - All Cases Coverage

    @Test("All LaunchPage cases are covered")
    func allLaunchPageCasesCovered() {
        // Verify we have the expected number of cases
        #expect(SettingsManager.LaunchPage.allCases.count == 8)
    }
}
