import CryptoKit
import Darwin
import Foundation

// MARK: - PlaylistDetailCache

/// Persists the last copy of each playlist page, so a playlist opens on the rows and artwork it held
/// last time while the fresh copy loads behind it.
///
/// One file per account and playlist under `~/Library/Application Support/Kaset/PlaylistCache`, as a
/// small versioned envelope around ``PlaylistDetail``. A page is written every time it grows — after the
/// first page, after each appended page, and after the recommendation section — so reopening a playlist
/// shows it as deep as it was left.
struct PlaylistDetailCache: Sendable {
    static let shared = PlaylistDetailCache()

    /// Bumped whenever a stored page must not be shown any more — a change to the models or to the
    /// parser leaves an old file decoding cleanly, so the version is the only signal that it is stale.
    static let schemaVersion = 1

    /// How many playlist pages are kept on disk. A reader moves through far fewer playlists than this
    /// in a session, and the entries are evicted least recently opened first.
    private static let maxEntries = 120

    /// How old a stored page may be before it is discarded rather than shown.
    private static let staleAge: TimeInterval = 30 * 24 * 60 * 60

    /// Decoded pages, keyed exactly like the files.
    ///
    /// A playlist page model is constructed whenever its window's body is evaluated, and each one seeds
    /// itself, so decoding the same JSON again for every construction would put that work on the main
    /// thread for nothing.
    ///
    /// Held per *directory* rather than per value: the directory is the cache, and a page is only ever
    /// saved and then read back through whichever value was handy. Two stores over different
    /// directories still never see each other's pages.
    private var memory: PageMemory {
        PageMemoryRegistry.shared.memory(for: self.directoryURL)
    }

    /// Directory holding one JSON file per account and playlist.
    let directoryURL: URL

    /// Filesystem work for the write path, off the caller's actor.
    ///
    /// A page is stored every time it grows, which is while the reader is scrolling: its encode, an
    /// atomic write and the directory stat a prune needs all ran on the main actor.
    private let disk: PlaylistCacheDiskStore

    private let logger = DiagnosticsLogger.api

    /// - Parameter directory: Directory for the stored pages. Defaults to
    ///   Application Support/Kaset/PlaylistCache; injectable so tests never touch the real cache.
    init(directory: URL? = nil) {
        let directoryURL = directory ?? Self.defaultDirectory()
        self.directoryURL = directoryURL
        try? FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        self.disk = PlaylistCacheDiskStore(
            directory: directoryURL,
            maxEntries: Self.maxEntries,
            staleAge: Self.staleAge
        )
    }

    // MARK: - Reads and writes

    /// The page stored for this playlist under this account, or `nil` when nothing usable is stored.
    ///
    /// The account is part of the key, not a filter applied afterwards: a playlist is the account's own
    /// copy, so one account's stored rows must never open under another.
    func load(playlistId: String, accountID: String?) -> PlaylistDetail? {
        let cacheKey = Self.cacheKey(playlistId: playlistId, accountID: accountID)
        if let decoded = self.memory.pages.object(forKey: cacheKey as NSString) {
            return decoded.detail
        }

        let fileURL = self.fileURL(for: cacheKey)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }

        do {
            let file = try JSONDecoder().decode(StoredPlaylist.self, from: data)
            guard file.version == Self.schemaVersion,
                  file.playlistId == Self.normalizedPlaylistId(playlistId),
                  file.accountID == Self.normalizedAccount(accountID)
            else {
                return nil
            }

            guard Date().timeIntervalSince(file.savedAt) < Self.staleAge else {
                let disk = self.disk
                Task { await disk.remove(at: fileURL) }
                return nil
            }

            // A page opened now is a page in use, so it is the last of the entries to be evicted.
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: fileURL.path
            )
            self.memory.pages.setObject(DecodedPage(file.detail), forKey: cacheKey as NSString)
            return file.detail
        } catch {
            self.logger.debug("Playlist cache: could not read a stored page: \(error.localizedDescription)")
            return nil
        }
    }

    /// Stores a page for the next open, replacing anything stored for the same playlist and account.
    ///
    /// The decoded page goes into memory here, so a reader of this store sees the page it just saved
    /// without waiting for the file; the encode, the write and the prune run on `disk`.
    func save(_ detail: PlaylistDetail, playlistId: String, accountID: String?) {
        let cacheKey = Self.cacheKey(playlistId: playlistId, accountID: accountID)
        let file = StoredPlaylist(
            version: Self.schemaVersion,
            playlistId: Self.normalizedPlaylistId(playlistId),
            accountID: Self.normalizedAccount(accountID),
            savedAt: Date(),
            detail: detail
        )

        self.memory.pages.setObject(DecodedPage(detail), forKey: cacheKey as NSString)

        let fileURL = self.fileURL(for: cacheKey)
        let disk = self.disk
        Task { await disk.store(file, at: fileURL) }
    }

    /// Drops the page stored for this playlist under this account, for a playlist that no longer exists.
    func remove(playlistId: String, accountID: String?) {
        let cacheKey = Self.cacheKey(playlistId: playlistId, accountID: accountID)
        self.memory.pages.removeObject(forKey: cacheKey as NSString)
        let fileURL = self.fileURL(for: cacheKey)
        let disk = self.disk
        Task { await disk.remove(at: fileURL) }
    }

    // MARK: - Keys

    /// The account a page is stored under. A page opened before an account is known shares one bucket
    /// rather than every account's.
    private static func normalizedAccount(_ accountID: String?) -> String {
        accountID ?? ""
    }

    /// The ID a page is filed under.
    ///
    /// YouTube Music wraps a playlist ID in `VL` on some surfaces and serves it bare on others — Liked
    /// Music is `LM` in the sidebar and `VLLM` from a browse response — and both name the same list. The
    /// alias is dropped from the key so a playlist opened from one place is found from every other.
    static func normalizedPlaylistId(_ playlistId: String) -> String {
        playlistId.hasPrefix("VL") ? String(playlistId.dropFirst(2)) : playlistId
    }

    private static func cacheKey(playlistId: String, accountID: String?) -> String {
        "\(self.normalizedAccount(accountID))\u{0}\(self.normalizedPlaylistId(playlistId))"
    }

    private func fileURL(for cacheKey: String) -> URL {
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let name = digest.hexEncodedString
        return self.directoryURL.appendingPathComponent(name).appendingPathExtension("json")
    }

    // MARK: - Locations

    /// Real `~/Library/Application Support/Kaset/PlaylistCache` directory.
    private static func defaultDirectory() -> URL {
        AppDirectories.applicationSupport.appendingPathComponent("PlaylistCache", isDirectory: true)
    }
}

// MARK: - PlaylistCacheDiskStore

/// Owns the stored pages' filesystem work: the encode, the atomic write and the prune that follows it.
///
/// A page is saved every time it grows, so doing that inline put a JSON encode, a flush and a
/// directory stat on the main actor once per appended page. The actor keeps that off the reader's
/// thread and serializes it, so a write and the prune that follows cannot interleave.
private actor PlaylistCacheDiskStore {
    private let directory: URL
    private let maxEntries: Int
    private let staleAge: TimeInterval
    private let fileManager = FileManager.default
    private let logger = DiagnosticsLogger.api

    init(directory: URL, maxEntries: Int, staleAge: TimeInterval) {
        self.directory = directory
        self.maxEntries = maxEntries
        self.staleAge = staleAge
    }

    func store(_ file: StoredPlaylist, at fileURL: URL) {
        do {
            let data = try JSONEncoder().encode(file)
            try data.write(to: fileURL, options: .atomic)
            self.prune()
        } catch {
            self.logger.debug("Playlist cache: could not store a page: \(error.localizedDescription)")
        }
    }

    func remove(at fileURL: URL) {
        try? self.fileManager.removeItem(at: fileURL)
    }

    /// Drops expired pages and keeps only the most recently opened ones.
    private func prune() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? self.fileManager.contentsOfDirectory(
            at: self.directory,
            includingPropertiesForKeys: keys
        ) else { return }

        let now = Date()
        var kept: [(url: URL, modified: Date)] = []
        for file in files where file.pathExtension == "json" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            if now.timeIntervalSince(modified) >= self.staleAge {
                try? self.fileManager.removeItem(at: file)
            } else {
                kept.append((file, modified))
            }
        }

        guard kept.count > self.maxEntries else { return }
        for entry in kept.sorted(by: { $0.modified < $1.modified }).prefix(kept.count - self.maxEntries) {
            try? self.fileManager.removeItem(at: entry.url)
        }
    }
}

// MARK: - Decoded page

/// The decoded pages of every directory a store has been made for, so a save through one value is a
/// hit for the next read through another over the same directory.
private final class PageMemoryRegistry: @unchecked Sendable {
    static let shared = PageMemoryRegistry()

    private let lock = NSLock()
    private var pages: [String: PageMemory] = [:]

    func memory(for directory: URL) -> PageMemory {
        self.lock.lock()
        defer { self.lock.unlock() }
        let key = directory.standardizedFileURL.path
        if let existing = self.pages[key] {
            return existing
        }
        let memory = PageMemory()
        self.pages[key] = memory
        return memory
    }
}

/// The pages a store has decoded, for the life of its process.
///
/// `NSCache` is thread-safe and drops entries under memory pressure; the wrapper exists so the value
/// type can carry one without making it global.
private final class PageMemory: @unchecked Sendable {
    let pages = NSCache<NSString, DecodedPage>()
}

/// A decoded page, held only for the process's lifetime so repeated constructions of the same page do
/// not decode the JSON again. `NSCache` needs class values.
private final class DecodedPage: @unchecked Sendable {
    let detail: PlaylistDetail

    init(_ detail: PlaylistDetail) {
        self.detail = detail
    }
}

// MARK: - Stored page

/// One stored playlist page: the schema that wrote it, what it belongs to, and when it was written.
///
/// The playlist and account IDs are repeated inside the file so a stored page is self-describing: a
/// copied file or a hand-edited cache cannot hand another playlist's rows to a page.
private struct StoredPlaylist: Codable {
    let version: Int
    let playlistId: String
    let accountID: String
    let savedAt: Date
    let detail: PlaylistDetail
}
