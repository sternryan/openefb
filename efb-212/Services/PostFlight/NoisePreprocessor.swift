//
//  NoisePreprocessor.swift
//  efb-212
//
//  Cockpit audio noise preprocessing with CoreML DeepFilterNet3 hook and
//  non-fatal passthrough fallback when model weights are absent.
//

import CoreML
import Foundation

nonisolated enum NoisePreprocessorError: Error, LocalizedError, Equatable, Sendable {
    case inputFileNotFound(URL)
    case outputWriteFailed(String)
    case modelLoadFailed(String)

    var errorDescription: String? {
        switch self {
        case .inputFileNotFound(let url):
            return "Input audio file not found: \(url.path)"
        case .outputWriteFailed(let detail):
            return "Failed to write denoised output: \(detail)"
        case .modelLoadFailed(let detail):
            return "Failed to load noise suppression model: \(detail)"
        }
    }
}

actor NoisePreprocessor {
    private let usePassthrough: Bool
    private let modelURL: URL?
    private var model: MLModel?
    private(set) var isPassthroughMode: Bool = true

    init(usePassthrough: Bool = false, modelURL: URL? = nil) {
        self.usePassthrough = usePassthrough
        self.modelURL = modelURL
    }

    /// Prepare CoreML noise suppression model if available; degrades cleanly to passthrough.
    func prepare() async {
        if usePassthrough {
            model = nil
            isPassthroughMode = true
            return
        }

        let candidateURL = modelURL ?? Bundle.main.url(forResource: "DeepFilterNet3", withExtension: "mlmodelc")
        guard let candidateURL, FileManager.default.fileExists(atPath: candidateURL.path) else {
            model = nil
            isPassthroughMode = true
            return
        }

        do {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            model = try MLModel(contentsOf: candidateURL, configuration: config)
            isPassthroughMode = false
        } catch {
            model = nil
            isPassthroughMode = true
        }
    }

    func denoise(
        inputURL: URL,
        outputURL: URL,
        progressHandler: @Sendable (Double) -> Void
    ) async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: inputURL.path) else {
            throw NoisePreprocessorError.inputFileNotFound(inputURL)
        }

        let parent = outputURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            if fm.fileExists(atPath: outputURL.path) {
                try fm.removeItem(at: outputURL)
            }
            // Streaming CoreML frame processing will hook here when DeepFilterNet3 is bundled;
            // passthrough preserves the exact verified PCM audio for downstream analysis.
            try fm.copyItem(at: inputURL, to: outputURL)
        } catch {
            throw NoisePreprocessorError.outputWriteFailed(error.localizedDescription)
        }

        progressHandler(1.0)
    }
}
