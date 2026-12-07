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
    case aliasedInputOutput(URL)
    case outputWriteFailed(String)
    case modelLoadFailed(String)

    var errorDescription: String? {
        switch self {
        case .inputFileNotFound(let url):
            return "Input audio file not found: \(url.path)"
        case .aliasedInputOutput(let url):
            return "Input and output audio paths refer to the same file: \(url.path)"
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
    private let modelLoader: @Sendable (URL) throws -> Void
    private let stageAudio: @Sendable (URL, URL) throws -> Void
    private(set) var hasValidatedModel: Bool = false
    /// Remains true until CoreML frame-level inference is implemented in denoise().
    private(set) var isPassthroughMode: Bool = true

    init(
        usePassthrough: Bool = false,
        modelURL: URL? = nil,
        modelLoader: (@Sendable (URL) throws -> Void)? = nil,
        stageAudio: (@Sendable (URL, URL) throws -> Void)? = nil
    ) {
        self.usePassthrough = usePassthrough
        self.modelURL = modelURL
        self.modelLoader = modelLoader ?? { url in
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            _ = try MLModel(contentsOf: url, configuration: config)
        }
        self.stageAudio = stageAudio ?? { src, dst in
            try FileManager.default.copyItem(at: src, to: dst)
        }
    }

    /// Prepare CoreML noise suppression model if available; degrades cleanly to passthrough.
    func prepare() async {
        // Passthrough stays true until frame-by-frame DeepFilterNet3 inference is wired in denoise().
        isPassthroughMode = true

        if usePassthrough {
            hasValidatedModel = false
            return
        }

        let candidateURL = modelURL ?? Bundle.main.url(forResource: "DeepFilterNet3", withExtension: "mlmodelc")
        guard let candidateURL, FileManager.default.fileExists(atPath: candidateURL.path) else {
            hasValidatedModel = false
            return
        }

        do {
            try modelLoader(candidateURL)
            hasValidatedModel = true
        } catch {
            hasValidatedModel = false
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

        let resolvedInput = inputURL.resolvingSymlinksInPath().standardizedFileURL
        let resolvedOutput = outputURL.resolvingSymlinksInPath().standardizedFileURL
        if resolvedInput == resolvedOutput {
            throw NoisePreprocessorError.aliasedInputOutput(outputURL)
        }

        if fm.fileExists(atPath: outputURL.path) {
            let inputResourceID = try? inputURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            let outputResourceID = try? outputURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            if let inputResourceID, let outputResourceID, inputResourceID.isEqual(outputResourceID) {
                throw NoisePreprocessorError.aliasedInputOutput(outputURL)
            }
        }

        let parent = outputURL.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".\(outputURL.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempURL) }

        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try stageAudio(inputURL, tempURL)
            if fm.fileExists(atPath: outputURL.path) {
                _ = try fm.replaceItemAt(outputURL, withItemAt: tempURL, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: tempURL, to: outputURL)
            }
        } catch let error as NoisePreprocessorError {
            throw error
        } catch {
            throw NoisePreprocessorError.outputWriteFailed(error.localizedDescription)
        }

        progressHandler(1.0)
    }
}
