//
//  PostFlightPipelineTests.swift
//  efb-212Tests
//
//  Unit and integration tests for Slice 4 post-flight batch bundle transcription,
//  noise preprocessing, speaker diarization/fallback, SpeakerMapper collision resolution,
//  RadioScoreCalculator nil/dimension semantics, ReplayEngine audio-only fallback, and
//  FlightSummaryBuilder debrief prompt wiring.
//

import AVFoundation
import Foundation
import GRDB
import Speech
import SwiftData
import Testing
@testable import efb_212

struct PostFlightPipelineTests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("openefb-postflight-test-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTestDatabase(in dir: URL) throws -> RecordingDatabase {
        let pool = try DatabasePool(path: dir.appendingPathComponent("recording.sqlite").path)
        return try RecordingDatabase(dbPool: pool)
    }

    private func makePCMBuffer(sampleCount: Int = 16_000, amplitude: Int16 = 450) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount))!
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        if let ptr = buffer.int16ChannelData?.pointee {
            for i in 0..<sampleCount {
                ptr[i] = (i % 40 < 20) ? amplitude : -amplitude
            }
        }
        return buffer
    }

    @Test func speakerMapperClassifiesATCAndPilotAndResolvesCollisionsDeterministically() throws {
        let flightID = UUID()
        let mapper = SpeakerMapper()

        let diarSegments = [
            DiarizationSegment(speakerID: 0, startTime: 0, endTime: 4, confidence: 0.92),
            DiarizationSegment(speakerID: 1, startTime: 5, endTime: 9, confidence: 0.90),
            DiarizationSegment(speakerID: 2, startTime: 10, endTime: 13, confidence: 0.88),
        ]

        // Speakers 0 and 1 both look like pilot; speaker 1 has longer text so speaker 1 wins .pilot and speaker 0 becomes .unknown.
        let transcripts = [
            TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.9, audioStartTime: 0.5, audioEndTime: 1.5, flightPhase: "takeoff"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger wilco requesting climb to three thousand five hundred", confidence: 0.9, audioStartTime: 5.2, audioEndTime: 8.5, flightPhase: "departure"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared for takeoff runway two seven climb and maintain three thousand", confidence: 0.9, audioStartTime: 10.2, audioEndTime: 12.8, flightPhase: "takeoff"),
        ]

        let resolved = mapper.mapSpeakers(diarizationSegments: diarSegments, transcriptSegments: transcripts)
        #expect(resolved[1] == .pilot)
        #expect(resolved[0] == .unknown)
        #expect(resolved[2] == .atc)

        // Exact text-length tie between two pilot-like speakers deterministically picks lowest speakerID across repeated runs
        let tieDiar = [
            DiarizationSegment(speakerID: 3, startTime: 0, endTime: 2, confidence: 0.9),
            DiarizationSegment(speakerID: 1, startTime: 3, endTime: 5, confidence: 0.9),
        ]
        let tieSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Roger wilco", confidence: 0.9, audioStartTime: 0.2, audioEndTime: 1.8, flightPhase: "cruise"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger wilco", confidence: 0.9, audioStartTime: 3.2, audioEndTime: 4.8, flightPhase: "cruise"),
        ]
        for _ in 0..<5 {
            let tieMap = mapper.mapSpeakers(diarizationSegments: tieDiar, transcriptSegments: tieSegs)
            #expect(tieMap[1] == .pilot)
            #expect(tieMap[3] == .unknown)
        }

        // applySpeakerMapping MUST preserve resolved .unknown on colliding speaker 0 (not reclassify "Roger" as .pilot)
        let annotated = mapper.applySpeakerMapping(
            segments: transcripts,
            diarization: DiarizationResult(
                segments: diarSegments,
                processingDuration: 0.1,
                providerName: "Test Diarizer",
                usedFallback: false
            )
        )
        try #require(annotated.count == 3)
        #expect(annotated[0].speaker == SpeakerRole.unknown.rawValue)
        #expect(annotated[1].speaker == SpeakerRole.pilot.rawValue)
        #expect(annotated[2].speaker == SpeakerRole.atc.rawValue)
        #expect(RadioScoreCalculator().score(segments: annotated).pilotSegmentCount == 1)
    }

    @Test func radioScoreCalculatorDimensionsAndNilSemantics() {
        let flightID = UUID()
        let calc = RadioScoreCalculator()

        // Empty / insufficient data -> nil dimensions (never 0)
        let emptyScore = calc.score(segments: [])
        #expect(emptyScore.overallScore == nil)
        #expect(emptyScore.brevityScore == nil)
        #expect(emptyScore.phraseologyScore == nil)
        #expect(emptyScore.readbackAccuracyScore == nil)
        #expect(emptyScore.responseLatencyScore == nil)

        // Punctuated filler + verbose call penalizes brevity; own tail boosts phraseology
        let fillerPilot = TranscriptSegmentRecord(
            flightID: flightID,
            text: "Uh, hey tower okay we are gonna request N81234",
            confidence: 0.9,
            audioStartTime: 0,
            audioEndTime: 2,
            flightPhase: "taxi",
            speaker: SpeakerRole.pilot.rawValue
        )
        let brevityWithFiller = calc.calculateBrevity(segments: [fillerPilot])
        #expect(brevityWithFiller != nil && brevityWithFiller! < 100)

        let cleanPilot = TranscriptSegmentRecord(
            flightID: flightID,
            text: "Roger heading 270 N81234",
            confidence: 0.95,
            audioStartTime: 0,
            audioEndTime: 2,
            flightPhase: "departure",
            speaker: SpeakerRole.pilot.rawValue
        )
        #expect(calc.calculateBrevity(segments: [cleanPilot]) == 100.0)
        let pWithTail = calc.calculatePhraseology(segments: [cleanPilot], ownAircraftTail: "N81234")
        let pWithoutTail = calc.calculatePhraseology(segments: [cleanPilot], ownAircraftTail: "N999ZZ")
        #expect(pWithTail != nil && pWithoutTail != nil && pWithTail! > pWithoutTail!)

        // Readback accuracy: complete clearance echo = 100, missing token drops score
        let atcClearance = TranscriptSegmentRecord(
            flightID: flightID,
            text: "Turn left heading 270 maintain 3,500 squawk 4512",
            confidence: 0.95,
            audioStartTime: 10,
            audioEndTime: 14,
            flightPhase: "departure",
            speaker: SpeakerRole.atc.rawValue
        )
        let fullReadback = TranscriptSegmentRecord(
            flightID: flightID,
            text: "Left heading 270 maintain 3500 squawk 4512 N81234",
            confidence: 0.95,
            audioStartTime: 15,
            audioEndTime: 18,
            flightPhase: "departure",
            speaker: SpeakerRole.pilot.rawValue
        )
        #expect(calc.calculateReadbackAccuracy(segments: [atcClearance, fullReadback]) == 100.0)

        let partialReadback = TranscriptSegmentRecord(
            flightID: flightID,
            text: "Heading 270 roger N81234",
            confidence: 0.95,
            audioStartTime: 15,
            audioEndTime: 18,
            flightPhase: "departure",
            speaker: SpeakerRole.pilot.rawValue
        )
        let partialAcc = calc.calculateReadbackAccuracy(segments: [atcClearance, partialReadback])
        #expect(partialAcc != nil && partialAcc! < 50.0)

        // Wrong readbacks must NEVER get substring credit
        let wrongRunway = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 2", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 20", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ])
        #expect(wrongRunway == 0.0)

        let callsignFalseHeading = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "departure", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger N270AB", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "departure", speaker: "pilot"),
        ])
        #expect(callsignFalseHeading == 0.0)

        let callsignFalseSquawk = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Squawk 4512", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "departure", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger N4512A", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "departure", speaker: "pilot"),
        ])
        #expect(callsignFalseSquawk == 0.0)

        let wrongFreq = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Over to 124.75", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ])
        #expect(wrongFreq == 0.0)

        // Response latency requires >= 3 qualifying adjacent ATC->Pilot pairs within 0...10s
        let twoPairs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower", confidence: 0.9, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.9, audioStartTime: 3, audioEndTime: 4, flightPhase: "approach", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27", confidence: 0.9, audioStartTime: 10, audioEndTime: 12, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27", confidence: 0.9, audioStartTime: 13, audioEndTime: 15, flightPhase: "landing", speaker: "pilot"),
        ]
        #expect(calc.calculateResponseLatency(segments: twoPairs) == nil)

        var threeFastPairs = twoPairs
        threeFastPairs.append(contentsOf: [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn left taxiway alpha", confidence: 0.9, audioStartTime: 20, audioEndTime: 22, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Wilco left alpha", confidence: 0.9, audioStartTime: 23, audioEndTime: 24, flightPhase: "taxi", speaker: "pilot"),
        ])
        #expect(calc.calculateResponseLatency(segments: threeFastPairs) == 100.0)

        // Out-of-window gaps (> 10s) must be excluded from latency measurement
        let staleGapPairs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower", confidence: 0.9, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.9, audioStartTime: 20, audioEndTime: 21, flightPhase: "approach", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27", confidence: 0.9, audioStartTime: 30, audioEndTime: 32, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.9, audioStartTime: 50, audioEndTime: 51, flightPhase: "landing", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Exit taxiway alpha", confidence: 0.9, audioStartTime: 60, audioEndTime: 62, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Wilco", confidence: 0.9, audioStartTime: 75, audioEndTime: 76, flightPhase: "taxi", speaker: "pilot"),
        ]
        #expect(calc.calculateResponseLatency(segments: staleGapPairs) == nil)

        let summary = calc.score(segments: threeFastPairs, ownAircraftTail: "N81234")
        #expect(summary.overallScore != nil && summary.overallScore! > 80.0)
        #expect(summary.pilotSegmentCount == 3)
        #expect(summary.atcSegmentCount == 3)
    }

    @Test func noisePreprocessorAndDiarizerGracefulFallback() async throws {
        let dir = try makeTempDir("fallback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let noise = NoisePreprocessor()
        await noise.prepare()
        #expect(await noise.isPassthroughMode == true)

        let missingIn = dir.appendingPathComponent("missing.wav")
        let outWAV = dir.appendingPathComponent("denoised.wav")
        await #expect(throws: NoisePreprocessorError.inputFileNotFound(missingIn)) {
            try await noise.denoise(inputURL: missingIn, outputURL: outWAV) { _ in }
        }

        // Write a real 1s WAV for safety, passthrough, and fallback tests
        let wavURL = dir.appendingPathComponent("sample.wav")
        let chunker = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 10)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 300))
        _ = try await chunker.finish()
        let firstWAV = dir.appendingPathComponent("chunk-00000000.wav")
        try FileManager.default.copyItem(at: firstWAV, to: wavURL)
        let originalBytes = try Data(contentsOf: wavURL)

        // Same-path alias and symlink alias must fail before deleting or mutating original recording
        do {
            try await noise.denoise(inputURL: wavURL, outputURL: wavURL) { _ in }
            Issue.record("Expected NoisePreprocessorError.aliasedInputOutput for direct same-path call")
        } catch let error as NoisePreprocessorError {
            guard case .aliasedInputOutput = error else {
                Issue.record("Unexpected NoisePreprocessorError: \(error)")
                return
            }
        }
        #expect(try Data(contentsOf: wavURL) == originalBytes)

        let symlinkURL = dir.appendingPathComponent("sample-link.wav")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: wavURL)
        do {
            try await noise.denoise(inputURL: wavURL, outputURL: symlinkURL) { _ in }
            Issue.record("Expected NoisePreprocessorError.aliasedInputOutput for symlink alias")
        } catch let error as NoisePreprocessorError {
            guard case .aliasedInputOutput = error else {
                Issue.record("Unexpected NoisePreprocessorError: \(error)")
                return
            }
        }
        #expect(try Data(contentsOf: wavURL) == originalBytes)

        // Happy-path passthrough copy succeeds
        try await noise.denoise(inputURL: wavURL, outputURL: outWAV) { _ in }
        #expect(try Data(contentsOf: outWAV) == originalBytes)

        // Failed staging write preserves existing outWAV bytes and cleans temp artifacts
        let existingSentinel = Data([0xAA, 0xBB, 0xCC, 0xDD])
        try existingSentinel.write(to: outWAV)
        struct SimulatedStageFailure: Error {}
        let failingNoise = NoisePreprocessor(stageAudio: { _, tempURL in
            try Data([0x11, 0x22]).write(to: tempURL)
            throw SimulatedStageFailure()
        })
        await failingNoise.prepare()
        do {
            try await failingNoise.denoise(inputURL: wavURL, outputURL: outWAV) { _ in }
            Issue.record("Expected outputWriteFailed when staging copy fails")
        } catch let error as NoisePreprocessorError {
            guard case .outputWriteFailed = error else {
                Issue.record("Unexpected NoisePreprocessorError: \(error)")
                return
            }
        }
        #expect(try Data(contentsOf: outWAV) == existingSentinel)
        let leftoverTemps = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".tmp-") }
        #expect(leftoverTemps.isEmpty)

        // Model-present case validates model while honestly keeping isPassthroughMode == true until inference exists
        let fakeModelURL = dir.appendingPathComponent("DeepFilterNet3.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeModelURL, withIntermediateDirectories: true)
        let validatedModelNoise = NoisePreprocessor(
            modelURL: fakeModelURL,
            modelLoader: { _ in }
        )
        await validatedModelNoise.prepare()
        #expect(await validatedModelNoise.hasValidatedModel == true)
        #expect(await validatedModelNoise.isPassthroughMode == true)

        // Default MLModel loader rejects corrupt empty .mlmodelc cleanly
        let corruptNoise = NoisePreprocessor(modelURL: fakeModelURL)
        await corruptNoise.prepare()
        #expect(await corruptNoise.hasValidatedModel == false)
        #expect(await corruptNoise.isPassthroughMode == true)

        // Strict diarizer: missing weights -> modelNotFound; corrupt empty .mlmodelc -> modelLoadFailed; isAvailable -> false
        let strictDiarizer = BundledDiarizationProvider(modelDirectoryURL: dir, requireModelWeights: true)
        #expect(await strictDiarizer.isAvailable == false)
        await #expect(throws: DiarizationError.modelNotFound("Sortformer.mlmodelc")) {
            try await strictDiarizer.prepare()
        }

        let corruptSortformer = dir.appendingPathComponent("Sortformer.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptSortformer, withIntermediateDirectories: true)
        #expect(await strictDiarizer.isAvailable == false)
        do {
            try await strictDiarizer.prepare()
            Issue.record("Expected DiarizationError.modelLoadFailed for empty/corrupt Sortformer.mlmodelc")
        } catch let error as DiarizationError {
            guard case .modelLoadFailed = error else {
                Issue.record("Unexpected DiarizationError: \(error)")
                return
            }
        }

        // Non-strict fallback still works cleanly
        let fallbackDiarizer = BundledDiarizationProvider(modelDirectoryURL: dir, requireModelWeights: false)
        #expect(await fallbackDiarizer.isAvailable == false)
        try await fallbackDiarizer.prepare()
        let diarResult = try await fallbackDiarizer.diarize(audioURL: wavURL, maxSpeakers: 4) { _ in }
        #expect(diarResult.usedFallback == true)
        #expect(diarResult.segments.isEmpty)
        #expect(diarResult.providerName == "Fallback (Text Attribution)")
    }

    @Test @MainActor func endToEndPostFlightPipelineBundleToDebriefSummaryAndReplay() async throws {
        let dir = try makeTempDir("e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let bundleRoot = dir.appendingPathComponent("Bundles", isDirectory: true)
        let recordingsDir = dir.appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_762_000_000)
        let writer = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: flightID,
            sessionID: "20261207T010000Z_P4",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N81234"
        )

        // Two 1-second chunks -> chunk 1 cumulative offset must be +1.0s
        let chunker = try ChunkedWAVRecorder(directoryURL: writer.bundleURL, chunkDurationSeconds: 1)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 350))
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 500))
        _ = try await chunker.finish(at: t0.addingTimeInterval(2))

        try await writer.appendTrackPoint(
            TrackPointRecord(flightID: flightID, timestamp: t0, latitude: 37.62, longitude: -122.38, altitudeFeet: 100, groundSpeedKnots: 15, verticalSpeedFPM: 0, courseDegrees: 280)
        )
        try await writer.appendTrackPoint(
            TrackPointRecord(flightID: flightID, timestamp: t0.addingTimeInterval(2), latitude: 37.63, longitude: -122.39, altitudeFeet: 500, groundSpeedKnots: 75, verticalSpeedFPM: 600, courseDegrees: 280)
        )
        try await writer.appendPhaseMarker(
            PhaseMarkerRecord(flightID: flightID, phase: FlightPhaseType.takeoff.rawValue, startTimestamp: t0, endTimestamp: t0.addingTimeInterval(1.1), latitude: 37.62, longitude: -122.38)
        )
        try await writer.appendPhaseMarker(
            PhaseMarkerRecord(flightID: flightID, phase: FlightPhaseType.departure.rawValue, startTimestamp: t0.addingTimeInterval(1.1), endTimestamp: t0.addingTimeInterval(5), latitude: 37.63, longitude: -122.39)
        )
        try await writer.seal(endedAt: t0.addingTimeInterval(2))

        let db = try makeTestDatabase(in: dir)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let importRes = try await FlightBundleImporter.importBundle(
            from: writer.bundleURL,
            modelContext: container.mainContext,
            recordingDatabase: db,
            recordingsDirectory: recordingsDir
        )
        let loaded = try FlightBundleReader.read(bundleURL: writer.bundleURL, verifyChecksums: true)

        struct StubChunkTranscriber: ChunkAudioTranscriber {
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                if audioURL.lastPathComponent.contains("00000000") {
                    return [
                        RawChunkTranscriptSegment(
                            text: "cleared for takeoff runway two seven heading two seven zero",
                            confidence: 0.94,
                            startOffset: 0.1,
                            endOffset: 0.8
                        )
                    ]
                }
                return [
                    RawChunkTranscriptSegment(
                        text: "roger cleared for takeoff runway two seven heading two seven zero november eight one two three four",
                        confidence: 0.92,
                        startOffset: 0.2,
                        endOffset: 0.9
                    )
                ]
            }
        }

        let mockDiarizer = MockDiarizer(
            name: "Mock Diarizer",
            segmentsToReturn: [
                DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 0.9, confidence: 0.95),
                DiarizationSegment(speakerID: 1, startTime: 1.0, endTime: 2.0, confidence: 0.95),
            ]
        )

        let result = try await PostFlightPipeline.run(
            bundle: loaded,
            recordingDB: db,
            audioURLForDiarization: importRes.stitchedAudioURL,
            ownAircraftTail: "N81234",
            chunkTranscriber: StubChunkTranscriber(),
            diarizer: mockDiarizer
        )

        #expect(result.usedDiarizationFallback == false)
        #expect(result.usedNoisePassthrough == true)

        let storedSegs = try db.transcriptSegments(forFlight: flightID)
        try #require(storedSegs.count == 2)
        #expect(storedSegs[0].flightPhase == FlightPhaseType.takeoff.rawValue)
        #expect(storedSegs[0].speaker == SpeakerRole.atc.rawValue)
        #expect(abs(storedSegs[0].audioStartTime - 0.1) < 0.01)

        // Chunk 1 offset is +1.0s (startOffset 0.2 -> 1.2s) -> falls into departure phase
        #expect(storedSegs[1].flightPhase == FlightPhaseType.departure.rawValue)
        #expect(storedSegs[1].speaker == SpeakerRole.pilot.rawValue)
        #expect(abs(storedSegs[1].audioStartTime - 1.2) < 0.01)
        // AviationVocabularyProcessor normalized phonetic digits/callsign
        #expect(storedSegs[1].text.contains("270"))

        let persistedScore = try #require(try db.radioScore(forFlight: flightID))
        #expect(persistedScore.pipelineID == "on_device")
        #expect(persistedScore.overallScore != nil)
        #expect(persistedScore.pilotSegmentCount == 1)
        #expect(persistedScore.atcSegmentCount == 1)

        // Debrief prompt wires speaker tags and radio technique summary inside token budget
        let metadata = FlightMetadata(
            aircraftType: "C172",
            pilotName: nil,
            departureICAO: nil,
            arrivalICAO: nil,
            date: t0,
            durationSeconds: 2.0
        )
        let prompt = try FlightSummaryBuilder.buildPrompt(flightID: flightID, recordingDB: db, metadata: metadata)
        #expect(prompt.count <= FlightSummaryBuilder.maxSummaryChars)
        #expect(prompt.contains("[ATC]"))
        #expect(prompt.contains("[PILOT]"))
        #expect(prompt.contains("Radio Technique:"))

        // Graceful fallback when diarizer throws .modelNotFound still persists speaker labels & radio score
        let failingDiarizer = MockDiarizer(prepareError: .modelNotFound("Sortformer.mlmodelc"))
        let fallbackRun = try await PostFlightPipeline.run(
            bundle: loaded,
            recordingDB: db,
            audioURLForDiarization: importRes.stitchedAudioURL,
            ownAircraftTail: "N81234",
            chunkTranscriber: StubChunkTranscriber(),
            diarizer: failingDiarizer
        )
        #expect(fallbackRun.usedDiarizationFallback == true)
        #expect(fallbackRun.diarizationFallbackReason != nil)
        #expect(fallbackRun.segments.count == 2)
        #expect(fallbackRun.segments[0].speaker == SpeakerRole.atc.rawValue)
        #expect(fallbackRun.segments[1].speaker == SpeakerRole.pilot.rawValue)
        #expect(try db.radioScore(forFlight: flightID) != nil)

        // Locate sealed bundle by flightID
        switch PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: bundleRoot) {
        case .found(let foundBundle):
            #expect(foundBundle.manifest.sessionID == loaded.manifest.sessionID)
        case .verificationFailed(_, let reason):
            Issue.record("Expected .found, got .verificationFailed: \(reason)")
        case .notFound:
            Issue.record("Expected .found, got .notFound")
        }

        // Audio-only flight with 30s leading silence derives recordingStartTime accurately for phase markers and seek
        let audioOnlyFlightID = UUID()
        let audioOrigin = t0
        try db.insertPhaseMarker(
            PhaseMarkerRecord(
                flightID: audioOnlyFlightID,
                phase: FlightPhaseType.cruise.rawValue,
                startTimestamp: audioOrigin.addingTimeInterval(15.0),
                endTimestamp: audioOrigin.addingTimeInterval(60.0),
                latitude: 37.62,
                longitude: -122.38
            )
        )
        try db.replaceTranscriptSegments(forFlight: audioOnlyFlightID, segments: [
            TranscriptSegmentRecord(
                flightID: audioOnlyFlightID,
                timestamp: audioOrigin.addingTimeInterval(30.0),
                text: "Test audio-only after leading silence",
                confidence: 0.9,
                audioStartTime: 30.0,
                audioEndTime: 60.0,
                flightPhase: "cruise",
                speaker: "pilot"
            )
        ])
        let replay = ReplayEngine()
        try replay.loadFlight(flightID: audioOnlyFlightID, recordingDB: db, audioURL: nil)
        #expect(replay.trackPointCount == 0)
        #expect(abs(replay.totalDuration - 60.0) < 0.01)
        try #require(replay.phaseMarkerFractions.count == 1)
        #expect(abs(replay.phaseMarkerFractions[0].fraction - 0.25) < 0.01)
        #expect(replay.currentTranscriptIndex == nil)
        replay.seekTo(35.0)
        #expect(replay.currentTranscriptIndex == 0)
    }

    @Test func atomicRollbackPreservesPriorAnalysisAndTamperedBundleBlocksFallback() async throws {
        let dir = try makeTempDir("rollback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pool = try DatabasePool(path: dir.appendingPathComponent("recording.sqlite").path)
        let db = try RecordingDatabase(dbPool: pool)
        let bundleRoot = dir.appendingPathComponent("Bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_762_001_000)
        let writer = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: flightID,
            sessionID: "20261207T020000Z_R2",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false,
            aircraftTail: "N81234"
        )
        let chunker = try ChunkedWAVRecorder(directoryURL: writer.bundleURL, chunkDurationSeconds: 10)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 400))
        _ = try await chunker.finish(at: t0.addingTimeInterval(1))
        try await writer.seal(endedAt: t0.addingTimeInterval(1))
        let loaded = try FlightBundleReader.read(bundleURL: writer.bundleURL, verifyChecksums: true)

        let fallbackWAV = dir.appendingPathComponent("fallback.wav")
        try FileManager.default.copyItem(at: loaded.chunks[0].fileURL, to: fallbackWAV)

        // Seed prior good transcript and radio score
        let priorSeg = TranscriptSegmentRecord(
            flightID: flightID,
            timestamp: t0,
            text: "Prior cleared for takeoff",
            confidence: 0.99,
            audioStartTime: 0.0,
            audioEndTime: 1.0,
            flightPhase: "takeoff",
            speaker: SpeakerRole.atc.rawValue
        )
        let priorScore = RadioScoreRecord(
            flightID: flightID,
            pipelineID: "on_device",
            overallScore: 88.0,
            brevityScore: 90.0,
            phraseologyScore: 86.0,
            readbackScore: 90.0,
            responseLatencyScore: 85.0,
            segmentCount: 1,
            pilotSegmentCount: 0,
            atcSegmentCount: 1,
            diarizationProvider: "Prior Provider"
        )
        try db.savePostFlightAnalysis(flightID: flightID, segments: [priorSeg], radioScore: priorScore)

        struct WorkingStubTranscriber: ChunkAudioTranscriber {
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                [RawChunkTranscriptSegment(text: "New overwrite attempt roger", confidence: 0.9, startOffset: 0.0, endOffset: 0.8)]
            }
        }

        // 1) Denoise failure must NOT clobber prior transcript or prior radio score
        struct DenoiseBoom: Error {}
        let badNoise = NoisePreprocessor(stageAudio: { _, _ in throw DenoiseBoom() })
        await #expect(throws: NoisePreprocessorError.self) {
            _ = try await PostFlightPipeline.run(
                bundle: loaded,
                recordingDB: db,
                chunkTranscriber: WorkingStubTranscriber(),
                noisePreprocessor: badNoise
            )
        }
        let afterDenoiseFailSegs = try db.transcriptSegments(forFlight: flightID)
        let afterDenoiseFailScore = try #require(try db.radioScore(forFlight: flightID))
        #expect(afterDenoiseFailSegs.map(\.text) == ["Prior cleared for takeoff"])
        #expect(afterDenoiseFailSegs.map(\.speaker) == [SpeakerRole.atc.rawValue])
        #expect(afterDenoiseFailScore.overallScore == 88.0)

        // 2) Simulated DB score-insert failure inside single transaction rolls back transcript replacement too
        try await pool.write { rawDB in
            try rawDB.execute(sql: """
                CREATE TRIGGER fail_radio_score_insert
                BEFORE INSERT ON radio_scores
                BEGIN
                    SELECT RAISE(ABORT, 'simulated score insert failure');
                END;
                """)
        }
        do {
            _ = try await PostFlightPipeline.run(
                bundle: loaded,
                recordingDB: db,
                chunkTranscriber: WorkingStubTranscriber()
            )
            Issue.record("Expected SQLite trigger error during radio_scores insert")
        } catch {
            // Expected trigger abort
        }
        try await pool.write { rawDB in
            try rawDB.execute(sql: "DROP TRIGGER IF EXISTS fail_radio_score_insert")
        }
        let afterTriggerFailSegs = try db.transcriptSegments(forFlight: flightID)
        let afterTriggerFailScore = try #require(try db.radioScore(forFlight: flightID))
        #expect(afterTriggerFailSegs.map(\.text) == ["Prior cleared for takeoff"])
        #expect(afterTriggerFailSegs.map(\.speaker) == [SpeakerRole.atc.rawValue])
        #expect(afterTriggerFailScore.overallScore == 88.0)

        // 3) Tampered sealed bundle blocks runForFlight even when fallbackAudioURL exists
        let chunkHandle = try FileHandle(forUpdating: loaded.chunks[0].fileURL)
        try chunkHandle.seekToEnd()
        try chunkHandle.write(contentsOf: Data([0x7F]))
        try chunkHandle.close()

        switch PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: bundleRoot) {
        case .verificationFailed:
            break
        case .found:
            Issue.record("Expected .verificationFailed after corrupting sealed chunk")
        case .notFound:
            Issue.record("Expected .verificationFailed, got .notFound")
        }

        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: fallbackWAV,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: WorkingStubTranscriber()
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        let afterTamperSegs = try db.transcriptSegments(forFlight: flightID)
        let afterTamperScore = try #require(try db.radioScore(forFlight: flightID))
        #expect(afterTamperSegs.map(\.text) == ["Prior cleared for takeoff"])
        #expect(afterTamperScore.overallScore == 88.0)
    }

    @Test func streamingAnalyzerFinalizationErrorsAndMultiTurnStandaloneFile() async throws {
        let dir = try makeTempDir("streaming")
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try makeTestDatabase(in: dir)
        let wavURL = dir.appendingPathComponent("exchange.wav")
        let chunker = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 60)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 350))
        _ = try await chunker.finish()
        try FileManager.default.copyItem(at: dir.appendingPathComponent("chunk-00000000.wav"), to: wavURL)

        // 1) runStreamingAnalysis normal completion calls finalize before collector exits
        actor StreamState {
            var yieldedCount = 0
            var streamEnded = false
            var finalized = false
            var canceled = false
            func recordYield() { yieldedCount += 1 }
            func markEnded() { streamEnded = true }
            func markFinalized() { finalized = true }
            func markCanceled() { canceled = true }
        }
        let normalState = StreamState()
        let pcm = makePCMBuffer(sampleCount: 1600, amplitude: 300)
        let normalSegs = try await AppleOnDeviceChunkTranscriber.runStreamingAnalysis(
            feed: { continuation in
                continuation.yield(AnalyzerInput(buffer: pcm))
                await normalState.recordYield()
            },
            analyze: { stream in
                for await _ in stream {}
                await normalState.markEnded()
            },
            finalize: {
                await normalState.markFinalized()
            },
            cancelAnalyzer: {
                await normalState.markCanceled()
            },
            collect: {
                while !(await normalState.finalized) {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                return [RawChunkTranscriptSegment(text: "Finalized turn", confidence: 0.9, startOffset: 0.0, endOffset: 0.8)]
            }
        )
        #expect(normalSegs.count == 1)
        #expect(await normalState.streamEnded == true)
        #expect(await normalState.finalized == true)
        #expect(await normalState.canceled == false)

        // 2) Feeder read error after 1 yielded buffer finishes input stream, cancels analyzer, propagates error,
        //    and leaves seeded prior DB transcript + score untouched
        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_762_002_000)
        let seededSeg = TranscriptSegmentRecord(
            flightID: flightID,
            timestamp: t0,
            text: "Seeded segment",
            confidence: 0.95,
            audioStartTime: 0,
            audioEndTime: 1,
            flightPhase: "cruise",
            speaker: "pilot"
        )
        let seededScore = RadioScoreRecord(
            flightID: flightID,
            pipelineID: "on_device",
            overallScore: 92.0,
            brevityScore: 92.0,
            phraseologyScore: 92.0,
            readbackScore: 92.0,
            responseLatencyScore: 92.0,
            segmentCount: 1,
            pilotSegmentCount: 1,
            atcSegmentCount: 0,
            diarizationProvider: "Seeded"
        )
        try db.savePostFlightAnalysis(flightID: flightID, segments: [seededSeg], radioScore: seededScore)

        struct FailingStreamTranscriber: ChunkAudioTranscriber {
            let state: StreamState
            let sampleBuffer: AVAudioPCMBuffer
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                try await AppleOnDeviceChunkTranscriber.runStreamingAnalysis(
                    feed: { continuation in
                        continuation.yield(AnalyzerInput(buffer: sampleBuffer))
                        await state.recordYield()
                        throw AudioBatchTranscriptionError.audioConversionFailed("simulated conversion error after partial buffer")
                    },
                    analyze: { stream in
                        for await _ in stream {}
                        await state.markEnded()
                    },
                    finalize: {
                        await state.markFinalized()
                    },
                    cancelAnalyzer: {
                        await state.markCanceled()
                    },
                    collect: {
                        while !Task.isCancelled {
                            try await Task.sleep(nanoseconds: 5_000_000)
                        }
                        return []
                    }
                )
            }
        }
        let failState = StreamState()
        await #expect(throws: AudioBatchTranscriptionError.audioConversionFailed("simulated conversion error after partial buffer")) {
            _ = try await PostFlightPipeline.runOnAudioFile(
                flightID: flightID,
                audioURL: wavURL,
                startedAt: t0,
                recordingDB: db,
                chunkTranscriber: FailingStreamTranscriber(state: failState, sampleBuffer: pcm)
            )
        }
        #expect(await failState.yieldedCount == 1)
        #expect(await failState.streamEnded == true)
        #expect(await failState.canceled == true)
        #expect(await failState.finalized == false)
        #expect(try db.transcriptSegments(forFlight: flightID).map(\.text) == ["Seeded segment"])
        #expect(try db.radioScore(forFlight: flightID)?.overallScore == 92.0)

        // 3) AVAudioConverter error propagates AudioBatchTranscriptionError explicitly
        let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let dstFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let converter = try #require(AVAudioConverter(from: srcFmt, to: dstFmt))
        let mismatchPCM = makePCMBuffer(sampleCount: 1600, amplitude: 200)
        #expect(throws: AudioBatchTranscriptionError.self) {
            _ = try AppleOnDeviceChunkTranscriber.convertBuffer(mismatchPCM, using: converter, targetFormat: dstFmt)
        }

        // 4) Single standalone file containing multiple ATC <-> Pilot exchanges splits turns and scores readbacks/latency
        struct MultiTurnStandaloneTranscriber: ChunkAudioTranscriber {
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                let tokens: [AppleOnDeviceChunkTranscriber.TimedRecognitionToken] = [
                    // Turn 1 (ATC): 0.0 - 1.5s
                    .init(text: "Turn", startTime: 0.0, duration: 0.3, confidence: 0.9),
                    .init(text: "left", startTime: 0.35, duration: 0.3, confidence: 0.9),
                    .init(text: "heading", startTime: 0.70, duration: 0.3, confidence: 0.9),
                    .init(text: "270.", startTime: 1.05, duration: 0.45, confidence: 0.9),
                    // Turn 2 (Pilot): 2.5 - 3.6s (gap 1.0s)
                    .init(text: "Roger", startTime: 2.5, duration: 0.3, confidence: 0.95),
                    .init(text: "heading", startTime: 2.85, duration: 0.3, confidence: 0.95),
                    .init(text: "270", startTime: 3.20, duration: 0.40, confidence: 0.95),
                    // Turn 3 (ATC): 5.0 - 6.3s (gap 1.4s)
                    .init(text: "Cleared", startTime: 5.0, duration: 0.3, confidence: 0.9),
                    .init(text: "to", startTime: 5.35, duration: 0.2, confidence: 0.9),
                    .init(text: "land", startTime: 5.60, duration: 0.2, confidence: 0.9),
                    .init(text: "runway", startTime: 5.85, duration: 0.2, confidence: 0.9),
                    .init(text: "27.", startTime: 6.10, duration: 0.2, confidence: 0.9),
                    // Turn 4 (Pilot): 7.2 - 8.4s (gap 0.9s)
                    .init(text: "Wilco", startTime: 7.2, duration: 0.3, confidence: 0.95),
                    .init(text: "runway", startTime: 7.55, duration: 0.3, confidence: 0.95),
                    .init(text: "27", startTime: 7.90, duration: 0.5, confidence: 0.95),
                    // Turn 5 (ATC): 10.0 - 10.8s (gap 1.6s)
                    .init(text: "Squawk", startTime: 10.0, duration: 0.3, confidence: 0.9),
                    .init(text: "4512.", startTime: 10.35, duration: 0.45, confidence: 0.9),
                    // Turn 6 (Pilot): 12.0 - 12.8s (gap 1.2s)
                    .init(text: "Squawk", startTime: 12.0, duration: 0.3, confidence: 0.95),
                    .init(text: "4512", startTime: 12.35, duration: 0.45, confidence: 0.95),
                ]
                return AppleOnDeviceChunkTranscriber.groupTimedTokensIntoSegments(tokens)
            }
        }
        let multiDiarizer = MockDiarizer(
            name: "MultiTurn Mock",
            segmentsToReturn: [
                DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 1.6, confidence: 0.95),
                DiarizationSegment(speakerID: 1, startTime: 2.4, endTime: 3.7, confidence: 0.95),
                DiarizationSegment(speakerID: 0, startTime: 4.9, endTime: 6.4, confidence: 0.95),
                DiarizationSegment(speakerID: 1, startTime: 7.1, endTime: 8.5, confidence: 0.95),
                DiarizationSegment(speakerID: 0, startTime: 9.9, endTime: 10.9, confidence: 0.95),
                DiarizationSegment(speakerID: 1, startTime: 11.9, endTime: 12.9, confidence: 0.95),
            ]
        )
        let standaloneFlightID = UUID()
        let standaloneResult = try await PostFlightPipeline.runOnAudioFile(
            flightID: standaloneFlightID,
            audioURL: wavURL,
            startedAt: t0,
            recordingDB: db,
            chunkTranscriber: MultiTurnStandaloneTranscriber(),
            diarizer: multiDiarizer
        )
        #expect(standaloneResult.segments.count == 6)
        #expect(standaloneResult.radioScore.atcSegmentCount == 3)
        #expect(standaloneResult.radioScore.pilotSegmentCount == 3)
        #expect(standaloneResult.radioScore.readbackAccuracyScore == 100.0)
        #expect(standaloneResult.radioScore.responseLatencyScore == 100.0)
    }
}
