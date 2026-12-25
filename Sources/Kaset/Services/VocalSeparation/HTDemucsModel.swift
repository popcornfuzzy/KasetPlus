import CoreML
import Foundation

/// Errors loading or running the HTDemucs Core ML model.
enum VocalSeparationError: LocalizedError {
    /// The model has not been downloaded yet.
    case modelMissing
    /// The model could not be compiled or loaded.
    case modelFailed(String)
    /// Inference returned an error or an unexpected result.
    case separationFailed(String)
    /// The track's audio could not be fetched or decoded.
    case audioFailed(String)

    var errorDescription: String? {
        switch self {
        case .modelMissing:
            "The vocal separation model is not downloaded yet."
        case let .modelFailed(message):
            "The vocal separation model could not be loaded: \(message)"
        case let .separationFailed(message):
            "Vocal separation failed: \(message)"
        case let .audioFailed(message):
            "The song's audio could not be prepared: \(message)"
        }
    }
}

/// The HTDemucs Core ML model: one 7.8 s stereo segment in, four stems out.
///
/// The model runs on the CPU and GPU. It is not put on the Neural Engine: HTDemucs is numerically
/// unstable at the reduced precision the engine uses.
final class HTDemucsModel: @unchecked Sendable {
    private let model: MLModel

    private static let inputNames = ["mix", "spec"]
    private static let outputNames = ["time", "freq"]

    /// Compiles the package on first use, then loads the compiled model.
    ///
    /// - Parameters:
    ///   - package: The `.mlpackage` directory that holds the downloaded model files.
    ///   - compiled: Where the compiled `.mlmodelc` is cached beside the package.
    static func load(package: URL, compiled: URL) async throws -> HTDemucsModel {
        let fileManager = FileManager.default
        let compiledURL: URL
        if fileManager.fileExists(atPath: compiled.path) {
            compiledURL = compiled
        } else {
            let temporary: URL
            do {
                temporary = try await Task.detached(priority: .userInitiated) {
                    try MLModel.compileModel(at: package)
                }.value
            } catch {
                throw VocalSeparationError.modelFailed(error.localizedDescription)
            }
            do {
                try fileManager.createDirectory(
                    at: compiled.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try fileManager.moveItem(at: temporary, to: compiled)
            } catch {
                // Another load may have compiled the package first.
                try? fileManager.removeItem(at: temporary)
                guard fileManager.fileExists(atPath: compiled.path) else {
                    throw VocalSeparationError.modelFailed(error.localizedDescription)
                }
            }
            compiledURL = compiled
        }

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        let model: MLModel
        do {
            model = try await MLModel.load(contentsOf: compiledURL, configuration: configuration)
        } catch {
            throw VocalSeparationError.modelFailed(error.localizedDescription)
        }

        let description = model.modelDescription
        let missing = (self.inputNames.filter { description.inputDescriptionsByName[$0] == nil })
            + (self.outputNames.filter { description.outputDescriptionsByName[$0] == nil })
        guard missing.isEmpty else {
            throw VocalSeparationError.modelFailed("The model is missing \(missing.joined(separator: ", ")).")
        }
        return HTDemucsModel(model: model)
    }

    private init(model: MLModel) {
        self.model = model
    }

    /// One inference on a segment: the stereo waveform and its magnitude spectrogram in, the time
    /// and frequency branches out, in row-major order.
    func run(mix: [Float], spec: [Float]) async throws -> (time: [Float], freq: [Float]) {
        guard mix.count == 2 * HTDemucsDSP.segmentSamples,
              spec.count == 4 * HTDemucsDSP.bins * HTDemucsDSP.frames
        else {
            throw VocalSeparationError.separationFailed("The segment has an unexpected size.")
        }
        let outputs: [String: MLTensor]
        do {
            outputs = try await self.model.prediction(from: [
                "mix": MLTensor(shape: [1, 2, HTDemucsDSP.segmentSamples], scalars: mix),
                "spec": MLTensor(
                    shape: [1, 4, HTDemucsDSP.bins, HTDemucsDSP.frames],
                    scalars: spec
                ),
            ])
        } catch {
            throw VocalSeparationError.separationFailed(error.localizedDescription)
        }
        guard let time = outputs["time"], let freq = outputs["freq"] else {
            throw VocalSeparationError.separationFailed("The model returned no output.")
        }
        return (await time.floatValues, await freq.floatValues)
    }
}

extension MLTensor {
    /// The tensor's values in row-major order.
    var floatValues: [Float] {
        get async { Array(await self.shapedArray(of: Float.self).scalars) }
    }
}
