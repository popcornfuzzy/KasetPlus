import CryptoKit
import Foundation

// MARK: - FeedPageCache

/// Persists the last copy of a feed page (Explore, Moods & Genres, New Releases, History, Radios),
/// so the page opens on the sections it held last time while the fresh copy loads behind it.
///
/// The playlist store (`PlaylistDetailCache`) is the same shape for one playlist page. One file per
/// page and account under `~/Library/Application Support/Kaset/FeedCache`, as a small versioned
/// envelope around ``HomeSection``.
struct FeedPageCache: Sendable {
    static let shared = FeedPageCache()

    /// Bumped whenever a stored page must not be shown any more.
    static let schemaVersion = 1

    private static let maxEntries = 60
    private static let staleAge: TimeInterval = 30 * 24 * 60 * 60

    private var memory: PageMemory {
        PageMemoryRegistry.shared.memory(for: self.directoryURL)
    }

    let directoryURL: URL
    private let disk: FeedCacheDiskStore
    private let logger = DiagnosticsLogger.api

    init(directory: URL? = nil) {
        let directoryURL = directory ?? Self.defaultDirectory()
        self.directoryURL = directoryURL
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        self.disk = FeedCacheDiskStore(
            directory: directoryURL,
            maxEntries: Self.maxEntries,
            staleAge: Self.staleAge
        )
    }

    /// The sections stored for this page under this account, or `nil` when nothing usable is stored.
    func load(page: String, accountID: String?) -> [HomeSection]? {
        let cacheKey = Self.cacheKey(page: page, accountID: accountID)
        if let decoded = self.memory.pages.object(forKey: cacheKey as NSString) {
            return decoded.sections
        }

        let fileURL = self.fileURL(for: cacheKey)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }

        do {
            let file = try JSONDecoder().decode(StoredFeed.self, from: data)
            guard file.version == Self.schemaVersion,
                  file.page == page,
                  file.accountID == Self.normalizedAccount(accountID)
            else {
                return nil
            }
            guard Date().timeIntervalSince(file.savedAt) < Self.staleAge else {
                let disk = self.disk
                Task { await disk.remove(at: fileURL) }
                return nil
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            self.memory.pages.setObject(DecodedFeed(file.sections), forKey: cacheKey as NSString)
            return file.sections
        } catch {
            self.logger.debug("Feed cache: could not read a stored page: \(error.localizedDescription)")
            return nil
        }
    }

    /// Stores a page for the next open, replacing anything stored for the same page and account.
    func save(_ sections: [HomeSection], page: String, accountID: String?) {
        let cacheKey = Self.cacheKey(page: page, accountID: accountID)
        let file = StoredFeed(
            version: Self.schemaVersion,
            page: page,
            accountID: Self.normalizedAccount(accountID),
            savedAt: Date(),
            sections: sections
        )
        self.memory.pages.setObject(DecodedFeed(sections), forKey: cacheKey as NSString)
        let fileURL = self.fileURL(for: cacheKey)
        let disk = self.disk
        Task { await disk.store(file, at: fileURL) }
    }

    func remove(page: String, accountID: String?) {
        let cacheKey = Self.cacheKey(page: page, accountID: accountID)
        self.memory.pages.removeObject(forKey: cacheKey as NSString)
        let fileURL = self.fileURL(for: cacheKey)
        let disk = self.disk
        Task { await disk.remove(at: fileURL) }
    }

    // MARK: - Keys

    private static func normalizedAccount(_ accountID: String?) -> String {
        accountID ?? "primary"
    }

    private static func cacheKey(page: String, accountID: String?) -> String {
        "feed:\(page):\(self.normalizedAccount(accountID))"
    }

    private func fileURL(for cacheKey: String) -> URL {
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return self.directoryURL.appendingPathComponent("\(name).json")
    }

    private static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Kaset", isDirectory: true)
            .appendingPathComponent("FeedCache", isDirectory: true)
    }
}

// MARK: - Disk store

private actor FeedCacheDiskStore {
    private let fileManager = FileManager.default
    private let directory: URL
    private let maxEntries: Int
    private let staleAge: TimeInterval
    private let logger = DiagnosticsLogger.api

    init(directory: URL, maxEntries: Int, staleAge: TimeInterval) {
        self.directory = directory
        self.maxEntries = maxEntries
        self.staleAge = staleAge
    }

    func store(_ feed: StoredFeed, at fileURL: URL) {
        do {
            let data = try JSONEncoder().encode(feed)
            try data.write(to: fileURL, options: .atomic)
            self.prune()
        } catch {
            self.logger.debug("Feed cache: could not store a page: \(error.localizedDescription)")
        }
    }

    func remove(at fileURL: URL) {
        try? self.fileManager.removeItem(at: fileURL)
    }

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

// MARK: - Memory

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

private final class PageMemory: @unchecked Sendable {
    let pages = NSCache<NSString, DecodedFeed>()
}

private final class DecodedFeed: @unchecked Sendable {
    let sections: [HomeSection]

    init(_ sections: [HomeSection]) {
        self.sections = sections
    }
}

// MARK: - Stored feed

private struct StoredFeed: Codable {
    let version: Int
    let page: String
    let accountID: String
    let savedAt: Date
    let sections: [HomeSection]
}
