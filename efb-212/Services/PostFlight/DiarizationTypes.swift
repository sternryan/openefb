//
//  DiarizationTypes.swift
//  efb-212
//
//  Speaker roles, diarization segment types, DiarizationProvider protocol,
//  a bundled CoreML-or-fallback provider, and deterministic test double.
//

import AVFoundation
import CoreML
import Foundation

nonisolated enum SpeakerRole: String, Codable, Sendable, CaseIterable, Equatable {
    case pilot
    case atc
    case copilot
    case other
    case unknown

    var displayName: String {
        switch self {
        case .pilot: return "Pilot"
        case .atc: return "ATC"
        case .copilot: return "Copilot"
        case .other: return "Other"
        case .unknown: return "Unknown"
        }
    }
}

nonisolated struct DiarizationSegment: Codable, Sendable, Identifiable, Equatable {
    var id: String { "\(speakerID)-\(startTime)" }

    let speakerID: Int
    let startTime: Double
    let endTime: Double
    let confidence: Float

    var duration: Double { max(0, endTime - startTime) }

    init(speakerID: Int, startTime: Double, endTime: Double, confidence: Float) {
        self.speakerID = speakerID
        self.startTime = startTime
        self.endTime = endTime
        self.confidence = confidence
    }
}

nonisolated struct DiarizationResult: Codable, Sendable, Equatable {
    let segments: [DiarizationSegment]
    let processingDuration: TimeInterval
    let providerName: String
    let usedFallback: Bool

    var speakerCount: Int {
        Set(segments.map(\.speakerID)).count
    }

    init(
        segments: [DiarizationSegment],
        processingDuration: TimeInterval,
        providerName: String,
        usedFallback: Bool = false
    ) {
        self.segments = segments
        self.processingDuration = processingDuration
        self.providerName = providerName
        self.usedFallback = usedFallback
    }
}

nonisolated enum DiarizationError: Error, LocalizedError, Equatable, Sendable {
    case notPrepared
    case modelNotFound(String)
    case modelLoadFailed(String)
    case inferenceUnavailable(String)
    case audioFormatError(String)
    case processingFailed(String)

    var errorDescription: String? {
        switch self {
        case .notPrepared:
            return "Diarization provider has not been prepared before diarize()."
        case .modelNotFound(let model):
            return "Diarization model not found: \(model)"
        case .modelLoadFailed(let detail):
            return "Diarization model failed to load: \(detail)"
        case .inferenceUnavailable(let detail):
            return "Diarization inference unavailable: \(detail)"
        case .audioFormatError(let detail):
            return "Audio format error: \(detail)"
        case .processingFailed(let detail):
            return "Diarization processing failed: \(detail)"
        }
    }
}

nonisolated protocol DiarizationProvider: Sendable {
    var name: String { get }
    var isAvailable: Bool { get async }

    func prepare() async throws
    func diarize(
        audioURL: URL,
        maxSpeakers: Int,
        progressHandler: @Sendable (Double) -> Void
    ) async throws -> DiarizationResult
}

/// On-device diarization provider that checks for bundled CoreML diarization weights
/// and degrades cleanly to text-based speaker attribution when model weights are absent.
nonisolated final class BundledDiarizationProvider: DiarizationProvider, @unchecked Sendable {
    let name = "On-Device CoreML Diarizer"

    private let modelDirectoryURL: URL?
    private let requireModelWeights: Bool
    private let stateLock = NSLock()
    private var prepared = false

    private static let candidateModelNames = ["Sortformer", "SpeakerDiarizer"]

    init(modelDirectoryURL: URL? = nil, requireModelWeights: Bool = false) {
        self.modelDirectoryURL = modelDirectoryURL
        self.requireModelWeights = requireModelWeights
    }

    private func resolveModelURL() -> URL? {
        let fm = FileManager.default
        if let dir = modelDirectoryURL {
            for candidate in Self.candidateModelNames {
                let url = dir.appendingPathComponent("\(candidate).mlmodelc")
                if fm.fileExists(atPath: url.path) {
                    return url
                }
            }
        }
        for candidate in Self.candidateModelNames {
            if let url = Bundle.main.url(forResource: candidate, withExtension: "mlmodelc") {
                return url
            }
        }
        return nil
    }

    /// Neural CoreML diarization inference is not enabled in this build; reports false honestly
    /// even when a model artifact exists on disk.
    var isAvailable: Bool {
        get async {
            false
        }
    }

    func prepare() async throws {
        if let candidateURL = resolveModelURL() {
            do {
                let config = MLModelConfiguration()
                config.computeUnits = .cpuAndNeuralEngine
                _ = try MLModel(contentsOf: candidateURL, configuration: config)
            } catch {
                if requireModelWeights {
                    throw DiarizationError.modelLoadFailed(error.localizedDescription)
                }
            }
            if requireModelWeights {
                throw DiarizationError.inferenceUnavailable(
                    "On-device CoreML diarization inference is not implemented in this build."
                )
            }
        } else if requireModelWeights {
            throw DiarizationError.modelNotFound("Sortformer.mlmodelc")
        }

        stateLock.withLock {
            prepared = true
        }
    }

    func diarize(
        audioURL: URL,
        maxSpeakers: Int,
        progressHandler: @Sendable (Double) -> Void
    ) async throws -> DiarizationResult {
        let isPrepared = stateLock.withLock { prepared }
        guard isPrepared else {
            throw DiarizationError.notPrepared
        }
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw DiarizationError.audioFormatError("Audio file not found: \(audioURL.lastPathComponent)")
        }

        let start = Date()
        do {
            let file = try AVAudioFile(forReading: audioURL)
            guard file.length > 0, file.processingFormat.sampleRate > 0 else {
                throw DiarizationError.audioFormatError("Audio file has zero frames: \(audioURL.lastPathComponent)")
            }
        } catch let err as DiarizationError {
            throw err
        } catch {
            throw DiarizationError.audioFormatError(error.localizedDescription)
        }

        progressHandler(1.0)
        let elapsed = Date().timeIntervalSince(start)
        return DiarizationResult(
            segments: [],
            processingDuration: elapsed,
            providerName: "Fallback (Text Attribution)",
            usedFallback: true
        )
    }
}

/// Deterministic test double for pipeline and fallback testing.
nonisolated struct MockDiarizer: DiarizationProvider {
    let name: String
    let available: Bool
    let segmentsToReturn: [DiarizationSegment]
    let prepareError: DiarizationError?
    let diarizeError: DiarizationError?

    init(
        name: String = "Mock Diarizer",
        available: Bool = true,
        segmentsToReturn: [DiarizationSegment] = [],
        prepareError: DiarizationError? = nil,
        diarizeError: DiarizationError? = nil
    ) {
        self.name = name
        self.available = available
        self.segmentsToReturn = segmentsToReturn
        self.prepareError = prepareError
        self.diarizeError = diarizeError
    }

    var isAvailable: Bool {
        get async { available }
    }

    func prepare() async throws {
        if let prepareError {
            throw prepareError
        }
    }

    func diarize(
        audioURL: URL,
        maxSpeakers: Int,
        progressHandler: @Sendable (Double) -> Void
    ) async throws -> DiarizationResult {
        if let diarizeError {
            throw diarizeError
        }
        progressHandler(1.0)
        return DiarizationResult(
            segments: segmentsToReturn,
            processingDuration: 0.01,
            providerName: name,
            usedFallback: false
        )
    }
}
