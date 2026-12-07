//
//  PostFlightPipeline.swift
//  efb-212
//
//  Orchestrates 100% offline on-device post-flight processing for a flight bundle
//  or local audio file:
//    1. Batch transcription (TranscriptionService + AviationVocabularyProcessor)
//    2. Noise preprocessing (DeepFilterNet3 CoreML hook or passthrough fallback)
//    3. Speaker diarization (CoreML DiarizationProvider or text fallback)
//    4. Speaker role mapping (SpeakerMapper) -> persisted to GRDB transcript_segments
//    5. Radio technique scoring (RadioScoreCalculator) -> persisted to GRDB radio_scores
//

import Foundation

nonisolated struct PostFlightPipelineResult: Sendable {
    let flightID: UUID
    let segments: [TranscriptSegmentRecord]
    let diarization: DiarizationResult
    let radioScore: RadioScoreSummary
    let radioScoreRecord: RadioScoreRecord
    let usedDiarizationFallback: Bool
    let diarizationFallbackReason: String?
    let usedNoisePassthrough: Bool
}

nonisolated enum PostFlightPipeline {

    /// Locate a sealed Capture Bundle v1 directory matching `flightID` under `bundlesDirectory`.
    static func locateSealedBundle(
        forFlightID flightID: UUID,
        bundlesDirectory: URL = FlightBundleReader.defaultBundlesDirectory()
    ) -> LoadedFlightBundle? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: bundlesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for dir in dirs {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            guard let candidate = try? FlightBundleReader.read(bundleURL: dir, verifyChecksums: false),
                  candidate.manifest.sealed,
                  candidate.manifest.flightID == flightID else {
                continue
            }
            if let verified = try? FlightBundleReader.read(bundleURL: dir, verifyChecksums: true),
               verified.manifest.sealed,
               verified.manifest.flightID == flightID {
                return verified
            }
        }
        return nil
    }

    /// Run complete offline post-flight analysis over a Capture Bundle v1.
    @discardableResult
    static func run(
        bundle: LoadedFlightBundle,
        recordingDB: RecordingDatabase,
        audioURLForDiarization: URL? = nil,
        ownAircraftTail: String? = nil,
        pipelineID: String = "on_device",
        locale: Locale = Locale(identifier: "en-US"),
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        diarizer: (any DiarizationProvider)? = nil,
        noisePreprocessor: NoisePreprocessor? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> PostFlightPipelineResult {
        let flightID = bundle.manifest.flightID
        let dbMarkers = (try? recordingDB.phaseMarkers(forFlight: flightID)) ?? []
        let phaseMarkers = dbMarkers.isEmpty ? bundle.phaseMarkers : dbMarkers

        let transcriptionService = TranscriptionService(recordingDB: recordingDB)
        let rawSegments = try await transcriptionService.transcribeBundle(
            bundle,
            phaseMarkers: phaseMarkers,
            locale: locale,
            chunkTranscriber: chunkTranscriber,
            onProgress: { frac in onProgress?(0.55 * frac) }
        )

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("openefb-postflight-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let workingAudioURL: URL
        if let suppliedAudio = audioURLForDiarization, fm.fileExists(atPath: suppliedAudio.path) {
            workingAudioURL = suppliedAudio
        } else if bundle.chunks.count == 1, let onlyChunk = bundle.chunks.first {
            workingAudioURL = onlyChunk.fileURL
        } else {
            let stitchedTemp = tempDir.appendingPathComponent("stitched.wav")
            _ = try FlightBundleReader.stitchChunksToWAV(bundleURL: bundle.directoryURL, destinationURL: stitchedTemp)
            workingAudioURL = stitchedTemp
        }

        return try await finishAnalysis(
            flightID: flightID,
            audioURL: workingAudioURL,
            rawSegments: rawSegments,
            ownAircraftTail: ownAircraftTail ?? bundle.manifest.aircraftTail,
            pipelineID: pipelineID,
            recordingDB: recordingDB,
            tempDir: tempDir,
            diarizer: diarizer,
            noisePreprocessor: noisePreprocessor,
            onProgress: onProgress
        )
    }

    /// Run complete offline post-flight analysis over a standalone local audio file.
    @discardableResult
    static func runOnAudioFile(
        flightID: UUID,
        audioURL: URL,
        startedAt: Date,
        ownAircraftTail: String? = nil,
        pipelineID: String = "on_device",
        locale: Locale = Locale(identifier: "en-US"),
        recordingDB: RecordingDatabase,
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        diarizer: (any DiarizationProvider)? = nil,
        noisePreprocessor: NoisePreprocessor? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> PostFlightPipelineResult {
        let phaseMarkers = (try? recordingDB.phaseMarkers(forFlight: flightID)) ?? []
        let transcriptionService = TranscriptionService(recordingDB: recordingDB)
        let rawSegments = try await transcriptionService.transcribeAudioFile(
            flightID: flightID,
            audioURL: audioURL,
            startedAt: startedAt,
            phaseMarkers: phaseMarkers,
            locale: locale,
            chunkTranscriber: chunkTranscriber
        )
        onProgress?(0.55)

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("openefb-postflight-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        return try await finishAnalysis(
            flightID: flightID,
            audioURL: audioURL,
            rawSegments: rawSegments,
            ownAircraftTail: ownAircraftTail,
            pipelineID: pipelineID,
            recordingDB: recordingDB,
            tempDir: tempDir,
            diarizer: diarizer,
            noisePreprocessor: noisePreprocessor,
            onProgress: onProgress
        )
    }

    private static func finishAnalysis(
        flightID: UUID,
        audioURL: URL,
        rawSegments: [TranscriptSegmentRecord],
        ownAircraftTail: String?,
        pipelineID: String,
        recordingDB: RecordingDatabase,
        tempDir: URL,
        diarizer: (any DiarizationProvider)?,
        noisePreprocessor: NoisePreprocessor?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> PostFlightPipelineResult {
        let preprocessor = noisePreprocessor ?? NoisePreprocessor()
        await preprocessor.prepare()
        let usedNoisePassthrough = await preprocessor.isPassthroughMode
        let denoisedURL = tempDir.appendingPathComponent("denoised.wav")
        try await preprocessor.denoise(inputURL: audioURL, outputURL: denoisedURL) { frac in
            onProgress?(0.55 + 0.15 * frac)
        }

        let provider = diarizer ?? BundledDiarizationProvider()
        var diarizationResult: DiarizationResult
        var fallbackReason: String?
        do {
            try Task.checkCancellation()
            try await provider.prepare()
            diarizationResult = try await provider.diarize(
                audioURL: denoisedURL,
                maxSpeakers: 4,
                progressHandler: { frac in onProgress?(0.70 + 0.20 * frac) }
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            fallbackReason = error.localizedDescription
            diarizationResult = DiarizationResult(
                segments: [],
                processingDuration: 0,
                providerName: "\(provider.name) (Fallback)",
                usedFallback: true
            )
        }

        let mapper = SpeakerMapper()
        let labeledSegments = mapper.applySpeakerMapping(segments: rawSegments, diarization: diarizationResult)
        try recordingDB.replaceTranscriptSegments(forFlight: flightID, segments: labeledSegments)

        let summary = RadioScoreCalculator().score(segments: labeledSegments, ownAircraftTail: ownAircraftTail)
        let scoreRecord = RadioScoreRecord(
            flightID: flightID,
            pipelineID: pipelineID,
            overallScore: summary.overallScore,
            brevityScore: summary.brevityScore,
            phraseologyScore: summary.phraseologyScore,
            readbackScore: summary.readbackAccuracyScore,
            responseLatencyScore: summary.responseLatencyScore,
            segmentCount: summary.totalSegmentCount,
            pilotSegmentCount: summary.pilotSegmentCount,
            atcSegmentCount: summary.atcSegmentCount,
            diarizationProvider: diarizationResult.providerName
        )
        try recordingDB.saveRadioScore(scoreRecord)
        onProgress?(1.0)

        return PostFlightPipelineResult(
            flightID: flightID,
            segments: labeledSegments,
            diarization: diarizationResult,
            radioScore: summary,
            radioScoreRecord: scoreRecord,
            usedDiarizationFallback: diarizationResult.usedFallback,
            diarizationFallbackReason: fallbackReason,
            usedNoisePassthrough: usedNoisePassthrough
        )
    }
}
