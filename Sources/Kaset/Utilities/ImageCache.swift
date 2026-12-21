import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Thread-safe image cache with memory and disk caching.
actor ImageCache {
    static let shared = ImageCache()

    /// Maximum concurrent network fetches during prefetching.
    private static let maxConcurrentPrefetch = 4

    /// Maximum disk cache size in bytes (200MB).
    private static let maxDiskCacheSize: Int64 = 200 * 1024 * 1024

    /// Maximum number of remembered unavailable URLs (see ``unavailableURLs``).
    private static let maxRememberedUnavailableURLs = 512

    /// Disk cache folder name. Versioned because the caching contract changed: older versions stored
    /// the body of YouTube's HTTP 404 as artwork (see ``isSuccessfulImageResponse(_:)``), and those
    /// poisoned entries would be served from disk before any network request was made.
    private static let diskCacheDirectoryName = "com.kaset.imagecache.v2"

    /// `NSCache` is thread-safe, and the synchronous ``cachedImage(for:)`` accessor needs to reach it
    /// off the actor, so it is held as `nonisolated(unsafe)` on purpose.
    nonisolated(unsafe) private let memoryCache = NSCache<NSURL, NSImage>()
    /// Largest pixel dimension the original bytes behind each URL hold, learned when it is decoded.
    ///
    /// A source can be smaller than the slot a view asks for (a 120px playlist cover drawn at 180pt).
    /// Without this, the memory cache treated that decode as "not sharp enough" on every request and
    /// re-read and re-decoded it from disk each time a page opened. Like `memoryCache`, it is an
    /// `NSCache` so the synchronous first-frame lookup can read it off the actor.
    nonisolated(unsafe) private let sourceMaxDimensions = NSCache<NSURL, NSNumber>()
    private var inFlight: [URL: Task<NSImage?, Never>] = [:]
    /// Artwork URLs that answered with a permanent failure (for example a thumbnail size YouTube does
    /// not have for this video). Remembered so the candidate chain does not re-request them on every
    /// render; transient failures are deliberately not remembered.
    private var unavailableURLs: Set<URL> = []
    /// Disk cache size in bytes, as of the last write or measurement.
    ///
    /// `nil` until the startup measurement lands. Kept as a number rather than derived on demand
    /// because deriving it walks the cache directory and stats every file in it.
    private var approximateDiskBytes: Int64?
    private var isEvictingDiskCache = false
    private let fileManager = FileManager.default
    private let session: URLSession
    private let diskCacheURL: URL

    /// - Parameters:
    ///   - session: Session used to download images. Injectable so tests can serve canned responses.
    ///   - diskCacheDirectoryName: Disk cache folder. Injectable so tests do not touch the real cache.
    ///   - monitorsMemoryPressure: Whether to install the memory-pressure observer. Only the shared
    ///     cache needs it — a test instance must not replace the shared observer.
    init(
        session: URLSession = .shared,
        diskCacheDirectoryName: String = ImageCache.diskCacheDirectoryName,
        monitorsMemoryPressure: Bool = true
    ) {
        // Sized for the decodes the app actually makes: a 320 pt artwork downsampled for Retina is
        // ~1.6 MB, so 50 MB held about thirty of them — a couple of Home pages could evict artwork
        // still on screen and pay to decode it from disk again. `NSCache` still sheds everything
        // under memory pressure, which is what the limit is really for.
        self.memoryCache.countLimit = 300
        self.memoryCache.totalCostLimit = 128 * 1024 * 1024 // 128MB
        self.sourceMaxDimensions.countLimit = 2048
        self.session = session

        // Set up disk cache directory
        let cacheDir = self.fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.diskCacheURL = cacheDir.appendingPathComponent(diskCacheDirectoryName, isDirectory: true)
        try? self.fileManager.createDirectory(at: self.diskCacheURL, withIntermediateDirectories: true)

        // Set up memory pressure monitoring
        if monitorsMemoryPressure {
            Self.setupMemoryPressureMonitoring(cache: self)
        }

        // Evict disk cache if needed on startup.
        // Perform file system I/O off the main actor.
        Task(priority: .utility) {
            await self.evictDiskCacheIfNeeded()
        }
    }

    /// Sets up monitoring for system memory pressure notifications.
    private static func setupMemoryPressureMonitoring(cache: ImageCache) {
        // Use DispatchSource for memory pressure monitoring
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            Task {
                await cache.clearMemoryCache()
            }
        }
        source.resume()
        // Store the source to prevent deallocation
        Self.memoryPressureSource = source
    }

    /// Dispatch source for memory pressure monitoring.
    nonisolated(unsafe) private static var memoryPressureSource: DispatchSourceMemoryPressure?

    #if DEBUG
        /// Puts an image in the memory cache, so the offscreen harness can draw a surface that would
        /// otherwise need the network (see `KasetHarness`). Debug builds only.
        nonisolated func storeForHarness(_ image: NSImage, for url: URL) {
            self.memoryCache.setObject(image, forKey: url as NSURL)
        }
    #endif

    /// Fetches an image from cache or network.
    /// - Parameters:
    ///   - url: The URL of the image to fetch.
    ///   - targetSize: Optional target size for downsampling. If provided, the image will be
    ///                 downsampled to fit this size, significantly reducing memory usage.
    func image(for url: URL, targetSize: CGSize? = nil) async -> NSImage? {
        // Check memory cache. A decode made for a smaller slot is treated as a miss: returning it would
        // make the biggest artwork surface in the app (the fullscreen card) render from the same 80px
        // decode a 40pt list row asked for, which is exactly how "the high quality version" goes missing.
        // The disk copy holds the original bytes, so the re-decode costs no network request — unless the
        // source itself is smaller than the target, in which case the cached decode is already the best
        // it can be and is reused instead of being read and decoded again on every open.
        if let cached = self.memoryCache.object(forKey: url as NSURL),
           self.isSufficient(cached, for: targetSize, url: url)
        {
            return cached
        }

        // Check disk cache. The read and the decode run off the actor (see `loadFromDisk`): this actor
        // represents every artwork lookup in the app, and a scroll into unseen shelves issues a dozen at
        // once, so a decode held here makes each picture wait for the ones ahead of it.
        if let decoded = await self.loadFromDisk(url: url, targetSize: targetSize) {
            self.recordSourceMaxDimension(decoded.sourceMaxDimension, for: url)
            self.storeInMemory(decoded.image, for: url)
            return decoded.image
        }

        // Skip artwork this process already learned is unavailable.
        if self.unavailableURLs.contains(url) {
            return nil
        }

        // Check if already fetching. The shared task decoded for its own caller's target, so a larger
        // request cannot simply take its image: a playlist page opens with the header (180pt) and the
        // accent background (64pt) asking for the same URL at once, and the smaller decode finishing
        // first used to leave the header blurry. Re-decode for this target from the bytes the task
        // stored, and only fetch again when that fails.
        if let existing = inFlight[url] {
            let result = await existing.value
            if let result, self.isSufficient(result, for: targetSize, url: url) {
                return result
            }
            if let decoded = await self.loadFromDisk(url: url, targetSize: targetSize) {
                self.recordSourceMaxDimension(decoded.sourceMaxDimension, for: url)
                self.storeInMemory(decoded.image, for: url)
                return decoded.image
            }
        }

        // Fetch from network
        let task = Task<NSImage?, Never> {
            do {
                let (data, response) = try await self.session.data(from: url)
                guard Self.isSuccessfulImageResponse(response) else {
                    if let statusCode = (response as? HTTPURLResponse)?.statusCode {
                        self.rememberUnavailableIfPermanent(url: url, statusCode: statusCode)
                        // Host and path only: the query carries the URL signature, which stays private.
                        DiagnosticsLogger.ui.error(
                            "Artwork request rejected with HTTP \(statusCode, privacy: .public) for \(url.host() ?? "unknown", privacy: .public)\(url.path(), privacy: .public)"
                        )
                    }
                    return nil
                }
                guard let decoded = await Self.decodeImage(data, targetSize: targetSize) else { return nil }
                self.recordSourceMaxDimension(decoded.sourceMaxDimension, for: url)
                self.storeInMemory(decoded.image, for: url)
                await self.saveToDisk(url: url, data: data)
                return decoded.image
            } catch {
                return nil
            }
        }

        self.inFlight[url] = task
        let result = await task.value
        self.inFlight.removeValue(forKey: url)
        return result
    }

    /// Whether a cached decode can serve a request for `targetSize`.
    ///
    /// A decode that already matches the source's full pixel size is the sharpest this URL can give,
    /// so a larger slot reuses it instead of re-reading the disk copy to arrive at the same pixels.
    private func isSufficient(_ image: NSImage, for targetSize: CGSize?, url: URL) -> Bool {
        if Self.isSufficientResolution(image, for: targetSize) { return true }
        guard let sourceMax = self.sourceMaxDimensions.object(forKey: url as NSURL)?.doubleValue else {
            return false
        }
        return max(image.size.width, image.size.height) >= sourceMax - 0.5
    }

    private func recordSourceMaxDimension(_ dimension: CGFloat, for url: URL) {
        guard dimension > 0 else { return }
        let key = url as NSURL
        if let existing = self.sourceMaxDimensions.object(forKey: key)?.doubleValue, existing >= dimension {
            return
        }
        self.sourceMaxDimensions.setObject(NSNumber(value: Double(dimension)), forKey: key)
    }

    /// Stores a decode in memory, keeping the sharper one when two targets finish out of order.
    private func storeInMemory(_ image: NSImage, for url: URL) {
        let key = url as NSURL
        let newDimension = max(image.size.width, image.size.height)
        if let existing = self.memoryCache.object(forKey: key) {
            let existingDimension = max(existing.size.width, existing.size.height)
            if existingDimension > newDimension {
                return
            }
        }
        let cost = Int(abs(image.size.width * image.size.height) * 4)
        self.memoryCache.setObject(image, forKey: key, cost: cost)
    }

    /// Returns artwork for `url` if it is already in the memory cache, without awaiting the actor.
    ///
    /// Artwork views are created and destroyed constantly (every fullscreen open/close, every screen
    /// switch), and each new view started from its placeholder while it "reloaded" a picture the app
    /// already had in memory — the now-playing art blinked on every transition. Seeding a view's first
    /// frame synchronously avoids that.
    nonisolated func cachedImage(for url: URL) -> NSImage? {
        self.memoryCache.object(forKey: url as NSURL)
    }

    /// Returns cached artwork for `url` when it can fill a view asking for `targetSize`, without
    /// awaiting the actor.
    ///
    /// A decode made for a smaller slot is refused unless it is already the source's full resolution,
    /// in which case re-decoding would produce the same pixels.
    nonisolated func cachedImage(for url: URL, targetSize: CGSize) -> NSImage? {
        guard let image = self.memoryCache.object(forKey: url as NSURL) else { return nil }
        if Self.isSufficientResolution(image, for: targetSize) { return image }
        if let sourceMax = self.sourceMaxDimensions.object(forKey: url as NSURL)?.doubleValue,
           max(image.size.width, image.size.height) >= sourceMax - 0.5
        {
            return image
        }
        return nil
    }

    /// Whether a cached decode is at least as large as the caller asked for.
    ///
    /// The memory cache is keyed by URL alone (see ``cachedImage(for:)``), so the entry can have been
    /// downsampled for a much smaller slot than the caller renders into. ``createImage(from:targetSize:)``
    /// caps a decode at twice the requested size for Retina, so a caller may accept anything at least as
    /// large as its own target.
    static func isSufficientResolution(_ image: NSImage, for targetSize: CGSize?) -> Bool {
        guard let targetSize else { return true }
        let required = max(targetSize.width, targetSize.height)
        guard required > 0 else { return true }
        return max(image.size.width, image.size.height) >= required
    }

    /// Whether a response may be treated as artwork.
    ///
    /// `URLSession`'s `data(from:)` hands back the body of HTTP error statuses too, and YouTube answers
    /// a thumbnail size it does not have for a video with **HTTP 404 whose body is still a valid
    /// 120x90 JPEG** (the same placeholder for every video). Decoding that body presented the
    /// placeholder as the album art — the artwork looked like it had vanished — and because the bogus
    /// image was written to the disk cache it survived relaunches instead of recovering. Non-HTTP
    /// responses (for example `file:` URLs) carry no status and are accepted.
    static func isSuccessfulImageResponse(_ response: URLResponse) -> Bool {
        guard let httpResponse = response as? HTTPURLResponse else { return true }
        return (200 ..< 300).contains(httpResponse.statusCode)
    }

    /// Remembers a URL as unavailable when the failure cannot resolve itself on retry.
    private func rememberUnavailableIfPermanent(url: URL, statusCode: Int) {
        // Only "this variant does not exist" is permanent: retrying those would re-request a URL that
        // YouTube will keep answering with 404 on every artwork view creation. 401/403 can be a rotated
        // signature or rate limiting, and 408/429/5xx are transient by definition, so they stay
        // retryable — a stale artwork URL must be able to recover inside the same session.
        guard statusCode == 404 || statusCode == 410 else { return }
        if self.unavailableURLs.count >= Self.maxRememberedUnavailableURLs {
            self.unavailableURLs.removeAll()
        }
        self.unavailableURLs.insert(url)
    }

    /// Prefetches images with controlled concurrency to avoid network congestion.
    /// Supports cooperative cancellation from SwiftUI's structured concurrency.
    /// - Parameters:
    ///   - urls: URLs to prefetch.
    ///   - targetSize: Optional target size for downsampling.
    ///   - maxConcurrent: Maximum number of concurrent fetches (default: 4).
    func prefetch(urls: [URL], targetSize: CGSize? = nil, maxConcurrent: Int = maxConcurrentPrefetch) async {
        // Use structured concurrency directly - cancellation propagates automatically
        // when SwiftUI's .task is cancelled (view disappears or id changes)
        await withTaskGroup(of: Void.self) { group in
            var inProgress = 0
            for url in urls {
                // Check cancellation before starting new work
                guard !Task.isCancelled else { break }

                // Skip if already in memory cache
                if self.memoryCache.object(forKey: url as NSURL) != nil {
                    continue
                }

                // Wait for a slot if we're at capacity
                if inProgress >= maxConcurrent {
                    await group.next()
                    inProgress -= 1
                }

                group.addTask(priority: .utility) {
                    guard !Task.isCancelled else { return }
                    _ = await self.image(for: url, targetSize: targetSize)
                }
                inProgress += 1
            }
            // Wait for remaining tasks (will be cancelled if parent is cancelled)
            await group.waitForAll()
        }
    }

    // MARK: - Image Creation with Downsampling

    /// A decoded image and the largest pixel dimension its source bytes hold.
    private struct DecodedArtwork: @unchecked Sendable {
        let image: NSImage
        let sourceMaxDimension: CGFloat
    }

    /// Decodes `data`, optionally downsampling for memory efficiency, and reports the source's full
    /// pixel size so a later larger request knows whether a re-decode can produce more pixels.
    private static func createImage(from data: Data, targetSize: CGSize?) -> DecodedArtwork? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]

        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            guard let image = NSImage(data: data) else { return nil }
            return DecodedArtwork(
                image: image,
                sourceMaxDimension: max(image.size.width, image.size.height)
            )
        }

        let sourceMax = Self.sourceMaxDimension(of: source)

        guard let targetSize else {
            guard let image = NSImage(data: data) else { return nil }
            let dimension = max(sourceMax ?? 0, max(image.size.width, image.size.height))
            return DecodedArtwork(image: image, sourceMaxDimension: dimension)
        }

        let maxDimension = max(targetSize.width, targetSize.height) * 2 // Account for Retina
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, downsampleOptions as CFDictionary
        )
        else {
            guard let image = NSImage(data: data) else { return nil }
            let dimension = max(sourceMax ?? 0, max(image.size.width, image.size.height))
            return DecodedArtwork(image: image, sourceMaxDimension: dimension)
        }

        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let decodedMax = max(cgImage.width, cgImage.height)
        return DecodedArtwork(
            image: image,
            sourceMaxDimension: max(sourceMax ?? 0, CGFloat(decodedMax))
        )
    }

    /// Largest pixel dimension of the source image, from its properties without decoding it.
    private static func sourceMaxDimension(of source: CGImageSource) -> CGFloat? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let dimension = max(width, height)
        return dimension > 0 ? CGFloat(dimension) : nil
    }

    /// Clears the memory cache.
    func clearMemoryCache() {
        self.memoryCache.removeAllObjects()
        self.sourceMaxDimensions.removeAllObjects()
        self.inFlight.removeAll()
    }

    /// Clears both memory and disk caches.
    func clearAllCaches() {
        self.clearMemoryCache()
        self.unavailableURLs.removeAll()
        self.approximateDiskBytes = nil
        try? self.fileManager.removeItem(at: self.diskCacheURL)
        try? self.fileManager.createDirectory(at: self.diskCacheURL, withIntermediateDirectories: true)
    }

    /// Returns the total size of the disk cache in bytes.
    func diskCacheSize() -> Int64 {
        var totalSize: Int64 = 0
        guard let enumerator = fileManager.enumerator(
            at: diskCacheURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        for case let fileURL as URL in enumerator {
            if let fileSize = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                totalSize += Int64(fileSize)
            }
        }
        return totalSize
    }

    // MARK: - Disk Cache Helpers

    private func cacheKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).hexEncodedString
    }

    private func diskCachePath(for url: URL) -> URL {
        self.diskCacheURL.appendingPathComponent(self.cacheKey(for: url))
    }

    /// Reads a cached body and decodes it, both off the actor.
    ///
    /// The file read and the ImageIO downsample are the slow half of a disk hit, and performing them on
    /// the actor made every other artwork lookup in the app queue behind them: a page scrolling into
    /// unseen rows asks for a dozen pictures at once, and they were decoded one at a time.
    private func loadFromDisk(url: URL, targetSize: CGSize? = nil) async -> DecodedArtwork? {
        let path = self.diskCachePath(for: url)
        return await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: path) else { return DecodedArtwork?.none }
            return Self.createImage(from: data, targetSize: targetSize)
        }.value
    }

    /// Decodes artwork off the actor, for the same reason as ``loadFromDisk(url:targetSize:)``.
    private static func decodeImage(_ data: Data, targetSize: CGSize?) async -> DecodedArtwork? {
        await Task.detached(priority: .userInitiated) {
            Self.createImage(from: data, targetSize: targetSize)
        }.value
    }

    private func saveToDisk(url: URL, data: Data) async {
        let path = self.diskCachePath(for: url)
        await Task.detached(priority: .utility) {
            try? data.write(to: path, options: .atomic)
        }.value

        // Check the limit against a running total. Evicting used to rebuild that total by walking
        // the whole cache directory, with a `stat` per file, after *every* image saved — which the
        // actor serializes, so every artwork lookup queued behind a full directory scan.
        if let bytes = self.approximateDiskBytes {
            let total = bytes + Int64(data.count)
            self.approximateDiskBytes = total
            guard total > Self.maxDiskCacheSize else { return }
        }

        guard !self.isEvictingDiskCache else { return }
        Task(priority: .utility) {
            await self.evictDiskCacheIfNeeded()
        }
    }

    // MARK: - Disk Cache Eviction

    /// Metadata for a cached file used during eviction.
    private struct CachedFileInfo: Sendable {
        let url: URL
        let modificationDate: Date
        let fileSize: Int
    }

    /// Measures the disk cache and evicts the oldest files while it is over the size limit.
    /// Uses LRU (Least Recently Used) eviction based on file modification dates.
    ///
    /// Runs directory enumeration and file removal off the actor so concurrent artwork lookups
    /// never queue behind filesystem scanning.
    private func evictDiskCacheIfNeeded() async {
        guard !self.isEvictingDiskCache else { return }
        self.isEvictingDiskCache = true
        defer { self.isEvictingDiskCache = false }

        let directory = self.diskCacheURL
        let maxBytes = Self.maxDiskCacheSize

        let updatedTotal = await Task.detached(priority: .utility) { () -> Int64? in
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return nil }

            var entries: [CachedFileInfo] = []
            entries.reserveCapacity(files.count)
            var total: Int64 = 0
            for url in files {
                guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      let date = values.contentModificationDate,
                      let size = values.fileSize
                else { continue }
                total += Int64(size)
                entries.append(CachedFileInfo(url: url, modificationDate: date, fileSize: size))
            }

            guard total > maxBytes else {
                return total
            }

            // Oldest first.
            entries.sort { $0.modificationDate < $1.modificationDate }

            var sizeToFree = total - maxBytes
            for entry in entries where sizeToFree > 0 {
                try? fm.removeItem(at: entry.url)
                sizeToFree -= Int64(entry.fileSize)
                total -= Int64(entry.fileSize)
            }

            return max(0, total)
        }.value

        if let updatedTotal {
            self.approximateDiskBytes = updatedTotal
        }
    }
}
