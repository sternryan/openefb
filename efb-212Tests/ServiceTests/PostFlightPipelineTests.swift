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

    @Test func speakerMapperClassifiesATCAndPilotAndResolvesCollisionsDeterministically() {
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

        let strictDiarizer = BundledDiarizationProvider(modelDirectoryURL: dir, requireModelWeights: true)
        await #expect(throws: DiarizationError.modelNotFound("Sortformer.mlmodelc")) {
            try await strictDiarizer.prepare()
        }

        // Write a real 1s WAV and confirm passthrough + fallback diarizer both succeed cleanly
        let wavURL = dir.appendingPathComponent("sample.wav")
        let chunker = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 10)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 300))
        _ = try await chunker.finish()
        let firstWAV = dir.appendingPathComponent("chunk-00000000.wav")
        try FileManager.default.copyItem(at: firstWAV, to: wavURL)

        try await noise.denoise(inputURL: wavURL, outputURL: outWAV) { _ in }
        #expect(try Data(contentsOf: outWAV) == Data(contentsOf: wavURL))

        let fallbackDiarizer = BundledDiarizationProvider(modelDirectoryURL: dir, requireModelWeights: false)
        try await fallbackDiarizer.prepare()
        let diarResult = try await fallbackDiarizer.diarize(audioURL: outWAV, maxSpeakers: 4) { _ in }
        #expect(diarResult.usedFallback == true)
        #expect(diarResult.segments.isEmpty)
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
        let foundBundle = PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: bundleRoot)
        #expect(foundBundle?.manifest.sessionID == loaded.manifest.sessionID)

        // Audio-only flight (no GPS track points) still computes positive ReplayEngine duration
        let audioOnlyFlightID = UUID()
        try db.replaceTranscriptSegments(forFlight: audioOnlyFlightID, segments: [
            TranscriptSegmentRecord(flightID: audioOnlyFlightID, timestamp: t0, text: "Test audio-only", confidence: 0.9, audioStartTime: 0, audioEndTime: 1.5, flightPhase: "cruise", speaker: "pilot")
        ])
        let replay = ReplayEngine()
        try replay.loadFlight(flightID: audioOnlyFlightID, recordingDB: db, audioURL: importRes.stitchedAudioURL)
        #expect(replay.trackPointCount == 0)
        #expect(replay.totalDuration >= 1.5)
    }
}
