import CryptoKit
import Foundation
import os

// MARK: - PaginatedContentType

/// Identifies content types that support pagination via continuation tokens.
/// Used internally by YTMusicClient to manage pagination state generically.
enum PaginatedContentType: String, Hashable {
    case home = "FEmusic_home"
    case explore = "FEmusic_explore"
    case moodsAndGenres = "FEmusic_moods_and_genres"
    case newReleases = "FEmusic_new_releases"
    case podcasts = "FEmusic_podcasts"
    case history = "FEmusic_history"

    /// Display name for logging.
    var displayName: String {
        switch self {
        case .home: "home"
        case .explore: "explore"
        case .moodsAndGenres: "moods and genres"
        case .newReleases: "new releases"
        case .podcasts: "podcasts"
        case .history: "history"
        }
    }
}

// MARK: - JSONPayload

/// A parsed JSON body handed from the nonisolated network task to the main actor.
///
/// The dictionary is only read after it is parsed, so moving it across is safe and lets the JSON
/// decode run off the main thread instead of blocking the page that is opening.
struct JSONPayload: @unchecked Sendable {
    let value: [String: Any]
}

// MARK: - Off-main parsing

/// Runs a parse off the main actor.
///
/// `YTMusicClient` and `YouTubeCommentsClient` are `@MainActor`, and their parsers walk large
/// response bodies. A nonisolated async function does not inherit the caller's actor, so the walk
/// runs while the page that asked for it stays responsive.
nonisolated func runOffMain<Value: Sendable>(
    _ work: @Sendable () throws -> Value
) async rethrows -> Value {
    try work()
}

extension JSONPayload {
    /// Parses the boxed body off the main actor; the box is what lets the body cross over.
    func parseOffMain<Value: Sendable>(
        _ parse: @Sendable ([String: Any]) throws -> Value
    ) async rethrows -> Value {
        try await runOffMain { try parse(self.value) }
    }
}

// MARK: - YTMusicClient

/// Client for making authenticated requests to YouTube Music's internal API.
@MainActor
final class YTMusicClient: YTMusicClientProtocol {
    private let authService: AuthService
    private let webKitManager: WebKitManager
    private let session: URLSession
    private let logger = DiagnosticsLogger.api

    /// Provider for the current brand account ID.
    /// Set this after initialization to enable brand account API requests.
    /// Returns nil for primary account, brand ID string for brand accounts.
    var brandIdProvider: (() -> String?)?

    /// YouTube Music API base URL.
    private static let baseURL = "https://music.youtube.com/youtubei/v1"

    /// API key used in requests (extracted from YouTube Music web client).
    ///
    /// Shared with the comments client: the key is the app's project key, and `www.youtube.com`
    /// accepts it too, so reading comments needs no key of its own.
    static let apiKey = "AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30"

    /// Client version for WEB_REMIX.
    private static let clientVersion = "1.20231204.01.00"

    /// Mobile client identity used for endpoints the music web client is not served
    /// (currently only the caption tracks behind podcast transcripts).
    private static let mobileClientName = "ANDROID"
    private static let mobileClientVersion = "20.10.38"

    /// The visionOS client identity. Its audio URLs carry plain `url` formats and serve the whole
    /// file, while the mobile clients' URLs stop after about 1 MB without a PO token.
    private static let visionOSClientName = "VISIONOS"
    private static let visionOSClientVersion = "1.02"
    private static let visionOSUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    /// Browser user agent shared by every request this client makes.
    /// `nonisolated` so the nonisolated caption download can reuse it.
    nonisolated private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// Centralized storage for continuation tokens keyed by content type.
    private var continuationTokens: [PaginatedContentType: String] = [:]

    /// Podcasts discovery is served through the home browse endpoint with the Podcasts chip selected.
    /// `FEmusic_podcasts` now returns HTTP 404.
    private static let podcastsBrowseParams = "ggNCSgQIDBADSgQICRABSgQIBBABSgQIBxABSgQICBABSgQIAxABSgQIDRABSgQIDhABSgQIChABSgQIBRABSgQIBhAB"

    init(authService: AuthService, webKitManager: WebKitManager = .shared) {
        self.authService = authService
        self.webKitManager = webKitManager

        let configuration = URLSessionConfiguration.default
        configuration.httpAdditionalHeaders = [
            "User-Agent": Self.browserUserAgent,
            "Accept-Encoding": "gzip, deflate, br",
        ]
        // Increase connection pool for parallel requests (HTTP/2 multiplexing is automatic)
        configuration.httpMaximumConnectionsPerHost = 6
        // Use shared URL cache for transport-level caching
        configuration.urlCache = URLCache.shared
        configuration.requestCachePolicy = .useProtocolCachePolicy
        // Reduce timeout for faster failure detection
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: configuration)
    }

    // MARK: - Generic Pagination Methods

    /// Fetches paginated content for the given content type.
    /// Stores the continuation token for subsequent calls to `getContinuation`.
    private func fetchPaginatedContent(type: PaginatedContentType, ttl: TimeInterval? = APICache.TTL.home) async throws -> HomeResponse {
        self.logger.info("Fetching \(type.displayName) page")

        let body: [String: Any] = [
            "browseId": type.rawValue,
        ]

        let data = try await request("browse", body: body, ttl: ttl)
        // The parse walks a large JSON body: run it off the main actor so the page does not block.
        let (response, token) = await JSONPayload(value: data).parseOffMain { payload in
            (HomeResponseParser.parse(payload), HomeResponseParser.extractContinuationToken(from: payload))
        }

        // Store continuation token for progressive loading
        self.continuationTokens[type] = token

        let hasMore = token != nil
        self.logger.info("\(type.displayName.capitalized) page loaded: \(response.sections.count) initial sections, hasMore: \(hasMore)")
        return response
    }

    /// Fetches the next batch of sections for the given content type via continuation.
    /// Returns nil if no more sections are available.
    private func fetchContinuation(type: PaginatedContentType) async throws -> [HomeSection]? {
        guard let token = continuationTokens[type] else {
            self.logger.debug("No \(type.displayName) continuation token available")
            return nil
        }

        self.logger.info("Fetching \(type.displayName) continuation")

        do {
            let continuationData = try await requestContinuation(token)
            let (additionalSections, nextToken) = await JSONPayload(value: continuationData).parseOffMain { payload in
                (
                    HomeResponseParser.parseContinuation(payload),
                    HomeResponseParser.extractContinuationTokenFromContinuation(payload)
                )
            }
            self.continuationTokens[type] = nextToken
            let hasMore = self.continuationTokens[type] != nil

            self.logger.info("\(type.displayName.capitalized) continuation loaded: \(additionalSections.count) sections, hasMore: \(hasMore)")
            return additionalSections
        } catch {
            self.logger.warning("Failed to fetch \(type.displayName) continuation: \(error.localizedDescription)")
            self.continuationTokens[type] = nil
            throw error
        }
    }

    /// Checks whether more sections are available for the given content type.
    private func hasMoreSections(for type: PaginatedContentType) -> Bool {
        self.continuationTokens[type] != nil
    }

    // MARK: - Public API Methods (Protocol Conformance)

    /// Fetches the home page content (initial sections only for fast display).
    /// Call `getHomeContinuation` to load additional sections progressively.
    func getHome() async throws -> HomeResponse {
        try await self.fetchPaginatedContent(type: .home)
    }

    /// Fetches the next batch of home sections via continuation.
    /// Returns nil if no more sections are available.
    func getHomeContinuation() async throws -> [HomeSection]? {
        try await self.fetchContinuation(type: .home)
    }

    /// Whether more home sections are available to load.
    var hasMoreHomeSections: Bool {
        self.hasMoreSections(for: .home)
    }

    /// Fetches the explore page content (initial sections only for fast display).
    func getExplore() async throws -> HomeResponse {
        try await self.fetchPaginatedContent(type: .explore)
    }

    /// Fetches the next batch of explore sections via continuation.
    func getExploreContinuation() async throws -> [HomeSection]? {
        try await self.fetchContinuation(type: .explore)
    }

    /// Whether more explore sections are available to load.
    var hasMoreExploreSections: Bool {
        self.hasMoreSections(for: .explore)
    }

    /// Fetches the radios page: the account's own mixes and its artists' radios.
    ///
    /// The mixes come from YouTube Music's own "Mixed for you" page, the grid behind the home
    /// feed's shelf of the same name. The radios are the stations each artist in the account's
    /// library carries, read from the library's artists listing.
    func getRadios() async throws -> HomeResponse {
        // Both requests are independent: ask for them together so the page waits for the slower
        // one, not for the sum of the two.
        async let mixes = self.fetchPersonalMixes()
        async let artistRadios = self.fetchArtistRadios()

        var sections: [HomeSection] = []
        if let mixesSection = try await mixes {
            sections.append(mixesSection)
        }
        if let radiosSection = await artistRadios {
            sections.append(radiosSection)
        }
        self.logger.info("Radios page loaded: \(sections.count) sections")
        return HomeResponse(sections: sections)
    }

    /// YouTube Music's "Mixed for you" grid, the "More" behind the home feed's mix shelf.
    private static let mixedForYouBrowseId = "FEmusic_mixed_for_you"
    private static let mixedForYouParams = "ggMEgAKCBA%3D%3D"

    /// The account's own mixes, as one section.
    private func fetchPersonalMixes() async throws -> HomeSection? {
        let body: [String: Any] = [
            "browseId": Self.mixedForYouBrowseId,
            "params": Self.mixedForYouParams,
        ]
        let data = try await self.request("browse", body: body, ttl: APICache.TTL.home)

        // The grid has no header of its own; the page names it.
        let items = await JSONPayload(value: data).parseOffMain { payload in
            HomeResponseParser.parse(payload).sections.flatMap(\.items)
        }
            .filter { item in
                // Liked Music is an auto playlist, not a mix.
                guard case let .playlist(playlist) = item else { return true }
                return playlist.normalizedId != "LM"
            }
        guard !items.isEmpty else { return nil }

        let title = String(localized: "Mixed for you")
        return HomeSection(
            id: ParsingHelpers.stableId(title: title, components: items.first?.id ?? ""),
            title: title,
            items: items
        )
    }

    /// Radio stations for the artists in the account's library.
    ///
    /// Best-effort: an empty library answers without the section, and a failure here must not blank
    /// the mixes above it.
    private func fetchArtistRadios() async -> HomeSection? {
        do {
            let data = try await self.request(
                "browse",
                body: ["browseId": "FEmusic_library_corpus_track_artists"],
                ttl: APICache.TTL.library
            )
            let items = await JSONPayload(value: data).parseOffMain { payload in
                RadioParser.parseArtistRadios(payload)
            }
            guard !items.isEmpty else { return nil }

            let title = String(localized: "Artist radios")
            return HomeSection(
                id: ParsingHelpers.stableId(title: title, components: items.first?.id ?? ""),
                title: title,
                items: items
            )
        } catch {
            self.logger.warning("Radios: artist radios unavailable: \(error.localizedDescription)")
            return nil
        }
    }

    /// Fetches the moods and genres page content (initial sections only for fast display).
    func getMoodsAndGenres() async throws -> HomeResponse {
        try await self.fetchPaginatedContent(type: .moodsAndGenres)
    }

    /// Fetches the next batch of moods and genres sections via continuation.
    func getMoodsAndGenresContinuation() async throws -> [HomeSection]? {
        try await self.fetchContinuation(type: .moodsAndGenres)
    }

    /// Whether more moods and genres sections are available to load.
    var hasMoreMoodsAndGenresSections: Bool {
        self.hasMoreSections(for: .moodsAndGenres)
    }

    /// Fetches the new releases page content (initial sections only for fast display).
    func getNewReleases() async throws -> HomeResponse {
        try await self.fetchPaginatedContent(type: .newReleases)
    }

    /// Fetches the next batch of new releases sections via continuation.
    func getNewReleasesContinuation() async throws -> [HomeSection]? {
        try await self.fetchContinuation(type: .newReleases)
    }

    /// Whether more new releases sections are available to load.
    var hasMoreNewReleasesSections: Bool {
        self.hasMoreSections(for: .newReleases)
    }

    /// Fetches the history page content (initial sections only for fast display).
    /// No cache — history changes with every song played.
    func getHistory() async throws -> HomeResponse {
        try await self.fetchPaginatedContent(type: .history, ttl: nil)
    }

    /// Fetches the next batch of history sections via continuation.
    func getHistoryContinuation() async throws -> [HomeSection]? {
        try await self.fetchContinuation(type: .history)
    }

    /// Whether more history sections are available to load.
    var hasMoreHistorySections: Bool {
        self.hasMoreSections(for: .history)
    }

    /// Fetches the podcasts page content (initial sections only for fast display).
    func getPodcasts() async throws -> [PodcastSection] {
        self.logger.info("Fetching podcasts page")

        let body: [String: Any] = [
            "browseId": PaginatedContentType.home.rawValue,
            "params": Self.podcastsBrowseParams,
        ]

        let data = try await request("browse", body: body, ttl: APICache.TTL.home)
        let (sections, token) = await JSONPayload(value: data).parseOffMain { payload in
            (PodcastParser.parseDiscovery(payload), HomeResponseParser.extractContinuationToken(from: payload))
        }

        // Store continuation token for progressive loading
        self.continuationTokens[.podcasts] = token

        let hasMore = token != nil
        self.logger.info("Podcasts page loaded: \(sections.count) initial sections, hasMore: \(hasMore)")
        return sections
    }

    /// Fetches the next batch of podcasts sections via continuation.
    func getPodcastsContinuation() async throws -> [PodcastSection]? {
        guard let token = continuationTokens[.podcasts] else {
            self.logger.debug("No podcasts continuation token available")
            return nil
        }

        self.logger.info("Fetching podcasts continuation")

        do {
            let continuationData = try await requestContinuation(token)
            let (additionalSections, nextToken) = await JSONPayload(value: continuationData).parseOffMain { payload in
                (
                    PodcastParser.parseContinuation(payload),
                    HomeResponseParser.extractContinuationTokenFromContinuation(payload)
                )
            }
            self.continuationTokens[.podcasts] = nextToken
            let hasMore = self.continuationTokens[.podcasts] != nil

            self.logger.info("Podcasts continuation loaded: \(additionalSections.count) sections, hasMore: \(hasMore)")
            return additionalSections
        } catch {
            self.logger.warning("Failed to fetch podcasts continuation: \(error.localizedDescription)")
            self.continuationTokens[.podcasts] = nil
            throw error
        }
    }

    /// Whether more podcasts sections are available to load.
    var hasMorePodcastsSections: Bool {
        self.hasMoreSections(for: .podcasts)
    }

    /// Fetches details for a podcast show including its episodes.
    func getPodcastShow(browseId: String) async throws -> PodcastShowDetail {
        self.logger.info("Fetching podcast show: \(browseId)")

        let body: [String: Any] = [
            "browseId": browseId,
        ]

        let data = try await request("browse", body: body, ttl: APICache.TTL.playlist)

        let showDetail = await JSONPayload(value: data).parseOffMain { payload in
            PodcastParser.parseShowDetail(payload, showId: browseId)
        }

        self.logger.info("Parsed podcast show '\(showDetail.show.title)' with \(showDetail.episodes.count) episodes")
        return showDetail
    }

    /// Fetches more episodes for a podcast show via continuation.
    func getPodcastEpisodesContinuation(token: String) async throws -> PodcastEpisodesContinuation {
        self.logger.info("Fetching more podcast episodes via continuation")

        let data = try await requestContinuation(token, ttl: APICache.TTL.playlist)
        let continuation = await JSONPayload(value: data).parseOffMain { payload in
            PodcastParser.parseEpisodesContinuation(payload)
        }

        self.logger.info("Parsed \(continuation.episodes.count) more episodes")
        return continuation
    }

    /// Makes a continuation request for browse endpoints.
    private func requestContinuation(_ token: String, ttl: TimeInterval? = APICache.TTL.home) async throws -> [String: Any] {
        let body: [String: Any] = [
            "continuation": token,
        ]
        return try await self.request("browse", body: body, ttl: ttl)
    }

    /// Makes a continuation request for next/queue endpoints.
    private func requestContinuation(_ token: String, body additionalBody: [String: Any]) async throws -> [String: Any] {
        var body = additionalBody
        body["continuation"] = token
        return try await self.request("next", body: body)
    }

    /// Searches for content.
    func search(query: String) async throws -> SearchResponse {
        self.logger.info("Searching for: \(query)")

        let body: [String: Any] = [
            "query": query,
        ]

        let data = try await request("search", body: body, ttl: APICache.TTL.search)
        try self.validateSearchResponse(data, query: query)
        let response = await JSONPayload(value: data).parseOffMain { payload in
            SearchResponseParser.parse(payload)
        }
        self.logger.info("Search found \(response.songs.count) songs, \(response.albums.count) albums, \(response.artists.count) artists, \(response.playlists.count) playlists")
        return response
    }

    /// Searches for songs only (filtered search).
    func searchSongs(query: String) async throws -> [Song] {
        self.logger.info("Searching songs only for: \(query)")

        // YouTube Music API params for songs filter
        // Derived from: EgWKAQ (filtered) + II (songs) + AWoMEA4QChADEAQQCRAF (no spelling correction)
        let songsFilterParams = "EgWKAQIIAWoMEA4QChADEAQQCRAF"

        let body: [String: Any] = [
            "query": query,
            "params": songsFilterParams,
        ]

        let data = try await request("search", body: body, ttl: APICache.TTL.search)
        try self.validateSearchResponse(data, query: query)
        let songs = await JSONPayload(value: data).parseOffMain { payload in
            SearchResponseParser.parseSongsOnly(payload)
        }
        self.logger.info("Songs search found \(songs.count) songs")
        return songs
    }

    // MARK: - Filtered Search with Pagination

    /// Filter params for YouTube Music search.
    /// Pattern: EgWKAQ (base) + filter code + AWoMEA4QChADEAQQCRAF (no spelling correction)
    private enum SearchFilterParams {
        static let songs = "EgWKAQIIAWoMEA4QChADEAQQCRAF"
        static let albums = "EgWKAQIYAWoMEA4QChADEAQQCRAF"
        static let artists = "EgWKAQIgAWoMEA4QChADEAQQCRAF"
        static let playlists = "EgWKAQIoAWoMEA4QChADEAQQCRAF"
        /// Featured playlists (first-party YouTube Music curated playlists)
        static let featuredPlaylists = "EgeKAQQoADgBagwQDhAKEAMQBBAJEAU="
        /// Community playlists (user-created playlists)
        static let communityPlaylists = "EgeKAQQoAEABagwQDhAKEAMQBBAJEAU="
        /// Podcasts (podcast shows)
        static let podcasts = "EgWKAQJQAWoQEBAQCRAEEAMQBRAKEBUQEQ%3D%3D"
    }

    /// Continuation token for filtered search pagination.
    private var searchContinuationToken: String?

    /// Whether more search results are available to load.
    var hasMoreSearchResults: Bool {
        self.searchContinuationToken != nil
    }

    /// Searches one filter's results.
    ///
    /// The six filtered searches were one request with a different `params` value and a different
    /// parse each; the filter names both. `All` and `Songs` are the two searches that are not filtered
    /// and keep their own implementations.
    func search(query: String, filter: SearchFilter) async throws -> SearchResponse {
        switch filter {
        case .all:
            return try await self.search(query: query)
        case .songs:
            return try await self.searchSongsWithPagination(query: query)
        case .albums:
            return try await self.filteredSearch(query: query, params: SearchFilterParams.albums) { data in
                let (albums, token) = SearchResponseParser.parseAlbumsOnly(data)
                return SearchResponse(songs: [], albums: albums, artists: [], playlists: [], continuationToken: token)
            }
        case .artists:
            return try await self.filteredSearch(query: query, params: SearchFilterParams.artists) { data in
                let (artists, token) = SearchResponseParser.parseArtistsOnly(data)
                return SearchResponse(songs: [], albums: [], artists: artists, playlists: [], continuationToken: token)
            }
        case .featuredPlaylists:
            return try await self.filteredSearch(query: query, params: SearchFilterParams.featuredPlaylists) { data in
                let (playlists, token) = SearchResponseParser.parsePlaylistsOnly(data)
                return SearchResponse(songs: [], albums: [], artists: [], playlists: playlists, continuationToken: token)
            }
        case .communityPlaylists:
            return try await self.filteredSearch(query: query, params: SearchFilterParams.communityPlaylists) { data in
                let (playlists, token) = SearchResponseParser.parsePlaylistsOnly(data)
                return SearchResponse(songs: [], albums: [], artists: [], playlists: playlists, continuationToken: token)
            }
        case .podcasts:
            return try await self.filteredSearch(query: query, params: SearchFilterParams.podcasts) { data in
                let (podcastShows, token) = SearchResponseParser.parsePodcastsOnly(data)
                return SearchResponse(
                    songs: [],
                    albums: [],
                    artists: [],
                    playlists: [],
                    podcastShows: podcastShows,
                    continuationToken: token
                )
            }
        }
    }

    /// One filtered search: the `params` value picks the result kind, and `parse` reads it back.
    private func filteredSearch(
        query: String,
        params: String,
        parse: @Sendable @escaping ([String: Any]) -> SearchResponse
    ) async throws -> SearchResponse {
        self.logger.info("Searching with a filter for: \(query)")

        let body: [String: Any] = [
            "query": query,
            "params": params,
        ]

        let data = try await self.request("search", body: body, ttl: APICache.TTL.search)
        try self.validateSearchResponse(data, query: query)

        let response = await JSONPayload(value: data).parseOffMain(parse)
        self.searchContinuationToken = response.continuationToken
        return response
    }


    /// Searches for songs only with pagination support.
    func searchSongsWithPagination(query: String) async throws -> SearchResponse {
        self.logger.info("Searching songs with pagination for: \(query)")

        let body: [String: Any] = [
            "query": query,
            "params": SearchFilterParams.songs,
        ]

        let data = try await request("search", body: body, ttl: APICache.TTL.search)
        try self.validateSearchResponse(data, query: query)
        let (songs, token) = await JSONPayload(value: data).parseOffMain { payload in
            SearchResponseParser.parseSongsWithContinuation(payload)
        }
        self.searchContinuationToken = token

        self.logger.info("Songs search found \(songs.count) songs, hasMore: \(token != nil)")
        return SearchResponse(songs: songs, albums: [], artists: [], playlists: [], continuationToken: token)
    }

    /// Fetches the next batch of search results via continuation.
    /// Returns nil if no more results are available.
    func getSearchContinuation() async throws -> SearchResponse? {
        guard let token = searchContinuationToken else {
            self.logger.debug("No search continuation token available")
            return nil
        }

        self.logger.info("Fetching search continuation")

        do {
            let continuationData = try await requestContinuation(token, ttl: nil)
            let response = await JSONPayload(value: continuationData).parseOffMain { payload in
                SearchResponseParser.parseContinuation(payload)
            }
            self.searchContinuationToken = response.continuationToken

            self.logger.info("Search continuation loaded: \(response.allItems.count) items, hasMore: \(response.hasMore)")
            return response
        } catch {
            self.logger.warning("Failed to fetch search continuation: \(error.localizedDescription)")
            self.searchContinuationToken = nil
            throw error
        }
    }

    /// Clears the search continuation token.
    func clearSearchContinuation() {
        self.searchContinuationToken = nil
    }

    /// Clears cached continuation/session state when switching accounts.
    func resetSessionStateForAccountSwitch() {
        self.logger.info("Resetting client session state for account switch")
        self.continuationTokens.removeAll()
        self.searchContinuationToken = nil
        self.playlistContinuationToken = nil
        self.playlistRecommendationsToken = nil
    }

    /// Fetches search suggestions for autocomplete.
    func getSearchSuggestions(query: String) async throws -> [SearchSuggestion] {
        guard !query.isEmpty else {
            return []
        }

        self.logger.debug("Fetching search suggestions for: \(query)")

        let body: [String: Any] = [
            "input": query,
        ]

        // No caching for suggestions - they're ephemeral
        let data = try await request("music/get_search_suggestions", body: body)
        let suggestions = await JSONPayload(value: data).parseOffMain { payload in
            SearchSuggestionsParser.parse(payload)
        }
        self.logger.debug("Found \(suggestions.count) suggestions")
        return suggestions
    }

    /// Fetches the user's library playlists.
    func getLibraryPlaylists() async throws -> [Playlist] {
        self.logger.info("Fetching library playlists")

        let body: [String: Any] = [
            "browseId": "FEmusic_liked_playlists",
        ]

        let data = try await request("browse", body: body, ttl: APICache.TTL.library)
        let playlists = await JSONPayload(value: data).parseOffMain { payload in
            PlaylistParser.parseLibraryPlaylists(payload)
        }
        self.logger.info("Parsed \(playlists.count) library playlists")
        return playlists
    }

    /// Fetches the user's library content including playlists, artists, and podcast shows.
    func getLibraryContent() async throws -> PlaylistParser.LibraryContent {
        self.logger.info("Fetching library content")

        let landingData = try await self.request(
            "browse",
            body: ["browseId": "FEmusic_library_landing"],
            ttl: APICache.TTL.library
        )

        // Past the landing there are two independent requests. Albums depends on nothing, so it
        // starts alongside the artists lookup instead of waiting a round trip behind it.
        async let albums = self.fetchLibraryAlbums()
        let landingContent = await JSONPayload(value: landingData).parseOffMain { payload in
            PlaylistParser.parseLibraryContent(payload)
        }
        let (artists, artistsSource) = try await self.fetchLibraryArtists(fallback: landingContent.artists)
        let resolvedAlbums = await albums
        let content = PlaylistParser.LibraryContent(
            playlists: Self.mergingLibraryItems(landingContent.playlists + resolvedAlbums),
            artists: artists,
            podcastShows: landingContent.podcastShows,
            artistsSource: artistsSource
        )

        self.logger.info(
            "Parsed \(content.playlists.count) library playlists, \(content.artists.count) artists, and \(content.podcastShows.count) podcasts"
        )
        return content
    }

    /// Fetches the account's saved albums.
    ///
    /// The landing does not carry them: saved albums live behind their own filter
    /// (`FEmusic_liked_albums`), the way followed artists have theirs, so a library built only from
    /// the landing loses every album the account saved — including one just added, which made "Add
    /// to Library" look like it undid itself on the next refresh. Failures are non-fatal: a library
    /// without its albums is still a library.
    private func fetchLibraryAlbums() async -> [Playlist] {
        do {
            let albumsData = try await self.request(
                "browse",
                body: ["browseId": "FEmusic_liked_albums"],
                ttl: APICache.TTL.library
            )

            let playlists = await JSONPayload(value: albumsData).parseOffMain { payload in
                PlaylistParser.parseLibraryContent(payload).playlists
            }
            return playlists.filter(\.isAlbum)
        } catch {
            self.logger.warning("Library albums endpoint failed, continuing without albums: \(error.localizedDescription)")
            return []
        }
    }

    /// Merges library items into one list, one entry per normalized playlist ID. The landing and the
    /// albums filter can name the same album, and the same item must not be listed twice.
    private static func mergingLibraryItems(_ items: [Playlist]) -> [Playlist] {
        var seenIds: Set<String> = []
        return items.filter { seenIds.insert($0.normalizedId).inserted }
    }

    /// Fetches followed artists with graceful fallback to the library landing preview.
    private func fetchLibraryArtists(
        fallback fallbackArtists: [Artist]
    ) async throws -> ([Artist], PlaylistParser.LibraryArtistsSource) {
        do {
            let artistsData = try await self.request(
                "browse",
                body: [
                    "browseId": "FEmusic_library_corpus_artists",
                    "params": "ggMCCAU=",
                ],
                ttl: APICache.TTL.library
            )
            let artists = await JSONPayload(value: artistsData).parseOffMain { payload in
                PlaylistParser.parseLibraryArtists(payload)
            }

            if !artists.isEmpty {
                return (artists, .dedicated)
            }

            self.logger.warning("Library corpus artists endpoint returned no artists, falling back to landing preview")
        } catch {
            self.logger.warning("Library corpus artists endpoint failed, falling back to landing preview: \(error.localizedDescription)")
        }

        return (fallbackArtists, .landingFallback)
    }

    // MARK: - Playlist with Pagination

    /// Continuation token for playlist tracks pagination.
    private var playlistContinuationToken: String?

    /// Continuation token for the recommendation section that follows a playlist's tracks.
    private var playlistRecommendationsToken: String?

    /// Whether more playlist tracks are available to load.
    var hasMorePlaylistTracks: Bool {
        self.playlistContinuationToken != nil
    }

    /// Fetches playlist details including tracks with pagination support.
    func getPlaylist(id: String) async throws -> PlaylistTracksResponse {
        self.logger.info("Fetching playlist: \(id)")

        // Playlist pages are browsed under `VL` + the playlist's ID, and that includes a mix
        // (`RDTMAK…`) and a station (`RDEM…`, `RDAMVM…`): browsed raw, an `RD…` ID answers HTTP 400.
        // An album page (`MPREb_…`), its audio playlist (`OLAK5uy_…`) and a channel (`UC…`) are
        // browsed by their own spelling.
        let browseId: String = if id.hasPrefix("VL") || id.hasPrefix("OLAK") || id.hasPrefix("MPRE") || id.hasPrefix("UC") {
            id
        } else {
            "VL\(id)"
        }

        let body: [String: Any] = [
            "browseId": browseId,
        ]

        let data = try await request("browse", body: body, ttl: APICache.TTL.playlist)

        let response = await JSONPayload(value: data).parseOffMain { payload in
            PlaylistParser.parsePlaylistWithContinuation(payload, playlistId: id)
        }

        // Store continuation tokens for pagination. Tracks and recommendations are separate: the
        // section that follows the playlist's shelf is not part of the playlist.
        self.playlistContinuationToken = response.continuationToken
        self.playlistRecommendationsToken = response.recommendationsToken
        let hasMore = response.hasMore

        self.logger.info("Parsed playlist '\(response.detail.title)' with \(response.detail.tracks.count) tracks, hasMore: \(hasMore)")
        return response
    }

    /// Fetches an album page: its title, credits and tracks.
    ///
    /// Reads the page without storing a continuation token: this is used from the background (see
    /// `TrackAlbumResolver`), and writing that state would hand the playlist page on screen another
    /// list's pagination.
    func getAlbumPage(albumId: String) async throws -> PlaylistDetail {
        self.logger.info("Fetching album page: \(albumId)")

        let data = try await request("browse", body: ["browseId": albumId], ttl: APICache.TTL.playlist)
        let detail = await JSONPayload(value: data).parseOffMain { payload in
            PlaylistParser.parsePlaylistWithContinuation(payload, playlistId: albumId).detail
        }
        self.logger.info("Parsed album '\(detail.title)' with \(detail.tracks.count) tracks")
        return detail
    }

    /// Fetches all tracks for a playlist using the queue endpoint.
    /// This returns all tracks in a single request without pagination.
    /// More reliable for radio playlists (RDCLAK prefix) where continuation doesn't work correctly.
    func getPlaylistAllTracks(playlistId: String) async throws -> [Song] {
        // Strip VL prefix if present since get_queue uses raw playlist ID
        let rawPlaylistId: String = if playlistId.hasPrefix("VL") {
            String(playlistId.dropFirst(2))
        } else {
            playlistId
        }

        self.logger.info("Fetching all playlist tracks via queue: \(rawPlaylistId)")

        let body: [String: Any] = [
            "playlistId": rawPlaylistId,
        ]

        // No caching for queue endpoint - we want fresh results each time
        let data = try await request("music/get_queue", body: body, ttl: nil)

        let tracks = await JSONPayload(value: data).parseOffMain { payload in
            PlaylistParser.parseQueueTracks(payload)
        }
        self.logger.info("Fetched \(tracks.count) tracks from queue endpoint")

        return tracks
    }

    /// Fetches the next batch of playlist tracks via continuation.
    /// Returns nil if no more tracks are available.
    func getPlaylistContinuation() async throws -> PlaylistContinuationResponse? {
        guard let token = playlistContinuationToken else {
            self.logger.debug("No playlist continuation token available")
            return nil
        }

        self.logger.info("Fetching playlist continuation")

        do {
            let continuationData = try await requestContinuation(token)
            let response = await JSONPayload(value: continuationData).parseOffMain { payload in
                PlaylistParser.parsePlaylistContinuation(payload)
            }
            self.playlistContinuationToken = response.continuationToken
            let hasMore = response.hasMore

            self.logger.info("Playlist continuation loaded: \(response.tracks.count) tracks, hasMore: \(hasMore)")
            return response
        } catch {
            self.logger.warning("Failed to fetch playlist continuation: \(error.localizedDescription)")
            self.playlistContinuationToken = nil
            throw error
        }
    }

    /// Fetches the recommendation section that follows a playlist's tracks.
    /// Returns nil when the page advertised no further section.
    func getPlaylistRecommendationsContinuation() async throws -> PlaylistContinuationResponse? {
        guard let token = playlistRecommendationsToken else {
            self.logger.debug("No playlist recommendations continuation token available")
            return nil
        }

        self.logger.info("Fetching playlist recommendations continuation")

        do {
            let continuationData = try await requestContinuation(token)
            let response = await JSONPayload(value: continuationData).parseOffMain { payload in
                PlaylistParser.parsePlaylistContinuation(payload)
            }
            self.playlistRecommendationsToken = response.continuationToken

            self.logger.info("Playlist recommendations loaded: \(response.tracks.count) songs, hasMore: \(response.hasMore)")
            return response
        } catch {
            self.logger.warning("Failed to fetch playlist recommendations: \(error.localizedDescription)")
            self.playlistRecommendationsToken = nil
            throw error
        }
    }

    /// Fetches artist details including their songs and albums.
    func getArtist(id: String) async throws -> ArtistDetail {
        self.logger.info("Fetching artist: \(id)")

        let body: [String: Any] = [
            "browseId": id,
        ]

        let data = try await request("browse", body: body, ttl: APICache.TTL.artist)

        let topKeys = Array(data.keys)
        self.logger.debug("Artist response top-level keys: \(topKeys)")

        var detail = await JSONPayload(value: data).parseOffMain { payload in
            ArtistParser.parseArtistDetail(payload, artistId: id)
        }

        // Artist page top songs don't include duration — fetch via queue endpoint (best-effort)
        let songsNeedingDuration = detail.songs.filter { $0.duration == nil }
        if !songsNeedingDuration.isEmpty {
            do {
                let durations = try await self.fetchSongDurations(videoIds: songsNeedingDuration.map(\.videoId))
                // A copy through `withDuration`, never a freshly built row: the page's own columns (its
                // play counts) have to survive the lookup, and a hand-written initializer here silently
                // dropped them for every artist whose songs carry no length.
                let enrichedSongs = detail.songs.map { song -> Song in
                    if song.duration == nil, let duration = durations[song.videoId] {
                        return song.withDuration(duration)
                    }
                    return song
                }
                detail = ArtistDetail(
                    artist: detail.artist,
                    description: detail.description,
                    songs: enrichedSongs,
                    albums: detail.albums,
                    singles: detail.singles,
                    episodes: detail.episodes,
                    playlistsByArtist: detail.playlistsByArtist,
                    relatedArtists: detail.relatedArtists,
                    podcasts: detail.podcasts,
                    moreEndpoints: detail.moreEndpoints,
                    thumbnailURL: detail.thumbnailURL,
                    channelId: detail.channelId,
                    isSubscribed: detail.isSubscribed,
                    subscriberCount: detail.subscriberCount,
                    monthlyListeners: detail.monthlyListeners,
                    hasMoreSongs: detail.hasMoreSongs,
                    songsBrowseId: detail.songsBrowseId,
                    songsParams: detail.songsParams,
                    mixPlaylistId: detail.mixPlaylistId,
                    mixVideoId: detail.mixVideoId
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                self.logger.debug("Best-effort duration fetch failed: \(error.localizedDescription)")
            }
        }

        self.logger.info("Parsed artist '\(detail.artist.name)' with \(detail.songs.count) songs and \(detail.albums.count) albums")
        return detail
    }

    /// Fetches durations for a batch of video IDs using the queue endpoint.
    private func fetchSongDurations(videoIds: [String]) async throws -> [String: TimeInterval] {
        guard !videoIds.isEmpty else { return [:] }

        let body: [String: Any] = [
            "videoIds": videoIds,
        ]

        let data = try await request("music/get_queue", body: body, ttl: APICache.TTL.artist)
        let durations = await JSONPayload(value: data).parseOffMain { payload in
            Self.parseSongDurations(from: payload)
        }

        self.logger.debug("Fetched durations for \(durations.count)/\(videoIds.count) songs")
        return durations
    }

    /// Reads each queue entry's length out of a `music/get_queue` response.
    private nonisolated static func parseSongDurations(from data: [String: Any]) -> [String: TimeInterval] {
        var durations: [String: TimeInterval] = [:]
        if let queueDatas = data["queueDatas"] as? [[String: Any]] {
            for queueData in queueDatas {
                guard let content = queueData["content"] as? [String: Any] else { continue }
                // Handle both direct and wrapped renderer structures
                let renderer: [String: Any]? = if let direct = content["playlistPanelVideoRenderer"] as? [String: Any] {
                    direct
                } else if let wrapper = content["playlistPanelVideoWrapperRenderer"] as? [String: Any],
                          let primary = wrapper["primaryRenderer"] as? [String: Any],
                          let wrapped = primary["playlistPanelVideoRenderer"] as? [String: Any]
                {
                    wrapped
                } else {
                    nil
                }
                if let renderer,
                   let videoId = renderer["videoId"] as? String,
                   let lengthText = renderer["lengthText"] as? [String: Any],
                   let runs = lengthText["runs"] as? [[String: Any]],
                   let durationText = runs.first?["text"] as? String,
                   let duration = ParsingHelpers.parseDuration(durationText)
                {
                    durations[videoId] = duration
                }
            }
        }
        return durations
    }

    /// Fetches all songs for an artist using the songs browse endpoint.
    func getArtistSongs(browseId: String, params: String?) async throws -> [Song] {
        self.logger.info("Fetching artist songs: \(browseId)")

        var body: [String: Any] = [
            "browseId": browseId,
        ]

        if let params {
            body["params"] = params
        }

        let data = try await request("browse", body: body, ttl: APICache.TTL.artist)

        let songs = await JSONPayload(value: data).parseOffMain { payload in
            ArtistParser.parseArtistSongs(payload)
        }
        self.logger.info("Parsed \(songs.count) artist songs")
        return songs
    }

    /// Fetches an artist's full discography (`MUSIC_PAGE_TYPE_ARTIST_DISCOGRAPHY`).
    func getArtistDiscography(browseId: String, params: String?) async throws -> [Album] {
        self.logger.info("Fetching artist discography: \(browseId)")

        var body: [String: Any] = [
            "browseId": browseId,
        ]
        if let params {
            body["params"] = params
        }

        let data = try await request("browse", body: body, ttl: APICache.TTL.artist)
        let albums = await JSONPayload(value: data).parseOffMain { payload in
            ArtistParser.parseArtistDiscography(payload)
        }
        self.logger.info("Parsed \(albums.count) discography albums")
        return albums
    }

    /// Fetches a filtered artist-page subset (`MUSIC_PAGE_TYPE_ARTIST`) — the
    /// full Latest-episodes listing behind a shelf's "See all". The
    /// authenticated response is a single `gridRenderer` of
    /// `musicMultiRowListItemRenderer` items (including live streams).
    func getArtistEpisodesList(browseId: String, params: String?) async throws -> [ArtistEpisode] {
        self.logger.info("Fetching artist episodes list: \(browseId)")

        var body: [String: Any] = [
            "browseId": browseId,
        ]
        if let params {
            body["params"] = params
        }

        let data = try await request("browse", body: body, ttl: APICache.TTL.artist)
        let episodes = await JSONPayload(value: data).parseOffMain { payload in
            ArtistParser.parseArtistEpisodesGrid(payload)
        }
        self.logger.info("Parsed \(episodes.count) episodes")
        return episodes
    }

    // MARK: - Lyrics

    /// Fetches lyrics for a song by video ID.
    /// - Parameter videoId: The video ID of the song
    /// - Returns: Lyrics if available, or Lyrics.unavailable if not
    func getLyrics(videoId: String) async throws -> Lyrics {
        self.logger.info("Fetching lyrics for: \(videoId)")

        // Step 1: Get the lyrics browse ID from the "next" endpoint
        let nextBody: [String: Any] = [
            "videoId": videoId,
            "enablePersistentPlaylistPanel": true,
            "isAudioOnly": true,
            "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
        ]

        let nextData = try await request("next", body: nextBody)

        let lyricsBrowseId = await JSONPayload(value: nextData).parseOffMain { payload in
            LyricsParser.extractLyricsBrowseId(from: payload)
        }
        guard let lyricsBrowseId else {
            self.logger.info("No lyrics available for: \(videoId)")
            return .unavailable
        }

        // Step 2: Fetch the actual lyrics using the browse ID
        let browseBody: [String: Any] = [
            "browseId": lyricsBrowseId,
        ]

        let browseData = try await request("browse", body: browseBody, ttl: APICache.TTL.lyrics)
        let lyrics = await JSONPayload(value: browseData).parseOffMain { payload in
            LyricsParser.parse(from: payload)
        }
        self.logger.info("Fetched lyrics for \(videoId): \(lyrics.isAvailable ? "available" : "unavailable")")
        return lyrics
    }

    // MARK: - Podcast Transcript

    /// Fetches the timed transcript of a podcast episode.
    ///
    /// The episode's caption track comes from the `player` endpoint with the mobile client
    /// identity (YouTube Music's own client is not served caption tracks), and the track's
    /// timed-text URL then provides the text and timings.
    /// - Parameters:
    ///   - videoId: The video ID of the podcast episode.
    ///   - preferredLanguageCode: Language to prefer; defaults to the app's current language.
    /// - Returns: A timed transcript, or `.unavailable` when the episode has no caption track.
    func getPodcastTranscript(
        videoId: String,
        preferredLanguageCode: String? = nil
    ) async throws -> PodcastTranscript {
        self.logger.info("Fetching podcast transcript for: \(videoId)")

        let languageCode = preferredLanguageCode ?? Self.currentLanguageCode()
        let playerResponse = try await self.requestWithMobileClient(
            "player",
            body: [
                "videoId": videoId,
                "contentCheckOk": true,
                "racyCheckOk": true,
            ]
        )

        // Chapters ride along with the same player response: the episode description carries the
        // creator's timestamped chapter lines.
        let (chapters, tracks) = await JSONPayload(value: playerResponse).parseOffMain { payload in
            (
                PodcastTranscriptParser.parseChapters(from: payload),
                PodcastTranscriptParser.parseCaptionTracks(from: payload)
            )
        }
        guard let track = PodcastTranscriptParser.selectTrack(tracks, preferredLanguageCode: languageCode),
              let timedTextURL = PodcastTranscriptParser.timedTextURL(for: track)
        else {
            self.logger.info("No caption track available for: \(videoId)")
            return .unavailable
        }

        let timedText = try await Self.fetchTimedText(timedTextURL, session: self.session)
        let lines = await runOffMain {
            PodcastTranscriptParser.mergeParagraphs(
                from: PodcastTranscriptParser.parseTimedTextJSON(timedText)
            )
        }

        guard !lines.isEmpty else {
            self.logger.info("Caption track for \(videoId) contained no usable text")
            return .unavailable
        }

        self.logger.info(
            "Podcast transcript for \(videoId): \(lines.count) paragraph(s), \(chapters.count) chapter(s), language: \(track.languageCode)"
        )
        return PodcastTranscript(
            lines: lines,
            chapters: chapters,
            languageCode: track.languageCode,
            isAutoGenerated: track.isAutoGenerated
        )
    }

    /// Language code to prefer when picking a caption track.
    private static func currentLanguageCode() -> String? {
        Locale.current.language.languageCode?.identifier
    }

    // MARK: - Audio Stream

    /// Fetches the directly playable audio-only stream URL of a track, for vocal separation.
    ///
    /// The mobile client identity answers with plain `url` audio/mp4 formats; the web client's
    /// formats carry a `signatureCipher` that would need JavaScript to resolve, so this request is
    /// made without account cookies and every request is unauthenticated.
    func getAudioStreamURL(videoId: String) async throws -> URL {
        let body: [String: Any] = [
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        let playerResponse = try await self.requestWithMobileClient("player", body: body)
        // The visionOS client needs the visitor data from a first response, and its URL serves the
        // whole file. The mobile client's own URL is the fallback.
        let visitorData = (playerResponse["responseContext"] as? [String: Any])?["visitorData"] as? String
        if let visitorData,
           let visionResponse = try? await self.requestWithVisionOSClient(
               "player",
               body: body,
               visitorData: visitorData
           ),
           let format = await JSONPayload(value: visionResponse).parseOffMain({ VocalSeparationAudioSource.bestAudioFormat(in: $0) })
        {
            self.logger.info("Audio stream for \(videoId, privacy: .public): itag \(format.itag) (visionOS)")
            return format.url
        }
        let payload = JSONPayload(value: playerResponse)
        guard let format = await payload.parseOffMain({ VocalSeparationAudioSource.bestAudioFormat(in: $0) }) else {
            throw YTMusicError.unknown(message: "No audio stream is available for this track.")
        }
        self.logger.info("Audio stream for \(videoId, privacy: .public): itag \(format.itag)")
        return format.url
    }

    /// Performs a `youtubei` request with the visionOS client identity and no account cookies.
    private func requestWithVisionOSClient(
        _ endpoint: String,
        body: [String: Any],
        visitorData: String
    ) async throws -> [String: Any] {
        var fullBody = body
        fullBody["context"] = [
            "client": [
                "clientName": Self.visionOSClientName,
                "clientVersion": Self.visionOSClientVersion,
                "deviceMake": "Apple",
                "deviceModel": "RealityDevice17,1",
                "osName": "visionOS",
                "osVersion": "26.5.23O471",
                "hl": "en",
                "gl": "US",
                "visitorData": visitorData,
            ],
            "user": ["lockedSafetyMode": false],
        ]

        let urlString = "\(Self.baseURL)/\(endpoint)?key=\(Self.apiKey)&prettyPrint=false"
        guard let url = URL(string: urlString) else {
            throw YTMusicError.unknown(message: "Invalid URL: \(urlString)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.visionOSUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
        request.setValue("101", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(Self.visionOSClientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        request.httpBody = try JSONSerialization.data(withJSONObject: fullBody)

        switch try await Self.performNetworkRequest(request: request, session: self.session) {
        case let .success(payload):
            return payload.value
        case .parseError:
            throw YTMusicError.parseError(message: "Response is not a JSON object")
        case let .authError(statusCode):
            throw YTMusicError.apiError(message: "HTTP \(statusCode)", code: statusCode)
        case let .httpError(statusCode, reason):
            throw YTMusicError.apiError(message: Self.apiErrorMessage(statusCode: statusCode, reason: reason), code: statusCode)
        case let .networkError(error):
            throw YTMusicError.networkError(underlying: error)
        }
    }

    /// Performs a `youtubei` request with the mobile client identity.
    ///
    /// The mobile clients are not tied to the account context (and the endpoints that need them
    /// answer without it), so this request sends neither `buildContext()` nor the account cookies.
    private func requestWithMobileClient(_ endpoint: String, body: [String: Any]) async throws -> [String: Any] {
        var fullBody = body
        fullBody["context"] = [
            "client": [
                "clientName": Self.mobileClientName,
                "clientVersion": Self.mobileClientVersion,
                "hl": "en",
                "gl": "US",
            ],
            "user": ["lockedSafetyMode": false],
        ]

        let urlString = "\(Self.baseURL)/\(endpoint)?key=\(Self.apiKey)&prettyPrint=false"
        guard let url = URL(string: urlString) else {
            throw YTMusicError.unknown(message: "Invalid URL: \(urlString)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
        request.httpBody = try JSONSerialization.data(withJSONObject: fullBody)

        switch try await Self.performNetworkRequest(request: request, session: self.session) {
        case let .success(payload):
            return payload.value
        case .parseError:
            throw YTMusicError.parseError(message: "Response is not a JSON object")
        case let .authError(statusCode):
            // This request carries no account credentials, so a rejection here says nothing
            // about the session and must not sign the user out.
            self.logger.error("Mobile client request rejected: HTTP \(statusCode)")
            throw YTMusicError.apiError(message: "HTTP \(statusCode)", code: statusCode)
        case let .httpError(statusCode, reason):
            self.logger.error("Mobile client request failed: HTTP \(statusCode) \(reason, privacy: .public)")
            throw YTMusicError.apiError(message: Self.apiErrorMessage(statusCode: statusCode, reason: reason), code: statusCode)
        case let .networkError(error):
            throw YTMusicError.networkError(underlying: error)
        }
    }

    /// Downloads a caption track payload (timed text).
    nonisolated private static func fetchTimedText(_ url: URL, session: URLSession) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1

        guard (200 ... 299).contains(statusCode) else {
            throw YTMusicError.apiError(message: "Caption download failed", code: statusCode)
        }

        return data
    }

    // MARK: - Radio Queue

    /// Fetches a radio queue (similar songs) based on a video ID.
    /// Uses the "next" endpoint with a radio playlist ID (RDAMVM prefix).
    /// - Parameter videoId: The seed video ID to base the radio on
    /// - Returns: RadioQueueResult with the songs, an infinite-radio continuation token, and the
    ///   server's automix tuning row when it sends one
    func getRadioQueue(videoId: String) async throws -> RadioQueueResult {
        self.logger.info("Fetching radio queue for: \(videoId)")

        // Use RDAMVM prefix to request a radio mix based on the song
        let body: [String: Any] = [
            "videoId": videoId,
            "playlistId": "RDAMVM\(videoId)",
            "enablePersistentPlaylistPanel": true,
            "isAudioOnly": true,
            "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
        ]

        let data = try await request("next", body: body)
        let result = await JSONPayload(value: data).parseOffMain { payload in
            RadioQueueParser.parse(from: payload)
        }
        self.logger.info(
            "Fetched radio queue with \(result.songs.count) songs, \(result.tunerChips.count) tuner chips"
        )
        return result
    }

    /// Fetches an automix queue with the tuning described by one of the queue's tuner chips.
    ///
    /// The chip's watch endpoint names a different mix playlist plus opaque params; asking for it
    /// with the currently playing video seeds the tuned variant from the same track.
    /// - Parameters:
    ///   - playlistId: The tuned mix playlist ID from the chip.
    ///   - params: The chip's opaque tuning params.
    ///   - videoId: The video to seed the tuned mix from.
    /// - Returns: RadioQueueResult for the tuned queue.
    func getTunedMixQueue(playlistId: String, params: String?, videoId: String?) async throws -> RadioQueueResult {
        self.logger.info("Fetching tuned mix queue for playlist: \(playlistId)")

        var body: [String: Any] = [
            "playlistId": playlistId,
            "enablePersistentPlaylistPanel": true,
            "isAudioOnly": true,
            "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
        ]

        if let params {
            body["params"] = params
        }

        if let videoId {
            body["videoId"] = videoId
        }

        // No caching: each tuning is a fresh mix.
        let data = try await request("next", body: body, ttl: nil)
        let result = await JSONPayload(value: data).parseOffMain { payload in
            RadioQueueParser.parse(from: payload)
        }
        self.logger.info("Fetched tuned mix queue with \(result.songs.count) songs")
        return result
    }

    /// Fetches a mix queue from a playlist ID (e.g., artist mix "RDEM...").
    /// Uses the "next" endpoint with the provided playlist ID.
    /// - Parameters:
    ///   - playlistId: The mix playlist ID (e.g., "RDEM..." for artist mix)
    ///   - startVideoId: Optional starting video ID
    /// - Returns: RadioQueueResult with songs and continuation token for infinite mix
    func getMixQueue(playlistId: String, startVideoId: String?) async throws -> RadioQueueResult {
        self.logger.info("Fetching mix queue for playlist: \(playlistId)")

        var body: [String: Any] = [
            "playlistId": playlistId,
            "enablePersistentPlaylistPanel": true,
            "isAudioOnly": true,
            "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
        ]

        // Add video ID if provided to start at a specific track
        if let videoId = startVideoId {
            body["videoId"] = videoId
        }

        let data = try await request("next", body: body)
        let result = await JSONPayload(value: data).parseOffMain { payload in
            RadioQueueParser.parse(from: payload)
        }
        self.logger.info("Fetched mix queue with \(result.songs.count) songs, hasContinuation: \(result.continuationToken != nil)")
        return result
    }

    /// Fetches more songs for a mix queue using a continuation token.
    /// - Parameter continuationToken: The continuation token from a previous getMixQueue call
    /// - Returns: RadioQueueResult with additional songs and next continuation token
    func getMixQueueContinuation(continuationToken: String) async throws -> RadioQueueResult {
        self.logger.info("Fetching mix queue continuation")

        let body: [String: Any] = [
            "enablePersistentPlaylistPanel": true,
            "isAudioOnly": true,
        ]

        let data = try await requestContinuation(continuationToken, body: body)
        let result = await JSONPayload(value: data).parseOffMain { payload in
            RadioQueueParser.parseContinuation(from: payload)
        }
        self.logger.info("Fetched \(result.songs.count) more songs, hasContinuation: \(result.continuationToken != nil)")
        return result
    }

    // MARK: - Song Metadata

    /// Fetches full song metadata including feedbackTokens for library management.
    /// Uses the `next` endpoint to get track details with library status.
    /// - Parameter videoId: The video ID of the song
    /// - Returns: A Song with full metadata including feedbackTokens and inLibrary status
    func getSong(videoId: String) async throws -> Song {
        self.logger.info("Fetching song metadata: \(videoId)")

        // Use the "next" endpoint which returns track info with feedbackTokens
        let body: [String: Any] = [
            "videoId": videoId,
            "enablePersistentPlaylistPanel": true,
            "isAudioOnly": true,
            "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
        ]

        let data = try await request("next", body: body, ttl: APICache.TTL.songMetadata)
        let song = try await JSONPayload(value: data).parseOffMain { payload in
            try SongMetadataParser.parse(payload, videoId: videoId)
        }
        self.logger.info("Parsed song '\(song.title)' - inLibrary: \(song.isInLibrary ?? false), hasTokens: \(song.feedbackTokens != nil)")
        return song
    }

    // MARK: - Album Song Variants

    /// The song each music video of an album stands for.
    ///
    /// The album's queue names the song at each place in the entry's watch endpoint params, and the
    /// queue endpoint answers with that song's own entry (title, byline, length). The mapping is the
    /// API's own, so an album of videos can play as songs without a title search.
    /// - Parameter albumId: An album page ID (`MPREb_…`) or its audio playlist ID (`OLAK…`).
    /// - Returns: One variant per music video the album queue names a song for, in album order.
    func getAlbumSongVariants(albumId: String) async throws -> [AlbumSongVariant] {
        guard let playlistId = try await self.albumQueuePlaylistId(albumId: albumId) else {
            self.logger.info("Album \(albumId) names no audio playlist; its videos play as they are")
            return []
        }

        let links = try await self.albumSongLinks(playlistId: playlistId)
        guard !links.isEmpty else { return [] }

        let songs = try await self.songsInQueue(videoIds: links.map(\.songVideoId))
        let songsByVideoId = songs.reduce(into: [String: Song]()) { result, song in
            result[song.videoId] = song
        }

        let variants = links.compactMap { link -> AlbumSongVariant? in
            guard let song = songsByVideoId[link.songVideoId] else { return nil }
            return AlbumSongVariant(videoId: link.videoId, song: song)
        }
        self.logger.info(
            "Album \(albumId): \(variants.count) of \(links.count) music videos name their song"
        )
        return variants
    }

    /// The album's audio playlist ID, read from the canonical URL its page carries.
    private func albumQueuePlaylistId(albumId: String) async throws -> String? {
        let normalizedId = albumId.hasPrefix("VL") ? String(albumId.dropFirst(2)) : albumId
        if normalizedId.hasPrefix("OLAK") {
            return normalizedId
        }

        // The same read the album page makes, so this is the page's cached response.
        let data = try await self.request(
            "browse",
            body: ["browseId": normalizedId],
            ttl: APICache.TTL.playlist
        )
        return await JSONPayload(value: data).parseOffMain { payload in
            AlbumQueueParser.albumPlaylistId(inBrowse: payload)
        }
    }

    /// The music videos of an album queue and the songs the queue names for them.
    private func albumSongLinks(playlistId: String) async throws -> [AlbumSongLink] {
        let data = try await self.request(
            "next",
            body: [
                "playlistId": playlistId,
                "enablePersistentPlaylistPanel": true,
            ],
            ttl: APICache.TTL.playlist
        )
        return await JSONPayload(value: data).parseOffMain { payload in
            AlbumQueueParser.songLinks(in: payload)
        }
    }

    /// The queue entries of the songs themselves, one request for the whole album.
    private func songsInQueue(videoIds: [String]) async throws -> [Song] {
        guard !videoIds.isEmpty else { return [] }

        let data = try await self.request(
            "music/get_queue",
            body: ["videoIds": videoIds],
            ttl: APICache.TTL.playlist
        )
        return await JSONPayload(value: data).parseOffMain { payload in
            PlaylistParser.parseQueueTracks(payload)
        }
    }

    // MARK: - Mood/Genre Category

    /// Fetches content for a moods/genres category page.
    /// These are browse pages that return sections of songs/playlists, not playlist tracks.
    /// - Parameters:
    ///   - browseId: The browse ID (e.g., "FEmusic_moods_and_genres_category")
    ///   - params: Optional params for the category (extracted from navigation button)
    /// - Returns: HomeResponse with sections for the category
    func getMoodCategory(browseId: String, params: String?) async throws -> HomeResponse {
        self.logger.info("Fetching mood category: \(browseId)")

        var body: [String: Any] = [
            "browseId": browseId,
        ]

        if let params {
            body["params"] = params
        }

        let data = try await request("browse", body: body, ttl: APICache.TTL.home)
        let response = await JSONPayload(value: data).parseOffMain { payload in
            HomeResponseParser.parse(payload)
        }
        self.logger.info("Mood category loaded: \(response.sections.count) sections")
        return response
    }

    // MARK: - Account Management

    /// Fetches the list of available accounts (primary + brand accounts).
    /// Used for account switching functionality.
    /// - Returns: AccountsListResponse containing all available accounts
    /// - Throws: YTMusicError if not authenticated or request fails
    func fetchAccountsList() async throws -> AccountsListResponse {
        self.logger.info("Fetching accounts list")

        let data = try await request("account/accounts_list", body: [:])
        let response = await JSONPayload(value: data).parseOffMain { payload in
            AccountsListParser.parse(payload)
        }

        self.logger.info("Accounts list loaded: \(response.accounts.count) accounts")
        return response
    }

    // MARK: - Like/Library Actions

    /// Rates a song (like/dislike/indifferent).
    /// - Parameters:
    ///   - videoId: The video ID of the song to rate
    ///   - rating: The rating to apply (like, dislike, or indifferent to remove rating)
    func rateSong(videoId: String, rating: LikeStatus) async throws {
        self.logger.info("Rating song \(videoId) with \(rating.rawValue)")

        let body: [String: Any] = [
            "target": ["videoId": videoId],
        ]

        // Endpoint varies by rating type
        let endpoint = switch rating {
        case .like:
            "like/like"
        case .dislike:
            "like/dislike"
        case .indifferent:
            "like/removelike"
        }

        _ = try await self.request(endpoint, body: body)
        self.logger.info("Successfully rated song \(videoId)")

        // Invalidate mutation-affected caches in a single pass
        APICache.shared.invalidateMutationCaches()
    }

    /// Adds or removes a song from the user's library.
    /// - Parameter feedbackTokens: Tokens obtained from song metadata (use add token to add, remove token to remove)
    func editSongLibraryStatus(feedbackTokens: [String]) async throws {
        guard !feedbackTokens.isEmpty else {
            self.logger.warning("No feedback tokens provided for library edit")
            return
        }

        self.logger.info("Editing song library status with \(feedbackTokens.count) tokens")

        let body: [String: Any] = [
            "feedbackTokens": feedbackTokens,
        ]

        _ = try await self.request("feedback", body: body)
        self.logger.info("Successfully edited library status")

        // Invalidate mutation-affected caches in a single pass
        APICache.shared.invalidateMutationCaches()
    }

    /// Adds a playlist to the user's library using the like/like endpoint.
    /// This is equivalent to the "Add to Library" action in YouTube Music.
    /// - Parameter playlistId: The playlist ID to add to library
    func subscribeToPlaylist(playlistId: String) async throws {
        // The ID is logged publicly on purpose: a library write that fails with `HTTP 404` fails
        // because of the ID it was sent, and which ID that was has to be readable from a log after the
        // fact. Playlist IDs are public identifiers, and never a credential.
        self.logger.info("Adding playlist to library: \(playlistId, privacy: .public)")

        // Remove VL prefix if present for the API call
        let cleanId = playlistId.hasPrefix("VL") ? String(playlistId.dropFirst(2)) : playlistId

        let body: [String: Any] = [
            "target": ["playlistId": cleanId],
        ]

        _ = try await self.request("like/like", body: body)
        self.logger.info("Successfully added playlist \(playlistId) to library")

        // Invalidate library cache so UI updates
        APICache.shared.invalidate(matching: "browse:")
    }

    /// Removes a playlist from the user's library using the like/removelike endpoint.
    /// This is equivalent to the "Remove from Library" action in YouTube Music.
    /// - Parameter playlistId: The playlist ID to remove from library
    func unsubscribeFromPlaylist(playlistId: String) async throws {
        self.logger.info("Removing playlist from library: \(playlistId, privacy: .public)")

        // Remove VL prefix if present for the API call
        let cleanId = playlistId.hasPrefix("VL") ? String(playlistId.dropFirst(2)) : playlistId

        let body: [String: Any] = [
            "target": ["playlistId": cleanId],
        ]

        _ = try await self.request("like/removelike", body: body)
        self.logger.info("Successfully removed playlist \(playlistId) from library")

        // Invalidate library cache so UI updates
        APICache.shared.invalidate(matching: "browse:")
    }

    /// Fetches playlist targets for the Add-to-Playlist flow.
    func getAddToPlaylistEntries(videoId: String) async throws -> [AddToPlaylistEntry] {
        self.logger.info("Fetching Add-to-Playlist targets for video: \(videoId)")

        let body: [String: Any] = [
            "videoIds": [videoId],
        ]

        let data = try await self.request("playlist/get_add_to_playlist", body: body)
        let entries = await JSONPayload(value: data).parseOffMain { payload in
            PlaylistParser.parseAddToPlaylistEntries(payload)
        }
        self.logger.info("Fetched \(entries.count) Add-to-Playlist targets")
        return entries
    }

    /// Creates a new playlist.
    func createPlaylist(title: String, privacy: PlaylistPrivacy) async throws -> Playlist {
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTitle.isEmpty else {
            throw YTMusicError.invalidInput("Playlist title cannot be empty")
        }

        self.logger.info("Creating playlist: \(normalizedTitle)")

        let body: [String: Any] = [
            "title": normalizedTitle,
            "privacyStatus": privacy.rawValue,
        ]

        let data = try await self.request("playlist/create", body: body)
        let playlist = await JSONPayload(value: data).parseOffMain { payload in
            PlaylistParser.parseCreatedPlaylist(payload)
        }
        guard let playlist else {
            throw YTMusicError.parseError(message: "Failed to parse created playlist")
        }

        APICache.shared.invalidateMutationCaches()
        self.logger.info("Created playlist \(playlist.id)")
        return playlist
    }

    /// Renames an existing playlist.
    func renamePlaylist(playlistId: String, newTitle: String) async throws {
        let normalizedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTitle.isEmpty else {
            throw YTMusicError.invalidInput("Playlist title cannot be empty")
        }

        let cleanPlaylistId = Self.normalizedPlaylistIdForMutation(playlistId)
        self.logger.info("Renaming playlist \(cleanPlaylistId)")

        let body: [String: Any] = [
            "playlistId": cleanPlaylistId,
            "actions": [
                [
                    "action": "ACTION_SET_PLAYLIST_NAME",
                    "playlistName": normalizedTitle,
                ],
            ],
        ]

        let data = try await self.request("browse/edit_playlist", body: body)
        try Self.validatePlaylistEditSucceeded(data)

        APICache.shared.invalidateMutationCaches()
        self.logger.info("Renamed playlist \(cleanPlaylistId)")
    }

    /// Changes the server-side track order for a playlist.
    /// YouTube Music stores the order on the playlist, so the selection is shared with every
    /// other client and the next fetch returns the tracks already reordered.
    func setPlaylistSortOrder(playlistId: String, sortOrder: PlaylistSortOrder) async throws {
        let cleanPlaylistId = Self.normalizedPlaylistIdForMutation(playlistId)
        // The prefix distinguishes the auto-playlists (LM, SE) from an owned playlist in the log,
        // which is what a rejected write needs in order to be diagnosed, without printing the id.
        self.logger.info(
            "Setting playlist \(cleanPlaylistId.prefix(6), privacy: .public) sort order to \(sortOrder.rawValue)"
        )

        let body: [String: Any] = [
            "playlistId": cleanPlaylistId,
            "actions": [
                [
                    "action": "ACTION_SET_PLAYLIST_VIDEO_ORDER",
                    "playlistVideoOrder": sortOrder.rawValue,
                ],
            ],
        ]

        let data = try await self.request("browse/edit_playlist", body: body)
        try Self.validatePlaylistEditSucceeded(data)

        APICache.shared.invalidateMutationCaches()
        self.logger.info("Set playlist \(cleanPlaylistId) sort order")
    }

    /// Deletes a playlist.
    func deletePlaylist(playlistId: String) async throws {
        let cleanPlaylistId = Self.normalizedPlaylistIdForMutation(playlistId)
        self.logger.info("Deleting playlist \(cleanPlaylistId)")

        let body: [String: Any] = [
            "playlistId": cleanPlaylistId,
        ]

        _ = try await self.request("playlist/delete", body: body)

        APICache.shared.invalidateMutationCaches()
        self.logger.info("Deleted playlist \(cleanPlaylistId)")
    }

    /// Adds a song to a playlist.
    func addSongToPlaylist(videoId: String, playlistId: String) async throws -> PlaylistVideoAddResult {
        let cleanPlaylistId = Self.normalizedPlaylistIdForMutation(playlistId)
        self.logger.info("Adding song \(videoId) to playlist \(cleanPlaylistId)")

        let body: [String: Any] = [
            "playlistId": cleanPlaylistId,
            "actions": [
                [
                    "action": "ACTION_ADD_VIDEO",
                    "addedVideoId": videoId,
                    "dedupeOption": "DEDUPE_OPTION_CHECK",
                ],
            ],
        ]

        let data = try await self.request("browse/edit_playlist", body: body)
        try Self.validatePlaylistEditSucceeded(data)

        let setVideoId = Self.extractSetVideoId(fromPlaylistEditResponse: data)
        let status = data["status"] as? String

        APICache.shared.invalidateMutationCaches()
        self.logger.info("Added song to playlist \(cleanPlaylistId)")
        return PlaylistVideoAddResult(setVideoId: setVideoId, status: status)
    }

    /// Removes a song from a playlist.
    func removeSongFromPlaylist(videoId: String, playlistId: String, setVideoId: String?) async throws {
        let cleanPlaylistId = Self.normalizedPlaylistIdForMutation(playlistId)
        self.logger.info("Removing song \(videoId) from playlist \(cleanPlaylistId)")

        let action: [String: Any]
        if let setVideoId {
            action = [
                "action": "ACTION_REMOVE_VIDEO",
                "removedVideoId": videoId,
                "setVideoId": setVideoId,
            ]
        } else {
            action = [
                "action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID",
                "removedVideoId": videoId,
            ]
        }

        let body: [String: Any] = [
            "playlistId": cleanPlaylistId,
            "actions": [action],
        ]

        let data = try await self.request("browse/edit_playlist", body: body)
        try Self.validatePlaylistEditSucceeded(data)

        APICache.shared.invalidateMutationCaches()
        self.logger.info("Removed song from playlist \(cleanPlaylistId)")
    }

    // MARK: - Podcast ID Conversion

    /// Converts a podcast show ID (MPSPP prefix) to a playlist ID (PL prefix) for the like/unlike API.
    /// - Podcast show IDs use "MPSPP" + "L" + {idSuffix}, e.g. "MPSPPLXz2p9...".
    /// - The corresponding playlist ID is "PL" + {idSuffix}, e.g. "PLXz2p9...".
    /// - We strip "MPSPP" (5 chars) leaving "LXz2p9...", then prepend "P" to get "PLXz2p9...".
    /// - Parameter showId: The podcast show ID to convert
    /// - Returns: The playlist ID for the like API
    /// - Throws: YTMusicError.invalidInput if the ID format is invalid
    private func convertPodcastShowIdToPlaylistId(_ showId: String) throws -> String {
        guard showId.hasPrefix("MPSPP") else {
            self.logger.warning("ShowId does not have MPSPP prefix, using as-is: \(showId)")
            return showId
        }

        let suffix = String(showId.dropFirst(5)) // "LXz2p9..."

        guard !suffix.isEmpty else {
            self.logger.error("Invalid podcast show ID (missing suffix after MPSPP): \(showId)")
            throw YTMusicError.invalidInput("Invalid podcast show ID: \(showId)")
        }

        guard suffix.hasPrefix("L") else {
            self.logger.error("Invalid podcast show ID (suffix must start with 'L'): \(showId)")
            throw YTMusicError.invalidInput("Invalid podcast show ID format: \(showId)")
        }

        return "P" + suffix // "P" + "LXz2p9..." = "PLXz2p9..."
    }

    private static func normalizedPlaylistIdForMutation(_ playlistId: String) -> String {
        if playlistId.hasPrefix("VL") {
            return String(playlistId.dropFirst(2))
        }
        return playlistId
    }

    private static func validatePlaylistEditSucceeded(_ data: [String: Any]) throws {
        guard let status = data["status"] as? String else {
            // Some edit responses don't include an explicit status; absence is treated as success.
            return
        }

        if status != "STATUS_SUCCEEDED" {
            if let message = Self.extractPlaylistEditFailureMessage(fromPlaylistEditResponse: data) {
                throw YTMusicError.apiError(message: message, code: nil)
            }
            throw YTMusicError.apiError(message: "Playlist edit failed with status \(status)", code: nil)
        }
    }

    private static func extractPlaylistEditFailureMessage(fromPlaylistEditResponse data: [String: Any]) -> String? {
        guard let actions = data["actions"] as? [[String: Any]] else {
            return nil
        }

        for action in actions {
            if let message = Self.extractNotificationResponseText(from: action), !message.isEmpty {
                return message
            }
        }

        return nil
    }

    private static func extractNotificationResponseText(from node: Any) -> String? {
        if let dict = node as? [String: Any] {
            if let renderer = dict["notificationActionRenderer"] as? [String: Any],
               let responseText = renderer["responseText"] as? [String: Any],
               let runs = responseText["runs"] as? [[String: Any]]
            {
                let text = runs.compactMap { $0["text"] as? String }.joined()
                if !text.isEmpty {
                    return text
                }
            }

            for value in dict.values {
                if let message = Self.extractNotificationResponseText(from: value) {
                    return message
                }
            }
            return nil
        }

        if let array = node as? [Any] {
            for value in array {
                if let message = Self.extractNotificationResponseText(from: value) {
                    return message
                }
            }
        }

        return nil
    }

    private static func extractSetVideoId(fromPlaylistEditResponse data: [String: Any]) -> String? {
        guard let results = data["playlistEditResults"] as? [[String: Any]] else {
            return nil
        }

        for result in results {
            if let addResult = result["playlistEditVideoAddedResultData"] as? [String: Any],
               let setVideoId = addResult["setVideoId"] as? String
            {
                return setVideoId
            }
        }

        return nil
    }

    /// Subscribes to a podcast show (adds to library).
    /// This uses the like/like endpoint with the playlist ID (PL prefix).
    /// Podcast shows have an MPSPP prefix that maps to PL for the like API.
    /// - Parameter showId: The podcast show ID (MPSPP prefix)
    func subscribeToPodcast(showId: String) async throws {
        self.logger.info("Subscribing to podcast: \(showId)")

        let playlistId = try self.convertPodcastShowIdToPlaylistId(showId)

        let body: [String: Any] = [
            "target": ["playlistId": playlistId],
        ]

        _ = try await self.request("like/like", body: body)
        self.logger.info("Successfully subscribed to podcast \(showId)")

        // Invalidate library cache so UI updates
        APICache.shared.invalidate(matching: "browse:")
    }

    /// Unsubscribes from a podcast show (removes from library).
    /// This uses the like/removelike endpoint with the playlist ID (PL prefix).
    /// Podcast shows have an MPSPP prefix that maps to PL for the like API.
    /// - Parameter showId: The podcast show ID (MPSPP prefix)
    func unsubscribeFromPodcast(showId: String) async throws {
        self.logger.info("Unsubscribing from podcast: \(showId)")

        let playlistId = try self.convertPodcastShowIdToPlaylistId(showId)

        let body: [String: Any] = [
            "target": ["playlistId": playlistId],
        ]

        self.logger.debug("Calling like/removelike with playlistId=\(playlistId)")
        _ = try await self.request("like/removelike", body: body)
        self.logger.info("Successfully unsubscribed from podcast \(showId)")

        // Invalidate library cache so UI updates
        APICache.shared.invalidate(matching: "browse:")
    }

    /// Subscribes to an artist by channel ID.
    /// This is equivalent to the "Subscribe" action in YouTube Music.
    /// - Parameter channelId: The channel ID of the artist (e.g., UCxxxxx)
    func subscribeToArtist(channelId: String) async throws {
        self.logger.info("Subscribing to artist: \(channelId)")

        let body: [String: Any] = [
            "channelIds": [channelId],
        ]

        _ = try await self.request("subscription/subscribe", body: body)
        self.logger.info("Successfully subscribed to artist \(channelId)")

        // Invalidate artist cache so UI updates
        APICache.shared.invalidate(matching: "browse:")
    }

    /// Unsubscribes from an artist by channel ID.
    /// This is equivalent to the "Unsubscribe" action in YouTube Music.
    /// - Parameter channelId: The channel ID of the artist (e.g., UCxxxxx)
    func unsubscribeFromArtist(channelId: String) async throws {
        self.logger.info("Unsubscribing from artist: \(channelId)")

        let body: [String: Any] = [
            "channelIds": [channelId],
        ]

        _ = try await self.request("subscription/unsubscribe", body: body)
        self.logger.info("Successfully unsubscribed from artist \(channelId)")

        // Invalidate artist cache so UI updates
        APICache.shared.invalidate(matching: "browse:")
    }

    // MARK: - Private Methods

    /// Builds authentication headers for API requests.
    private func buildAuthHeaders() async throws -> [String: String] {
        // Log available cookies for debugging auth issues
        let allCookies = await webKitManager.getAllCookies()
        let youtubeCookies = await webKitManager.getCookies(for: "youtube.com")
        self.logger.debug("Building auth headers - total cookies: \(allCookies.count), youtube.com cookies: \(youtubeCookies.count)")

        guard let cookieHeader = await webKitManager.cookieHeader(for: "youtube.com") else {
            self.logger.error("No cookies found for youtube.com domain")
            throw YTMusicError.notAuthenticated
        }

        guard let sapisid = await webKitManager.getSAPISID() else {
            self.logger.error("SAPISID cookie not found or expired")
            throw YTMusicError.authExpired
        }

        // Compute SAPISIDHASH
        let origin = WebKitManager.origin
        let timestamp = Int(Date().timeIntervalSince1970)
        let hashInput = "\(timestamp) \(sapisid) \(origin)"
        let hash = Insecure.SHA1.hash(data: Data(hashInput.utf8))
            .map { String(format: "%02x", $0) }
            .joined()

        let sapisidhash = "\(timestamp)_\(hash)"

        return [
            "Cookie": cookieHeader,
            "Authorization": "SAPISIDHASH \(sapisidhash)",
            "Origin": origin,
            "Referer": origin,
            "Content-Type": "application/json",
            "X-Goog-AuthUser": "0",
            "X-Origin": origin,
        ]
    }

    /// Builds the standard context payload.
    /// Includes `onBehalfOfUser` when a brand account is selected.
    private func buildContext() -> [String: Any] {
        var userDict: [String: Any] = [
            "lockedSafetyMode": false,
        ]

        // Add brand account ID if one is selected
        if let brandId = self.brandIdProvider?() {
            userDict["onBehalfOfUser"] = brandId
            self.logger.debug("Using brand account: \(brandId)")
        } else {
            self.logger.debug("Using primary account (no brand ID)")
        }

        return [
            "client": [
                "clientName": "WEB_REMIX",
                "clientVersion": Self.clientVersion,
                "hl": "en",
                "gl": "US",
                "experimentIds": [],
                "experimentsToken": "",
                "browserName": "Safari",
                "browserVersion": "17.0",
                "osName": "Macintosh",
                "osVersion": "10_15_7",
                "platform": "DESKTOP",
                "userAgent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                "utcOffsetMinutes": -TimeZone.current.secondsFromGMT() / 60,
            ],
            "user": userDict,
        ]
    }

    /// Validates search responses to avoid treating malformed data as empty results.
    private func validateSearchResponse(_ data: [String: Any], query: String) throws {
        guard SearchResponseParser.isValidSearchResponse(data) else {
            self.logger.warning("Search response missing expected structure for query: \(query)")
            throw YTMusicError.networkError(underlying: URLError(.cannotParseResponse))
        }
    }

    /// Makes an authenticated request to the API with optional caching and retry.
    private func request(_ endpoint: String, body: [String: Any], ttl: TimeInterval? = nil) async throws -> [String: Any] {
        // Build request body with context so cache keys reflect the actual request
        var fullBody = body
        fullBody["context"] = self.buildContext()

        // Generate stable cache key from endpoint, full body, and brand account ID
        // Brand ID must be in cache key to prevent returning cached data from other accounts
        let brandId = self.brandIdProvider?() ?? ""
        let cacheKey = APICache.stableCacheKey(endpoint: endpoint, body: fullBody, brandId: brandId)
        self.logger.debug(
            "Request \(endpoint): brandId=\(brandId.isEmpty ? "primary" : brandId), cacheKey=\(cacheKey)"
        )

        // Check cache first
        if ttl != nil, let cached = APICache.shared.get(key: cacheKey) {
            self.logger.debug(
                "Cache hit for \(endpoint) (brandId=\(brandId.isEmpty ? "primary" : brandId))"
            )
            return cached
        }

        // Execute with retry policy
        let json = try await RetryPolicy.default.execute { [self] in
            try await self.performRequest(endpoint, fullBody: fullBody)
        }

        // Cache response if TTL specified
        if let ttl {
            APICache.shared.set(key: cacheKey, data: json, ttl: ttl)
        }

        return json
    }

    /// Performs the actual network request.
    private func performRequest(_ endpoint: String, fullBody: [String: Any]) async throws -> [String:
        Any]
    {
        let urlString = "\(Self.baseURL)/\(endpoint)?key=\(Self.apiKey)&prettyPrint=false"
        guard let url = URL(string: urlString) else {
            throw YTMusicError.unknown(message: "Invalid URL: \(urlString)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"

        // Add auth headers
        let headers = try await self.buildAuthHeaders()
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: fullBody)

        if let context = fullBody["context"] as? [String: Any],
           let user = context["user"] as? [String: Any]
        {
            let onBehalfOfUser = user["onBehalfOfUser"] as? String
            self.logger.debug(
                "Making request to \(endpoint) (onBehalfOfUser=\(onBehalfOfUser ?? "primary"))"
            )
        } else {
            self.logger.debug("Making request to \(endpoint) (missing context)")
        }

        // Perform network I/O off the main thread
        let result = try await Self.performNetworkRequest(request: request, session: self.session)

        // Handle errors back on main actor
        switch result {
        case let .success(payload):
            return payload.value
        case .parseError:
            throw YTMusicError.parseError(message: "Response is not a JSON object")
        case let .authError(statusCode):
            self.logger.error("Auth error: HTTP \(statusCode)")
            self.authService.sessionExpired()
            throw YTMusicError.authExpired
        case let .httpError(statusCode, reason):
            self.logger.error("API error: HTTP \(statusCode) \(reason, privacy: .public)")
            throw YTMusicError.apiError(
                message: Self.apiErrorMessage(statusCode: statusCode, reason: reason),
                code: statusCode
            )
        case let .networkError(error):
            throw YTMusicError.networkError(underlying: error)
        }
    }

    // MARK: - Nonisolated Network Helper

    /// Result type for network request to avoid throwing across actor boundaries.
    private enum NetworkResult: Sendable {
        case success(JSONPayload)
        case parseError
        case authError(statusCode: Int)
        case httpError(statusCode: Int, reason: String)
        case networkError(Error)
    }

    // Performs network request off the main thread.
    // Returns raw Data to be parsed on the caller's actor.
    nonisolated private static func performNetworkRequest(
        request: URLRequest,
        session: URLSession
    ) async throws -> NetworkResult {
        do {
            let (data, response) = try await session.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                return .networkError(URLError(.badServerResponse))
            }

            // Handle auth errors
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                return .authError(statusCode: httpResponse.statusCode)
            }

            // Handle other HTTP errors
            guard (200 ... 299).contains(httpResponse.statusCode) else {
                return .httpError(
                    statusCode: httpResponse.statusCode,
                    reason: Self.serverErrorMessage(from: data)
                )
            }

            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .parseError
            }
            return .success(JSONPayload(value: json))
        } catch {
            return .networkError(error)
        }
    }

    /// Extracts the server's own explanation for a rejected request, when it sends one.
    ///
    /// YouTube answers a bad request with `{"error": {"code": 400, "message": "…", "status":
    /// "INVALID_ARGUMENT"}}`. Without this the error surfaces as a bare `HTTP 400`, which says nothing
    /// about what the server objected to.
    nonisolated static func serverErrorMessage(from body: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = json["error"] as? [String: Any]
        else {
            return ""
        }

        let status = error["status"] as? String ?? ""
        let message = error["message"] as? String ?? ""

        if message.isEmpty {
            return status
        }
        return status.isEmpty ? message : "\(status) — \(message)"
    }

    /// The `message` half of a `YTMusicError.apiError`, including the server's reason when there is one.
    private static func apiErrorMessage(statusCode: Int, reason: String) -> String {
        reason.isEmpty ? "HTTP \(statusCode)" : "HTTP \(statusCode): \(reason)"
    }
}
