import AppKit
import Foundation
import Observation

/// Manages user preferences persisted via UserDefaults.
@MainActor
@Observable
final class SettingsManager {
    static let shared = SettingsManager()

    /// Default line size of the lyrics on the Now Playing sidebar's opened lyric page.
    nonisolated static let nowPlayingSidebarLyricsFontSizeDefault: Double = 20

    /// Limits the sidebar lyric-page size is clamped to.
    nonisolated static let nowPlayingSidebarLyricsFontSizeRange: ClosedRange<Double> = 14 ... 32

    /// Clamps a sidebar lyric-page size to its range. A non-finite value falls back to the default.
    nonisolated static func clampedNowPlayingSidebarLyricsFontSize(_ size: Double) -> Double {
        guard size.isFinite else { return self.nowPlayingSidebarLyricsFontSizeDefault }
        return min(max(size, self.nowPlayingSidebarLyricsFontSizeRange.lowerBound), self.nowPlayingSidebarLyricsFontSizeRange.upperBound)
    }

    /// Where the settings are written. Production uses the app's own defaults; a test passes a
    /// suite of its own, so two tests can hold different settings at the same time instead of
    /// rewriting the process's.
    private let defaults: UserDefaults

    // MARK: - Settings Keys

    private enum Keys {
        static let showNowPlayingNotifications = "settings.showNowPlayingNotifications"
        static let defaultLaunchPage = "settings.defaultLaunchPage"
        static let hapticFeedbackEnabled = "settings.hapticFeedbackEnabled"
        static let rememberPlaybackSettings = "settings.rememberPlaybackSettings"
        static let lastFMEnabled = "settings.lastFMEnabled"
        static let enabledServices = "settings.enabledServices"
        static let scrobblePercentThreshold = "settings.scrobblePercentThreshold"
        static let scrobbleMinSeconds = "settings.scrobbleMinSeconds"
        static let discordRichPresenceEnabled = "settings.discordRichPresenceEnabled"
        static let mediaControlStyle = "settings.mediaControlStyle"
        static let syncedLyricsEnabled = "settings.syncedLyricsEnabled"
        static let lyricsAnimationStyle = "settings.lyricsAnimationStyle"
        static let lyricsAnimationStyleBraccatoMigration = "settings.lyricsAnimationStyleBraccatoMigration"
        static let lyricsWordSlideEnabled = "settings.lyricsWordSlideEnabled"
        static let nowPlayingSidebarLyricsFontSize = "settings.nowPlayingSidebarLyricsFontSize"
        /// Legacy single-choice preset, kept only to migrate into the per-provider model.
        static let lyricsProvider = "settings.lyricsProvider"
        static let lyricsProviderOrder = "settings.lyricsProviderOrder"
        static let lyricsDisabledProviders = "settings.lyricsDisabledProviders"
        static let safeAdBlockingEnabled = "settings.safeAdBlockingEnabled"
        static let animatedCanvasEnabled = "settings.animatedCanvasEnabled"
        static let artistLogosEnabled = "settings.artistLogosEnabled"
        static let nowPlayingSidebarEnabled = "settings.nowPlayingSidebarEnabled"
        static let nowPlayingSidebarWidth = "settings.nowPlayingSidebarWidth"
        static let preferAudioVersionsEnabled = "settings.preferAudioVersionsEnabled"
        static let vocalSeparationAudioSource = "settings.vocalSeparationAudioSource"
        static let appearance = "settings.appearance"
    }

    // MARK: - Appearance

    /// The app's light/dark appearance, or the system's own setting.
    enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
        case system
        case light
        case dark

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .system: String(localized: "Automatic")
            case .light: String(localized: "Light")
            case .dark: String(localized: "Dark")
            }
        }

        /// `nil` follows the system appearance.
        var nsAppearance: NSAppearance? {
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }
    }

    // MARK: - Launch Page Options

    /// Available pages to launch the app with.
    enum LaunchPage: String, CaseIterable, Identifiable {
        case home
        case explore
        case radios
        case moodsAndGenres
        case newReleases
        case likedMusic
        case playlists
        case lastUsed

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .home: String(localized: "Home")
            case .explore: String(localized: "Explore")
            case .radios: String(localized: "Radios")
            case .moodsAndGenres: String(localized: "Moods & Genres")
            case .newReleases: String(localized: "New Releases")
            case .likedMusic: String(localized: "Liked Music")
            case .playlists: String(localized: "Playlists")
            case .lastUsed: String(localized: "Last Used")
            }
        }

        /// Converts LaunchPage to NavigationItem for navigation.
        var navigationItem: NavigationItem {
            switch self {
            case .home: .home
            case .explore: .explore
            case .radios: .radios
            case .moodsAndGenres: .moodsAndGenres
            case .newReleases: .newReleases
            case .likedMusic: .likedMusic
            case .playlists: .library
            case .lastUsed: .home // Fallback, actual value comes from lastUsedPage
            }
        }
    }

    // MARK: - Vocal Separation Audio Source

    /// How vocal balance gets the song's audio: capture the WebView's own sound live, or fetch
    /// and download the track's audio stream.
    enum VocalSeparationAudioSource: String, CaseIterable, Identifiable, Sendable {
        case liveCapture
        case download

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .liveCapture: String(localized: "Live Capture")
            case .download: String(localized: "Download Track Audio")
            }
        }

        var detail: String {
            switch self {
            case .liveCapture: String(localized: "Captures the page audio. Mix trails by about 12 s.")
            case .download: String(localized: "Downloads the track audio. No delay; stems are cached.")
            }
        }
    }

    // MARK: - Media Control Style

    /// Controls which buttons appear in the Now Playing widget (Control Center).
    enum MediaControlStyle: String, CaseIterable, Identifiable {
        case skipForwardBackward
        case nextPreviousTrack

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .skipForwardBackward: "Skip Forward/Backward"
            case .nextPreviousTrack: "Next/Previous Track"
            }
        }
    }

    // MARK: - Lyrics Providers

    /// A lyrics source the user can enable, disable, and reorder. Position in
    /// the order defines priority when capabilities tie.
    enum LyricsProviderID: String, CaseIterable, Identifiable, Codable, Sendable {
        case betterLyrics
        case paxsenix
        case unison
        case kugou
        case lrclib

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .betterLyrics: "BetterLyrics"
            case .paxsenix: "Paxsenix"
            case .unison: "Unison"
            case .kugou: "KuGo"
            case .lrclib: "LRCLIB"
            }
        }

        /// Short description shown beneath the provider name in settings.
        var detail: String {
            switch self {
            case .betterLyrics: String(localized: "Apple Music TTML · word-synced")
            case .paxsenix: String(localized: "Apple Music · word-synced")
            case .unison: String(localized: "Community · word-synced")
            case .kugou: String(localized: "KuGou · line-synced")
            case .lrclib: String(localized: "Community · line-synced")
            }
        }
    }

    /// The default priority order, highest first.
    static let defaultLyricsProviderOrder: [LyricsProviderID] = [.betterLyrics, .paxsenix, .unison, .kugou, .lrclib]

    // MARK: - Settings Properties

    /// Whether to show system notifications when the track changes.
    var showNowPlayingNotifications: Bool {
        didSet {
            self.defaults.set(self.showNowPlayingNotifications, forKey: Keys.showNowPlayingNotifications)
        }
    }

    /// The default page to show when the app launches.
    var defaultLaunchPage: LaunchPage {
        didSet {
            self.defaults.set(self.defaultLaunchPage.rawValue, forKey: Keys.defaultLaunchPage)
        }
    }

    /// Whether haptic feedback is enabled.
    var hapticFeedbackEnabled: Bool {
        didSet {
            self.defaults.set(self.hapticFeedbackEnabled, forKey: Keys.hapticFeedbackEnabled)
        }
    }

    /// Whether to remember shuffle/repeat settings across app restarts.
    var rememberPlaybackSettings: Bool {
        didSet {
            self.defaults.set(self.rememberPlaybackSettings, forKey: Keys.rememberPlaybackSettings)
            // Clear stale values when setting is disabled to prevent unexpected restoration
            if !self.rememberPlaybackSettings {
                self.defaults.removeObject(forKey: "playerShuffleEnabled")
                self.defaults.removeObject(forKey: "playerRepeatMode")
            }
        }
    }

    /// Which buttons to show in the Now Playing widget: skip forward/backward or next/previous track.
    var mediaControlStyle: MediaControlStyle {
        didSet {
            self.defaults.set(self.mediaControlStyle.rawValue, forKey: Keys.mediaControlStyle)
        }
    }

    /// Per-service enabled flags stored as a dictionary.
    private var enabledServices: [String: Bool] {
        didSet {
            self.defaults.set(self.enabledServices, forKey: Keys.enabledServices)
        }
    }

    /// Whether a specific scrobbling service is enabled by name.
    func isServiceEnabled(_ serviceName: String) -> Bool {
        self.enabledServices[serviceName] ?? false
    }

    /// Whether the user has an explicit persisted preference for a service.
    /// Distinguishes between "never configured" and "explicitly disabled".
    func hasExplicitServicePreference(_ serviceName: String) -> Bool {
        self.enabledServices[serviceName] != nil
    }

    /// Sets the enabled state for a specific scrobbling service by name.
    func setServiceEnabled(_ serviceName: String, _ enabled: Bool) {
        self.enabledServices[serviceName] = enabled
    }

    /// Whether Last.fm scrobbling is enabled (backward-compatible convenience).
    var lastFMEnabled: Bool {
        get { self.isServiceEnabled("Last.fm") }
        set { self.setServiceEnabled("Last.fm", newValue) }
    }

    /// Percentage of track duration required before scrobbling (0.0–1.0).
    var scrobblePercentThreshold: Double {
        didSet {
            self.defaults.set(self.scrobblePercentThreshold, forKey: Keys.scrobblePercentThreshold)
        }
    }

    /// Minimum seconds of play time before scrobbling (overrides percentage for long tracks).
    var scrobbleMinSeconds: TimeInterval {
        didSet {
            self.defaults.set(self.scrobbleMinSeconds, forKey: Keys.scrobbleMinSeconds)
        }
    }

    /// Whether Kaset's Discord card is set on the Discord client running on this Mac.
    /// Off by default: the card says what the reader is listening to, which is theirs to publish.
    var discordRichPresenceEnabled: Bool {
        didSet {
            self.defaults.set(self.discordRichPresenceEnabled, forKey: Keys.discordRichPresenceEnabled)
        }
    }

    /// The last page the user was on (for "Last Used" option).
    var lastUsedPage: LaunchPage = .home

    /// Priority order of the lyrics providers, highest first.
    private(set) var lyricsProviderOrder: [LyricsProviderID] {
        didSet {
            self.defaults.set(self.lyricsProviderOrder.map(\.rawValue), forKey: Keys.lyricsProviderOrder)
        }
    }

    /// Providers the user switched off. Stored separately from the order so
    /// re-enabling a provider restores it to its previous priority.
    private(set) var disabledLyricsProviders: Set<LyricsProviderID> {
        didSet {
            self.defaults.set(self.disabledLyricsProviders.map(\.rawValue), forKey: Keys.lyricsDisabledProviders)
        }
    }

    /// Enabled providers in priority order — exactly what the lyrics service searches.
    var enabledLyricsProviders: [LyricsProviderID] {
        Self.enabledLyricsProviders(
            order: self.lyricsProviderOrder,
            disabled: self.disabledLyricsProviders
        )
    }

    nonisolated static func enabledLyricsProviders(
        order: [LyricsProviderID],
        disabled: Set<LyricsProviderID>
    ) -> [LyricsProviderID] {
        order.filter { !disabled.contains($0) }
    }

    func isLyricsProviderEnabled(_ id: LyricsProviderID) -> Bool {
        !self.disabledLyricsProviders.contains(id)
    }

    func setLyricsProvider(_ id: LyricsProviderID, enabled: Bool) {
        if enabled {
            self.disabledLyricsProviders.remove(id)
        } else {
            self.disabledLyricsProviders.insert(id)
        }
    }

    nonisolated static func reorderedLyricsProviders(
        _ order: [LyricsProviderID],
        from source: IndexSet,
        to destination: Int
    ) -> [LyricsProviderID] {
        let moving = source.compactMap { order.indices.contains($0) ? order[$0] : nil }
        var remaining = order
        for index in source.sorted(by: >) where order.indices.contains(index) {
            remaining.remove(at: index)
        }
        let insertIndex = destination - source.filter { $0 < destination }.count
        remaining.insert(contentsOf: moving, at: max(0, min(insertIndex, remaining.count)))
        return remaining
    }

    /// Moves a single provider one slot up (`offset` = -1) or down (`offset` = 1).
    func moveLyricsProvider(_ id: LyricsProviderID, by offset: Int) {
        guard let index = self.lyricsProviderOrder.firstIndex(of: id) else { return }
        let target = index + offset
        guard self.lyricsProviderOrder.indices.contains(target) else { return }
        var order = self.lyricsProviderOrder
        order.swapAt(index, target)
        self.lyricsProviderOrder = order
    }

    /// Drops `id` onto `target`, landing at `target`'s position and shifting the
    /// providers in between. Used by drag-and-drop reordering.
    func moveLyricsProvider(_ id: LyricsProviderID, to target: LyricsProviderID) {
        self.lyricsProviderOrder = Self.reorderedLyricsProviders(
            self.lyricsProviderOrder,
            moving: id,
            onto: target
        )
    }

    nonisolated static func reorderedLyricsProviders(
        _ order: [LyricsProviderID],
        moving id: LyricsProviderID,
        onto target: LyricsProviderID
    ) -> [LyricsProviderID] {
        guard id != target,
              let from = order.firstIndex(of: id),
              let to = order.firstIndex(of: target)
        else { return order }
        let destination = from < to ? to + 1 : to
        return Self.reorderedLyricsProviders(order, from: IndexSet(integer: from), to: destination)
    }

    /// Whether synced lyrics are preferred.
    var syncedLyricsEnabled: Bool {
        didSet {
            self.defaults.set(self.syncedLyricsEnabled, forKey: Keys.syncedLyricsEnabled)
        }
    }

    /// How word-by-word lyrics animate as they are sung.
    var lyricsAnimationStyle: LyricsAnimationStyle {
        didSet {
            self.defaults.set(self.lyricsAnimationStyle.rawValue, forKey: Keys.lyricsAnimationStyle)
        }
    }

    /// Whether a Better Lyrics word also slides towards its trailing edge as it widens.
    ///
    /// Off by default: the slide is the one part of the animation that moves text sideways, and across
    /// a sheet of words being sung in turn it reads as movement around the text rather than as
    /// emphasis. The amount is Better Lyrics' own and is not a setting.
    var lyricsWordSlideEnabled: Bool {
        didSet {
            self.defaults.set(self.lyricsWordSlideEnabled, forKey: Keys.lyricsWordSlideEnabled)
        }
    }

    /// The Better Lyrics timing the lyric rows draw with: `standard`, or `withWordSlide` when the
    /// reader asked for the word's sideways slide.
    ///
    /// Resolved here rather than in each sheet so both surfaces — the panel and the player — cannot
    /// disagree about what the switch means, and so "off" is a value a test can assert on instead of
    /// a branch repeated in a view.
    var richLyricsTiming: RichLyricsTiming {
        self.lyricsWordSlideEnabled ? .withWordSlide : .standard
    }

    /// Whether conservative ad blocking hooks are enabled.
    var safeAdBlockingEnabled: Bool {
        didSet {
            self.defaults.set(self.safeAdBlockingEnabled, forKey: Keys.safeAdBlockingEnabled)
        }
    }

    /// Whether animated album canvases are shown in the fullscreen now-playing view.
    var animatedCanvasEnabled: Bool {
        didSet {
            self.defaults.set(self.animatedCanvasEnabled, forKey: Keys.animatedCanvasEnabled)
        }
    }

    /// Whether artist pages draw the artist's wordmark logo from Apple Music when it has one.
    var artistLogosEnabled: Bool {
        didSet {
            self.defaults.set(self.artistLogosEnabled, forKey: Keys.artistLogosEnabled)
        }
    }

    /// Whether the right sidebar uses the artwork-first "Now Playing" design (canvas artwork, a
    /// three-line lyric preview and the next song, each expanding to the full experience) instead of
    /// the classic Lyrics and Queue panels.
    var nowPlayingSidebarEnabled: Bool {
        didSet {
            self.defaults.set(self.nowPlayingSidebarEnabled, forKey: Keys.nowPlayingSidebarEnabled)
        }
    }

    /// Width of the Now Playing sidebar column, so a reader who widens or narrows it gets the same
    /// width back next launch. Stored unclamped; the layout clamps it to its own limits on read.
    var nowPlayingSidebarWidth: Double {
        didSet {
            self.defaults.set(self.nowPlayingSidebarWidth, forKey: Keys.nowPlayingSidebarWidth)
        }
    }

    /// Backing store for the sidebar lyric-page size. Always clamped to the setting's range.
    private var sidebarLyricsFontSize: Double

    /// Line size of the lyrics on the Now Playing sidebar's opened lyric page. Clamped to
    /// `nowPlayingSidebarLyricsFontSizeRange` on read and write.
    var nowPlayingSidebarLyricsFontSize: Double {
        get { self.sidebarLyricsFontSize }
        set {
            let clamped = Self.clampedNowPlayingSidebarLyricsFontSize(newValue)
            guard clamped != self.sidebarLyricsFontSize else { return }
            self.sidebarLyricsFontSize = clamped
            self.defaults.set(clamped, forKey: Keys.nowPlayingSidebarLyricsFontSize)
        }
    }

    /// Whether music videos are played as their song-only versions (album art) with the video
    /// kept for the sidebar video.
    var preferAudioVersionsEnabled: Bool {
        didSet {
            self.defaults.set(self.preferAudioVersionsEnabled, forKey: Keys.preferAudioVersionsEnabled)
        }
    }

    /// Whether the app follows the system appearance or forces light or dark.
    var appearance: AppAppearance {
        didSet {
            self.defaults.set(self.appearance.rawValue, forKey: Keys.appearance)
        }
    }

    /// How vocal balance gets the song's audio. Defaults to live capture, which needs no download.
    var vocalSeparationAudioSource: VocalSeparationAudioSource {
        didSet {
            self.defaults.set(self.vocalSeparationAudioSource.rawValue, forKey: Keys.vocalSeparationAudioSource)
        }
    }

    // MARK: - Initialization

    /// - Parameter defaults: the store to read and write. The app's own by default; the keys are the
    ///   same whichever store it is, so an existing installation's settings are untouched.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Load persisted settings or use defaults
        self.showNowPlayingNotifications = self.defaults.object(forKey: Keys.showNowPlayingNotifications) as? Bool ?? true
        self.hapticFeedbackEnabled = self.defaults.object(forKey: Keys.hapticFeedbackEnabled) as? Bool ?? true
        self.rememberPlaybackSettings = self.defaults.object(forKey: Keys.rememberPlaybackSettings) as? Bool ?? false

        // Load per-service enabled flags, migrating from legacy lastFMEnabled if needed
        if let stored = self.defaults.dictionary(forKey: Keys.enabledServices) as? [String: Bool] {
            self.enabledServices = stored
        } else if let legacyEnabled = self.defaults.object(forKey: Keys.lastFMEnabled) as? Bool {
            // Migrate from single-service flag to dictionary
            self.enabledServices = ["Last.fm": legacyEnabled]
        } else {
            self.enabledServices = [:]
        }
        self.scrobblePercentThreshold = self.defaults.object(forKey: Keys.scrobblePercentThreshold) as? Double ?? 0.5
        self.scrobbleMinSeconds = self.defaults.object(forKey: Keys.scrobbleMinSeconds) as? Double ?? 240
        self.discordRichPresenceEnabled = self.defaults.object(forKey: Keys.discordRichPresenceEnabled) as? Bool ?? false
        self.syncedLyricsEnabled = self.defaults.object(forKey: Keys.syncedLyricsEnabled) as? Bool ?? true
        self.lyricsAnimationStyle = self.defaults.string(forKey: Keys.lyricsAnimationStyle)
            .flatMap(LyricsAnimationStyle.init(rawValue:)) ?? .standard
        self.lyricsWordSlideEnabled = self.defaults.object(forKey: Keys.lyricsWordSlideEnabled) as? Bool ?? false
        if let storedOrder = self.defaults.stringArray(forKey: Keys.lyricsProviderOrder) {
            let storedIDs = storedOrder.compactMap(LyricsProviderID.init(rawValue:))
            // Append providers added since the order was saved so new sources
            // become available without a migration.
            let missing = LyricsProviderID.allCases.filter { !storedIDs.contains($0) }
            self.lyricsProviderOrder = storedIDs + missing
        } else {
            self.lyricsProviderOrder = Self.defaultLyricsProviderOrder
        }

        if let storedDisabled = self.defaults.stringArray(forKey: Keys.lyricsDisabledProviders) {
            self.disabledLyricsProviders = Set(storedDisabled.compactMap(LyricsProviderID.init(rawValue:)))
        } else {
            // Migrate the legacy single-choice preset into the per-provider model.
            self.disabledLyricsProviders = Self.disabledProvidersForLegacyChoice(
                self.defaults.string(forKey: Keys.lyricsProvider)
            )
        }
        self.safeAdBlockingEnabled = self.defaults.object(forKey: Keys.safeAdBlockingEnabled) as? Bool ?? true
        self.animatedCanvasEnabled = self.defaults.object(forKey: Keys.animatedCanvasEnabled) as? Bool ?? true
        self.artistLogosEnabled = self.defaults.object(forKey: Keys.artistLogosEnabled) as? Bool ?? true
        // Default on: the sidebar is the app's right-sidebar design out of the box. A reader who
        // prefers the classic lyrics/queue panels opts out and gets a stored `false` back.
        self.nowPlayingSidebarEnabled = self.defaults.object(forKey: Keys.nowPlayingSidebarEnabled) as? Bool ?? true

        self.nowPlayingSidebarWidth = self.defaults.object(forKey: Keys.nowPlayingSidebarWidth) as? Double ?? 380
        let storedLyricsFontSize = self.defaults.object(forKey: Keys.nowPlayingSidebarLyricsFontSize) as? Double
        self.sidebarLyricsFontSize = Self.clampedNowPlayingSidebarLyricsFontSize(
            storedLyricsFontSize ?? Self.nowPlayingSidebarLyricsFontSizeDefault
        )
        self.preferAudioVersionsEnabled = self.defaults.object(forKey: Keys.preferAudioVersionsEnabled) as? Bool ?? true
        self.appearance = self.defaults.string(forKey: Keys.appearance)
            .flatMap(AppAppearance.init(rawValue:)) ?? .system
        self.vocalSeparationAudioSource = self.defaults.string(forKey: Keys.vocalSeparationAudioSource)
            .flatMap(VocalSeparationAudioSource.init(rawValue:)) ?? .liveCapture

        if let rawValue = self.defaults.string(forKey: Keys.mediaControlStyle),
           let style = MediaControlStyle(rawValue: rawValue)
        {
            self.mediaControlStyle = style
        } else {
            self.mediaControlStyle = .nextPreviousTrack
        }

        if let rawValue = self.defaults.string(forKey: Keys.defaultLaunchPage),
           let page = LaunchPage(rawValue: rawValue)
        {
            self.defaultLaunchPage = page
        } else {
            self.defaultLaunchPage = .home
        }

        // A stored size outside the range is written back clamped, so the saved value matches the
        // size the page and the slider show.
        if let storedLyricsFontSize, storedLyricsFontSize != self.sidebarLyricsFontSize {
            self.defaults.set(self.sidebarLyricsFontSize, forKey: Keys.nowPlayingSidebarLyricsFontSize)
        }

        // Persist migration from legacy lastFMEnabled key (must run after all properties initialized)
        if self.defaults.object(forKey: Keys.enabledServices) == nil,
           self.defaults.object(forKey: Keys.lastFMEnabled) != nil
        {
            self.defaults.set(self.enabledServices, forKey: Keys.enabledServices)
            self.defaults.removeObject(forKey: Keys.lastFMEnabled)
        }

        // One-time move to the Braccato default: a saved Better Lyrics or Apple Music choice becomes
        // Braccato, and every other setting is left alone. Later choices are kept.
        if !self.defaults.bool(forKey: Keys.lyricsAnimationStyleBraccatoMigration) {
            if self.lyricsAnimationStyle != .braccato {
                self.lyricsAnimationStyle = .braccato
            }
            self.defaults.set(true, forKey: Keys.lyricsAnimationStyleBraccatoMigration)
        }
    }

    // MARK: - Migration

    /// Maps the legacy single-choice preset to the disabled-provider set of the
    /// new per-provider model.
    nonisolated static func disabledProvidersForLegacyChoice(_ rawValue: String?) -> Set<LyricsProviderID> {
        switch rawValue {
        case "betterLyrics": [.paxsenix, .unison, .kugou, .lrclib]
        case "kugouAndLRCLib": [.betterLyrics, .paxsenix, .unison]
        case "lrclib": [.betterLyrics, .paxsenix, .unison, .kugou]
        default: [] // "paxsenixAndLRCLib" (or never configured): everything enabled
        }
    }

    // MARK: - Computed Properties

    /// Returns the page to navigate to on launch based on settings.
    var launchPage: LaunchPage {
        switch self.defaultLaunchPage {
        case .lastUsed:
            self.lastUsedPage
        default:
            self.defaultLaunchPage
        }
    }

    /// Returns the NavigationItem to use on app launch.
    var launchNavigationItem: NavigationItem {
        self.launchPage.navigationItem
    }
}
