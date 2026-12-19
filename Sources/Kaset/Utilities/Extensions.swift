import Foundation
import SwiftUI

// MARK: - Collection Extensions

extension Collection {
    /// Safe subscript that returns nil if index is out of bounds.
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - Hex Encoding

/// Lowercase hexadecimal digits, shared by every hex encoder in the app.
private let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

extension Sequence where Element == UInt8 {
    /// Lowercase hexadecimal representation, written in one pass.
    ///
    /// This replaces `String(format: "%02x", $0)` per byte, which allocates a `String` for every
    /// byte of every hash. Cache keys are computed on every disk lookup and every save, so the
    /// difference is paid on the hot path rather than once.
    var hexEncodedString: String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(self.underestimatedCount * 2)
        for byte in self {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - TimeInterval Extensions

extension TimeInterval {
    /// Formats the time interval as "mm:ss" or "h:mm:ss".
    var formattedDuration: String {
        let totalSeconds = Int(self)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
}

// MARK: - View Extensions

extension View {
    /// Applies a modifier conditionally.
    @ViewBuilder
    func `if`(_ condition: Bool, transform: (Self) -> some View) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
    }

    /// Applies a modifier if a value is present.
    @ViewBuilder
    func ifLet<Value>(_ value: Value?, transform: (Self, Value) -> some View) -> some View {
        if let value {
            transform(self, value)
        } else {
            self
        }
    }
}

// MARK: - URL Extensions

extension URL {
    private static let thumbnailSizeUpgrades: [(token: String, replacements: [String])] = [
        ("w60-h60", ["w544-h544", "w320-h320", "w226-h226"]),
        ("w120-h120", ["w544-h544", "w320-h320", "w226-h226"]),
        ("w180-h180", ["w544-h544", "w320-h320", "w226-h226"]),
        ("w226-h226", ["w544-h544", "w320-h320"]),
    ]

    private static let thumbnailScalarUpgrades: [String] = ["=s60", "=s88", "=s120", "=s160"]

    private static let thumbnailNamedUpgrades: [(variant: String, upgrades: [String])] = [
        ("/default.jpg", ["/maxresdefault.jpg", "/hq720.jpg", "/sddefault.jpg", "/hqdefault.jpg"]),
        ("/mqdefault.jpg", ["/maxresdefault.jpg", "/hq720.jpg", "/sddefault.jpg", "/hqdefault.jpg"]),
        // The original still follows this chain (step 5), so `sddefault` only has to look upward.
        ("/sddefault.jpg", ["/maxresdefault.jpg", "/hq720.jpg"]),
        ("/hqdefault.jpg", ["/maxresdefault.jpg", "/hq720.jpg", "/sddefault.jpg"]),
    ]

    private static let thumbnailSizeDownsizes: [(token: String, replacements: [String])] = [
        ("w544-h544", ["w320-h320", "w226-h226"]),
        ("w320-h320", ["w226-h226"]),
    ]

    /// Returns a higher quality YouTube thumbnail URL.
    var highQualityThumbnailURL: URL? {
        self.highQualityThumbnailCandidates.first
    }

    /// Returns ordered thumbnail URL candidates, best quality first and the exact URL last.
    ///
    /// The first candidate is the preferred HQ variant; the tail is a fallback chain, because the
    /// promoted sizes do not exist for every video: `maxresdefault.jpg` and large `=wN-hN` requests
    /// are missing for a share of them (YouTube answers those with HTTP 404, and `ImageCache` rejects
    /// that body instead of rendering the placeholder it contains). Callers that render artwork
    /// should walk the whole chain.
    var highQualityThumbnailCandidates: [URL] {
        let isYtImg = self.host?.contains("ytimg.com") == true
        guard isYtImg || self.host?.contains("googleusercontent.com") == true else {
            return [self]
        }

        let originalString = self.absoluteString
        var candidates: [URL] = []
        var seen: Set<String> = []

        func appendCandidate(_ urlString: String) {
            guard let url = URL(string: urlString) else { return }
            guard seen.insert(url.absoluteString).inserted else { return }
            candidates.append(url)
        }

        // 1) Promote known YouTube-style size tokens (largest first).
        for (token, replacements) in Self.thumbnailSizeUpgrades where originalString.contains(token) {
            for replacement in replacements {
                appendCandidate(originalString.replacingOccurrences(of: token, with: replacement))
            }
        }

        // 2) Promote googleusercontent '=sXX' style size parameters.
        for token in Self.thumbnailScalarUpgrades where originalString.contains(token) {
            appendCandidate(originalString.replacingOccurrences(of: token, with: "=s544"))
            appendCandidate(originalString.replacingOccurrences(of: token, with: "=s320"))
            appendCandidate(originalString.replacingOccurrences(of: token, with: "=s226"))
        }

        // 3) Promote the classic `i.ytimg.com` named stills.
        //
        // These names are the only shapes that host serves, so a still has to be requested by name: the
        // API answers a large share of tracks with `sddefault.jpg` (640x480) or `hqdefault.jpg` (480x360),
        // and without promoting those the preferred candidate *is* that small still. The largest surface
        // (fullscreen artwork, up to 380pt — 760px on a Retina display) then drew it upscaled even though
        // `maxresdefault.jpg` / `hq720.jpg` (1280x720) exists for the same video. The promoted stills are
        // also true 16:9 where the 4:3 defaults are letterboxed, so this is a visible win, not just a
        // sharper one.
        if isYtImg {
            for (variant, upgrades) in Self.thumbnailNamedUpgrades where originalString.contains(variant) {
                for upgrade in upgrades {
                    appendCandidate(originalString.replacingOccurrences(of: variant, with: upgrade))
                }
            }
        }

        // 4) Keep previous behavior as a deterministic fallback candidate.
        if originalString.contains("w60-h60") {
            appendCandidate(originalString.replacingOccurrences(of: "w60-h60", with: "w226-h226"))
        }
        if originalString.contains("w120-h120") {
            appendCandidate(originalString.replacingOccurrences(of: "w120-h120", with: "w226-h226"))
        }

        // 5) End with the exact URL. Every promoted variant can be unavailable, but this URL is the
        // one the API/WebView actually served, so it is the last resort before the artwork is blank.
        appendCandidate(originalString)

        // 6) Degrade to variants that exist more often. Placed after the original so the preferred size
        // stays first: a URL that was already promoted to the largest variant must still be able to
        // fall back to a smaller one (`hqdefault.jpg` always exists).
        if isYtImg {
            if originalString.contains("/maxresdefault.jpg") {
                appendCandidate(originalString.replacingOccurrences(of: "/maxresdefault.jpg", with: "/sddefault.jpg"))
                appendCandidate(originalString.replacingOccurrences(of: "/maxresdefault.jpg", with: "/hqdefault.jpg"))
            } else if originalString.contains("/hq720.jpg") {
                appendCandidate(originalString.replacingOccurrences(of: "/hq720.jpg", with: "/sddefault.jpg"))
                appendCandidate(originalString.replacingOccurrences(of: "/hq720.jpg", with: "/hqdefault.jpg"))
            } else if originalString.contains("/sddefault.jpg") {
                appendCandidate(originalString.replacingOccurrences(of: "/sddefault.jpg", with: "/hqdefault.jpg"))
            }
        }

        // Same idea for size tokens: the largest variants are the ones most often missing.
        for (token, replacements) in Self.thumbnailSizeDownsizes where originalString.contains(token) {
            for replacement in replacements {
                appendCandidate(originalString.replacingOccurrences(of: token, with: replacement))
            }
        }

        return candidates
    }

    /// The artist-page header image re-cut as the square avatar YouTube shows beside an artist's name.
    ///
    /// An artist page's header serves the channel's *banner* — `=w540-h225` up to `=w2880-h1200`, a 2.4:1
    /// letterbox — and drawing that inside the header's circle showed one magnified centre slice of it,
    /// which is what read as a low-resolution picture. The same signed image path answers a
    /// `=w544-h544` request with the square avatar (it is the crop YouTube puts in the page's own
    /// metadata), so the header draws this and keeps the banner as its fallback.
    var squareArtistAvatarURL: URL? {
        guard self.host?.contains("ytimg.com") == true
            || self.host?.contains("googleusercontent.com") == true,
            let separator = self.absoluteString.lastIndex(of: "=")
        else {
            return nil
        }

        // Only a `w<width>-h<height>…` size token can be re-cut; anything else is left to the caller.
        let token = self.absoluteString[self.absoluteString.index(after: separator)...]
        guard token.hasPrefix("w"), token.contains("-h") else { return nil }

        return URL(string: String(self.absoluteString[..<separator]) + "=w544-h544-p-l90-rj")
    }
}

// MARK: - String Extensions

extension String {
    /// Returns a truncated version of the string.
    func truncated(to length: Int, trailing: String = "…") -> String {
        if count > length {
            return String(prefix(length)) + trailing
        }
        return self
    }
}

// MARK: - Color Extensions

extension Color {
    /// Creates a Color from a hex string (e.g., "#FF5733" or "FF5733").
    init?(hex: String) {
        var hexSanitized = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        hexSanitized = hexSanitized.replacingOccurrences(of: "#", with: "")

        var rgb: UInt64 = 0
        guard Scanner(string: hexSanitized).scanHexInt64(&rgb) else {
            return nil
        }

        let length = hexSanitized.count
        switch length {
        case 6: // RGB
            let red = Double((rgb >> 16) & 0xFF) / 255.0
            let green = Double((rgb >> 8) & 0xFF) / 255.0
            let blue = Double(rgb & 0xFF) / 255.0
            self.init(red: red, green: green, blue: blue)
        case 8: // ARGB
            let red = Double((rgb >> 16) & 0xFF) / 255.0
            let green = Double((rgb >> 8) & 0xFF) / 255.0
            let blue = Double(rgb & 0xFF) / 255.0
            let alpha = Double((rgb >> 24) & 0xFF) / 255.0
            self.init(red: red, green: green, blue: blue, opacity: alpha)
        default:
            return nil
        }
    }
}

// MARK: - App Directories

/// The app's on-disk locations, resolved the same way everywhere.
enum AppDirectories {
    /// The account's real home directory.
    ///
    /// `homeDirectoryForCurrentUser` (and `NSHomeDirectory()`) point at the app's container while the
    /// app is sandboxed, so the passwd database is the way back to the real home directory.
    static func realHomeDirectory() -> URL? {
        guard let passwd = getpwuid(getuid()),
              let home = passwd.pointee.pw_dir
        else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
    }

    /// Real `~/Library/Application Support/Kaset`.
    ///
    /// Resolved from the actual home directory rather than `.applicationSupportDirectory`, because a
    /// sandboxed app is redirected to its container. The sandbox grants access to this real path
    /// through a home-relative temporary exception in `Kaset.entitlements`.
    static var applicationSupport: URL {
        let home = Self.realHomeDirectory() ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Application Support/Kaset", isDirectory: true)
    }
}

// MARK: - File Names

extension String {
    /// Sanitises an identifier for use as a file name.
    ///
    /// Only alphanumerics, `-` and `_` survive; anything else becomes `_`, so an id such as `../evil`
    /// cannot escape the directory it names a file in.
    private static let allowedFileNameScalars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))

    var sanitizedFileName: String {
        let sanitized = self.unicodeScalars.map { scalar -> String in
            Self.allowedFileNameScalars.contains(scalar) ? String(scalar) : "_"
        }.joined()
        return sanitized.isEmpty ? "unknown" : sanitized
    }
}
