//
//  PostFlightPipeline.swift
//  efb-212
//
//  Orchestrates 100% offline on-device post-flight processing for a flight bundle
//  or local audio file:
//    1. Batch transcription (TranscriptionService + AviationVocabularyProcessor)
//    2. Noise preprocessing (DeepFilterNet3 CoreML hook or passthrough fallback)
//    3. Speaker diarization (CoreML DiarizationProvider or text fallback)
//    4. Speaker role mapping (SpeakerMapper)
//    5. Radio technique scoring (RadioScoreCalculator)
//    6. Single-transaction persistence to GRDB (transcript_segments + radio_scores)
//

import Foundation

nonisolated enum SealedBundleLookupResult: Sendable {
    case found(LoadedFlightBundle)
    case verificationFailed(bundleURL: URL, reason: String)
    case notFound
}

nonisolated enum PostFlightPipelineError: Error, LocalizedError, Equatable, Sendable {
    case bundleVerificationFailed(String)
    case noAudioSourceAvailable

    var errorDescription: String? {
        switch self {
        case .bundleVerificationFailed(let reason):
            return "Sealed flight bundle failed integrity verification: \(reason)"
        case .noAudioSourceAvailable:
            return "No verified sealed flight bundle or local audio file is available."
        }
    }
}

nonisolated struct PostFlightPipelineResult: Sendable {
    let flightID: UUID
    let segments: [TranscriptSegmentRecord]
    let persistedSegmentCount: Int
    let diarization: DiarizationResult
    let radioScore: RadioScoreSummary
    let radioScoreRecord: RadioScoreRecord
    let usedDiarizationFallback: Bool
    let diarizationFallbackReason: String?
    let usedNoisePassthrough: Bool
}

nonisolated enum PostFlightPipeline {

    /// Locate a sealed Capture Bundle v1 directory matching `flightID` under `bundlesDirectory`,
    /// distinguishing missing bundles from unreadable directories or tampered/unreadable bundles.
    private static func containsBundleArtifacts(in directory: URL) -> Bool {
        let artifactNames: Set<String> = [
            "protocol.json", "track.jsonl", "phases.jsonl", "events.jsonl", "chunks.jsonl", "audio"
        ]
        do {
            let items = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return items.contains { name in
                artifactNames.contains(name) || name.hasSuffix(".wav") || name.hasSuffix(".sha256")
            }
        } catch {
            // Unreadable bundle directory must fail closed rather than look empty
            return true
        }
    }

    private static func isNotFoundError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain &&
            (nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isNotFoundError(underlying)
        }
        return false
    }

    static func locateSealedBundle(
        forFlightID flightID: UUID,
        bundlesDirectory: URL = FlightBundleReader.defaultBundlesDirectory(),
        bundleReader: @Sendable (URL) throws -> LoadedFlightBundle = {
            try FlightBundleReader.read(bundleURL: $0, verifyChecksums: true)
        }
    ) -> SealedBundleLookupResult {
        let fm = FileManager.default
        let rootValues: URLResourceValues
        do {
            rootValues = try bundlesDirectory.resourceValues(forKeys: [.isDirectoryKey])
        } catch {
            if isNotFoundError(error) {
                return .notFound
            }
            return .verificationFailed(
                bundleURL: bundlesDirectory,
                reason: "Failed to inspect bundles directory: \(error.localizedDescription)"
            )
        }
        guard rootValues.isDirectory == true else {
            return .verificationFailed(
                bundleURL: bundlesDirectory,
                reason: "Bundles directory path is not a directory."
            )
        }

        let dirs: [URL]
        do {
            dirs = try fm.contentsOfDirectory(
                at: bundlesDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            return .verificationFailed(
                bundleURL: bundlesDirectory,
                reason: "Failed to read bundles directory: \(error.localizedDescription)"
            )
        }

        let decoder = JSONDecoder()
        let sortedDirs = dirs.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var firstIndeterminateFailure: (url: URL, reason: String)?
        for dir in sortedDirs {
            let dirValues: URLResourceValues
            do {
                dirValues = try dir.resourceValues(forKeys: [.isDirectoryKey])
            } catch {
                if firstIndeterminateFailure == nil {
                    firstIndeterminateFailure = (
                        url: dir,
                        reason: "Failed to inspect bundle candidate \(dir.lastPathComponent): \(error.localizedDescription)"
                    )
                }
                continue
            }
            guard dirValues.isDirectory == true else { continue }

            let manifestURL = dir.appendingPathComponent("manifest.json")
            let manifestData: Data
            do {
                manifestData = try FlightBundleReader.readBoundedRegularFile(at: manifestURL)
            } catch {
                if isNotFoundError(error) {
                    if containsBundleArtifacts(in: dir), firstIndeterminateFailure == nil {
                        firstIndeterminateFailure = (
                            url: dir,
                            reason: "Bundle directory \(dir.lastPathComponent) is missing manifest.json."
                        )
                    }
                } else if firstIndeterminateFailure == nil {
                    firstIndeterminateFailure = (
                        url: dir,
                        reason: "Failed to read manifest in \(dir.lastPathComponent): \(error.localizedDescription)"
                    )
                }
                continue
            }

            let manifest: BundleManifestV1
            do {
                manifest = try decoder.decode(BundleManifestV1.self, from: manifestData)
            } catch {
                if firstIndeterminateFailure == nil {
                    firstIndeterminateFailure = (
                        url: dir,
                        reason: "Damaged manifest in \(dir.lastPathComponent): \(error.localizedDescription)"
                    )
                }
                continue
            }

            guard manifest.flightID == flightID else {
                continue
            }
            guard manifest.sealed else {
                return .verificationFailed(
                    bundleURL: dir,
                    reason: "Bundle \(dir.lastPathComponent) for flight is incomplete (unsealed)."
                )
            }

            do {
                let verified = try bundleReader(dir)
                guard verified.manifest.flightID == flightID else {
                    return .verificationFailed(
                        bundleURL: dir,
                        reason: "Verified bundle flightID (\(verified.manifest.flightID)) does not match requested flightID (\(flightID))."
                    )
                }
                guard verified.manifest.sealed else {
                    return .verificationFailed(
                        bundleURL: dir,
                        reason: "Verified bundle \(dir.lastPathComponent) is not sealed."
                    )
                }
                return .found(verified)
            } catch {
                return .verificationFailed(bundleURL: dir, reason: error.localizedDescription)
            }
        }
        if let indeterminate = firstIndeterminateFailure {
            return .verificationFailed(bundleURL: indeterminate.url, reason: indeterminate.reason)
        }
        return .notFound
    }

    /// Resolve the flight's sealed bundle (blocking on verification failure) or run on the trusted local audio file.
    @discardableResult
    static func runForFlight(
        flightID: UUID,
        startedAt: Date,
        fallbackAudioURL: URL?,
        trustedAudioRoot: URL = FlightBundleImporter.defaultRecordingsDirectory(),
        ownAircraftTail: String? = nil,
        pipelineID: String = "on_device",
        locale: Locale = Locale(identifier: "en-US"),
        recordingDB: RecordingDatabase,
        bundlesDirectory: URL = FlightBundleReader.defaultBundlesDirectory(),
        bundleReader: @Sendable (URL) throws -> LoadedFlightBundle = {
            try FlightBundleReader.read(bundleURL: $0, verifyChecksums: true)
        },
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        diarizer: (any DiarizationProvider)? = nil,
        noisePreprocessor: NoisePreprocessor? = nil,
        persist: Bool = true,
        expectedTranscriptRevision: Int64? = nil,
        commitCriticalSection: @escaping @Sendable (UUID, () throws -> Void) throws -> Void,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> PostFlightPipelineResult {
        try Task.checkCancellation()
        let resolvedRevision = try expectedTranscriptRevision ?? recordingDB.transcriptRevision(forFlight: flightID)
        try commitCriticalSection(flightID) {}
        switch locateSealedBundle(
            forFlightID: flightID,
            bundlesDirectory: bundlesDirectory,
            bundleReader: bundleReader
        ) {
        case .found(let bundle):
            return try await run(
                bundle: bundle,
                recordingDB: recordingDB,
                ownAircraftTail: ownAircraftTail,
                pipelineID: pipelineID,
                locale: locale,
                chunkTranscriber: chunkTranscriber,
                diarizer: diarizer,
                noisePreprocessor: noisePreprocessor,
                persist: persist,
                expectedTranscriptRevision: resolvedRevision,
                commitCriticalSection: commitCriticalSection,
                onProgress: onProgress
            )
        case .verificationFailed(_, let reason):
            throw PostFlightPipelineError.bundleVerificationFailed(reason)
        case .notFound:
            guard let audioURL = fallbackAudioURL,
                  FileManager.default.fileExists(atPath: audioURL.path) else {
                throw PostFlightPipelineError.noAudioSourceAvailable
            }
            return try await runOnAudioFile(
                flightID: flightID,
                audioURL: audioURL,
                trustedAudioRoot: trustedAudioRoot,
                startedAt: startedAt,
                ownAircraftTail: ownAircraftTail,
                pipelineID: pipelineID,
                locale: locale,
                recordingDB: recordingDB,
                chunkTranscriber: chunkTranscriber,
                diarizer: diarizer,
                noisePreprocessor: noisePreprocessor,
                persist: persist,
                expectedTranscriptRevision: resolvedRevision,
                commitCriticalSection: commitCriticalSection,
                onProgress: onProgress
            )
        }
    }

    /// Run complete offline post-flight analysis over a verified Capture Bundle v1.
    /// Copies and verifies every chunk once into an isolated staging directory so both
    /// transcription and diarization operate on the exact same verified bytes.
    @discardableResult
    static func run(
        bundle: LoadedFlightBundle,
        recordingDB: RecordingDatabase,
        ownAircraftTail: String? = nil,
        pipelineID: String = "on_device",
        locale: Locale = Locale(identifier: "en-US"),
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        diarizer: (any DiarizationProvider)? = nil,
        noisePreprocessor: NoisePreprocessor? = nil,
        persist: Bool = true,
        expectedTranscriptRevision: Int64? = nil,
        commitCriticalSection: @escaping @Sendable (UUID, () throws -> Void) throws -> Void,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> PostFlightPipelineResult {
        try Task.checkCancellation()
        let flightID = bundle.manifest.flightID
        let resolvedRevision = try expectedTranscriptRevision ?? recordingDB.transcriptRevision(forFlight: flightID)
        try commitCriticalSection(flightID) {}

        let staged: StagedVerifiedBundle
        do {
            staged = try FlightBundleReader.stageVerifiedBundle(bundle)
        } catch {
            throw PostFlightPipelineError.bundleVerificationFailed(error.localizedDescription)
        }
        defer { staged.cleanup() }

        let stagedBundle = staged.bundle
        let stagedChunks = stagedBundle.chunks

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("openefb-postflight-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let dbMarkers = (try? recordingDB.phaseMarkers(forFlight: flightID)) ?? []
        let phaseMarkers = dbMarkers.isEmpty ? stagedBundle.phaseMarkers : dbMarkers

        let transcriptionService = TranscriptionService(recordingDB: recordingDB)
        let rawSegments = try await transcriptionService.transcribeVerifiedBundle(
            staged,
            phaseMarkers: phaseMarkers,
            locale: locale,
            chunkTranscriber: chunkTranscriber,
            persist: false,
            onProgress: { frac in onProgress?(0.55 * frac) }
        )

        let workingAudioURL: URL
        if stagedChunks.count == 1, let onlyChunk = stagedChunks.first {
            workingAudioURL = onlyChunk.fileURL
        } else {
            let stitchedTemp = tempDir.appendingPathComponent("stitched.wav")
            _ = try FlightBundleReader.stitchWAVFiles(
                stagedChunks.map(\.fileURL),
                audioProtocol: stagedBundle.audioProtocol,
                destinationURL: stitchedTemp
            )
            workingAudioURL = stitchedTemp
        }

        return try await finishAnalysis(
            flightID: flightID,
            audioURL: workingAudioURL,
            rawSegments: rawSegments,
            expectedTranscriptRevision: resolvedRevision,
            ownAircraftTail: ownAircraftTail ?? bundle.manifest.aircraftTail,
            pipelineID: pipelineID,
            recordingDB: recordingDB,
            tempDir: tempDir,
            diarizer: diarizer,
            noisePreprocessor: noisePreprocessor,
            persist: persist,
            commitCriticalSection: commitCriticalSection,
            onProgress: onProgress
        )
    }

    /// Run complete offline post-flight analysis over a standalone local audio file.
    @discardableResult
    static func runOnAudioFile(
        flightID: UUID,
        audioURL: URL,
        trustedAudioRoot: URL = FlightBundleImporter.defaultRecordingsDirectory(),
        startedAt: Date,
        ownAircraftTail: String? = nil,
        pipelineID: String = "on_device",
        locale: Locale = Locale(identifier: "en-US"),
        recordingDB: RecordingDatabase,
        chunkTranscriber: (any ChunkAudioTranscriber)? = nil,
        diarizer: (any DiarizationProvider)? = nil,
        noisePreprocessor: NoisePreprocessor? = nil,
        persist: Bool = true,
        expectedTranscriptRevision: Int64? = nil,
        commitCriticalSection: @escaping @Sendable (UUID, () throws -> Void) throws -> Void,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> PostFlightPipelineResult {
        try Task.checkCancellation()
        let resolvedRevision = try expectedTranscriptRevision ?? recordingDB.transcriptRevision(forFlight: flightID)
        try commitCriticalSection(flightID) {}

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("openefb-postflight-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let stagedAudio = try FlightBundleReader.stageRegularFile(
            from: audioURL,
            trustedRoot: trustedAudioRoot
        )
        defer { stagedAudio.cleanup() }

        let phaseMarkers = (try? recordingDB.phaseMarkers(forFlight: flightID)) ?? []
        let transcriptionService = TranscriptionService(recordingDB: recordingDB)
        let rawSegments = try await transcriptionService.transcribeStagedAudioFile(
            flightID: flightID,
            stagedAudio: stagedAudio,
            startedAt: startedAt,
            phaseMarkers: phaseMarkers,
            locale: locale,
            chunkTranscriber: chunkTranscriber,
            persist: false
        )
        onProgress?(0.55)

        return try await finishAnalysis(
            flightID: flightID,
            audioURL: stagedAudio.fileURL,
            rawSegments: rawSegments,
            expectedTranscriptRevision: resolvedRevision,
            ownAircraftTail: ownAircraftTail,
            pipelineID: pipelineID,
            recordingDB: recordingDB,
            tempDir: tempDir,
            diarizer: diarizer,
            noisePreprocessor: noisePreprocessor,
            persist: persist,
            commitCriticalSection: commitCriticalSection,
            onProgress: onProgress
        )
    }

    private static func finishAnalysis(
        flightID: UUID,
        audioURL: URL,
        rawSegments: [TranscriptSegmentRecord],
        expectedTranscriptRevision: Int64,
        ownAircraftTail: String?,
        pipelineID: String,
        recordingDB: RecordingDatabase,
        tempDir: URL,
        diarizer: (any DiarizationProvider)?,
        noisePreprocessor: NoisePreprocessor?,
        persist: Bool,
        commitCriticalSection: @escaping @Sendable (UUID, () throws -> Void) throws -> Void,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> PostFlightPipelineResult {
        try Task.checkCancellation()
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
            try Task.checkCancellation()
            diarizationResult = try await provider.diarize(
                audioURL: denoisedURL,
                maxSpeakers: 4,
                progressHandler: { frac in onProgress?(0.70 + 0.20 * frac) }
            )
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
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

        try Task.checkCancellation()
        var persistedSegmentCount = labeledSegments.count
        if persist {
            let commit: () throws -> Void = {
                try Task.checkCancellation()
                persistedSegmentCount = try recordingDB.savePostFlightAnalysis(
                    flightID: flightID,
                    segments: labeledSegments,
                    radioScore: scoreRecord,
                    expectedTranscriptRevision: expectedTranscriptRevision
                )
            }
            try commitCriticalSection(flightID, commit)
        } else {
            try commitCriticalSection(flightID) {}
        }
        onProgress?(1.0)

        return PostFlightPipelineResult(
            flightID: flightID,
            segments: labeledSegments,
            persistedSegmentCount: persistedSegmentCount,
            diarization: diarizationResult,
            radioScore: summary,
            radioScoreRecord: scoreRecord,
            usedDiarizationFallback: diarizationResult.usedFallback,
            diarizationFallbackReason: fallbackReason,
            usedNoisePassthrough: usedNoisePassthrough
        )
    }
}
