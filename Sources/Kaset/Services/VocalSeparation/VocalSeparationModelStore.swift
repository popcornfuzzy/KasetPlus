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
    /// A file already on disk is checked against its pinned SHA-256 before it is skipped. A file
    /// that fails the check (for example after the app quit during an earlier download) is deleted
    /// and downloaded again.
    ///
    /// - Parameters:
    ///   - resumeData: Resume data from an earlier paused download, for the file that was in
    ///     progress. It is used for the first file that is still missing.
    ///   - progress: Called with 0...1 as bytes arrive.
    ///   - control: Lets the caller pause the download, which then returns `.paused`.
    /// - Returns: `.finished` when every file is on disk, `.paused` when the reader paused.
    func download(
        resumeData: Data? = nil,
        progress: @escaping @Sendable (Double) -> Void,
        control: VocalSeparationDownloadControl? = nil
    ) async throws -> VocalSeparationDownloadOutcome {
        let fileManager = FileManager.default
        self.removeOutdated()
        try fileManager.createDirectory(at: self.packageURL, withIntermediateDirectories: true)

        var completedBytes: Int64 = 0
        let total = Double(Self.totalBytes)
        var pendingResumeData = resumeData
        for file in Self.files {
            let destination = self.packageURL.appendingPathComponent(file.path)
            if self.keepExistingFile(file, at: destination) {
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
            control?.setPauseHandler { [weak downloader] in downloader?.pause() }
            let fileResumeData = pendingResumeData
            pendingResumeData = nil
            let outcome: VocalSeparationFileDownload.Outcome
            do {
                outcome = try await downloader.download(from: remote, resumeData: fileResumeData)
            } catch {
                control?.setPauseHandler(nil)
                if error is CancellationError {
                    throw CancellationError()
                }
                throw VocalSeparationModelError.downloadFailed(error.localizedDescription)
            }
            control?.setPauseHandler(nil)

            if case let .paused(pausedData) = outcome {
                let paused = Self.pausedProgress(
                    completedBytes: completedBytes,
                    writtenBytes: downloader.receivedBytes,
                    fileByteCount: file.byteCount,
                    resumeData: pausedData
                )
                return .paused(resumeData: pausedData, progress: paused)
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
        return .finished
    }

    /// Progress (0...1) of the whole model when a file download is paused: the finished files
    /// plus the bytes kept as resume data. Without resume data those bytes are lost, so only the
    /// finished files count.
    nonisolated static func pausedProgress(
        completedBytes: Int64,
        writtenBytes: Int64,
        fileByteCount: Int64,
        resumeData: Data?
    ) -> Double {
        let written = resumeData == nil ? 0 : min(writtenBytes, fileByteCount)
        let total = Double(Self.totalBytes)
        return min(1, max(0, (Double(completedBytes) + Double(written)) / total))
    }

    /// Whether the file at `url` can be kept instead of downloaded again.
    ///
    /// A file with a pinned SHA-256 is kept only when its content matches. A file that fails the
    /// check is deleted, so the caller downloads it again. A file without a pinned checksum is kept
    /// as it is. Returns `false` when the file is missing or was deleted.
    func keepExistingFile(_ file: VocalSeparationModelFile, at url: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return false }
        guard let expected = file.sha256 else { return true }
        let actual = try? Self.sha256(of: url)
        guard actual == expected else {
            try? fileManager.removeItem(at: url)
            return false
        }
        return true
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

/// Outcome of one model download attempt.
enum VocalSeparationDownloadOutcome: Sendable, Equatable {
    /// Every model file is on disk.
    case finished
    /// The reader paused the download. `resumeData` holds the bytes of the file in progress when
    /// the server gave them (otherwise `nil`, and that file starts again), and `progress` is how
    /// much of the whole model is on disk.
    case paused(resumeData: Data?, progress: Double)
}

/// Lets the caller pause a running model download with URLSession resume data.
///
/// The service holds one while `download` runs and calls ``pause()`` from the pill's Pause
/// button. The download registers the file downloader as the pause handler and clears it when
/// the file ends.
final class VocalSeparationDownloadControl: @unchecked Sendable {
    private let lock = NSLock()
    private var pauseHandler: (@Sendable () -> Void)?

    /// Sets the action that pauses the download in progress; `nil` clears it.
    func setPauseHandler(_ handler: (@Sendable () -> Void)?) {
        self.lock.lock()
        self.pauseHandler = handler
        self.lock.unlock()
    }

    /// Asks the download in progress to stop and keep its bytes as resume data. Does nothing
    /// when no download runs.
    func pause() {
        self.lock.lock()
        let handler = self.pauseHandler
        self.lock.unlock()
        handler?()
    }
}

/// Downloads one file with progress, cancelable through the task that awaits it and pausable
/// with URLSession resume data.
private final class VocalSeparationFileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    /// How a file download ended.
    enum Outcome: Sendable {
        case finished
        /// Cancelled for a pause; `resumeData` holds the bytes received so far when the server
        /// allows a resume.
        case paused(resumeData: Data?)
    }

    private let destination: URL
    private let progress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Outcome, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var isFinished = false
    private var moveError: Error?
    private var completionError: Error?
    private var didComplete = false
    private var pauseRequested = false
    private var resumeDataReady = false
    private var producedResumeData: Data?
    private var bytesWritten: Int64 = 0

    init(destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    /// Bytes received so far for the file in progress, including a resumed part.
    var receivedBytes: Int64 {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.bytesWritten
    }

    /// Downloads from `url`, continuing from `resumeData` when given.
    func download(from url: URL, resumeData: Data?) async throws -> Outcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Outcome, Error>) in
                self.lock.lock()
                self.continuation = continuation
                self.lock.unlock()

                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 60
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task: URLSessionDownloadTask = if let resumeData {
                    session.downloadTask(withResumeData: resumeData)
                } else {
                    session.downloadTask(with: url)
                }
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

    /// Stops the download and keeps its bytes as resume data for a later `download` call.
    ///
    /// The outcome is `.paused` with the resume data, or `nil` when URLSession has none to give;
    /// the file then starts again from zero on resume.
    func pause() {
        self.lock.lock()
        guard self.task != nil, !self.didComplete, !self.pauseRequested else {
            self.lock.unlock()
            return
        }
        self.pauseRequested = true
        let task = self.task
        self.lock.unlock()
        task?.cancel { [weak self] data in
            self?.resumeDataProduced(data)
        }
    }

    /// The awaited task was cancelled (the reader stopped the work): no resume data is kept.
    private func cancel() {
        self.lock.lock()
        let task = self.task
        self.lock.unlock()
        task?.cancel()
    }

    private func resumeDataProduced(_ data: Data?) {
        self.lock.lock()
        self.producedResumeData = data
        self.resumeDataReady = true
        self.lock.unlock()
        self.completeIfReady()
    }

    /// Resumes the awaiting caller once the download has ended and, for a pause, the resume data
    /// has arrived. URLSession reports the cancelled task and calls the resume-data handler in
    /// either order, so both have to be there before the call returns.
    private func completeIfReady() {
        self.lock.lock()
        guard !self.isFinished, self.didComplete else {
            self.lock.unlock()
            return
        }
        if self.pauseRequested, !self.resumeDataReady {
            self.lock.unlock()
            return
        }
        self.isFinished = true
        let continuation = self.continuation
        self.continuation = nil
        let session = self.session
        self.session = nil
        self.task = nil
        let pauseRequested = self.pauseRequested
        let resumeData = self.producedResumeData
        let error = self.completionError
        let moveError = self.moveError
        self.lock.unlock()
        session?.finishTasksAndInvalidate()

        if pauseRequested {
            continuation?.resume(returning: .paused(resumeData: resumeData))
        } else if let error {
            if (error as? URLError)?.code == .cancelled {
                continuation?.resume(throwing: CancellationError())
            } else {
                continuation?.resume(throwing: error)
            }
        } else if let moveError {
            continuation?.resume(throwing: moveError)
        } else {
            continuation?.resume(returning: .finished)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        self.lock.lock()
        self.bytesWritten = max(self.bytesWritten, totalBytesWritten)
        self.lock.unlock()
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
        guard !self.isFinished, !self.didComplete else {
            self.lock.unlock()
            return
        }
        self.completionError = error
        self.didComplete = true
        self.lock.unlock()
        self.completeIfReady()
    }
}
