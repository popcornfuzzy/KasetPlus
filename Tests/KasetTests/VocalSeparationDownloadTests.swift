import Foundation
import Testing
@testable import Kaset

/// Real download of the vocal separation model, with a pause and a resume in the middle.
///
/// The unit tests cover the resume-data plumbing without a network. This suite hits Hugging Face
/// with the real ~200 MB model in a temporary directory: it starts the download, pauses it after
/// a few megabytes, checks that URLSession gave resume data, and resumes it to the end with the
/// pinned weights checksum. Because the download is the network's cost and time, it is opt-in
/// behind `IntegrationTestGate`:
///
/// ```bash
/// KASET_INTEGRATION_TESTS=1 swift test --skip KasetUITests --filter VocalSeparationDownloadTests
/// ```
@Suite(
    .serialized,
    .enabled(if: IntegrationTestGate.isEnabled, IntegrationTestGate.requirement),
    .timeLimit(.minutes(5))
)
struct VocalSeparationDownloadTests {
    @Test("The model download pauses with resume data and finishes on resume")
    func pauseAndResumeModelDownload() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaset-vocal-download-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VocalSeparationModelStore(directory: directory)
        #expect(!store.isInstalled())

        /// Pauses the download once, at the first progress report past a twentieth of the model.
        final class PauseTrigger: @unchecked Sendable {
            private let lock = NSLock()
            private let control: VocalSeparationDownloadControl
            private var didPause = false

            init(control: VocalSeparationDownloadControl) {
                self.control = control
            }

            func pauseIfNeeded(progress: Double) {
                guard progress >= 0.05 else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                guard !self.didPause else { return }
                self.didPause = true
                self.control.pause()
            }
        }

        let control = VocalSeparationDownloadControl()
        let trigger = PauseTrigger(control: control)
        let first = try await store.download(
            progress: { progress in trigger.pauseIfNeeded(progress: progress) },
            control: control
        )
        guard case let .paused(resumeData, pausedAt) = first else {
            Issue.record("The download finished before the pause took effect")
            return
        }
        let data = try #require(resumeData, "Hugging Face did not give resume data for the paused file")
        #expect(data.count > 0)
        #expect(pausedAt >= 0.05)
        #expect(pausedAt < 1)
        #expect(!store.isInstalled())

        // The weights were not moved into place by the pause, so Resume downloads the rest.
        let weights = store.packageURL
            .appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        #expect(!FileManager.default.fileExists(atPath: weights.path))

        let second = try await store.download(resumeData: data, progress: { _ in })
        #expect(second == .finished)
        #expect(store.isInstalled())
        let pinned = try #require(VocalSeparationModelStore.files.first { $0.sha256 != nil }?.sha256)
        #expect(try VocalSeparationModelStore.sha256(of: weights) == pinned)
    }
}
