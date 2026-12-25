import CryptoKit
import Foundation

/// Errors downloading the vocal separation model.
enum VocalSeparationModelError: LocalizedError {
    /// A downloaded file did not match its pinned checksum.
    case integrityMismatch(expected: String, actual: String)
    /// The download failed.
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case let .integrityMismatch(expected, actual):
            "The downloaded model is damaged (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
        case let .downloadFailed(message):
            "The model download failed: \(message)"
        }
    }
}

/// One file of the HTDemucs Core ML package.
struct VocalSeparationModelFile: Sendable, Equatable {
    /// Path inside the `.mlpackage` directory.
    let path: String
    /// Downloaded size in bytes, used for download progress.
    let byteCount: Int64
    /// Pinned SHA-256 of the file, when one is pinned.
    let sha256: String?
}

/// Downloads, verifies and caches the HTDemucs model on demand.
///
/// The model is never shipped with the app: it lives in `Application Support/Kaset/VocalSeparation/
/// Models` and is fetched from Hugging Face the first time the reader turns vocal balance on. The
/// download is pinned to a revision and the weights to a SHA-256, so a partial or changed upload is
/// rejected instead of being loaded.
///
/// The model is the Core ML conversion of Meta's HTDemucs (`TrevorJS/htdemucs-CoreML`, tagged MIT
/// on Hugging Face), the same model family Better Lyrics Composer runs through ONNX Runtime. It is
/// not bundled: the reader downloads it explicitly. The copyright and weight-licence notes are in
/// THIRD-PARTY-NOTICES.md; see docs/adr/0081.
struct VocalSeparationModelStore: Sendable {
    static let repository = "TrevorJS/htdemucs-CoreML"
    static let revision = "f46494c39557da0b318e8e33af2acc8b354504f6"
    static let packageDirectoryName = "htdemucs_fp32.mlpackage"
    static let compiledDirectoryName = "htdemucs_fp32.mlmodelc"

    /// The files an `.mlpackage` needs: manifest, model program and weights.
    static let files: [VocalSeparationModelFile] = [
        VocalSeparationModelFile(path: "Manifest.json", byteCount: 617, sha256: nil),
        VocalSeparationModelFile(
            path: "Data/com.apple.CoreML/model.mlmodel",
            byteCount: 538_090,
            sha256: nil
        ),
        VocalSeparationModelFile(
            path: "Data/com.apple.CoreML/weights/weight.bin",
            byteCount: 209_160_960,
            sha256: "a901ad380afd63e364931b20174392063146ebdb56e33c4e06afb265a651e5ec"
        ),
    ]

    /// Total size of the model download.
    static var totalBytes: Int64 {
        self.files.reduce(0) { $0 + $1.byteCount }
    }

    /// Folder name of the pinned model: the revision plus a short digest of the whole model spec
    /// (repository, revision, file paths, sizes and pinned checksums).
    ///
    /// Any change to the model in a future update — a new revision, a renamed file, new weights —
    /// changes this name. The model then counts as not installed and `removeOutdated()` deletes the
    /// folder of the old model.
    static var versionName: String {
        let spec = (
            [self.repository, self.revision, self.packageDirectoryName, self.compiledDirectoryName]
                + self.files.map { "\($0.path):\($0.byteCount):\($0.sha256 ?? "-")" }
        ).joined(separator: "\n")
        let digest = SHA256.hash(data: Data(spec.utf8)).prefix(6)
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(self.revision)-\(digest)"
    }

    /// Directory the model is kept in.
    let directory: URL

    /// Default store under `Application Support/Kaset/VocalSeparation/Models`.
    init(directory: URL? = nil) {
        self.directory = directory
            ?? AppDirectories.applicationSupport.appendingPathComponent(
                "VocalSeparation/Models",
                isDirectory: true
            )
    }

    /// Directory of the pinned model: one folder per model version under `Models`.
    var versionDirectory: URL {
        self.directory.appendingPathComponent(Self.versionName, isDirectory: true)
    }

    /// The downloaded `.mlpackage`.
    var packageURL: URL {
        self.versionDirectory.appendingPathComponent(Self.packageDirectoryName, isDirectory: true)
    }

    /// The compiled `.mlmodelc`, cached beside the package by Core ML.
    var compiledURL: URL {
        self.versionDirectory.appendingPathComponent(Self.compiledDirectoryName, isDirectory: true)
    }

    /// Remote URL of one package file, pinned to the model revision.
    static func remoteURL(for file: VocalSeparationModelFile) -> URL? {
        let path = "\(self.packageDirectoryName)/\(file.path)"
        return URL(string: "https://huggingface.co/\(self.repository)/resolve/\(self.revision)/\(path)")
    }

    /// Whether every model file is on disk.
    func isInstalled() -> Bool {
        let fileManager = FileManager.default
        return Self.files.allSatisfy { file in
            fileManager.fileExists(atPath: self.packageURL.appendingPathComponent(file.path).path)
        }
    }

    /// Deletes every model folder under `Models` that does not belong to the current model spec.
    ///
    /// Called at start-up and before a download. When a future update changes the model, the old
    /// revision's folder is removed instead of staying on disk beside the new one. An install from
    /// before versioned folders is adopted when its files match the current model; anything else
    /// there is deleted.
    func removeOutdated() {
        let fileManager = FileManager.default
        self.adoptLegacyInstallIfNeeded()
        guard let entries = try? fileManager.contentsOfDirectory(
            at: self.directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries where entry.lastPathComponent != Self.versionName {
            try? fileManager.removeItem(at: entry)
        }
    }

    /// Moves an install kept directly under `Models` (the layout before versioned folders) into the
    /// current version's folder, when its pinned files match the current model.
    ///
    /// Only the weights are checksummed (they are the big file); the other files only have to be
    /// there. A legacy folder that does not match is left for `removeOutdated()` to delete.
    private func adoptLegacyInstallIfNeeded() {
        let fileManager = FileManager.default
        let legacyPackage = self.directory.appendingPathComponent(Self.packageDirectoryName, isDirectory: true)
        let legacyCompiled = self.directory.appendingPathComponent(Self.compiledDirectoryName, isDirectory: true)
        guard !self.isInstalled(), fileManager.fileExists(atPath: legacyPackage.path) else { return }
        let matches = Self.files.allSatisfy { file in
            let url = legacyPackage.appendingPathComponent(file.path)
            guard fileManager.fileExists(atPath: url.path) else { return false }
            guard let expected = file.sha256 else { return true }
            return (try? Self.sha256(of: url)) == expected
        }
        guard matches else { return }
        do {
            try fileManager.createDirectory(at: self.versionDirectory, withIntermediateDirectories: true)
            try fileManager.moveItem(at: legacyPackage, to: self.packageURL)
            if fileManager.fileExists(atPath: legacyCompiled.path) {
                try? fileManager.removeItem(at: self.compiledURL)
                try? fileManager.moveItem(at: legacyCompiled, to: self.compiledURL)
            }
        } catch {
            // Leave the legacy files to `removeOutdated()`; the model downloads again.
            try? fileManager.removeItem(at: self.versionDirectory)
        }
    }

    /// Downloads the files that are missing, with SHA-256 verification of the weights.
    ///
    /// - Parameter progress: Called with 0...1 as bytes arrive.
    func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let fileManager = FileManager.default
        self.removeOutdated()
        try fileManager.createDirectory(at: self.packageURL, withIntermediateDirectories: true)

        var completedBytes: Int64 = 0
        let total = Double(Self.totalBytes)
        for file in Self.files {
            let destination = self.packageURL.appendingPathComponent(file.path)
            if fileManager.fileExists(atPath: destination.path) {
                completedBytes += file.byteCount
                progress(Double(completedBytes) / total)
                continue
            }
            guard let remote = Self.remoteURL(for: file) else {
                throw VocalSeparationModelError.downloadFailed("Invalid model URL.")
            }

            let base = completedBytes
            let downloader = VocalSeparationFileDownload(destination: destination) { written, _ in
                let clamped = min(Double(written), Double(file.byteCount))
                progress(min(1, (Double(base) + clamped) / total))
            }
            do {
                try await downloader.download(from: remote)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw VocalSeparationModelError.downloadFailed(error.localizedDescription)
            }

            if let expected = file.sha256 {
                let actual = try Self.sha256(of: destination)
                guard actual == expected else {
                    try? fileManager.removeItem(at: destination)
                    throw VocalSeparationModelError.integrityMismatch(expected: expected, actual: actual)
                }
            }
            completedBytes += file.byteCount
            progress(Double(completedBytes) / total)
        }
    }

    /// Loads the model, compiling it on first use.
    func loadModel() async throws -> HTDemucsModel {
        guard self.isInstalled() else { throw VocalSeparationError.modelMissing }
        return try await HTDemucsModel.load(package: self.packageURL, compiled: self.compiledURL)
    }

    /// Streaming SHA-256 of a file.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Downloads one file with progress, cancelable through the task that awaits it.
private final class VocalSeparationFileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var isFinished = false
    private var moveError: Error?

    init(destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    func download(from url: URL) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.lock.lock()
                self.continuation = continuation
                self.lock.unlock()

                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 60
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.downloadTask(with: url)
                self.lock.lock()
                self.session = session
                self.task = task
                self.lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        self.lock.lock()
        let task = self.task
        self.lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        self.progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            let fileManager = FileManager.default
            try fileManager.createDirectory(
                at: self.destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? fileManager.removeItem(at: self.destination)
            try fileManager.moveItem(at: location, to: self.destination)
        } catch {
            self.lock.lock()
            self.moveError = error
            self.lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        self.lock.lock()
        guard !self.isFinished else {
            self.lock.unlock()
            return
        }
        self.isFinished = true
        let continuation = self.continuation
        self.continuation = nil
        let moveError = self.moveError
        let session = self.session
        self.session = nil
        self.lock.unlock()
        session?.finishTasksAndInvalidate()

        if let error {
            continuation?.resume(throwing: error)
        } else if let moveError {
            continuation?.resume(throwing: moveError)
        } else {
            continuation?.resume()
        }
    }
}
