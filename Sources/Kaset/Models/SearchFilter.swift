import Foundation

/// One chip in the search bar's filter row, and the search that chip runs.
///
/// It lives with the models rather than inside `SearchViewModel` because the client is handed one: a
/// filtered search is a single request with a per-filter `params` value, so the filter a person picks
/// and the request that answers it are the same value.
enum SearchFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case songs = "Songs"
    case albums = "Albums"
    case artists = "Artists"
    case featuredPlaylists = "Featured playlists"
    case communityPlaylists = "Community playlists"
    case podcasts = "Podcasts"

    var id: String {
        rawValue
    }

    var displayName: String {
        switch self {
        case .all:
            String(localized: "All")
        case .songs:
            String(localized: "Songs")
        case .albums:
            String(localized: "Albums")
        case .artists:
            String(localized: "Artists")
        case .featuredPlaylists:
            String(localized: "Featured playlists")
        case .communityPlaylists:
            String(localized: "Community playlists")
        case .podcasts:
            String(localized: "Podcasts")
        }
    }
}
