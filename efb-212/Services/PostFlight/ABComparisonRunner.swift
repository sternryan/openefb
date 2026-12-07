//
//  ABComparisonRunner.swift
//  efb-212
//
//  Runs Pipeline A (On-Device) or Pipeline B (External STT + same Diarization/Scorer)
//  over a verified flight bundle or audio file and persists results strictly into
//  `ab_comparison_runs` without mutating primary `transcript_segments` or `radio_scores`.
//

import Foundation

nonisolated enum ABPipelineKind: String, CaseIterable, Sendable {
    case onDevice = "on_device"
    case externalSTT = "external_stt"

    var displayTitle: String {
        switch self {
        case .onDevice:
            return "Pipeline A · On-Device"
        case .externalSTT:
            return "Pipeline B · External STT"
        }
    }
}

nonisolated enum ABComparisonRunner {

    static func run(
        flightID: UUID,
        startedAt: Date,
        fallbackAudioURL: URL?,
        trustedAudioRoot: URL = FlightBundleImporter.defaultRecordingsDirectory(),
        ownAircraftTail: String? = nil,
        pipelineKind: ABPipelineKind,
        providerLabel: String? = nil,
        modelID: String,
        locale: Locale = Locale(identifier: "en-US"),
        recordingDB: RecordingDatabase,
        bundlesDirectory: URL = FlightBundleReader.defaultBundlesDirectory(),
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        diarizer: (any DiarizationProvider)? = nil,
        noisePreprocessor: NoisePreprocessor? = nil,
        expectedTranscriptRevision: Int64? = nil,
        commitCriticalSection: @escaping @Sendable (UUID, () throws -> Void) throws -> Void,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ABComparisonRunRecord {
        try Task.checkCancellation()
        let resolvedRevision = try expectedTranscriptRevision ?? recordingDB.transcriptRevision(forFlight: flightID)
        let resolvedStart = Date()
        let pipelineResult = try await PostFlightPipeline.runForFlight(
            flightID: flightID,
            startedAt: startedAt,
            fallbackAudioURL: fallbackAudioURL,
            trustedAudioRoot: trustedAudioRoot,
            ownAircraftTail: ownAircraftTail,
            pipelineID: pipelineKind.rawValue,
            locale: locale,
            recordingDB: recordingDB,
            bundlesDirectory: bundlesDirectory,
            chunkTranscriber: chunkTranscriber,
            diarizer: diarizer,
            noisePreprocessor: noisePreprocessor,
            persist: false,
            expectedTranscriptRevision: resolvedRevision,
            commitCriticalSection: commitCriticalSection,
            onProgress: onProgress
        )
        let elapsed = max(0, Date().timeIntervalSince(resolvedStart))

        let encoder = JSONEncoder()
        let segmentsData = try encoder.encode(pipelineResult.segments)
        let scoreData = try encoder.encode(pipelineResult.radioScore)
        let segmentsJSON = String(data: segmentsData, encoding: .utf8) ?? "[]"
        let radioScoreJSON = String(data: scoreData, encoding: .utf8) ?? "{}"

        let resolvedProvider = providerLabel ?? {
            switch pipelineKind {
            case .onDevice:
                return "On-Device Speech + \(pipelineResult.diarization.providerName)"
            case .externalSTT:
                return "External STT + \(pipelineResult.diarization.providerName)"
            }
        }()

        let record = ABComparisonRunRecord(
            flightID: flightID,
            pipelineID: pipelineKind.rawValue,
            providerLabel: resolvedProvider,
            modelID: modelID,
            segmentsJSON: segmentsJSON,
            radioScoreJSON: radioScoreJSON,
            processingSeconds: elapsed,
            usedDiarizationFallback: pipelineResult.usedDiarizationFallback
        )

        try commitCriticalSection(flightID) {
            try Task.checkCancellation()
            try recordingDB.saveABComparisonRun(
                record,
                expectedTranscriptRevision: resolvedRevision
            )
        }
        return record
    }
}
