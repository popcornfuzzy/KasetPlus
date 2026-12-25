#!/usr/bin/env swift
//
//  main.swift
//  Standalone API Explorer for YouTube Music
//
//  A unified tool for exploring both public and authenticated YouTube Music API endpoints.
//  Reads cookies from the Kaset app's debug cookie export, or from the app's login Keychain
//  item, for authenticated requests.
//
//  Usage:
//    chmod +x Tools/api-explorer.swift
//    ./Tools/api-explorer.swift [command] [options]
//
//  Commands:
//    browse <browseId> [params]    - Explore a browse endpoint
//    action <endpoint> <body>      - Explore an action endpoint (body as JSON)
//    continuation <token> [ep]     - Explore a continuation (ep: browse or next)
//    albumqueue <albumId>          - Show the song each album music video stands for
//    transcript <videoId>          - Explore the transcript (caption) flow for a video
//    chapters <videoId>            - Explore where a video's chapters live in the payloads
//    comments <videoId>            - Explore where a video's or episode's comments live
//    music-comments <videoId>      - Explore comments on music.youtube.com with the Music clients
//    list                          - List all known endpoints
//    auth                          - Check authentication status
//    help                          - Show this help message
//
//  Options:
//    -v, --verbose                 - Show full raw JSON response (not truncated)
//    -o, --output <file>           - Save raw JSON response to a file
//
//  Environment:
//    YOUTUBE_WEB_API_KEY           - Innertube key for the optional www.youtube.com probes.
//                                    Public, but never written into this file: secret scanners
//                                    flag the literal. The Music host needs no such opt-in.
//
//  Examples:
//    ./Tools/api-explorer.swift browse FEmusic_home
//    ./Tools/api-explorer.swift browse FEmusic_charts
//    ./Tools/api-explorer.swift browse FEmusic_liked_playlists   # Requires auth
//    ./Tools/api-explorer.swift action search '{"query":"never gonna give you up"}'
//    ./Tools/api-explorer.swift continuation <token> next        # Mix queue continuation
//    ./Tools/api-explorer.swift auth
//    ./Tools/api-explorer.swift list
//

import CommonCrypto
import Dispatch
import Foundation
import Security

// MARK: - Configuration

let apiKey = "AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30"
let clientVersion = "1.20231204.01.00"
/// Innertube key for the `www.youtube.com` clients, read from the environment instead of being
/// written into this file.
///
/// It is not a secret — the same key ships inside every YouTube web page — but it is shaped like a
/// Google API credential, so repository secret scanners raise an alert for the literal and keep
/// raising it on every commit that touches the line. Provide it when a probe needs the web host:
///
///     YOUTUBE_WEB_API_KEY=AIza… swift run api-explorer chapters <videoId>
///
/// The `music.youtube.com` probes never need it: they use `apiKey` above, and they answer for
/// everything the app requests.
let youtubeWebAPIKey = ProcessInfo.processInfo.environment["YOUTUBE_WEB_API_KEY"] ?? ""
let youtubeWebClientVersion = "2.20250310.01.00"
let baseURL = "https://music.youtube.com/youtubei/v1"
let origin = "https://music.youtube.com"

/// Global auth user index (0 = primary account, 1+ = brand accounts)
nonisolated(unsafe) var globalAuthUserIndex = 0

/// Global brand account ID (21-digit number from myaccount.google.com/brandaccounts)
nonisolated(unsafe) var globalBrandAccountId: String?

// MARK: - Cookie Management

/// Reads cookies for authenticated requests, from the app's backup file or the login Keychain.
///
/// The file is written by `DebugCookieFileExporter`, which only runs in DEBUG builds and writes
/// inside the app's container when it is sandboxed — so a release or sandboxed app is signed in
/// while this file is missing. The Keychain holds the same archive, so the explorer stays usable
/// from a signed-in app either way. No cookie value is ever printed.
func loadCookiesFromAppBackup() -> [HTTPCookie]? {
    if let cookies = loadCookiesFromBackupFile() {
        return cookies
    }

    return loadCookiesFromKeychain()
}

/// Reads cookies from Kaset app's backup file in Application Support.
/// This allows the standalone tool to make authenticated API requests.
func loadCookiesFromBackupFile() -> [HTTPCookie]? {
    guard let appSupport = FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
    ).first else {
        return nil
    }

    let cookieFile = appSupport
        .appendingPathComponent("Kaset", isDirectory: true)
        .appendingPathComponent("cookies.dat")

    guard FileManager.default.fileExists(atPath: cookieFile.path) else {
        return nil
    }

    guard let data = try? Data(contentsOf: cookieFile) else {
        print("⚠️ Cookie file exists but failed to read: \(cookieFile.path)")
        return nil
    }

    guard let cookies = decodeCookieArchive(data) else {
        print("⚠️ Cookie file exists but failed to unarchive. File may be corrupted or use a different format.")
        print("   Path: \(cookieFile.path)")
        print("   Size: \(data.count) bytes")
        return nil
    }

    return cookies
}

/// Reads the cookie archive the Kaset app keeps in the login Keychain, under the service and
/// account `KeychainCookieStorage` writes it to. macOS may ask the human to allow this tool to
/// read another app's keychain item; a refusal is reported as "no cookies" rather than an error.
func loadCookiesFromKeychain() -> [HTTPCookie]? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.kaset.auth-cookies",
        kSecAttrAccount as String: "youtube-music-cookies",
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]

    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)

    guard status == errSecSuccess, let data = result as? Data else {
        return nil
    }

    return decodeCookieArchive(data)
}

/// Decodes the `[HTTPCookie]` archive both cookie sources hold: an array of archived property
/// dictionaries, one per auth cookie.
func decodeCookieArchive(_ data: Data) -> [HTTPCookie]? {
    guard let cookieDataArray = try? NSKeyedUnarchiver.unarchivedObject(
        ofClasses: [NSArray.self, NSData.self],
        from: data
    ) as? [Data] else {
        return nil
    }

    let cookies = cookieDataArray.compactMap { cookieData -> HTTPCookie? in
        guard let stringProperties = try? NSKeyedUnarchiver.unarchivedObject(
            ofClasses: [NSDictionary.self, NSString.self, NSDate.self, NSNumber.self],
            from: cookieData
        ) as? [String: Any] else {
            return nil
        }

        var convertedProperties: [HTTPCookiePropertyKey: Any] = [:]
        for (key, value) in stringProperties {
            convertedProperties[HTTPCookiePropertyKey(key)] = value
        }
        return HTTPCookie(properties: convertedProperties)
    }

    return cookies.isEmpty ? nil : cookies
}

/// Filters cookies to those that match the music.youtube.com domain.
/// Cookies with domain `.youtube.com` match `music.youtube.com` (subdomain matching).
func filterCookiesForMusicYouTube(_ cookies: [HTTPCookie]) -> [HTTPCookie] {
    cookies.filter { cookie in
        let domain = cookie.domain.lowercased()
        // Cookies with leading dot match subdomains (e.g., ".youtube.com" matches "music.youtube.com")
        if domain.hasPrefix(".") {
            let withoutDot = String(domain.dropFirst())
            return "music.youtube.com".hasSuffix(withoutDot) || withoutDot == "music.youtube.com"
        }
        // Exact match or subdomain
        return domain == "music.youtube.com" || "music.youtube.com".hasSuffix("." + domain)
    }
}

/// Gets the SAPISID value from cookies for authentication.
/// Prefers .youtube.com domain cookies over .google.com for music.youtube.com requests.
func getSAPISID(from cookies: [HTTPCookie]) -> String? {
    // Filter to youtube.com domain cookies first (better match for music.youtube.com)
    let ytCookies = filterCookiesForMusicYouTube(cookies)
    let secureCookie = ytCookies.first { $0.name == "__Secure-3PAPISID" }
    let fallbackCookie = ytCookies.first { $0.name == "SAPISID" }
    return (secureCookie ?? fallbackCookie)?.value
}

/// Builds a cookie header string using HTTPCookie's built-in method.
/// This ensures proper cookie formatting that matches what browsers send.
func buildCookieHeader(from cookies: [HTTPCookie]) -> String? {
    // Filter to only cookies that match music.youtube.com
    let matchingCookies = filterCookiesForMusicYouTube(cookies)
    guard !matchingCookies.isEmpty else { return nil }

    // Use HTTPCookie's built-in method for proper formatting
    let headerFields = HTTPCookie.requestHeaderFields(with: matchingCookies)
    return headerFields["Cookie"]
}

/// Computes SAPISIDHASH for YouTube API authentication.
func computeSAPISIDHASH(sapisid: String) -> String {
    let timestamp = Int(Date().timeIntervalSince1970)
    let input = "\(timestamp) \(sapisid) \(origin)"

    let data = Data(input.utf8)
    var hash = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    data.withUnsafeBytes { buffer in
        _ = CC_SHA1(buffer.baseAddress, CC_LONG(buffer.count), &hash)
    }
    let hashHex = hash.map { String(format: "%02x", $0) }.joined()

    return "\(timestamp)_\(hashHex)"
}

// MARK: - Request Builder

func buildContext(brandAccountId: String? = nil) -> [String: Any] {
    var userDict: [String: Any] = [
        "lockedSafetyMode": false,
    ]

    // Add brand account ID if specified
    if let brandId = brandAccountId ?? globalBrandAccountId {
        userDict["onBehalfOfUser"] = brandId
    }

    return [
        "client": [
            "clientName": "WEB_REMIX",
            "clientVersion": clientVersion,
            "hl": "en",
            "gl": "US",
            "browserName": "Safari",
            "browserVersion": "17.0",
            "osName": "Macintosh",
            "osVersion": "10_15_7",
            "platform": "DESKTOP",
        ],
        "user": userDict,
    ]
}

func buildHeaders(authenticated: Bool = false, authUserIndex: Int? = nil) -> [String: String] {
    var headers: [String: String] = [
        "Content-Type": "application/json",
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
        "Origin": origin,
        "Referer": "\(origin)/",
    ]

    if authenticated, let cookies = loadCookiesFromAppBackup() {
        if let sapisid = getSAPISID(from: cookies),
           let cookieHeader = buildCookieHeader(from: cookies)
        {
            let sapisidhash = computeSAPISIDHASH(sapisid: sapisid)
            headers["Cookie"] = cookieHeader
            headers["Authorization"] = "SAPISIDHASH \(sapisidhash)"
            headers["X-Goog-AuthUser"] = "\(authUserIndex ?? globalAuthUserIndex)"
            headers["X-Origin"] = origin
        }
    }

    return headers
}

// MARK: - API Request

func makeRequest(endpoint: String, body: [String: Any], authenticated: Bool = false) async throws -> (data: [String: Any], statusCode: Int) {
    let urlString = "\(baseURL)/\(endpoint)?key=\(apiKey)&prettyPrint=false"
    guard let url = URL(string: urlString) else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"

    for (key, value) in buildHeaders(authenticated: authenticated) {
        request.setValue(value, forHTTPHeaderField: key)
    }

    var fullBody = body
    fullBody["context"] = buildContext()
    request.httpBody = try JSONSerialization.data(withJSONObject: fullBody)

    let (data, response) = try await URLSession.shared.data(for: request)

    guard let httpResponse = response as? HTTPURLResponse else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
    }

    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON response"])
    }

    return (json, httpResponse.statusCode)
}

// MARK: - Response Analysis

/// Posts to the Music endpoint with a chosen Innertube client.
///
/// Some fields are only returned to the clients the apps use, not to WEB_REMIX: the album queue of
/// ANDROID_MUSIC carries the album place of a music video's song, which the web client drops.
func makeRequestWithClient(
    endpoint: String,
    body: [String: Any],
    clientName: String,
    clientVersionValue: String,
    clientId: String? = nil
) async throws -> (data: [String: Any], statusCode: Int) {
    let urlString = "\(baseURL)/\(endpoint)?key=\(apiKey)&prettyPrint=false"
    guard let url = URL(string: urlString) else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    for (key, value) in buildHeaders(authenticated: true) {
        request.setValue(value, forHTTPHeaderField: key)
    }
    if let clientId {
        request.setValue(clientId, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(clientVersionValue, forHTTPHeaderField: "X-YouTube-Client-Version")
    }

    var fullBody = body
    fullBody["context"] = [
        "client": [
            "clientName": clientName,
            "clientVersion": clientVersionValue,
            "hl": "en",
            "gl": "US",
        ],
        "user": ["lockedSafetyMode": false],
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: fullBody)

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse,
          let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
    }

    return (json, httpResponse.statusCode)
}

private func joinedRunsText(_ data: [String: Any]?) -> String? {
    guard let data,
          let runs = data["runs"] as? [[String: Any]]
    else {
        return nil
    }

    let text = runs.compactMap { $0["text"] as? String }.joined()
    return text.isEmpty ? nil : text
}

private func findFirstRenderer(named key: String, in value: Any) -> [String: Any]? {
    if let dictionary = value as? [String: Any] {
        if let renderer = dictionary[key] as? [String: Any] {
            return renderer
        }

        for nestedValue in dictionary.values {
            if let renderer = findFirstRenderer(named: key, in: nestedValue) {
                return renderer
            }
        }
    } else if let array = value as? [Any] {
        for item in array {
            if let renderer = findFirstRenderer(named: key, in: item) {
                return renderer
            }
        }
    }

    return nil
}

private func extractPlaylistTrackCount(from text: String) -> Int? {
    guard let regex = try? NSRegularExpression(
        pattern: #"([\d,]+)\s+(?:songs?|tracks?)"#,
        options: .caseInsensitive
    ),
        let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
        let countRange = Range(match.range(at: 1), in: text)
    else {
        return nil
    }

    return Int(text[countRange].replacingOccurrences(of: ",", with: ""))
}

private func playlistBrowseSummary(_ data: [String: Any]) -> String? {
    guard let shelfRenderer = findFirstRenderer(named: "musicPlaylistShelfRenderer", in: data) else {
        return nil
    }

    let shelfContents = shelfRenderer["contents"] as? [[String: Any]] ?? []
    let initialTrackCount = shelfContents.reduce(into: 0) { partialResult, item in
        if item["musicResponsiveListItemRenderer"] != nil {
            partialResult += 1
        }
    }
    let hasContinuation =
        ((shelfRenderer["continuations"] as? [[String: Any]])?.isEmpty == false) ||
        (shelfContents.last?["continuationItemRenderer"] != nil)

    let responsiveHeader = findFirstRenderer(named: "musicResponsiveHeaderRenderer", in: data)
    let detailHeader = findFirstRenderer(named: "musicDetailHeaderRenderer", in: data)
    let title =
        joinedRunsText(responsiveHeader?["title"] as? [String: Any]) ??
        joinedRunsText(detailHeader?["title"] as? [String: Any])
    let author: String? = {
        guard let facepile = responsiveHeader?["facepile"] as? [String: Any],
              let avatarStackViewModel = facepile["avatarStackViewModel"] as? [String: Any],
              let text = avatarStackViewModel["text"] as? [String: Any],
              let content = text["content"] as? String,
              !content.isEmpty
        else {
            return nil
        }

        return content
    }()
    let totalTrackCount =
        joinedRunsText(responsiveHeader?["secondSubtitle"] as? [String: Any]).flatMap(extractPlaylistTrackCount(from:)) ??
        joinedRunsText(detailHeader?["secondSubtitle"] as? [String: Any]).flatMap(extractPlaylistTrackCount(from:))

    var output = "\n🎵 Playlist summary:\n"
    if let title {
        output += "  • Title: \(title)\n"
    }
    if let author {
        output += "  • Author: \(author)\n"
    }
    if let totalTrackCount {
        output += "  • Reported total tracks: \(totalTrackCount.formatted())\n"
    }
    output += "  • Initial track rows: \(initialTrackCount)\n"
    output += "  • Has continuation: \(hasContinuation ? "yes" : "no")\n"

    return output
}

func analyzeResponse(_ data: [String: Any], verbose: Bool = false) -> String {
    var output = ""

    // Top-level keys
    let keys = Array(data.keys).sorted()
    output += "📋 Top-level keys (\(keys.count)): \(keys.joined(separator: ", "))\n"

    // Check for error
    if let error = data["error"] as? [String: Any] {
        let code = error["code"] ?? "unknown"
        let message = error["message"] ?? "Unknown error"
        output += "❌ Error: \(code) - \(message)\n"
        return output
    }

    // Navigate to contents if present
    if let contents = data["contents"] as? [String: Any] {
        output += "\n📦 Contents structure:\n"
        for (key, value) in contents.sorted(by: { $0.key < $1.key }) {
            if let dict = value as? [String: Any] {
                output += "  • \(key): {\(dict.keys.sorted().joined(separator: ", "))}\n"
            } else if let array = value as? [Any] {
                output += "  • \(key): [\(array.count) items]\n"
            } else {
                output += "  • \(key): \(type(of: value))\n"
            }
        }

        // Try to find sections
        if let singleColumn = contents["singleColumnBrowseResultsRenderer"] as? [String: Any],
           let tabs = singleColumn["tabs"] as? [[String: Any]]
        {
            output += "\n📑 Found \(tabs.count) tab(s)\n"

            for (index, tab) in tabs.enumerated() {
                if let tabRenderer = tab["tabRenderer"] as? [String: Any],
                   let title = tabRenderer["title"] as? String
                {
                    output += "  Tab \(index): \"\(title)\"\n"

                    if let content = tabRenderer["content"] as? [String: Any],
                       let sectionList = content["sectionListRenderer"] as? [String: Any],
                       let sections = sectionList["contents"] as? [[String: Any]]
                    {
                        output += "    Sections: \(sections.count)\n"

                        for (sIndex, section) in sections.prefix(10).enumerated() {
                            let sectionType = section.keys.first ?? "unknown"
                            output += "    [\(sIndex)] \(sectionType)\n"

                            if verbose, let renderer = section[sectionType] as? [String: Any] {
                                // Try to get title
                                if let header = renderer["header"] as? [String: Any] {
                                    for (_, hValue) in header {
                                        if let hDict = hValue as? [String: Any],
                                           let title = hDict["title"] as? [String: Any],
                                           let runs = title["runs"] as? [[String: Any]],
                                           let text = runs.first?["text"] as? String
                                        {
                                            output += "        Title: \"\(text)\"\n"
                                        }
                                    }
                                }
                            }
                        }

                        if sections.count > 10 {
                            output += "    ... and \(sections.count - 10) more sections\n"
                        }
                    }
                }
            }
        }
    }

    // Check for header
    if let header = data["header"] as? [String: Any] {
        output += "\n🏷️ Header keys: \(header.keys.sorted().joined(separator: ", "))\n"
    }

    if let playlistSummary = playlistBrowseSummary(data) {
        output += playlistSummary
    }

    return output
}

// MARK: - Commands

/// Known endpoints that require authentication
let authRequiredEndpoints = Set([
    "FEmusic_liked_playlists",
    "FEmusic_liked_videos",
    "FEmusic_history",
    "FEmusic_library_landing",
    "FEmusic_library_albums",
    "FEmusic_library_artists",
    "FEmusic_library_corpus_artists",
    "FEmusic_library_corpus_track_artists",
    "FEmusic_library_songs",
    "FEmusic_library_non_music_audio_list",
    "FEmusic_recently_played",
    "FEmusic_offline",
    "FEmusic_mixed_for_you",
    "FEmusic_library_privately_owned_landing",
    "FEmusic_library_privately_owned_tracks",
    "FEmusic_library_privately_owned_albums",
    "FEmusic_library_privately_owned_artists",
])

/// Checks if a browseId requires authentication.
/// This includes known endpoints plus dynamic browseId prefixes that are sign-in backed.
func needsAuthentication(_ browseId: String) -> Bool {
    if authRequiredEndpoints.contains(browseId) {
        return true
    }
    // Library artists (MPLAUC...) come from signed-in library responses
    // and return 401 when browsed directly without auth.
    if browseId.hasPrefix("MPLAUC") {
        return true
    }
    // Playlists (VL...) benefit from authentication for personalized content
    if browseId.hasPrefix("VL") || browseId.hasPrefix("PL") {
        return loadCookiesFromAppBackup() != nil // Use auth if available
    }
    // Podcast shows (MPSPP...) require authentication for episode data
    if browseId.hasPrefix("MPSPP") {
        return true
    }
    return false
}

func exploreBrowse(_ browseId: String, params: String? = nil, verbose: Bool = false, outputFile: String? = nil) async {
    let needsAuth = needsAuthentication(browseId)
    let authIcon = needsAuth ? "🔐" : "🌐"

    print("\(authIcon) Exploring browse endpoint: \(browseId)")
    if let params {
        print("   Params: \(params)")
    }
    if needsAuth {
        let hasAuth = loadCookiesFromAppBackup() != nil
        print("   Auth required: \(hasAuth ? "✅ cookies available" : "❌ no cookies found")")
    }
    print()

    var body: [String: Any] = ["browseId": browseId]
    if let params {
        body["params"] = params
    }

    do {
        let (data, statusCode) = try await makeRequest(endpoint: "browse", body: body, authenticated: needsAuth)

        if statusCode == 401 || statusCode == 403 {
            print("❌ HTTP \(statusCode) - Authentication required")
            print("   Run the Kaset app and sign in, then try again.")
            return
        }

        print("✅ HTTP \(statusCode)")
        print()
        print(analyzeResponse(data, verbose: verbose))

        if verbose {
            print("\n📄 Raw response (pretty-printed):")
            if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted),
               let prettyString = String(data: prettyData, encoding: .utf8)
            {
                print(prettyString)
            }
        }

        if let outputFile {
            if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted) {
                let url = URL(fileURLWithPath: outputFile)
                try prettyData.write(to: url)
                print("\n💾 Saved to: \(outputFile)")
            }
        }
    } catch {
        print("❌ Error: \(error.localizedDescription)")
    }
}

/// Known action endpoints that require authentication
/// Known action endpoints that require authentication.
/// Note: music/get_queue works without auth but returns richer data with auth.
let authRequiredActions = Set([
    "like/like",
    "like/dislike",
    "like/removelike",
    "feedback",
    "subscription/subscribe",
    "subscription/unsubscribe",
    "playlist/get_add_to_playlist",
    "browse/edit_playlist",
    "playlist/create",
    "playlist/delete",
    "account/account_menu",
    "account/accounts_list",
    "notification/get_notification_menu",
    "stats/watchtime",
    "next",
])

func exploreAction(_ endpoint: String, bodyJson: String, verbose: Bool = false, outputFile: String? = nil) async {
    let needsAuth = authRequiredActions.contains(endpoint)
    let authIcon = needsAuth ? "🔐" : "🌐"

    print("\(authIcon) Exploring action endpoint: \(endpoint)")
    if needsAuth {
        let hasAuth = loadCookiesFromAppBackup() != nil
        print("   Auth required: \(hasAuth ? "✅ cookies available" : "❌ no cookies found")")
    }
    print()

    guard let bodyData = bodyJson.data(using: .utf8),
          let body = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
    else {
        print("❌ Invalid JSON body: \(bodyJson)")
        return
    }

    do {
        let (data, statusCode) = try await makeRequest(endpoint: endpoint, body: body, authenticated: needsAuth)

        if statusCode == 401 || statusCode == 403 {
            print("❌ HTTP \(statusCode) - Authentication required")
            print("   Run the Kaset app and sign in, then try again.")
            return
        }

        print("✅ HTTP \(statusCode)")
        print()
        print(analyzeResponse(data, verbose: verbose))

        if verbose {
            print("\n📄 Raw response (pretty-printed):")
            if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted),
               let prettyString = String(data: prettyData, encoding: .utf8)
            {
                print(prettyString)
            }
        }

        if let outputFile {
            if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted) {
                let url = URL(fileURLWithPath: outputFile)
                try prettyData.write(to: url)
                print("\n💾 Saved to: \(outputFile)")
            }
        }
    } catch {
        print("❌ Error: \(error.localizedDescription)")
    }
}

/// Explores a continuation request to fetch more items.
/// - Parameters:
///   - token: The continuation token
///   - endpoint: The endpoint to use ("browse" for home/library, "next" for mix queues)
func exploreContinuation(_ token: String, endpoint: String = "browse", verbose: Bool = false, outputFile: String? = nil) async {
    print("🔄 Exploring continuation request")
    print("   Token: \(token.prefix(50))...")
    print("   Endpoint: \(endpoint)")
    print()

    var body: [String: Any] = ["continuation": token]

    // For "next" endpoint continuations (mix queues), add required parameters
    if endpoint == "next" {
        body["enablePersistentPlaylistPanel"] = true
        body["isAudioOnly"] = true
    }

    do {
        // Always authenticate for continuations
        let (data, statusCode) = try await makeRequest(endpoint: endpoint, body: body, authenticated: true)

        if statusCode == 401 || statusCode == 403 {
            print("❌ HTTP \(statusCode) - Authentication required")
            return
        }

        print("✅ HTTP \(statusCode)")
        print()
        print(analyzeResponse(data, verbose: verbose))

        // Analyze continuation-specific structure
        print("\n📊 Continuation Analysis:")
        if let continuationContents = data["continuationContents"] as? [String: Any] {
            print("   Found continuationContents with keys: \(Array(continuationContents.keys))")
            for (key, value) in continuationContents {
                if let renderer = value as? [String: Any] {
                    if let contents = renderer["contents"] as? [[String: Any]] {
                        print("   └─ \(key): \(contents.count) items")

                        // For playlistPanelContinuation (mix queues), show song count
                        if key == "playlistPanelContinuation" {
                            var songCount = 0
                            for item in contents {
                                if item["playlistPanelVideoRenderer"] != nil ||
                                    item["playlistPanelVideoWrapperRenderer"] != nil
                                {
                                    songCount += 1
                                }
                            }
                            print("   └─ Songs in continuation: \(songCount)")
                        }
                    }
                    if let continuations = renderer["continuations"] as? [[String: Any]] {
                        print("   └─ \(key) has 'continuations' array (\(continuations.count) tokens)")
                        // Check for nextRadioContinuationData (mix queue specific)
                        if let firstCont = continuations.first,
                           firstCont["nextRadioContinuationData"] != nil
                        {
                            print("   └─ Has nextRadioContinuationData (more mix songs available)")
                        }
                    }
                }
            }
        } else if let actions = data["onResponseReceivedActions"] as? [[String: Any]] {
            print("   Found onResponseReceivedActions (2025 format)")
            for (idx, action) in actions.enumerated() {
                print("   └─ Action \(idx) keys: \(Array(action.keys))")
                if let appendAction = action["appendContinuationItemsAction"] as? [String: Any],
                   let items = appendAction["continuationItems"] as? [[String: Any]]
                {
                    print("      └─ continuationItems: \(items.count) items")
                }
            }
        } else {
            print("   ⚠️ No recognized continuation format found")
            print("   Top-level keys: \(Array(data.keys))")
        }

        if verbose {
            print("\n📄 Raw response (pretty-printed):")
            if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted),
               let prettyString = String(data: prettyData, encoding: .utf8)
            {
                print(prettyString)
            }
        }

        if let outputFile {
            if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted) {
                let url = URL(fileURLWithPath: outputFile)
                try prettyData.write(to: url)
                print("\n💾 Saved to: \(outputFile)")
            }
        }
    } catch {
        print("❌ Error: \(error.localizedDescription)")
    }
}

// MARK: - Song / Video Variant Exploration

/// Describes one queue panel renderer as `videoId | musicVideoType | title`.
private func describePanelRenderer(_ renderer: [String: Any]) -> String {
    let videoId = renderer["videoId"] as? String ?? "?"
    let title = joinedRunsText(renderer["title"] as? [String: Any]) ?? "?"

    let videoType: String = {
        guard let navEndpoint = renderer["navigationEndpoint"] as? [String: Any],
              let watchEndpoint = navEndpoint["watchEndpoint"] as? [String: Any],
              let configs = watchEndpoint["watchEndpointMusicSupportedConfigs"] as? [String: Any],
              let musicConfig = configs["watchEndpointMusicConfig"] as? [String: Any],
              let type = musicConfig["musicVideoType"] as? String
        else { return "(no musicVideoType)" }
        return type
    }()

    return "\(videoId) | \(videoType) | \(title)"
}

/// Returns `(primary, counterpart)` renderers from a queue panel item, handling both the direct
/// and `playlistPanelVideoWrapperRenderer` shapes.
private func panelRenderers(from item: [String: Any]) -> (primary: [String: Any], counterpart: [String: Any]?)? {
    if let direct = item["playlistPanelVideoRenderer"] as? [String: Any] {
        return (direct, nil)
    }

    guard let wrapper = item["playlistPanelVideoWrapperRenderer"] as? [String: Any],
          let primary = (wrapper["primaryRenderer"] as? [String: Any])?["playlistPanelVideoRenderer"] as? [String: Any]
    else {
        return nil
    }

    let counterpart: [String: Any]? = if let counterparts = wrapper["counterpart"] as? [[String: Any]],
                                         let first = counterparts.first,
                                         let counterpartRenderer = first["counterpartRenderer"] as? [String: Any]
    {
        counterpartRenderer["playlistPanelVideoRenderer"] as? [String: Any]
    } else {
        nil
    }

    return (primary, counterpart)
}

/// Recursively collects playlist panel items from a response.
private func collectPanelItems(in value: Any, into items: inout [[String: Any]]) {
    if let dictionary = value as? [String: Any] {
        if dictionary["playlistPanelVideoRenderer"] != nil || dictionary["playlistPanelVideoWrapperRenderer"] != nil {
            items.append(dictionary)
            return
        }
        for nested in dictionary.values {
            collectPanelItems(in: nested, into: &items)
        }
    } else if let array = value as? [Any] {
        for element in array {
            collectPanelItems(in: element, into: &items)
        }
    }
}

/// Prints the song/video pairing for a video id from `next` and `music/get_queue`.
func exploreVariants(_ videoId: String, verbose: Bool = false, outputFile: String? = nil) async {
    print("🎬 Exploring song/video variants for: \(videoId)")
    print()

    let endpoints: [(String, [String: Any])] = [
        ("next (audio-only)", ["videoId": videoId, "enablePersistentPlaylistPanel": true, "isAudioOnly": true]),
        ("next (no isAudioOnly)", ["videoId": videoId, "enablePersistentPlaylistPanel": true]),
        ("next (RDAMVM radio)", ["videoId": videoId, "playlistId": "RDAMVM\(videoId)", "enablePersistentPlaylistPanel": true]),
        (
            "next (music-supported-configs)",
            [
                "videoId": videoId,
                "playlistId": "RDAMVM\(videoId)",
                "enablePersistentPlaylistPanel": true,
                "isAudioOnly": true,
                "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
                "watchEndpointMusicSupportedConfigs": [
                    "watchEndpointMusicConfig": [
                        "hasPersistentPlaylistPanel": true,
                        "musicVideoType": "MUSIC_VIDEO_TYPE_ATV",
                    ],
                ],
            ]
        ),
        ("music/get_queue", ["videoIds": [videoId]]),
    ]

    for (label, body) in endpoints {
        let endpoint = label.hasPrefix("music/") ? "music/get_queue" : "next"
        print("── \(label) ─────────────────────────────────────────────")
        do {
            let (data, statusCode) = try await makeRequest(endpoint: endpoint, body: body)
            print("✅ HTTP \(statusCode)")

            var items: [[String: Any]] = []
            collectPanelItems(in: data, into: &items)

            if items.isEmpty {
                print("   ⚠️ No playlist panel items found")
            }

            for (index, item) in items.prefix(verbose ? 50 : 10).enumerated() {
                guard let renderers = panelRenderers(from: item) else { continue }
                print("   [\(index)] primary:     \(describePanelRenderer(renderers.primary))")
                if let counterpart = renderers.counterpart {
                    print("         counterpart: \(describePanelRenderer(counterpart))")
                } else {
                    print("         counterpart: (none)")
                }
            }

            if verbose {
                print("\n📄 Raw response (pretty-printed):")
                if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted),
                   let prettyString = String(data: prettyData, encoding: .utf8)
                {
                    print(prettyString)
                }
            }

            if let outputFile {
                if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted) {
                    try prettyData.write(to: URL(fileURLWithPath: outputFile))
                    print("   💾 Saved to: \(outputFile)")
                }
            }
        } catch {
            print("❌ Error: \(error.localizedDescription)")
        }
        print()
    }
}

// MARK: - Album Song Mapping Exploration

/// Prints the song each album music video stands for, read from the queue's watch endpoint params.
///
/// An album music video carries the video id of the song it stands for in field 52 of its watch
/// endpoint params; a song has no such field.
func exploreAlbumSongs(_ albumId: String, verbose: Bool = false, outputFile: String? = nil) async {
    print("💿 Exploring album song mapping: \(albumId)")
    print()

    var playlistId: String? = albumId.hasPrefix("OLAK") ? albumId : nil

    if albumId.hasPrefix("MPREb_") {
        do {
            let (data, statusCode) = try await makeRequest(endpoint: "browse", body: ["browseId": albumId])
            print("🎵 Album page: HTTP \(statusCode)")

            var watchEndpoints: [[String: Any]] = []
            collectWatchEndpoints(in: data, into: &watchEndpoints)
            print("   watch endpoints on the page: \(watchEndpoints.count)")

            for endpoint in watchEndpoints.prefix(verbose ? 500 : 12) {
                let videoId = endpoint["videoId"] as? String ?? "?"
                let params = endpoint["params"] as? String ?? ""
                let playlist = endpoint["playlistId"] as? String ?? "-"
                let songId = albumSongVideoId(inParams: params)
                let shown = params.isEmpty ? "(none)" : "\(params.prefix(24))…"
                print("   \(videoId) | playlist \(playlist) | params \(shown) | song \(songId ?? "-")")
                if playlistId == nil, playlist.hasPrefix("OLAK") { playlistId = playlist }
            }
        } catch {
            print("❌ Album page error: \(error.localizedDescription)")
        }
    }

    guard let queueId = playlistId else {
        print("\n⚠️ The album page named no OLAK playlist id; nothing to ask the queue for")
        return
    }

    print("\n── music/get_queue \(queueId) ───────────────────────────────")
    do {
        let (data, statusCode) = try await makeRequest(
            endpoint: "music/get_queue",
            body: ["playlistId": queueId]
        )
        print("✅ HTTP \(statusCode)")

        var items: [[String: Any]] = []
        collectPanelItems(in: data, into: &items)
        print("   queue entries: \(items.count)")

        var withSongId = 0
        for (index, item) in items.enumerated() {
            guard let renderers = panelRenderers(from: item) else { continue }
            let renderer = renderers.primary
            let videoId = renderer["videoId"] as? String ?? "?"
            let navEndpoint = renderer["navigationEndpoint"] as? [String: Any]
            let watchEndpoint = navEndpoint?["watchEndpoint"] as? [String: Any]
            let params = watchEndpoint?["params"] as? String ?? ""
            let songId = albumSongVideoId(inParams: params)
            if songId != nil { withSongId += 1 }
            print("   [\(index)] \(describePanelRenderer(renderer))")
            print("         params: \(params.isEmpty ? "(none)" : params)")
            print("         song:   \(songId ?? "-")")
            _ = videoId
        }
        print("\n   entries naming a song: \(withSongId) of \(items.count)")

        // The apps' own clients are the ones Morphe reads: the album place of a music video's
        // song is a field WEB_REMIX does not always return.
        var nextSongIds: [String] = []
        let clients: [(name: String, version: String, id: String?)] = [
            ("WEB_REMIX", clientVersion, nil),
            ("ANDROID_MUSIC", "8.15.51", "21"),
        ]
        for client in clients {
            print("\n── next (\(client.name)) \(queueId) ──")
            do {
                let (nextData, nextStatus) = try await makeRequestWithClient(
                    endpoint: "next",
                    body: ["playlistId": queueId, "enablePersistentPlaylistPanel": true],
                    clientName: client.name,
                    clientVersionValue: client.version,
                    clientId: client.id
                )
                print("✅ HTTP \(nextStatus)")

                var nextItems: [[String: Any]] = []
                collectPanelItems(in: nextData, into: &nextItems)
                var nextWithSongId = 0
                for (index, item) in nextItems.enumerated() {
                    guard let renderers = panelRenderers(from: item) else { continue }
                    let renderer = renderers.primary
                    let navEndpoint = renderer["navigationEndpoint"] as? [String: Any]
                    let watchEndpoint = navEndpoint?["watchEndpoint"] as? [String: Any]
                    let params = watchEndpoint?["params"] as? String ?? ""
                    let songId = albumSongVideoId(inParams: params)
                    if let songId {
                        nextWithSongId += 1
                        nextSongIds.append(songId)
                    }
                    print("   [\(index)] \(describePanelRenderer(renderer)) | song \(songId ?? "-")")
                }
                print("   entries naming a song: \(nextWithSongId) of \(nextItems.count)")
            } catch {
                print("❌ next error: \(error.localizedDescription)")
            }
        }

        guard !nextSongIds.isEmpty else { return }

        // The queue entries of the songs themselves, one request for the whole album.
        print("\n── music/get_queue (videoIds: \(nextSongIds.count)) ──")
        do {
            let (songsData, songsStatus) = try await makeRequest(
                endpoint: "music/get_queue",
                body: ["videoIds": nextSongIds]
            )
            print("✅ HTTP \(songsStatus)")
            var songItems: [[String: Any]] = []
            collectPanelItems(in: songsData, into: &songItems)
            for (index, item) in songItems.enumerated() {
                guard let renderers = panelRenderers(from: item) else { continue }
                let renderer = renderers.primary
                let videoId = renderer["videoId"] as? String ?? "?"
                let duration = joinedRunsText(renderer["lengthText"] as? [String: Any]) ?? "-:"
                print("   [\(index)] \(videoId) | \(duration) | \(describePanelRenderer(renderer))")
            }
            print("   song entries: \(songItems.count) of \(nextSongIds.count)")
        } catch {
            print("❌ song fetch error: \(error.localizedDescription)")
        }

        if let outputFile,
           let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted)
        {
            try prettyData.write(to: URL(fileURLWithPath: outputFile))
            print("   💾 Saved to: \(outputFile)")
        }
    } catch {
        print("❌ Queue error: \(error.localizedDescription)")
    }
}

/// Collects every `watchEndpoint` on a response.
private func collectWatchEndpoints(in value: Any, into endpoints: inout [[String: Any]]) {
    if let dictionary = value as? [String: Any] {
        if let watchEndpoint = dictionary["watchEndpoint"] as? [String: Any] {
            endpoints.append(watchEndpoint)
        }
        for nested in dictionary.values {
            collectWatchEndpoints(in: nested, into: &endpoints)
        }
    } else if let array = value as? [Any] {
        for element in array {
            collectWatchEndpoints(in: element, into: &endpoints)
        }
    }
}

/// Decodes the song video id out of an album music video's watch endpoint `params`.
///
/// The params are URL-safe base64 protobuf, with the padding URL encoded, and field 52 holds the
/// video id of the album song the music video stands for.
func albumSongVideoId(inParams params: String) -> String? {
    guard !params.isEmpty, let data = base64URLDecode(params) else { return nil }

    let bytes = [UInt8](data)
    var index = 0
    while index < bytes.count {
        guard let (tag, next) = readVarint(bytes, from: index) else { return nil }
        index = next
        let number = Int(tag >> 3)
        let wireType = Int(tag & 0x7)

        switch wireType {
        case 0:
            guard let (_, next) = readVarint(bytes, from: index) else { return nil }
            index = next
        case 1:
            index += 8
        case 2:
            guard let (length, next) = readVarint(bytes, from: index) else { return nil }
            let start = next
            let end = start + Int(length)
            guard end <= bytes.count else { return nil }
            if number == 52 {
                let value = String(decoding: bytes[start..<end], as: UTF8.self)
                return value.isEmpty ? nil : value
            }
            index = end
        case 5:
            index += 4
        default:
            return nil
        }
    }

    return nil
}

private func readVarint(_ bytes: [UInt8], from index: Int) -> (UInt64, Int)? {
    var value: UInt64 = 0
    var shift: UInt64 = 0
    var cursor = index
    while cursor < bytes.count {
        let byte = bytes[cursor]
        value |= UInt64(byte & 0x7F) << shift
        cursor += 1
        if byte & 0x80 == 0 { return (value, cursor) }
        shift += 7
        if shift > 63 { return nil }
    }
    return nil
}

private func base64URLDecode(_ value: String) -> Data? {
    var text = value
        .replacingOccurrences(of: "%3D", with: "=")
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    while text.count % 4 != 0 { text += "=" }
    return Data(base64Encoded: text)
}

func checkAuthStatus() {
    print("🔐 Authentication Status")
    print("========================\n")

    guard let cookies = loadCookiesFromAppBackup() else {
        print("❌ No cookies found")
        print()
        print("To enable authenticated API access:")
        print("  1. Run the Kaset app")
        print("  2. Sign in to YouTube Music")
        print("  3. Run this tool again — it reads the app's debug export when there is one")
        print("     (~/Library/Application Support/Kaset/cookies.dat) and otherwise the app's")
        print("     cookie archive in the login Keychain")
        return
    }

    let matchingCookies = filterCookiesForMusicYouTube(cookies)
    print("✅ Found \(cookies.count) cookies")
    print("✅ \(matchingCookies.count) cookies match music.youtube.com domain\n")

    // Check for key auth cookies (in youtube.com domain)
    let authCookieNames = ["SAPISID", "__Secure-3PAPISID", "SID", "HSID", "SSID", "APISID", "__Secure-1PAPISID"]

    print("Auth cookies (youtube.com domain):")
    for name in authCookieNames {
        if let cookie = matchingCookies.first(where: { $0.name == name }) {
            var status = "✅"
            var expiry = ""

            if let date = cookie.expiresDate {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .short
                expiry = formatter.string(from: date)

                if date < Date() {
                    status = "⚠️ EXPIRED"
                }
            } else if cookie.isSessionOnly {
                expiry = "session-only"
            }

            print("  \(status) \(name): expires \(expiry)")
        } else {
            print("  ❌ \(name): not found")
        }
    }

    print()

    // Check if we can compute SAPISIDHASH. The cookie's value is deliberately not printed, not even
    // truncated: this output lands in terminals, logs and transcripts, and a cookie fragment is still
    // a credential fragment.
    if getSAPISID(from: cookies) != nil {
        print("✅ Can compute SAPISIDHASH for authenticated requests")
    } else {
        print("❌ Cannot compute SAPISIDHASH - missing SAPISID cookie")
    }
}

// MARK: - Account Discovery

/// Discovers all available accounts (primary + brand accounts) by probing authuser indices
func discoverAccounts(verbose: Bool) async {
    print("🔍 Discovering Accounts")
    print("=======================\n")

    guard loadCookiesFromAppBackup() != nil else {
        print("❌ No cookies found. Please sign in to Kaset first.")
        return
    }

    var accounts: [(index: Int, name: String, handle: String?)] = []
    let maxAttempts = 10 // Probe up to 10 accounts

    for index in 0 ..< maxAttempts {
        if verbose {
            print("  Probing authuser=\(index)...")
        }

        if let accountInfo = await fetchAccountInfo(authUserIndex: index, verbose: verbose) {
            accounts.append((index: index, name: accountInfo.name, handle: accountInfo.handle))
            if verbose {
                print("    ✅ Found: \(accountInfo.name)")
            }
        } else {
            // No more accounts at this index
            if verbose {
                print("    ❌ No account at index \(index)")
            }
            // If we found at least one account, stop after first failure
            // Brand accounts are typically consecutive starting from 0
            if !accounts.isEmpty {
                break
            }
        }
    }

    print()
    if accounts.isEmpty {
        print("❌ No accounts found. Make sure you're signed in.")
    } else {
        print("📋 Found \(accounts.count) account(s):\n")
        for account in accounts {
            let handleStr = account.handle.map { " (\($0))" } ?? ""
            let typeStr = account.index == 0 ? " [Primary]" : " [Brand Account]"
            print("  \(account.index): \(account.name)\(handleStr)\(typeStr)")
        }
        print()
        print("💡 Use --authuser N to make requests as a specific account")
        print("   Example: ./api-explorer.swift browse FEmusic_liked_playlists --authuser 1")
    }
}

/// Fetches account info for a specific authuser index
private func fetchAccountInfo(authUserIndex: Int, verbose: Bool) async -> (name: String, handle: String?)? {
    let url = URL(string: "\(baseURL)/account/account_menu?key=\(apiKey)")!
    var request = URLRequest(url: url)
    request.httpMethod = "POST"

    let headers = buildHeaders(authenticated: true, authUserIndex: authUserIndex)
    for (key, value) in headers {
        request.setValue(value, forHTTPHeaderField: key)
    }

    let body: [String: Any] = [
        "context": [
            "client": [
                "clientName": "WEB_REMIX",
                "clientVersion": "1.20241127.01.00",
            ],
        ],
    ]

    request.httpBody = try? JSONSerialization.data(withJSONObject: body)

    do {
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            return nil
        }

        // 401/403 means no account at this index
        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            return nil
        }

        guard httpResponse.statusCode == 200 else {
            if verbose {
                print("    HTTP \(httpResponse.statusCode)")
            }
            return nil
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        // Check if we got an error response
        if json["error"] != nil {
            return nil
        }

        // Extract account name from response
        // Path: actions[0].openPopupAction.popup.multiPageMenuRenderer.header.activeAccountHeaderRenderer.accountName.runs[0].text
        guard let actions = json["actions"] as? [[String: Any]],
              let firstAction = actions.first,
              let openPopupAction = firstAction["openPopupAction"] as? [String: Any],
              let popup = openPopupAction["popup"] as? [String: Any],
              let multiPageMenuRenderer = popup["multiPageMenuRenderer"] as? [String: Any],
              let header = multiPageMenuRenderer["header"] as? [String: Any],
              let activeAccountHeaderRenderer = header["activeAccountHeaderRenderer"] as? [String: Any]
        else {
            return nil
        }

        // Extract account name
        var accountName: String?
        if let accountNameObj = activeAccountHeaderRenderer["accountName"] as? [String: Any],
           let runs = accountNameObj["runs"] as? [[String: Any]],
           let firstRun = runs.first,
           let text = firstRun["text"] as? String
        {
            accountName = text
        }

        guard let name = accountName, !name.isEmpty else {
            return nil
        }

        // Extract channel handle (optional)
        var channelHandle: String?
        if let channelHandleObj = activeAccountHeaderRenderer["channelHandle"] as? [String: Any],
           let runs = channelHandleObj["runs"] as? [[String: Any]],
           let firstRun = runs.first,
           let text = firstRun["text"] as? String
        {
            channelHandle = text
        }

        return (name: name, handle: channelHandle)

    } catch {
        if verbose {
            print("    Error: \(error.localizedDescription)")
        }
        return nil
    }
}

// MARK: - Brand Account Discovery

/// Discovers all brand accounts using the account/accounts_list endpoint
func discoverBrandAccounts(verbose: Bool) async {
    print("🔍 Discovering Brand Accounts")
    print("=============================\n")

    guard loadCookiesFromAppBackup() != nil else {
        print("❌ No cookies found. Please sign in to Kaset first.")
        return
    }

    do {
        let (data, statusCode) = try await makeRequest(
            endpoint: "account/accounts_list",
            body: [:],
            authenticated: true
        )

        guard statusCode == 200 else {
            print("❌ HTTP \(statusCode) - Failed to fetch accounts list")
            return
        }

        // Parse accounts from response
        // Path: actions[0].getMultiPageMenuAction.menu.multiPageMenuRenderer.sections[0]
        //       .accountSectionListRenderer.contents[0].accountItemSectionRenderer.contents[]
        guard let actions = data["actions"] as? [[String: Any]],
              let firstAction = actions.first,
              let getMultiPageMenuAction = firstAction["getMultiPageMenuAction"] as? [String: Any],
              let menu = getMultiPageMenuAction["menu"] as? [String: Any],
              let multiPageMenuRenderer = menu["multiPageMenuRenderer"] as? [String: Any],
              let sections = multiPageMenuRenderer["sections"] as? [[String: Any]],
              let firstSection = sections.first,
              let accountSectionListRenderer = firstSection["accountSectionListRenderer"] as? [String: Any],
              let contents = accountSectionListRenderer["contents"] as? [[String: Any]],
              let firstContent = contents.first,
              let accountItemSectionRenderer = firstContent["accountItemSectionRenderer"] as? [String: Any],
              let accountItems = accountItemSectionRenderer["contents"] as? [[String: Any]]
        else {
            print("❌ Failed to parse accounts list response")
            if verbose {
                print("\nResponse structure:")
                if let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted),
                   let prettyString = String(data: prettyData, encoding: .utf8)
                {
                    print(prettyString)
                }
            }
            return
        }

        // Also get the Google account header for the email
        var googleEmail: String?
        if let header = accountSectionListRenderer["header"] as? [String: Any],
           let googleAccountHeaderRenderer = header["googleAccountHeaderRenderer"] as? [String: Any],
           let email = googleAccountHeaderRenderer["email"] as? [String: Any],
           let runs = email["runs"] as? [[String: Any]],
           let firstRun = runs.first,
           let text = firstRun["text"] as? String
        {
            googleEmail = text
        }

        if let email = googleEmail {
            print("📧 Google Account: \(email)\n")
        }

        // Extract account info from each item
        var accounts: [(name: String, handle: String?, brandId: String?, isSelected: Bool)] = []

        for accountItem in accountItems {
            guard let item = accountItem["accountItem"] as? [String: Any] else {
                continue
            }

            // Extract account name
            var name: String?
            if let accountName = item["accountName"] as? [String: Any],
               let runs = accountName["runs"] as? [[String: Any]],
               let firstRun = runs.first,
               let text = firstRun["text"] as? String
            {
                name = text
            }

            // Extract channel handle
            var handle: String?
            if let channelHandle = item["channelHandle"] as? [String: Any],
               let runs = channelHandle["runs"] as? [[String: Any]],
               let firstRun = runs.first,
               let text = firstRun["text"] as? String
            {
                handle = text
            }

            // Extract brand account ID from pageIdToken
            var brandId: String?
            if let serviceEndpoint = item["serviceEndpoint"] as? [String: Any],
               let selectActiveIdentityEndpoint = serviceEndpoint["selectActiveIdentityEndpoint"] as? [String: Any],
               let supportedTokens = selectActiveIdentityEndpoint["supportedTokens"] as? [[String: Any]]
            {
                for token in supportedTokens {
                    if let pageIdToken = token["pageIdToken"] as? [String: Any],
                       let pageId = pageIdToken["pageId"] as? String
                    {
                        brandId = pageId
                        break
                    }
                }
            }

            // Check if selected
            let isSelected = item["isSelected"] as? Bool ?? false

            if let accountName = name {
                accounts.append((name: accountName, handle: handle, brandId: brandId, isSelected: isSelected))
            }
        }

        if accounts.isEmpty {
            print("❌ No accounts found in response")
            return
        }

        print("📋 Found \(accounts.count) account(s):\n")

        for (index, account) in accounts.enumerated() {
            let handleStr = account.handle.map { " (\($0))" } ?? ""
            let selectedStr = account.isSelected ? " ← current" : ""
            let typeStr = account.brandId == nil ? " [Primary]" : " [Brand Account]"

            print("  \(index): \(account.name)\(handleStr)\(typeStr)\(selectedStr)")

            if let brandId = account.brandId {
                print("     Brand ID: \(brandId)")
            }
        }

        print()
        print("💡 To use a brand account, use the --brand flag with the Brand ID:")
        print("   Example: ./api-explorer.swift browse FEmusic_liked_playlists --brand <ID>")
        print()
        print("   This sets context.user.onBehalfOfUser in the request body,")
        print("   which is required for brand account access.")

    } catch {
        print("❌ Error: \(error.localizedDescription)")
    }
}

// MARK: - Transcript Exploration

/// Transcript metadata scraped from a YouTube watch page.
private struct WatchPageTranscriptInfo {
    /// `getTranscriptEndpoint.params` — the protobuf blob `get_transcript` expects.
    var transcriptParams: String?
    /// Timed-text caption track URLs found in the page's player response.
    var captionURLs: [String]
    /// Visitor data advertised by the page; some youtubei endpoints reject requests without it.
    var visitorData: String?
}

/// Returns the first capture group of `pattern` in `text`, if any.
private func firstRegexMatch(in text: String, pattern: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
        return nil
    }
    let range = NSRange(text.startIndex..., in: text)
    guard let match = regex.firstMatch(in: text, range: range),
          match.numberOfRanges > 1,
          let matchRange = Range(match.range(at: 1), in: text)
    else {
        return nil
    }
    return String(text[matchRange])
}

/// Returns every first capture group of `pattern` in `text`.
private func allRegexMatches(in text: String, pattern: String) -> [String] {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
        return []
    }
    let range = NSRange(text.startIndex..., in: text)
    return regex.matches(in: text, range: range).compactMap { match in
        guard match.numberOfRanges > 1, let matchRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[matchRange])
    }
}

/// Fetches a YouTube watch page and extracts the transcript request parameters.
///
/// The watch page embeds `getTranscriptEndpoint.params`, the protobuf blob the
/// `get_transcript` endpoint requires. This is the only documented way to learn it
/// without reverse-engineering the protobuf schema by hand.
private func fetchWatchPageTranscriptInfo(videoId: String) async throws -> WatchPageTranscriptInfo {
    guard let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)") else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid video ID"])
    }

    var request = URLRequest(url: url)
    request.setValue(
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
        forHTTPHeaderField: "User-Agent"
    )
    request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

    let (data, _) = try await URLSession.shared.data(for: request)
    let html = String(decoding: data, as: UTF8.self)

    // The watch page embeds this value URL-encoded; `get_transcript` expects the
    // decoded base64 (padding included).
    let rawParams = firstRegexMatch(in: html, pattern: "\"getTranscriptEndpoint\":\\{\"params\":\"([^\"]+)\"")

    return WatchPageTranscriptInfo(
        transcriptParams: rawParams?.removingPercentEncoding ?? rawParams,
        captionURLs: allRegexMatches(in: html, pattern: "\"baseUrl\":\"([^\"]+timedtext[^\"]*)\""),
        visitorData: firstRegexMatch(in: html, pattern: "\"visitorData\":\"([^\"]+)\"")
    )
}

/// Performs a POST against an arbitrary `youtubei/v1` host with an explicit client
/// identity, used to find which client accepts a given request body. Authenticated requests use the
/// Music host's session and origin.
private func makeHostRequest(
    host: String,
    endpoint: String,
    body: [String: Any],
    clientName: String,
    clientVersionValue: String,
    key: String,
    visitorData: String? = nil,
    authenticated: Bool = false
) async throws -> (data: [String: Any], statusCode: Int) {
    guard let url = URL(string: "\(host)/youtubei/v1/\(endpoint)?key=\(key)&prettyPrint=false") else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
        forHTTPHeaderField: "User-Agent"
    )
    if authenticated {
        for (field, value) in buildHeaders(authenticated: true) {
            request.setValue(value, forHTTPHeaderField: field)
        }
    } else {
        request.setValue(host, forHTTPHeaderField: "Origin")
        request.setValue("\(host)/", forHTTPHeaderField: "Referer")
    }
    if let visitorData {
        request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
    }

    var clientContext: [String: Any] = [
        "clientName": clientName,
        "clientVersion": clientVersionValue,
        "hl": "en",
        "gl": "US",
    ]
    if let visitorData {
        clientContext["visitorData"] = visitorData
    }

    var fullBody = body
    fullBody["context"] = [
        "client": clientContext,
        "user": ["lockedSafetyMode": false],
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: fullBody)

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse,
          let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
    }

    return (json, httpResponse.statusCode)
}

/// Explores the transcript flow for a video: learns the request parameters from the
/// watch page, calls `get_transcript`, and prints the resulting cue structure.
/// Explores the audio streams `player` offers a video, per client, and checks that the URL a
/// format carries can be read. Used to decide whether the app can fetch a track's audio to run
/// vocal separation on it.
func exploreStream(_ videoId: String) async {
    let attempts: [(label: String, clientName: String, clientVersionValue: String)] = [
        ("music.youtube.com / ANDROID", "ANDROID", "20.10.38"),
        ("music.youtube.com / IOS", "IOS", "20.10.4"),
        ("music.youtube.com / ANDROID_MUSIC", "ANDROID_MUSIC", "8.15.51"),
        ("music.youtube.com / WEB_REMIX", "WEB_REMIX", clientVersion),
    ]

    print("🎧 Exploring audio streams for: \(videoId)")
    print()

    for attempt in attempts {
        for authenticated in [false, true] {
            print("📡 player → \(attempt.label)\(authenticated ? " (signed in)" : " (no cookies)")")
            do {
                let (data, statusCode) = try await makeHostRequest(
                    host: "https://music.youtube.com",
                    endpoint: "player",
                    body: ["videoId": videoId, "contentCheckOk": true, "racyCheckOk": true],
                    clientName: attempt.clientName,
                    clientVersionValue: attempt.clientVersionValue,
                    key: apiKey,
                    authenticated: authenticated
                )
                guard statusCode == 200 else {
                    print("⚠️  HTTP \(statusCode)")
                    continue
                }
            let playability = data["playabilityStatus"] as? [String: Any]
            print("   playability: \(playability?["status"] as? String ?? "?") \(playability?["reason"] as? String ?? "")")
            guard let streaming = data["streamingData"] as? [String: Any],
                  let formats = streaming["adaptiveFormats"] as? [[String: Any]]
            else {
                print("   ⚠️  No streamingData.adaptiveFormats")
                continue
            }
            let audio = formats.filter { ($0["mimeType"] as? String ?? "").hasPrefix("audio/") }
            print("   \(audio.count) audio format(s)")
            for format in audio {
                let itag = format["itag"] as? Int ?? -1
                let mime = format["mimeType"] as? String ?? "?"
                let bitrate = format["bitrate"] as? Int ?? 0
                let hasURL = (format["url"] as? String)?.isEmpty == false
                let hasCipher = (format["signatureCipher"] as? String)?.isEmpty == false
                print("   • itag \(itag) \(mime) \(bitrate / 1000) kbps url=\(hasURL ? "yes" : "no") cipher=\(hasCipher ? "yes" : "no")")
            }
            // Probe the format the app picks (the highest-bitrate audio/mp4 with a plain URL) the
            // way the separator fetches it: query-parameter ranges at the start and past 1 MB.
            // Without a PO token the mobile clients' URLs stop answering past about 1 MB with 403.
            if let preferred = audio
                .filter({ ($0["mimeType"] as? String ?? "").hasPrefix("audio/mp4") && ($0["url"] as? String)?.isEmpty == false })
                .max(by: { ($0["bitrate"] as? Int ?? 0) < ($1["bitrate"] as? Int ?? 0) }),
               let urlString = preferred["url"] as? String,
               let url = URL(string: urlString)
            {
                for range in ["0-1023", "1048576-1049599"] {
                    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { continue }
                    let existing = components.queryItems ?? []
                    components.queryItems = existing + [URLQueryItem(name: "range", value: range)]
                    guard let ranged = components.url else { continue }
                    var request = URLRequest(url: ranged)
                    request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
                    let (first, response) = try await URLSession.shared.data(for: request)
                    let http = response as? HTTPURLResponse
                    print("   fetch itag \(preferred["itag"] as? Int ?? -1) (best audio/mp4) range=\(range): HTTP \(http?.statusCode ?? -1), \(first.count) bytes")
                }
            }
            } catch {
                print("❌ \(error.localizedDescription)")
            }
            print()
        }
    }
}

func exploreTranscript(_ videoId: String, verbose: Bool = false, outputFile: String? = nil) async {
    print("📝 Exploring transcript for: \(videoId)")
    print()

    let info: WatchPageTranscriptInfo
    do {
        info = try await fetchWatchPageTranscriptInfo(videoId: videoId)
    } catch {
        print("❌ Failed to fetch watch page: \(error.localizedDescription)")
        return
    }

    guard let params = info.transcriptParams else {
        print("❌ No getTranscriptEndpoint.params found on the watch page (no transcript for this video)")
        if !info.captionURLs.isEmpty {
            print("   But \(info.captionURLs.count) timed-text caption track(s) were found.")
        }
        return
    }

    print("✅ Found getTranscriptEndpoint.params")
    print("   params: \(params)")

    if let decoded = Data(base64Encoded: params) {
        let hex = decoded.map { String(format: "%02x", $0) }.joined(separator: " ")
        let ascii = decoded.map { byte -> String in
            (0x20 ... 0x7E).contains(byte) ? String(UnicodeScalar(byte)) : "."
        }.joined()
        print("   decoded (\(decoded.count) bytes): \(hex)")
        print("   ascii: \"\(ascii)\"")
    }

    print()
    print("   visitorData: \(info.visitorData?.prefix(24) ?? "none")...")
    print()
    print("ℹ️  get_transcript is known to reject these params with HTTP 400 (precondition check")
    print("   failed) for the music, web and mobile clients, so it is only probed once below.")

    do {
        let (data, statusCode) = try await makeHostRequest(
            host: "https://music.youtube.com",
            endpoint: "get_transcript",
            body: ["params": params],
            clientName: "WEB_REMIX",
            clientVersionValue: clientVersion,
            key: apiKey,
            visitorData: info.visitorData
        )

        if statusCode == 200 {
            print()
            print("✅ get_transcript answered HTTP 200 — the endpoint accepts the watch page params again")
            printTranscriptCues(data)

            if let outputFile,
               let prettyData = try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted)
            {
                try? prettyData.write(to: URL(fileURLWithPath: outputFile))
                print("\n💾 Saved to: \(outputFile)")
            }

            return
        }

        let message = (data["error"] as? [String: Any])?["message"] as? String ?? "unknown error"
        print()
        print("⚠️  get_transcript → HTTP \(statusCode): \(message)")
    } catch {
        print("❌ get_transcript error: \(error.localizedDescription)")
    }

    print()
    print("↩️  Using the player endpoint's caption tracks instead...")
    await exploreCaptionTracks(videoId: videoId, verbose: verbose)
}

/// Explores the caption tracks returned by the `player` endpoint and fetches one
/// timed-text track, which is the fallback source for transcript text and timings.
func exploreCaptionTracks(videoId: String, verbose: Bool = false) async {
    let attempts: [(label: String, host: String, clientName: String, clientVersionAttempt: String, key: String)] = [
        ("music.youtube.com / ANDROID", "https://music.youtube.com", "ANDROID", "20.10.38", apiKey),
        ("www.youtube.com / ANDROID", "https://www.youtube.com", "ANDROID", "20.10.38", youtubeWebAPIKey),
        ("music.youtube.com / IOS", "https://music.youtube.com", "IOS", "20.10.4", apiKey),
        ("www.youtube.com / IOS", "https://www.youtube.com", "IOS", "20.10.4", youtubeWebAPIKey),
        ("www.youtube.com / WEB", "https://www.youtube.com", "WEB", youtubeWebClientVersion, youtubeWebAPIKey),
    ]

    // The `www.youtube.com` rows carry no key unless one was exported, so they are skipped here.
    for attempt in attempts where !attempt.key.isEmpty {
        print()
        print("📡 player → \(attempt.label)")

        do {
            let (data, statusCode) = try await makeHostRequest(
                host: attempt.host,
                endpoint: "player",
                body: [
                    "videoId": videoId,
                    "contentCheckOk": true,
                    "racyCheckOk": true,
                ],
                clientName: attempt.clientName,
                clientVersionValue: attempt.clientVersionAttempt,
                key: attempt.key
            )

            guard statusCode == 200 else {
                print("⚠️  HTTP \(statusCode)")
                continue
            }

            guard let captions = data["captions"] as? [String: Any],
                  let tracklist = captions["playerCaptionsTracklistRenderer"] as? [String: Any],
                  let tracks = tracklist["captionTracks"] as? [[String: Any]]
            else {
                let playability = data["playabilityStatus"] as? [String: Any]
                print("⚠️  No caption tracks (playability: \(playability?["status"] as? String ?? "?"), reason: \(playability?["reason"] as? String ?? "-"))")
                continue
            }

            print("✅ HTTP 200 — \(tracks.count) caption track(s)")
            printChapterCandidates(from: data, label: attempt.label)
            for track in tracks.prefix(6) {
                let language = track["languageCode"] as? String ?? "?"
                let kind = track["kind"] as? String ?? "manual"
                let baseURL = track["baseUrl"] as? String ?? ""
                let name = (track["name"] as? [String: Any])?["runs"] as? [[String: Any]]
                let label = name?.first?["text"] as? String ?? language
                print("   • \(language) [\(kind)] \(label)")
                print("     \(baseURL.prefix(150))")
            }

            guard let firstTrack = tracks.first, let baseURL = firstTrack["baseUrl"] as? String else { continue }
            await fetchTimedText(baseURL: baseURL, verbose: verbose)
            return
        } catch {
            print("❌ Error: \(error.localizedDescription)")
        }
    }

    print()
    print("❌ No caption tracks available either")
}

/// Explores where a video's chapters live in the YouTube payloads.
///
/// Chapters are not a first-class Music API concept: the watch player embeds them as player
/// bar markers, and other shapes hide them inside engagement panels. Rather than guessing the
/// path, this walks every payload it can get and reports each chapter-shaped key it finds.
func exploreChapters(_ videoId: String, verbose: Bool = false) async {
    print("🔖 Exploring chapters for: \(videoId)")

    let attempts: [(label: String, host: String, clientName: String, clientVersionAttempt: String, key: String)] = [
        ("music.youtube.com / ANDROID", "https://music.youtube.com", "ANDROID", "20.10.38", apiKey),
        ("music.youtube.com / WEB_REMIX", "https://music.youtube.com", "WEB_REMIX", clientVersion, apiKey),
        ("www.youtube.com / ANDROID", "https://www.youtube.com", "ANDROID", "20.10.38", youtubeWebAPIKey),
        ("www.youtube.com / WEB", "https://www.youtube.com", "WEB", youtubeWebClientVersion, youtubeWebAPIKey),
    ]

    // The `www.youtube.com` rows carry no key unless one was exported, so they are skipped here.
    for attempt in attempts where !attempt.key.isEmpty {
        print()
        print("📡 player → \(attempt.label)")

        do {
            let (data, statusCode) = try await makeHostRequest(
                host: attempt.host,
                endpoint: "player",
                body: [
                    "videoId": videoId,
                    "contentCheckOk": true,
                    "racyCheckOk": true,
                ],
                clientName: attempt.clientName,
                clientVersionValue: attempt.clientVersionAttempt,
                key: attempt.key
            )

            guard statusCode == 200 else {
                print("⚠️  HTTP \(statusCode)")
                continue
            }

            printChapterCandidates(from: data, label: attempt.label)
            printChapterMarkers(from: data, verbose: verbose)
            printDescriptionCandidates(from: data, verbose: verbose)
            print("   top-level keys: \(data.keys.sorted().joined(separator: ", "))")

            if verbose {
                let pretty = (try? JSONSerialization.data(withJSONObject: data, options: .prettyPrinted))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "<unprintable>"
                print(pretty)
            }
        } catch {
            print("❌ Error: \(error.localizedDescription)")
        }
    }

    print()
    print("──────── next ────────")

    do {
        let (data, statusCode) = try await makeHostRequest(
            host: "https://music.youtube.com",
            endpoint: "next",
            body: ["videoId": videoId],
            clientName: "WEB_REMIX",
            clientVersionValue: clientVersion,
            key: apiKey
        )

        if statusCode == 200 {
            printChapterCandidates(from: data, label: "next / WEB_REMIX")
            printChapterMarkers(from: data, verbose: verbose)
            printDescriptionCandidates(from: data, verbose: verbose)
            print("\nℹ️  Top-level keys: \(data.keys.sorted().joined(separator: ", "))")
        } else {
            print("⚠️  next → HTTP \(statusCode)")
        }
    } catch {
        print("❌ next error: \(error.localizedDescription)")
    }
}

/// Recursively reports every payload path whose key looks like chapter or marker data.
func chapterCandidatePaths(in value: Any, path: String = "") -> [(path: String, summary: String)] {
    var results: [(path: String, summary: String)] = []

    if let dictionary = value as? [String: Any] {
        for (key, child) in dictionary {
            let childPath = path.isEmpty ? key : "\(path).\(key)"
            let lowercased = key.lowercased()
            if lowercased.contains("chapter") || lowercased.contains("marker") {
                results.append((childPath, summarizeJSONValue(child)))
            }
            results.append(contentsOf: chapterCandidatePaths(in: child, path: childPath))
        }
    } else if let array = value as? [Any] {
        for (index, child) in array.enumerated() where index < 40 {
            results.append(contentsOf: chapterCandidatePaths(in: child, path: "\(path)[\(index)]"))
        }
    }

    return results
}

/// One-line description of a payload node, for the path report.
func summarizeJSONValue(_ value: Any) -> String {
    if let dictionary = value as? [String: Any] {
        let keys = dictionary.keys.sorted()
        let shown = keys.prefix(8).joined(separator: ", ")
        return "{ \(shown)\(keys.count > 8 ? ", …" : "") }"
    }
    if let array = value as? [Any] {
        return "[\(array.count)]"
    }
    return String(String(describing: value).prefix(120))
}

/// Prints the paths that carry chapter-shaped keys, or says so when there are none.
func printChapterCandidates(from data: [String: Any], label: String) {
    let candidates = chapterCandidatePaths(in: data)
    guard !candidates.isEmpty else {
        print("   no chapter/marker keys in \(label)")
        return
    }

    print("   chapter-shaped keys (\(candidates.count)):")
    for candidate in candidates {
        print("   • \(candidate.path) \(candidate.summary)")
    }
}

/// Reports whether a description is available and how many timestamped lines it has.
///
/// When a creator does not use YouTube's own chapter editor, chapters are still derived by
/// YouTube from timestamped description lines — the same rule is usable here.
func printDescriptionCandidates(from data: [String: Any], verbose: Bool = false) {
    var descriptions: [(path: String, text: String)] = []

    if let details = data["videoDetails"] as? [String: Any],
       let description = details["shortDescription"] as? String
    {
        descriptions.append(("videoDetails.shortDescription", description))
    }

    for candidate in descriptionPaths(in: data) {
        descriptions.append(candidate)
    }

    guard !descriptions.isEmpty else {
        print("   no description found")
        return
    }

    for description in descriptions {
        let timestamped = timestampedLines(in: description.text)
        print("   description at \(description.path): \(description.text.count) chars, \(timestamped.count) timestamp line(s)")

        if verbose {
            for line in timestamped.prefix(30) {
                print("      • \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }
}

/// Finds string values that look like video descriptions elsewhere in a payload.
func descriptionPaths(in value: Any, path: String = "") -> [(path: String, text: String)] {
    var results: [(path: String, text: String)] = []

    if let dictionary = value as? [String: Any] {
        for (key, child) in dictionary {
            let childPath = path.isEmpty ? key : "\(path).\(key)"
            let lowercased = key.lowercased()
            if lowercased.contains("description"), let text = child as? String, text.count > 40 {
                results.append((childPath, text))
            }
            results.append(contentsOf: descriptionPaths(in: child, path: childPath))
        }
    } else if let array = value as? [Any] {
        for (index, child) in array.enumerated() where index < 40 {
            results.append(contentsOf: descriptionPaths(in: child, path: "\(path)[\(index)]"))
        }
    }

    return results
}

/// Lines that start with a chapter-style timestamp, e.g. `0:00 Intro` or `01:02:03 Q&A`.
func timestampedLines(in text: String) -> [String] {
    text.split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init)
        .filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.first?.isNumber == true else { return false }
            let head = trimmed.prefix(while: { $0.isNumber || $0 == ":" })
            let parts = head.split(separator: ":")
            guard (2 ... 3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty }) else { return false }
            let rest = trimmed.dropFirst(head.count).trimmingCharacters(in: .whitespaces)
            return !rest.isEmpty
        }
}

/// Decodes a `markersMap` player bar structure when one is present.
func printChapterMarkers(from data: [String: Any], verbose: Bool = false) {
    guard let overlays = data["playerOverlays"] as? [String: Any],
          let overlay = overlays["playerOverlayRenderer"] as? [String: Any],
          let decoratedBar = overlay["decoratedPlayerBarRenderer"] as? [String: Any],
          let innerBar = decoratedBar["decoratedPlayerBarRenderer"] as? [String: Any],
          let playerBar = innerBar["playerBar"] as? [String: Any],
          let multiMarkers = playerBar["multiMarkersPlayerBarRenderer"] as? [String: Any],
          let markersMap = multiMarkers["markersMap"] as? [[String: Any]]
    else {
        return
    }

    print("   ✅ chapter markers found")

    for entry in markersMap {
        let key = entry["key"] as? String ?? "?"
        guard let value = entry["value"] as? [String: Any] else { continue }

        if let chapters = value["chapters"] as? [[String: Any]] {
            print("   [\(key)] \(chapters.count) chapter(s):")
            for chapter in chapters {
                guard let renderer = chapter["chapterRenderer"] as? [String: Any] else { continue }
                let title = (renderer["title"] as? [String: Any])?["simpleText"] as? String ?? "?"
                let start = renderer["timeRangeStartMillis"] as? Int ?? -1
                print("      • \(start) ms — \(title)")
            }
        }

        if verbose {
            print("   [\(key)] value keys: \(value.keys.sorted().joined(separator: ", "))")
        }
    }
}

/// Fetches a timed-text track as JSON3 and prints its segment structure.
private func fetchTimedText(baseURL: String, verbose: Bool) async {
    // The track URL already carries a `fmt=` value; a second one is ignored, so the
    // existing value has to be stripped before choosing the format.
    let sanitizedBaseURL = baseURL.replacingOccurrences(
        of: "&fmt=[^&]*",
        with: "",
        options: .regularExpression
    )

    for format in ["json3", "srv3"] {
        let separator = sanitizedBaseURL.contains("?") ? "&" : "?"
        guard let url = URL(string: "\(sanitizedBaseURL)\(separator)fmt=\(format)") else { continue }

        print()
        print("📥 Fetching timed text (fmt=\(format))...")

        do {
            var request = URLRequest(url: url)
            request.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )

            let (data, response) = try await URLSession.shared.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "?"
            print("   HTTP \(statusCode), \(data.count) bytes, content-type: \(contentType)")

            guard statusCode == 200 else { continue }

            if let preview = String(data: data.prefix(400), encoding: .utf8) {
                print("   preview: \(preview.replacingOccurrences(of: "\n", with: " ").prefix(300))")
            }

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let events = json["events"] as? [[String: Any]]
            {
                func eventText(_ event: [String: Any]) -> String {
                    (event["segs"] as? [[String: Any]])?.compactMap { $0["utf8"] as? String }.joined() ?? ""
                }

                // Events that only carry a line break are dropped, as the app's parser does.
                let segments = events.filter { !eventText($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                print("   ✅ JSON3: \(segments.count) segment(s) with text")
                for event in segments.prefix(6) {
                    let startMs = event["tStartMs"] as? Int ?? 0
                    let durationMs = event["dDurationMs"] as? Int ?? 0
                    print(String(format: "   [%7.2fs +%4.1fs] %@", Double(startMs) / 1000, Double(durationMs) / 1000, eventText(event)))
                }
                return
            }

            if let xml = String(data: data, encoding: .utf8) {
                let paragraphs = allRegexMatches(in: xml, pattern: "<p t=\"([0-9]+)\"")
                let legacyTexts = allRegexMatches(in: xml, pattern: "<text start=\"([^\"]+)\"")

                if !paragraphs.isEmpty {
                    print("   ✅ SRV3: \(paragraphs.count) paragraph(s), first at \(paragraphs.first ?? "-")ms")
                    for (index, line) in parseSRV3Paragraphs(xml).prefix(6).enumerated() {
                        print(String(format: "   %2d [%7.2fs +%4.1fs] %@", index, Double(line.startMs) / 1000, Double(line.durationMs) / 1000, line.text))
                    }
                } else {
                    print("   ✅ SRV1: \(legacyTexts.count) text element(s), first starts at \(legacyTexts.first ?? "-")s")
                }

                if verbose {
                    print(String(xml.prefix(600)))
                }
                return
            }
        } catch {
            print("❌ Error: \(error.localizedDescription)")
        }
    }
}

/// Parses SRV3 timed-text XML (`<p t=\d+ d=\d+>`) into timed lines.
func parseSRV3Paragraphs(_ xml: String) -> [(startMs: Int, durationMs: Int, text: String)] {
    guard let regex = try? NSRegularExpression(
        pattern: "<p ([^>]*)>(.*?)</p>",
        options: [.dotMatchesLineSeparators]
    ) else {
        return []
    }

    let range = NSRange(xml.startIndex..., in: xml)
    return regex.matches(in: xml, range: range).compactMap { match in
        guard match.numberOfRanges > 2,
              let attributeRange = Range(match.range(at: 1), in: xml),
              let textRange = Range(match.range(at: 2), in: xml)
        else {
            return nil
        }

        let attributes = String(xml[attributeRange])
        let startMs = Int(firstRegexMatch(in: attributes, pattern: "t=\"([0-9]+)\"") ?? "") ?? 0
        let durationMs = Int(firstRegexMatch(in: attributes, pattern: "d=\"([0-9]+)\"") ?? "") ?? 0
        let text = String(xml[textRange])
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;#39;", with: "'")
            .replacingOccurrences(of: "&amp;quot;", with: "\"")
            .replacingOccurrences(of: "&amp;amp;", with: "&")
            .replacingOccurrences(of: "&amp;lt;", with: "<")
            .replacingOccurrences(of: "&amp;gt;", with: ">")
            .replacingOccurrences(of: "&amp;nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return (startMs, durationMs, text)
    }
}

/// Prints the transcript cue structure returned by `get_transcript`.
private func printTranscriptCues(_ data: [String: Any]) {
    guard let actions = data["actions"] as? [[String: Any]],
          let content = actions.first?["updateEngagementPanelAction"] as? [String: Any],
          let transcriptRenderer = content["content"] as? [String: Any],
          let body = transcriptRenderer["transcriptRenderer"] as? [String: Any],
          let transcriptBody = body["body"] as? [String: Any],
          let transcriptBodyRenderer = transcriptBody["transcriptBodyRenderer"] as? [String: Any],
          let cueGroups = transcriptBodyRenderer["cueGroups"] as? [[String: Any]]
    else {
        print("⚠️  Response does not contain the expected transcript cue structure")
        return
    }

    var cues: [(startMs: Int, durationMs: Int, text: String)] = []
    for group in cueGroups {
        guard let groupRenderer = group["transcriptCueGroupRenderer"] as? [String: Any],
              let groupCues = groupRenderer["cues"] as? [[String: Any]]
        else { continue }

        for cue in groupCues {
            guard let cueRenderer = cue["transcriptCueRenderer"] as? [String: Any],
                  let startMs = Int(cueRenderer["startOffsetMs"] as? String ?? "") ?? (cueRenderer["startOffsetMs"] as? Int),
                  let cueContent = cueRenderer["cue"] as? [String: Any]
            else { continue }

            let text = cueContent["simpleText"] as? String
                ?? (cueContent["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
                ?? ""
            let durationMs = Int(cueRenderer["durationMs"] as? String ?? "") ?? (cueRenderer["durationMs"] as? Int) ?? 0
            cues.append((startMs, durationMs, text))
        }
    }

    print("📊 Parsed \(cues.count) transcript cue(s):")
    for cue in cues.prefix(8) {
        let seconds = Double(cue.startMs) / 1000
        print(String(format: "   [%7.2fs] %@", seconds, cue.text))
    }
    if cues.count > 8 {
        print("   ... \(cues.count - 8) more")
    }
}

// MARK: - Comments Exploration

/// Collects every payload node whose key mentions comments, with its path.
func commentNodes(in value: Any, path: String = "") -> [(path: String, node: [String: Any])] {
    var results: [(path: String, node: [String: Any])] = []

    if let dictionary = value as? [String: Any] {
        for (key, child) in dictionary {
            let childPath = path.isEmpty ? key : "\(path).\(key)"
            if key.lowercased().contains("comment"), let node = child as? [String: Any] {
                results.append((childPath, node))
            }
            results.append(contentsOf: commentNodes(in: child, path: childPath))
        }
    } else if let array = value as? [Any] {
        for (index, child) in array.enumerated() where index < 60 {
            results.append(contentsOf: commentNodes(in: child, path: "\(path)[\(index)]"))
        }
    }

    return results
}

/// Collects the page sections that declare themselves the comment section.
///
/// A watch page's comments arrive as an `itemSectionRenderer` whose `sectionIdentifier` is
/// `comment-item-section`, so the section key says nothing about comments even though the token
/// inside it is the one that pages them.
func commentSections(in value: Any, path: String = "") -> [(path: String, node: [String: Any])] {
    var results: [(path: String, node: [String: Any])] = []

    if let dictionary = value as? [String: Any] {
        if let identifier = dictionary["sectionIdentifier"] as? String,
           identifier.lowercased().contains("comment")
        {
            results.append((path.isEmpty ? "(root)" : path, dictionary))
        }
        for (key, child) in dictionary {
            let childPath = path.isEmpty ? key : "\(path).\(key)"
            results.append(contentsOf: commentSections(in: child, path: childPath))
        }
    } else if let array = value as? [Any] {
        for (index, child) in array.enumerated() where index < 80 {
            results.append(contentsOf: commentSections(in: child, path: "\(path)[\(index)]"))
        }
    }

    return results
}

/// The web client's Innertube key, read from the watch page it ships in.
///
/// The `www.youtube.com` host needs a key of its own; the page embeds it, so the explorer can
/// probe the host without a credential being written into this file.
private func fetchWebInnertubeKey(videoId: String) async throws -> (key: String, visitorData: String?) {
    guard let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)") else {
        throw NSError(domain: "APIExplorer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid video ID"])
    }

    var request = URLRequest(url: url)
    request.setValue(
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
        forHTTPHeaderField: "User-Agent"
    )
    request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

    let (data, _) = try await URLSession.shared.data(for: request)
    let html = String(decoding: data, as: UTF8.self)

    guard let key = firstRegexMatch(in: html, pattern: "\"INNERTUBE_API_KEY\":\"(AIza[^\"]+)\"") else {
        throw NSError(
            domain: "APIExplorer",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "The watch page named no INNERTUBE_API_KEY"]
        )
    }

    return (key, firstRegexMatch(in: html, pattern: "\"visitorData\":\"([^\"]+)\""))
}

/// Every continuation token inside a payload node, in payload order.
func continuationTokens(in value: Any, into tokens: inout [String]) {
    if let dictionary = value as? [String: Any] {
        if let command = dictionary["continuationCommand"] as? [String: Any],
           let token = command["token"] as? String,
           !token.isEmpty
        {
            tokens.append(token)
        }
        for child in dictionary.values {
            continuationTokens(in: child, into: &tokens)
        }
    } else if let array = value as? [Any] {
        for child in array {
            continuationTokens(in: child, into: &tokens)
        }
    }
}

/// Every renderer dictionary for `key` in a response.
func renderers(named key: String, in value: Any, into found: inout [[String: Any]]) {
    if let dictionary = value as? [String: Any] {
        if let renderer = dictionary[key] as? [String: Any] {
            found.append(renderer)
        }
        for child in dictionary.values {
            renderers(named: key, in: child, into: &found)
        }
    } else if let array = value as? [Any] {
        for child in array {
            renderers(named: key, in: child, into: &found)
        }
    }
}

/// Text of a renderer text node (`simpleText` or `runs`).
func textNode(_ value: Any?) -> String? {
    guard let dictionary = value as? [String: Any] else { return nil }
    if let simple = dictionary["simpleText"] as? String, !simple.isEmpty { return simple }
    return joinedRunsText(dictionary)
}

/// Every key under a payload whose name mentions GIFs, stickers or image attachments.
private func attachmentKeys(in value: Any, path: String = "", depth: Int = 0) -> [String] {
    guard depth < 12 else { return [] }
    var found: [String] = []
    if let dictionary = value as? [String: Any] {
        for (key, child) in dictionary.sorted(by: { $0.key < $1.key }) {
            let childPath = path.isEmpty ? key : "\(path).\(key)"
            let lower = key.lowercased()
            if lower.contains("gif") || lower.contains("sticker") || lower.contains("attach")
                || lower.contains("image")
            {
                found.append(childPath)
            }
            found.append(contentsOf: attachmentKeys(in: child, path: childPath, depth: depth + 1))
        }
    } else if let array = value as? [Any] {
        for (index, child) in array.enumerated() where index < 6 {
            found.append(contentsOf: attachmentKeys(in: child, path: "\(path)[\(index)]", depth: depth + 1))
        }
    }
    return Array(Set(found)).sorted()
}

/// Prints the action endpoints a comment payload carries: the composer's submit endpoint, each
/// comment's toolbar commands, and any GIF or image attachment fields.
///
/// Tokens and parameters are never printed, only their key names and presence.
func printCommentActions(from data: [String: Any], label: String) {
    print("   ── \(label) actions ──")

    for item in commentItems(in: data) {
        guard let header = item["commentsHeaderRenderer"] as? [String: Any],
              let simplebox = (header["createRenderer"] as? [String: Any])?["commentSimpleboxRenderer"] as? [String: Any]
                else { continue }

        print("   composer keys: \(simplebox.keys.sorted().joined(separator: ", "))")
        let buttonKeys = simplebox.keys.filter { $0.lowercased().contains("button") || $0.lowercased().contains("emoji") || $0.lowercased().contains("gif") || $0.lowercased().contains("sticker") }
        print("   composer buttons: \(buttonKeys.sorted().joined(separator: ", "))")
        let composerAttachments = attachmentKeys(in: simplebox)
        if !composerAttachments.isEmpty {
            print("   composer attachment keys: \(composerAttachments.prefix(20).joined(separator: ", "))")
        }
        for (key, child) in simplebox.sorted(by: { $0.key < $1.key }) {
            guard key.lowercased().contains("endpoint") || key.contains("Endpoint") || key == "submitEndpoint" else { continue }
            if let dictionary = child as? [String: Any] {
                print("   composer \(key): \(dictionary.keys.sorted().joined(separator: ", "))")
                for (innerKey, inner) in dictionary.sorted(by: { $0.key < $1.key }) {
                    if let innerDictionary = inner as? [String: Any] {
                        print("      \(innerKey) keys: \(innerDictionary.keys.sorted().joined(separator: ", "))")
                    }
                }
            }
        }
    }

    let mutations = (data["frameworkUpdates"] as? [String: Any])
        .flatMap { $0["entityBatchUpdate"] as? [String: Any] }
        .flatMap { $0["mutations"] as? [[String: Any]] } ?? []

    var printedEntity = false
    var printedToolbar = false
    for mutation in mutations {
        guard let payload = mutation["payload"] as? [String: Any] else { continue }

        if !printedEntity, let entity = payload["commentEntityPayload"] as? [String: Any] {
            printedEntity = true
            print("   entity properties keys: \(((entity["properties"] as? [String: Any])?.keys.sorted() ?? []).joined(separator: ", "))")
            print("   entity toolbar keys: \(((entity["toolbar"] as? [String: Any])?.keys.sorted() ?? []).joined(separator: ", "))")
            print("   entity keys: \(entity.keys.sorted().joined(separator: ", "))")
            let attachments = attachmentKeys(in: entity)
            if !attachments.isEmpty {
                print("   entity attachment keys: \(attachments.prefix(30).joined(separator: ", "))")
            }
            if let content = (entity["properties"] as? [String: Any])?["content"] as? [String: Any] {
                print("   entity content keys: \(content.keys.sorted().joined(separator: ", "))")
            }
        }

        if !printedToolbar, let surface = payload["engagementToolbarSurfaceEntityPayload"] as? [String: Any] {
            printedToolbar = true
            print("   toolbar surface keys: \(surface.keys.sorted().joined(separator: ", "))")
            for (key, value) in surface.sorted(by: { $0.key < $1.key }) {
                guard key.lowercased().contains("command"), let wrapper = value as? [String: Any],
                      let command = wrapper["innertubeCommand"] as? [String: Any]
                else { continue }
                let endpoints = command.keys.filter { $0.lowercased().contains("endpoint") || $0.lowercased().contains("command") }
                print("      \(key): \(command.keys.sorted().joined(separator: ", "))")
                for endpoint in endpoints {
                    if let dictionary = command[endpoint] as? [String: Any] {
                        print("         \(endpoint) keys: \(dictionary.keys.sorted().joined(separator: ", "))")
                        for (innerKey, inner) in dictionary.sorted(by: { $0.key < $1.key }) {
                            if let innerDictionary = inner as? [String: Any] {
                                print("            \(innerKey) keys: \(innerDictionary.keys.sorted().joined(separator: ", "))")
                            } else {
                                print("            \(innerKey): \(type(of: inner))")
                            }
                        }
                    }
                }
            }
        }
    }

    let allAttachments = attachmentKeys(in: data)
        .filter { !$0.contains(".image.") && !$0.contains("avatar") && !$0.contains("thumbnail") }
    if !allAttachments.isEmpty {
        print("   payload attachment keys: \(allAttachments.prefix(30).joined(separator: ", "))")
    }
}

/// The comment continuation items a page carries.
private func commentItems(in data: [String: Any]) -> [[String: Any]] {
    var items: [[String: Any]] = []
    for endpoint in data["onResponseReceivedEndpoints"] as? [[String: Any]] ?? [] {
        if let command = endpoint["reloadContinuationItemsCommand"] as? [String: Any],
           let page = command["continuationItems"] as? [[String: Any]]
        {
            items.append(contentsOf: page)
        }
        if let action = endpoint["appendContinuationItemsAction"] as? [String: Any],
           let page = action["continuationItems"] as? [[String: Any]]
        {
            items.append(contentsOf: page)
        }
    }
    return items
}

/// Reports the comment-shaped keys a payload carries, and the tokens that follow them.
@discardableResult
func printCommentCandidates(from data: [String: Any], label: String, verbose: Bool = false) -> [String] {
    let nodes = commentNodes(in: data) + commentSections(in: data)
    guard !nodes.isEmpty else {
        print("   no comment-shaped keys or comment section in \(label)")
        return []
    }

    var tokens: [String] = []
    print("   comment-shaped keys (\(nodes.count)):")
    for node in nodes.prefix(20) {
        print("   • \(node.path) \(summarizeJSONValue(node.node))")

        let count = textNode(node.node["commentCount"]) ?? textNode(node.node["countText"])
        if let count {
            print("      count: \(count)")
        }

        var nodeTokens: [String] = []
        continuationTokens(in: node.node, into: &nodeTokens)
        for token in nodeTokens where !tokens.contains(token) {
            tokens.append(token)
        }
        if !nodeTokens.isEmpty {
            print("      continuation token(s): \(nodeTokens.count)")
        }

        if verbose {
            let pretty = (try? JSONSerialization.data(withJSONObject: node.node, options: .prettyPrinted))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "<unprintable>"
            print(pretty)
        }
    }

    return tokens
}

/// Prints one page of comment threads and returns the token that pages further.
///
/// A comment page carries `commentThreadRenderer` items whose text lives in `frameworkUpdates`'
/// `commentEntityPayload` entities, keyed by the view model's `commentKey`; the older inline
/// `commentRenderer` shape is read too.
@discardableResult
func printCommentThreads(from data: [String: Any], label: String, limit: Int = 8) -> String? {
    var items: [[String: Any]] = []
    for endpoint in data["onResponseReceivedEndpoints"] as? [[String: Any]] ?? [] {
        if let command = endpoint["reloadContinuationItemsCommand"] as? [String: Any],
           let page = command["continuationItems"] as? [[String: Any]]
        {
            items.append(contentsOf: page)
        }
        if let action = endpoint["appendContinuationItemsAction"] as? [String: Any],
           let page = action["continuationItems"] as? [[String: Any]]
        {
            items.append(contentsOf: page)
        }
    }

    for item in items {
        guard let header = item["commentsHeaderRenderer"] as? [String: Any] else { continue }
        if let count = textNode(header["commentsCount"]) ?? textNode(header["countText"]) {
            print("   total comments: \(count)")
        }

        if let sortMenu = (header["sortMenu"] as? [String: Any])?["sortFilterSubMenuRenderer"] as? [String: Any],
           let entries = sortMenu["subMenuItems"] as? [[String: Any]]
        {
            let titles = entries.compactMap { $0["title"] as? String }
            print("   sort orders: \(titles.joined(separator: ", "))")
        }
    }

    var entities: [String: [String: Any]] = [:]
    if let updates = data["frameworkUpdates"] as? [String: Any],
       let batch = updates["entityBatchUpdate"] as? [String: Any],
       let mutations = batch["mutations"] as? [[String: Any]]
    {
        for mutation in mutations {
            guard let payload = mutation["payload"] as? [String: Any],
                  let entity = payload["commentEntityPayload"] as? [String: Any],
                  let key = entity["key"] as? String
            else { continue }
            entities[key] = entity
        }
    }

    var threads = items.compactMap { $0["commentThreadRenderer"] as? [String: Any] }
    if threads.isEmpty {
        renderers(named: "commentThreadRenderer", in: data, into: &threads)
    }

    print("\n   \(label): \(threads.count) comment thread(s), \(entities.count) comment entities")

    for (index, thread) in threads.prefix(limit).enumerated() {
        let viewModel = (thread["commentViewModel"] as? [String: Any])?["commentViewModel"] as? [String: Any]
        let legacy = (thread["comment"] as? [String: Any])?["commentRenderer"] as? [String: Any]
        let entity = (viewModel?["commentKey"] as? String).flatMap { entities[$0] }
        let properties = entity?["properties"] as? [String: Any]
        let toolbar = entity?["toolbar"] as? [String: Any]

        let author = (entity?["author"] as? [String: Any])?["displayName"] as? String
            ?? textNode(legacy?["authorText"])
            ?? "?"
        let content = (properties?["content"] as? [String: Any])?["content"] as? String
            ?? textNode(legacy?["contentText"])
            ?? "(no text)"
        let published = properties?["publishedTime"] as? String ?? textNode(legacy?["publishedTimeText"]) ?? "?"
        let likes = toolbar?["likeCountNotliked"] as? String ?? textNode(legacy?["voteCount"]) ?? "-"
        let replies = toolbar?["replyCount"] as? String ?? (legacy?["replyCount"] as? Int).map(String.init) ?? "0"
        let replyToken = (thread["replies"] as? [String: Any])?["commentRepliesRenderer"] != nil

        print("   [\(index)] \(author) · \(published) · \(likes) likes · \(replies) replies\(replyToken ? " (replies paged separately)" : "")")
        print("      \(content.prefix(140).replacingOccurrences(of: "\n", with: " "))")
    }

    if threads.isEmpty {
        print("   ⚠️ No comment thread in \(label); keys: \(data.keys.sorted().joined(separator: ", "))")
    }

    guard let last = items.last,
          let continuation = last["continuationItemRenderer"] as? [String: Any]
    else {
        return nil
    }

    return ((continuation["continuationEndpoint"] as? [String: Any])?["continuationCommand"] as? [String: Any])?["token"] as? String
}

/// Explores where a video's or podcast episode's comments live, and how to page them.
///
/// YouTube Music's `next` carries the comments entry point (a count and a token the watch page
/// turns into a comment section); the comments themselves are `next` continuation pages. The probe
/// asks the music host first and the web host second, and follows whichever tokens it finds.
func exploreComments(_ videoId: String, verbose: Bool = false, outputFile: String? = nil) async {
    print("💬 Exploring comments for: \(videoId)")

    var followed = 0

    print()
    print("📡 next → music.youtube.com / WEB_REMIX")
    do {
        let (data, statusCode) = try await makeRequest(
            endpoint: "next",
            body: [
                "videoId": videoId,
                "enablePersistentPlaylistPanel": true,
                "isAudioOnly": true,
            ]
        )
        print("   HTTP \(statusCode)")

        if statusCode == 200 {
            let tokens = printCommentCandidates(from: data, label: "next / WEB_REMIX", verbose: verbose)
            printCommentThreads(from: data, label: "next / WEB_REMIX")
            print("   top-level keys: \(data.keys.sorted().joined(separator: ", "))")

            for token in tokens.prefix(3) {
                followed += 1
                print("\n📡 next continuation → music.youtube.com / WEB_REMIX (\(token.prefix(24))…)")
                let (page, pageStatus) = try await makeRequest(
                    endpoint: "next",
                    body: ["continuation": token]
                )
                print("   HTTP \(pageStatus)")
                if pageStatus == 200 {
                    printCommentThreads(from: page, label: "comments page")
                    printCommentCandidates(from: page, label: "comments page")
                    print("   top-level keys: \(page.keys.sorted().joined(separator: ", "))")

                    if let outputFile,
                       let pretty = try? JSONSerialization.data(withJSONObject: page, options: .prettyPrinted)
                    {
                        try? pretty.write(to: URL(fileURLWithPath: outputFile))
                        print("   💾 Saved comment page to: \(outputFile)")
                    }
                } else {
                    let message = (page["error"] as? [String: Any])?["message"] as? String ?? "unknown error"
                    print("   ⚠️ \(message)")
                }
            }
        }
    } catch {
        print("   ❌ \(error.localizedDescription)")
    }

    // The comments of a music video live on the web watch page; this host needs a key of its own.
    var webKey = youtubeWebAPIKey
    var visitorData: String?
    if webKey.isEmpty {
        print("\n🔑 Reading the web host's key from the watch page…")
        do {
            let info = try await fetchWebInnertubeKey(videoId: videoId)
            webKey = info.key
            visitorData = info.visitorData
            print("   ✅ found one (not printed)")
        } catch {
            print("   ❌ \(error.localizedDescription)")
            print("   Set YOUTUBE_WEB_API_KEY to probe www.youtube.com, where video comments live.")
            return
        }
    }

    print("\n📡 next → www.youtube.com / WEB")
    do {
        let (data, statusCode) = try await makeHostRequest(
            host: "https://www.youtube.com",
            endpoint: "next",
            body: ["videoId": videoId],
            clientName: "WEB",
            clientVersionValue: youtubeWebClientVersion,
            key: webKey,
            visitorData: visitorData
        )
        print("   HTTP \(statusCode)")

        guard statusCode == 200 else { return }

        let tokens = printCommentCandidates(from: data, label: "next / WEB", verbose: verbose)
        printCommentThreads(from: data, label: "next / WEB")
        print("   top-level keys: \(data.keys.sorted().joined(separator: ", "))")

        // The comment section's own token is the first one the watch page's `next` carries.
        var pageToken: String? = tokens.first
        var pageNumber = 0
        while let token = pageToken, pageNumber < 3 {
            pageNumber += 1
            followed += 1
            print("\n📡 comments page \(pageNumber) → www.youtube.com / WEB (\(token.prefix(24))…)")
            let (page, pageStatus) = try await makeHostRequest(
                host: "https://www.youtube.com",
                endpoint: "next",
                body: ["continuation": token],
                clientName: "WEB",
                clientVersionValue: youtubeWebClientVersion,
                key: webKey,
                visitorData: visitorData
            )
            print("   HTTP \(pageStatus)")

            guard pageStatus == 200 else {
                let message = (page["error"] as? [String: Any])?["message"] as? String ?? "unknown error"
                print("   ⚠️ \(message)")
                break
            }

            pageToken = printCommentThreads(from: page, label: "comments page \(pageNumber)")

            if let outputFile, pageNumber == 1,
               let pretty = try? JSONSerialization.data(withJSONObject: page, options: .prettyPrinted)
            {
                try? pretty.write(to: URL(fileURLWithPath: outputFile))
                print("   💾 Saved comment page to: \(outputFile)")
            }
        }
    } catch {
        print("   ❌ \(error.localizedDescription)")
    }

    if followed == 0 {
        print("\n⚠️ No comment continuation token was found for \(videoId)")
    }
}

/// Explores comments on the Music host itself, with the clients the Music app uses.
///
/// The Music app reads a video's comments through `next` on `music.youtube.com` with the `WEB`
/// client, not with `WEB_REMIX`. This probe asks each Music client for the same video and prints
/// the comment section, its action commands and any GIF or sticker fields.
func exploreMusicComments(_ videoId: String, verbose: Bool = false, outputFile: String? = nil) async {
    print("💬 Exploring Music-host comments for: \(videoId)")

    let clients: [(name: String, version: String, id: String?)] = [
        ("WEB", youtubeWebClientVersion, nil),
        ("WEB_REMIX", clientVersion, nil),
        ("ANDROID_MUSIC", "8.15.51", "21"),
    ]

    for client in clients {
        print("\n📡 next → music.youtube.com / \(client.name)")
        do {
            let (data, statusCode) = try await makeHostRequest(
                host: "https://music.youtube.com",
                endpoint: "next",
                body: ["videoId": videoId],
                clientName: client.name,
                clientVersionValue: client.version,
                key: apiKey,
                authenticated: true
            )
            print("   HTTP \(statusCode)")
            guard statusCode == 200 else { continue }

            let tokens = printCommentCandidates(from: data, label: "next / \(client.name)", verbose: verbose)
            printCommentThreads(from: data, label: "next / \(client.name)")
            printCommentActions(from: data, label: "next / \(client.name)")
            print("   top-level keys: \(data.keys.sorted().joined(separator: ", "))")

            guard client.name == "WEB", let token = tokens.first else { continue }

            print("\n📡 comments page → music.youtube.com / WEB (\(token.prefix(24))…)")
            let (page, pageStatus) = try await makeHostRequest(
                host: "https://music.youtube.com",
                endpoint: "next",
                body: ["continuation": token],
                clientName: "WEB",
                clientVersionValue: youtubeWebClientVersion,
                key: apiKey,
                authenticated: true
            )
            print("   HTTP \(pageStatus)")
            guard pageStatus == 200 else { continue }

            printCommentThreads(from: page, label: "comments page")
            printCommentActions(from: page, label: "comments page")

            if let outputFile,
               let pretty = try? JSONSerialization.data(withJSONObject: page, options: .prettyPrinted)
            {
                try? pretty.write(to: URL(fileURLWithPath: outputFile))
                print("   💾 Saved comment page to: \(outputFile)")
            }
        } catch {
            print("   ❌ \(error.localizedDescription)")
        }
    }
}

// MARK: - Lyrics Provider Probe

struct LyricsProbeInfo: Sendable {
    let title: String
    let artist: String
    let album: String?
    let duration: Double?
    let videoId: String?
}

struct LyricsProbeOutcome: Sendable {
    let provider: String
    let capability: String
    let detail: String
    let latencyMs: Int
    var rank: Int {
        switch self.capability {
        case "word": 2
        case "line": 1
        case "plain": 0
        default: -1
        }
    }
    var isAvailable: Bool { self.rank >= 0 }
}

struct LPUnisonEntry: Decodable {
    let format: String?
    let syncType: String?
    let lyrics: String?
    let song: String?
    let artist: String?
}

private func lpFrame(_ request: URLRequest) -> URLRequest {
    var request = request
    request.timeoutInterval = 15
    return request
}

private func lpStripBrackets(_ text: String) -> String {
    var result = text
    for pattern in [#"\(.*\)"#, #"\[.*\]"#, #"（.*）"#] {
        result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func lpKey(_ text: String) -> String {
    var key = lpStripBrackets(text)
        .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
        .lowercased()
    key = key.replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
    return key.trimmingCharacters(in: .whitespaces)
}

private func lpClassifyTTML(_ ttml: String) -> String {
    if ttml.contains("itunes:timing=\"Word\"") || ttml.range(of: #"<span[^>]*\bbegin="#, options: .regularExpression) != nil {
        return "word"
    }
    if ttml.contains("itunes:timing=\"Line\"") || ttml.range(of: #"<p[^>]*\bbegin="#, options: .regularExpression) != nil {
        return "line"
    }
    return "plain"
}

private func probeBetterLyrics(_ info: LyricsProbeInfo) async throws -> (String, String) {
    var components = URLComponents(string: "https://lyrics-api.boidu.dev/getLyrics")!
    var items = [
        URLQueryItem(name: "s", value: info.title),
        URLQueryItem(name: "a", value: info.artist),
    ]
    if let duration = info.duration, duration > 0 {
        items.append(URLQueryItem(name: "d", value: String(Int(duration.rounded()))))
    }
    if let album = info.album, !album.isEmpty {
        items.append(URLQueryItem(name: "al", value: album))
    }
    components.queryItems = items
    var request = URLRequest(url: components.url!)
    request.setValue("Kaset/1.0", forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await URLSession.shared.data(for: lpFrame(request))
    guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
        return ("miss", "HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
    }
    struct Response: Decodable { let ttml: String? }
    let decoded = try JSONDecoder().decode(Response.self, from: data)
    guard let ttml = decoded.ttml, !ttml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return ("miss", "no ttml")
    }
    return (lpClassifyTTML(ttml), "ttml \(ttml.count) chars")
}

private func probeUnison(_ info: LyricsProbeInfo) async throws -> (String, String) {
    func fetch(_ items: [URLQueryItem]) async throws -> LPUnisonEntry? {
        var components = URLComponents(string: "https://unison.boidu.dev/lyrics")!
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.setValue("Kaset/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: lpFrame(request))
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 404 { return nil }
        guard (200 ..< 300).contains(http.statusCode) else { return nil }
        struct Envelope: Decodable { let success: Bool; let data: LPUnisonEntry? }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        return envelope.success ? envelope.data : nil
    }

    var entry: LPUnisonEntry?
    if let videoId = info.videoId, !videoId.isEmpty {
        entry = try await fetch([URLQueryItem(name: "v", value: videoId)])
    }
    if entry == nil {
        var items = [
            URLQueryItem(name: "song", value: info.title),
            URLQueryItem(name: "artist", value: info.artist),
        ]
        if let album = info.album, !album.isEmpty { items.append(URLQueryItem(name: "album", value: album)) }
        if let duration = info.duration, duration > 0 { items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
        entry = try await fetch(items)
    }
    guard let entry, let lyrics = entry.lyrics, !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return ("miss", "no record")
    }
    let format = (entry.format ?? "plain").lowercased()
    let capability: String
    switch format {
    case "ttml":
        capability = lpClassifyTTML(lyrics)
    case "lrc":
        capability = "line"
    default:
        capability = (entry.syncType ?? "").lowercased() == "richsync" ? "word" : "plain"
    }
    return (capability, "format \(format), sync \(entry.syncType ?? "?"), \(lyrics.count) chars")
}

private func probeLRCLib(_ info: LyricsProbeInfo) async throws -> (String, String) {
    var components = URLComponents(string: "https://lrclib.net/api/search")!
    components.queryItems = [
        URLQueryItem(name: "track_name", value: lpStripBrackets(info.title)),
        URLQueryItem(name: "artist_name", value: info.artist),
    ]
    var request = URLRequest(url: components.url!)
    request.setValue("Kaset/1.0", forHTTPHeaderField: "User-Agent")
    let (data, response) = try await URLSession.shared.data(for: lpFrame(request))
    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
        return ("miss", "HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
    }
    struct Entry: Decodable {
        let trackName: String?
        let duration: TimeInterval?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
    }
    let results = try JSONDecoder().decode([Entry].self, from: data)
    let matched = results.filter { entry in
        guard entry.instrumental != true else { return false }
        guard entry.syncedLyrics != nil || entry.plainLyrics != nil else { return false }
        guard lpKey(entry.trackName ?? "") == lpKey(info.title) else { return false }
        if let duration = info.duration, let entryDuration = entry.duration,
           abs(entryDuration - duration) > 10
        {
            return false
        }
        return true
    }
    guard !matched.isEmpty else {
        return ("miss", "\(results.count) hits, none matched")
    }
    if let synced = matched.first(where: { $0.syncedLyrics != nil }) {
        return ("line", "\(matched.count) matched, synced \(synced.syncedLyrics?.count ?? 0) chars")
    }
    return ("plain", "\(matched.count) matched, plain only")
}

private func probeKuGo(_ info: LyricsProbeInfo) async throws -> (String, String) {
    func get(_ url: URL, query: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.setValue("Kaset/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: lpFrame(request))
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    let titleKey = lpKey(info.title)
    let artistTokens = Set(info.artist.lowercased().components(separatedBy: CharacterSet(charactersIn: ",&/")).flatMap { $0.split(separator: " ").map(String.init) }.filter { $0.count > 1 })
    let keyword = "\(lpStripBrackets(info.title)) - \(info.artist)"

    struct SongSearch: Decodable {
        let data: DataField?
        struct DataField: Decodable { let info: [Song]? }
        struct Song: Decodable { let hash: String?; let duration: Int?; let songname: String?; let singername: String? }
    }
    struct LyricsSearch: Decodable {
        let candidates: [Candidate]?
        struct Candidate: Decodable {
            let id: Int64?
            let accesskey: String?
            let song: String?
            let singer: String?
            private enum CodingKeys: String, CodingKey { case id, accesskey, song, singer }
            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let number = try? container.decode(Int64.self, forKey: .id) {
                    self.id = number
                } else if let text = try? container.decode(String.self, forKey: .id) {
                    self.id = Int64(text)
                } else {
                    self.id = nil
                }
                self.accesskey = try? container.decode(String.self, forKey: .accesskey)
                self.song = try? container.decode(String.self, forKey: .song)
                self.singer = try? container.decode(String.self, forKey: .singer)
            }
        }
    }
    struct Download: Decodable { let content: String? }

    func matches(_ song: String?, _ singer: String?) -> Bool {
        guard let song, let singer else { return false }
        guard lpKey(song) == titleKey else { return false }
        if artistTokens.isEmpty { return true }
        let singerLower = singer.lowercased()
        return artistTokens.contains { singerLower.contains($0) }
    }

    let songData = try await get(
        URL(string: "https://mobileservice.kugou.com/api/v3/search/song")!,
        query: [
            URLQueryItem(name: "version", value: "9108"),
            URLQueryItem(name: "plat", value: "0"),
            URLQueryItem(name: "pagesize", value: "8"),
            URLQueryItem(name: "showtype", value: "0"),
            URLQueryItem(name: "keyword", value: keyword),
        ]
    )
    let songs = try JSONDecoder().decode(SongSearch.self, from: songData).data?.info ?? []
    let matchingSongs = songs.filter { matches($0.songname, $0.singername) }
    var candidate: LyricsSearch.Candidate?
    for song in matchingSongs {
        guard let hash = song.hash, !hash.isEmpty else { continue }
        let data = try await get(
            URL(string: "https://lyrics.kugou.com/search")!,
            query: [
                URLQueryItem(name: "ver", value: "1"),
                URLQueryItem(name: "man", value: "yes"),
                URLQueryItem(name: "client", value: "pc"),
                URLQueryItem(name: "hash", value: hash),
            ]
        )
        if let first = try JSONDecoder().decode(LyricsSearch.self, from: data).candidates?.first {
            candidate = first
            break
        }
    }
    if candidate == nil {
        var query = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "keyword", value: keyword),
        ]
        if let duration = info.duration { query.append(URLQueryItem(name: "duration", value: "\(Int(duration) * 1000)")) }
        let data = try await get(URL(string: "https://lyrics.kugou.com/search")!, query: query)
        candidate = try JSONDecoder().decode(LyricsSearch.self, from: data).candidates?.first { matches($0.song, $0.singer) }
    }
    guard let candidate, let id = candidate.id, let accessKey = candidate.accesskey else {
        return ("miss", "\(songs.count) songs, no lyrics match")
    }
    let downloadData = try await get(
        URL(string: "https://lyrics.kugou.com/download")!,
        query: [
            URLQueryItem(name: "fmt", value: "lrc"),
            URLQueryItem(name: "charset", value: "utf8"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "id", value: "\(id)"),
            URLQueryItem(name: "accesskey", value: accessKey),
        ]
    )
    guard let content = try JSONDecoder().decode(Download.self, from: downloadData).content,
          let decoded = Data(base64Encoded: content.components(separatedBy: .whitespacesAndNewlines).joined()),
          let text = String(data: decoded, encoding: .utf8),
          !text.isEmpty
    else {
        return ("miss", "empty download")
    }
    let hasTags = text.range(of: #"(?m)^\[\d{2}:\d{2}\.\d{2,3}\]"#, options: .regularExpression) != nil
    return hasTags ? ("line", "lrc \(text.count) chars") : ("miss", "lrc without timestamps")
}

private func probePaxsenix(_ info: LyricsProbeInfo) async throws -> (String, String) {
    let browserUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:95.0) Gecko/20100101 Firefox/95.0"
    func regexMatch(_ string: String, _ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string))
        else { return nil }
        let target = match.numberOfRanges > 1 ? match.range(at: 1) : match.range
        guard let range = Range(target, in: string) else { return nil }
        return String(string[range])
    }

    // Apple Music web token: page -> index js -> bearer token.
    var pageRequest = URLRequest(url: URL(string: "https://beta.music.apple.com")!)
    pageRequest.setValue(browserUA, forHTTPHeaderField: "User-Agent")
    let (pageData, _) = try await URLSession.shared.data(for: lpFrame(pageRequest))
    let page = String(data: pageData, encoding: .utf8) ?? ""
    guard let jsPath = regexMatch(page, #"/assets/index~[^/]+\.js"#) else {
        return ("miss", "token: no js path (page \(pageData.count) bytes, starts \(page.prefix(40).replacingOccurrences(of: "\n", with: " ")))")
    }
    var scriptRequest = URLRequest(url: URL(string: "https://beta.music.apple.com" + jsPath)!)
    scriptRequest.setValue(browserUA, forHTTPHeaderField: "User-Agent")
    let (scriptData, _) = try await URLSession.shared.data(for: lpFrame(scriptRequest))
    let script = String(data: scriptData, encoding: .utf8) ?? ""
    guard let token = regexMatch(script, #"eyJ[A-Za-z0-9\-_=]+\.[A-Za-z0-9\-_=]+\.[A-Za-z0-9\-_=]+"#) else {
        return ("miss", "token: no bearer")
    }

    var searchComponents = URLComponents(string: "https://amp-api.music.apple.com/v1/catalog/us/search")!
    searchComponents.queryItems = [
        URLQueryItem(name: "term", value: "\(lpStripBrackets(info.title)) \(info.artist)"),
        URLQueryItem(name: "types", value: "songs"),
        URLQueryItem(name: "limit", value: "25"),
        URLQueryItem(name: "l", value: "en-US"),
        URLQueryItem(name: "platform", value: "web"),
    ]
    var searchRequest = URLRequest(url: searchComponents.url!)
    searchRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    searchRequest.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
    searchRequest.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
    searchRequest.setValue(browserUA, forHTTPHeaderField: "User-Agent")
    searchRequest.setValue("application/json", forHTTPHeaderField: "Accept")
    let (searchData, searchResponse) = try await URLSession.shared.data(for: lpFrame(searchRequest))
    guard let searchHTTP = searchResponse as? HTTPURLResponse, (200 ..< 300).contains(searchHTTP.statusCode) else {
        return ("miss", "apple search HTTP \((searchResponse as? HTTPURLResponse)?.statusCode ?? -1)")
    }
    let searchJSON = (try? JSONSerialization.jsonObject(with: searchData)) as? [String: Any]
    let results = searchJSON?["results"] as? [String: Any]
    let songs = results?["songs"] as? [String: Any]
    let dataArray = songs?["data"] as? [[String: Any]] ?? []
    let resources = searchJSON?["resources"] as? [String: Any]
    let resourceSongs = resources?["songs"] as? [String: Any]

    var scored: [(id: String, score: Double)] = []
    for ref in dataArray {
        guard let id = ref["id"] as? String else { continue }
        let attributes = (resourceSongs?[id] as? [String: Any])?["attributes"] as? [String: Any]
            ?? ref["attributes"] as? [String: Any]
        guard let attributes, let name = attributes["name"] as? String else { continue }
        let artistName = attributes["artistName"] as? String ?? ""
        let durationMs = attributes["durationInMillis"] as? Double
        var score = 0.0
        if let durationMs, let duration = info.duration {
            let diff = abs(durationMs / 1000 - duration)
            if diff <= 2 { score += 100 } else if diff <= 5 { score += 50 } else if diff <= 10 { score += 10 } else { score -= 50 }
        }
        let nameKey = lpKey(name)
        let titleKey = lpKey(info.title)
        if nameKey == titleKey { score += 80 } else if nameKey.contains(titleKey) || titleKey.contains(nameKey) { score += 40 }
        if artistName.lowercased().contains(info.artist.lowercased()) { score += 50 }
        if score > 0 { scored.append((id, score)) }
    }
    scored.sort { $0.score > $1.score }
    guard let track = scored.first else { return ("miss", "apple search: no match") }

    var lyricsComponents = URLComponents(string: "https://lyrics.paxsenix.org/apple-music/lyrics")!
    lyricsComponents.queryItems = [URLQueryItem(name: "id", value: track.id)]
    var lyricsRequest = URLRequest(url: lyricsComponents.url!)
    lyricsRequest.setValue("Kaset/1.0", forHTTPHeaderField: "User-Agent")
    let (lyricsData, lyricsResponse) = try await URLSession.shared.data(for: lpFrame(lyricsRequest))
    guard let lyricsHTTP = lyricsResponse as? HTTPURLResponse, (200 ..< 300).contains(lyricsHTTP.statusCode) else {
        return ("miss", "lyrics HTTP \((lyricsResponse as? HTTPURLResponse)?.statusCode ?? -1)")
    }
    let json = (try? JSONSerialization.jsonObject(with: lyricsData)) as? [String: Any] ?? [:]
    if let ttml = json["ttmlContent"] as? String, !ttml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return (lpClassifyTTML(ttml), "ttml \(ttml.count) chars")
    }
    for key in ["elrcMultiPerson", "elrc"] {
        if let elrc = json[key] as? String, !elrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let isWord = elrc.range(of: #"^<[^>]*\|[^>]*>$"#, options: [.regularExpression, .anchored]) != nil
            return (isWord ? "word" : "line", "\(key) \(elrc.count) chars")
        }
    }
    if let plain = json["plain"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return ("plain", "plain \(plain.count) chars")
    }
    if let content = json["content"] as? [[String: Any]], !content.isEmpty {
        let type = json["type"] as? String
        return (type == "Syllable" ? "word" : "plain", "content \(content.count) lines")
    }
    return ("miss", "no lyrics fields")
}

private func lpOutcome(_ name: String, _ work: @Sendable () async throws -> (String, String)) async -> LyricsProbeOutcome {
    let start = Date()
    let result: (String, String)
    do {
        result = try await work()
    } catch {
        result = ("miss", "error: \(error.localizedDescription)")
    }
    return LyricsProbeOutcome(
        provider: name,
        capability: result.0,
        detail: result.1,
        latencyMs: Int(Date().timeIntervalSince(start) * 1000)
    )
}

func exploreLyricsProbe(title: String, artist: String, duration: Double?, album: String?, videoId: String?) async {
    let info = LyricsProbeInfo(title: title, artist: artist, album: album, duration: duration, videoId: videoId)
    let started = Date()
    let outcomes = await withTaskGroup(of: LyricsProbeOutcome.self) { group in
        group.addTask { await lpOutcome("BetterLyrics") { try await probeBetterLyrics(info) } }
        group.addTask { await lpOutcome("Paxsenix") { try await probePaxsenix(info) } }
        group.addTask { await lpOutcome("Unison") { try await probeUnison(info) } }
        group.addTask { await lpOutcome("KuGo") { try await probeKuGo(info) } }
        group.addTask { await lpOutcome("LRCLIB") { try await probeLRCLib(info) } }
        var collected: [LyricsProbeOutcome] = []
        for await outcome in group { collected.append(outcome) }
        return collected
    }

    let durationText = duration.map { String(format: "%.0fs", $0) }.map { " (\($0))" } ?? ""
    print("🎵 \(title) — \(artist)\(durationText)")
    let sorted = outcomes.sorted { $0.latencyMs < $1.latencyMs }
    for outcome in sorted {
        let name = outcome.provider.padding(toLength: 13, withPad: " ", startingAt: 0)
        let cap = outcome.capability.padding(toLength: 6, withPad: " ", startingAt: 0)
        let ms = String(outcome.latencyMs).padding(toLength: 6, withPad: " ", startingAt: 0)
        print("   \(name) \(cap) \(ms) ms  \(outcome.detail)")
    }

    let available = sorted.filter(\.isAvailable)
    let totalMs = Int(Date().timeIntervalSince(started) * 1000)
    guard let first = available.first else {
        print("   → no lyrics from any provider (all done in \(totalMs) ms)\n")
        return
    }
    let maxRank = available.map(\.rank).max() ?? -1
    let best = available.first { $0.rank == maxRank } ?? first
    let declaredMax = 2 // the default chain includes word-capable providers
    let shimmerShows = outcomes.count > 1 && first.rank < declaredMax
    let upgraded = best.rank > first.rank
    let firstTime = first.latencyMs
    let wordArrival = available.first { $0.rank == declaredMax }?.latencyMs
    let allDone = sorted.map(\.latencyMs).max() ?? firstTime
    let shimmerEnd = min(wordArrival ?? Int.max, allDone)
    print("   → first shown: \(first.provider) (\(first.capability)) at \(firstTime) ms")
    print("   → best result: \(best.provider) (\(best.capability)) at \(best.latencyMs) ms")
    if shimmerShows {
        print("   → shimmer: YES for \(max(0, shimmerEnd - firstTime)) ms; result \(upgraded ? "UPGRADED" : "did NOT change") (all done \(totalMs) ms)")
    } else {
        print("   → shimmer: NO; result \(upgraded ? "upgraded" : "unchanged") (all done \(totalMs) ms)")
    }
    print("")
}

func listEndpoints() {
    print("""
    ╔══════════════════════════════════════════════════════════════════════════════╗
    ║                      YouTube Music API Endpoint Reference                     ║
    ╚══════════════════════════════════════════════════════════════════════════════╝

    ═══════════════════════════════════════════════════════════════════════════════
    📚 BROWSE ENDPOINTS (POST /browse with browseId)
    ═══════════════════════════════════════════════════════════════════════════════

    🌐 PUBLIC (No Auth Required)
    ───────────────────────────────────────────────────────────────────────────────
    FEmusic_home                  Home feed with personalized recommendations
    FEmusic_explore               Explore page (new releases, charts shortcuts)
    FEmusic_charts                Top songs, albums, trending by country/genre
    FEmusic_moods_and_genres      Browse by mood (Chill, Focus) or genre (Pop, Rock)
    FEmusic_new_releases          Recently released albums, singles, videos
    FEmusic_podcasts              Podcast discovery

    🔐 AUTHENTICATED (Requires Sign-in)
    ───────────────────────────────────────────────────────────────────────────────
    FEmusic_liked_playlists       User's saved/created playlists
    FEmusic_liked_videos          Liked songs (returns playlist format)
    FEmusic_history               Listening history (organized by time)
    FEmusic_library_landing       Library overview page
    FEmusic_library_albums        Saved albums (requires params*)
    FEmusic_library_artists       Rejected with HTTP 400 in current sessions
    FEmusic_library_corpus_artists Followed artists (returns public UC... pages)
    FEmusic_library_corpus_track_artists  Artists chip from Library (returns MPLAUC... pages)
    FEmusic_library_songs         All songs in library (requires params*)
    FEmusic_recently_played       Recently played content
    FEmusic_offline               Downloaded content (may not work on desktop)

    🔐 UPLOADS (User-Uploaded Content)
    ───────────────────────────────────────────────────────────────────────────────
    FEmusic_library_privately_owned_landing   Uploads landing page
    FEmusic_library_privately_owned_tracks    User-uploaded songs
    FEmusic_library_privately_owned_albums    User-uploaded albums
    FEmusic_library_privately_owned_artists   Artists from user uploads

    🌐 DYNAMIC BROWSE IDs (Pattern-based)
    ───────────────────────────────────────────────────────────────────────────────
    VL{playlistId}                Playlist detail (e.g., VLPLxyz...)
    UC{channelId}                 Artist/Channel detail (e.g., UCxyz...)
    MPLAUC{libraryArtistId}       Library artist detail (from Artists chip, requires auth)
    MPREb_{albumId}               Album detail
    MPLYt_{lyricsId}              Lyrics content
    FEmusic_moods_and_genres_category   Mood/Genre category (with params)

    ═══════════════════════════════════════════════════════════════════════════════
    📡 ACTION ENDPOINTS
    ═══════════════════════════════════════════════════════════════════════════════

    🌐 PUBLIC
    ───────────────────────────────────────────────────────────────────────────────
    search                        Search for content
                                  Body: {"query": "search term"}

    music/get_search_suggestions  Autocomplete suggestions
                                  Body: {"input": "partial query"}

    player                        Video metadata, streaming formats, thumbnails
                                  Body: {"videoId": "VIDEO_ID"}

    next                          Track info, lyrics ID, radio queue, feedback tokens
                                  Body: {"videoId": "VIDEO_ID"}
                                  Also carries the comments entry point and its token
                                  (see the `comments` command)

    music/get_queue               Queue data for videos or full playlist tracks
                                  Body: {"videoIds": ["ID1", "ID2"]}
                                    or: {"playlistId": "RDCLAK..."}  (returns ALL tracks)
                                  Note: Response uses playlistPanelVideoWrapperRenderer
                                        wrapper structure, not direct playlistPanelVideoRenderer

    guide                         Sidebar navigation structure
                                  Body: {}

    🔐 RATINGS (Requires Auth)
    ───────────────────────────────────────────────────────────────────────────────
    like/like                     Like a song/album/playlist
                                  Body: {"target": {"videoId": "VIDEO_ID"}}

    like/dislike                  Dislike a song
                                  Body: {"target": {"videoId": "VIDEO_ID"}}

    like/removelike               Remove like/dislike rating
                                  Body: {"target": {"videoId": "VIDEO_ID"}}

    🔐 LIBRARY MANAGEMENT (Requires Auth)
    ───────────────────────────────────────────────────────────────────────────────
    feedback                      Add/remove from library via feedback tokens
                                  Body: {"feedbackTokens": ["TOKEN"]}

    subscription/subscribe        Subscribe to an artist
                                  Body: {"channelIds": ["UC..."]}

    subscription/unsubscribe      Unsubscribe from an artist
                                  Body: {"channelIds": ["UC..."]}

    🔐 PLAYLIST MANAGEMENT (Requires Auth)
    ───────────────────────────────────────────────────────────────────────────────
    playlist/get_add_to_playlist  Get playlists for "Add to Playlist" menu
                                  Body: {"videoId": "VIDEO_ID"}

    playlist/create               Create a new playlist
                                  Body: {"title": "Name", "privacyStatus": "PRIVATE"}

    playlist/delete               Delete a playlist
                                  Body: {"playlistId": "PLxyz..."}

    browse/edit_playlist          Add/remove tracks from playlist
                                  Body: {"playlistId": "...", "actions": [...]}

    🔐 ACCOUNT (Requires Auth)
    ───────────────────────────────────────────────────────────────────────────────
    account/account_menu          Account settings and options
                                  Body: {}

    notification/get_notification_menu   User notifications
                                  Body: {}

    stats/watchtime               Listening statistics
                                  Body: {}

    ═══════════════════════════════════════════════════════════════════════════════
    📌 LIBRARY PARAMS (for library_albums, library_artists, library_songs)
    ═══════════════════════════════════════════════════════════════════════════════

    ggMGKgQIARAA    Recently Added
    ggMGKgQIAhAA    Recently Played
    ggMGKgQIAxAA    Alphabetical A-Z
    ggMGKgQIBBAA    Alphabetical Z-A
    ggMCCAE         Default Sort

    Example: ./api-explorer.swift browse FEmusic_library_albums ggMGKgQIARAA

    FEmusic_library_corpus_track_artists is the Library Artists chip endpoint.
    It requires sign-in for useful content but does not need sort params.
    Signed-in responses return MPLAUC... browseIds (MUSIC_PAGE_TYPE_LIBRARY_ARTIST).
    Browsing an MPLAUC... page directly also requires sign-in.

    ═══════════════════════════════════════════════════════════════════════════════
    💡 USAGE TIPS
    ═══════════════════════════════════════════════════════════════════════════════

    Check auth status:     ./api-explorer.swift auth
    Explore with verbose:  ./api-explorer.swift browse FEmusic_charts -v
    Dynamic browse ID:     ./api-explorer.swift browse VLPLrAXtmErZgOeiKm4sgNOknGvNjby9efdf
    Action with body:      ./api-explorer.swift action player '{"videoId":"dQw4w9WgXcQ"}'

    * Param-based library endpoints above return HTTP 400 without both auth AND params

    """)
}

func showHelp() {
    print("""
    YouTube Music API Explorer
    ==========================

    A standalone tool for exploring YouTube Music API endpoints.
    Supports both public and authenticated endpoints (reads cookies from Kaset app).

    Usage:
      ./api-explorer.swift <command> [options]

    Commands:
      browse <browseId> [params]     Explore a browse endpoint
      action <endpoint> <body>       Explore an action endpoint (body as JSON)
      variants <videoId>             Show the song/video counterpart pairing for a track
      continuation <token> [ep]      Explore a continuation (ep: 'browse' or 'next')
      transcript <videoId>           Explore the transcript (caption) flow for a video
      chapters <videoId>             Explore where a video's chapters live in the payloads
      comments <videoId>             Explore where a video's or episode's comments live
      lyrics <title>|<artist> [durationSec] [album] [videoId]
                                     Time all lyrics providers for a track and compare fidelity
      list                           List all known endpoints
      auth                           Check authentication status
      accounts                       Discover available accounts (via authuser)
      brandaccounts                  List all brand accounts with their IDs
      help                           Show this help message

    Options:
      -v, --verbose                  Show full raw JSON response (not truncated)
      -o, --output <file>            Save raw JSON response to a file
      --authuser N                   Use Google account at index N (for multi-account)
      --brand <ID>                   Use brand account ID (21-digit number)

    Examples:
      # Explore public endpoints
      ./api-explorer.swift browse FEmusic_home
      ./api-explorer.swift browse FEmusic_charts
      ./api-explorer.swift browse FEmusic_moods_and_genres -v

      # Explore authenticated endpoints (requires Kaset sign-in)
      ./api-explorer.swift browse FEmusic_liked_playlists
      ./api-explorer.swift browse FEmusic_history
      ./api-explorer.swift browse FEmusic_library_corpus_track_artists

      # Discover brand accounts and use them
      ./api-explorer.swift brandaccounts                            # List brand accounts with IDs
      ./api-explorer.swift browse FEmusic_liked_playlists --brand <ID>  # Use brand account

      # Action endpoints
      ./api-explorer.swift action search '{"query":"never gonna give you up"}'
      ./api-explorer.swift action player '{"videoId":"dQw4w9WgXcQ"}'

      # Song/video variants
      ./api-explorer.swift variants dQw4w9WgXcQ
      ./api-explorer.swift action next '{"playlistId":"RDEM...","videoId":"abc123"}'

      # Continuation (for pagination / infinite mix)
      ./api-explorer.swift continuation <token>           # browse endpoint (default)
      ./api-explorer.swift continuation <token> next      # next endpoint (for mix queues)

      # Check auth status
      ./api-explorer.swift auth

        Authentication:
            For authenticated endpoints, sign in to the Kaset app first.
            Debug builds export auth cookies to:
                ~/Library/Application Support/Kaset/cookies.dat

    """)
}

// MARK: - Main Entry Point

func runMain() async {
    let args = Array(CommandLine.arguments.dropFirst())
    let verbose = args.contains("-v") || args.contains("--verbose")

    // Parse output file option
    var outputFile: String?
    for (index, arg) in args.enumerated() {
        if arg == "-o" || arg == "--output", index + 1 < args.count {
            outputFile = args[index + 1]
            break
        }
    }

    // Parse authuser option
    for (index, arg) in args.enumerated() {
        if arg == "--authuser", index + 1 < args.count {
            if let value = Int(args[index + 1]) {
                globalAuthUserIndex = value
            }
            break
        }
    }

    // Parse brand account option
    for (index, arg) in args.enumerated() {
        if arg == "--brand", index + 1 < args.count {
            globalBrandAccountId = args[index + 1]
            break
        }
    }

    // Filter out option flags and their values
    var filteredArgs: [String] = []
    var skipNext = false
    for arg in args {
        if skipNext {
            skipNext = false
            continue
        }
        if arg == "-v" || arg == "--verbose" {
            continue
        }
        if arg == "-o" || arg == "--output" || arg == "--authuser" || arg == "--brand" {
            skipNext = true
            continue
        }
        filteredArgs.append(arg)
    }

    guard let command = filteredArgs.first else {
        showHelp()
        return
    }

    switch command {
    case "browse":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: browse <browseId> [params]")
            return
        }
        let browseId = filteredArgs[1]
        let params: String? = filteredArgs.count >= 3 ? filteredArgs[2] : nil
        await exploreBrowse(browseId, params: params, verbose: verbose, outputFile: outputFile)

    case "action":
        guard filteredArgs.count >= 3 else {
            print("❌ Usage: action <endpoint> <body-json>")
            print("   Example: action search '{\"query\":\"hello\"}'")
            return
        }
        let endpoint = filteredArgs[1]
        let bodyJson = filteredArgs[2]
        await exploreAction(endpoint, bodyJson: bodyJson, verbose: verbose, outputFile: outputFile)

    case "variants":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: variants <videoId>")
            print("   Prints the song/video counterpart pairing from `next` and `music/get_queue`.")
            return
        }
        await exploreVariants(filteredArgs[1], verbose: verbose, outputFile: outputFile)

    case "albumqueue":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: albumqueue <albumId|playlistId>")
            print("   Prints the song each album music video stands for, from the watch endpoint params.")
            return
        }
        await exploreAlbumSongs(filteredArgs[1], verbose: verbose, outputFile: outputFile)

    case "continuation":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: continuation <token> [endpoint]")
            print("   endpoint: 'browse' (default) for home/library, 'next' for mix queues")
            print("   Get the token from a browse response's continuationItemRenderer or")
            print("   from a next response's nextRadioContinuationData.continuation")
            return
        }
        let token = filteredArgs[1]
        let endpoint = filteredArgs.count >= 3 ? filteredArgs[2] : "browse"
        await exploreContinuation(token, endpoint: endpoint, verbose: verbose, outputFile: outputFile)

    case "stream":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: stream <videoId>")
            print("   Lists the audio formats `player` returns per client and checks one URL.")
            return
        }
        await exploreStream(filteredArgs[1])

    case "transcript":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: transcript <videoId>")
            print("   Example: transcript -yy3aBtYd2c")
            return
        }
        await exploreTranscript(filteredArgs[1], verbose: verbose, outputFile: outputFile)

    case "chapters":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: chapters <videoId>")
            print("   Example: chapters -yy3aBtYd2c")
            return
        }
        await exploreChapters(filteredArgs[1], verbose: verbose)

    case "comments":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: comments <videoId>")
            print("   Example: comments dQw4w9WgXcQ")
            return
        }
        await exploreComments(filteredArgs[1], verbose: verbose, outputFile: outputFile)

    case "music-comments":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: music-comments <videoId>")
            print("   Example: music-comments dQw4w9WgXcQ")
            return
        }
        await exploreMusicComments(filteredArgs[1], verbose: verbose, outputFile: outputFile)

    case "lyrics":
        guard filteredArgs.count >= 2 else {
            print("❌ Usage: lyrics \"<title>\" \"<artist>\" [durationSec] [album] [videoId]")
            return
        }
        let title = filteredArgs[1]
        let artist = filteredArgs.count >= 3 ? filteredArgs[2] : ""
        let duration = filteredArgs.count >= 4 ? Double(filteredArgs[3]) : nil
        let album = filteredArgs.count >= 5 ? filteredArgs[4] : nil
        let videoId = filteredArgs.count >= 6 ? filteredArgs[5] : nil
        await exploreLyricsProbe(title: title, artist: artist, duration: duration, album: album, videoId: videoId)

    case "list":
        listEndpoints()

    case "auth":
        checkAuthStatus()

    case "accounts":
        await discoverAccounts(verbose: verbose)

    case "brandaccounts":
        await discoverBrandAccounts(verbose: verbose)

    case "help", "-h", "--help":
        showHelp()

    default:
        print("❌ Unknown command: \(command)")
        print("   Run './api-explorer.swift help' for usage")
    }
}

/// Run the async main
let semaphore = DispatchSemaphore(value: 0)
Task.detached {
    await runMain()
    semaphore.signal()
}

semaphore.wait()
