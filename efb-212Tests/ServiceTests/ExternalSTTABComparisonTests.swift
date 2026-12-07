//
//  ExternalSTTABComparisonTests.swift
//  efb-212Tests
//
//  Unit and integration tests for Slice 5:
//    - ExternalTranscriptionSettings defaults, URL validation, Keychain-only token storage
//    - ExternalSTTClient /v1/models connection test, /v1/audio/transcriptions upload, retry/no-retry, timeout error hygiene
//    - RecordingDatabase v5 ab_comparison_runs migration, non-destructive A/B isolation, quarantine & delete cleanup
//

import AVFoundation
import Foundation
import GRDB
import Testing
@testable import efb_212

@Suite(.serialized)
struct ExternalSTTABComparisonTests {

    private nonisolated final class InMemoryKeychainStore: ExternalSTTKeychainStore, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: String] = [:]

        func readToken(for account: String) throws -> String? {
            lock.withLock { stored[account] }
        }

        func saveToken(_ token: String, for account: String) throws {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            lock.withLock {
                if trimmed.isEmpty {
                    stored.removeValue(forKey: account)
                } else {
                    stored[account] = trimmed
                }
            }
        }

        func deleteToken(for account: String) throws {
            lock.withLock { _ = stored.removeValue(forKey: account) }
        }
    }

    private nonisolated final class MockSTTURLProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        private static var handlers: [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

        static func registerHandler(
            forHost host: String,
            handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
        ) {
            lock.withLock { handlers[host] = handler }
        }

        static func unregisterHandler(forHost host: String) {
            lock.withLock { _ = handlers.removeValue(forKey: host) }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let host = request.url?.host else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let handler = Self.lock.withLock { Self.handlers[host] }
            guard let handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty {
                    client?.urlProtocol(self, didLoad: data)
                }
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSTTURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTestWAVFile(in dir: URL, name: String = "chunk.wav", sampleCount: Int = 8_000) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount))!
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        if let ptr = buffer.int16ChannelData?.pointee {
            for i in 0..<sampleCount {
                ptr[i] = (i % 40 < 20) ? 400 : -400
            }
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        try file.write(from: buffer)
        return url
    }

    private static func requestBodyBytes(_ request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            out.append(buffer, count: read)
        }
        return out
    }

    @Test func settingsDefaultsValidationAndKeychainIsolation() throws {
        let suiteName = "openefb.test.extstt.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = InMemoryKeychainStore()
        let store = ExternalTranscriptionSettingsStore(defaults: defaults, keychain: keychain)

        let initial = store.loadConfig()
        #expect(initial.isEnabled == false)
        #expect(initial.baseURLString.isEmpty)
        #expect(initial.modelID.isEmpty)
        #expect(initial.timeoutSeconds == 60.0)
        #expect(initial.isReadyForTranscription == false)

        // URL validation rejects non-HTTP schemes, credentials, queries, fragments, and missing hosts; trims trailing slashes
        #expect(ExternalTranscriptionConfig.validatedBaseURL(from: "") == nil)
        #expect(ExternalTranscriptionConfig.validatedBaseURL(from: "file:///tmp/audio") == nil)
        #expect(ExternalTranscriptionConfig.validatedBaseURL(from: "https://") == nil)
        #expect(ExternalTranscriptionConfig.validatedBaseURL(from: ["https://", "demoUser", ":", "demoWord", "@stt.example.com"].joined()) == nil)
        #expect(ExternalTranscriptionConfig.validatedBaseURL(from: "https://stt.example.com?q=1") == nil)
        let providerAURL = try #require(ExternalTranscriptionConfig.validatedBaseURL(from: "  https://stt.example.com/proxy/  "))
        #expect(providerAURL.absoluteString == "https://stt.example.com/proxy")

        // Saving token scopes Keychain storage to the endpoint origin and never writes into UserDefaults
        let secretA = "alpha-\(UUID().uuidString)"
        try store.saveToken(secretA, for: providerAURL)
        #expect(try store.loadToken(for: providerAURL) == secretA)
        store.saveConfig(ExternalTranscriptionConfig(
            isEnabled: true,
            baseURLString: "https://stt.example.com/proxy/",
            modelID: "  whisper-large-v3  ",
            timeoutSeconds: 999.0 // clamps to 300
        ))
        let persistedDict = defaults.persistentDomain(forName: suiteName) ?? [:]
        #expect(persistedDict.values.contains { "\($0)".contains(secretA) } == false)
        let loaded = store.loadConfig()
        #expect(loaded.timeoutSeconds == 300.0)
        #expect(loaded.modelID == "whisper-large-v3")
        #expect(loaded.isReadyForTranscription == true)

        let builtClientA = try store.buildClient()
        #expect(builtClientA.apiToken == secretA)
        #expect(builtClientA.modelID == "whisper-large-v3")

        // Switching to a different origin (different host, scheme, or port) must not inherit provider A's token
        let providerBHostURL = try #require(URL(string: "https://other.example.com"))
        let providerBPortURL = try #require(URL(string: "https://stt.example.com:8443"))
        #expect(try store.loadToken(for: providerBHostURL) == nil)
        #expect(try store.loadToken(for: providerBPortURL) == nil)

        store.saveConfig(ExternalTranscriptionConfig(
            isEnabled: true,
            baseURLString: providerBHostURL.absoluteString,
            modelID: "whisper-large-v3"
        ))
        let builtClientB = try store.buildClient()
        #expect(builtClientB.baseURL == providerBHostURL)
        #expect(builtClientB.apiToken == nil)

        try store.deleteToken(for: providerAURL)
        #expect(try store.loadToken(for: providerAURL) == nil)
    }

    @Test func externalSTTClientConnectionMultipartRetryAndAuthErrorHygiene() async throws {
        let host = "mock-stt-\(UUID().uuidString).local"
        defer { MockSTTURLProtocol.unregisterHandler(forHost: host) }
        let session = makeMockSession()

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("openefb-extstt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wavURL = try makeTestWAVFile(in: dir)

        let attemptsLock = NSLock()
        var uploadAttempts = 0
        var seenAuthHeader: String?
        var seenContentType: String?
        var seenMultipartBody = ""

        MockSTTURLProtocol.registerHandler(forHost: host) { req in
            let path = req.url?.path ?? ""
            if path == "/v1/models" {
                let auth = req.value(forHTTPHeaderField: "Authorization")
                attemptsLock.withLock { seenAuthHeader = auth }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                let data = Data(#"{"object":"list","data":[{"id":"model-a"},{"id":"model-b"}]}"#.utf8)
                return (resp, data)
            }
            if path == "/v1/audio/transcriptions" {
                let current = attemptsLock.withLock {
                    uploadAttempts += 1
                    seenAuthHeader = req.value(forHTTPHeaderField: "Authorization")
                    seenContentType = req.value(forHTTPHeaderField: "Content-Type")
                    seenMultipartBody = String(decoding: Self.requestBodyBytes(req), as: UTF8.self)
                    return uploadAttempts
                }
                if current == 1 {
                    let retryResp = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                    return (retryResp, Data("transient overload".utf8))
                }
                let okResp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                let json = Data(#"{"text":"Climb and maintain 5000","segments":[{"start":0.1,"end":0.45,"text":"Climb and maintain 5000","avg_logprob":-0.1}]}"#.utf8)
                return (okResp, json)
            }
            let notFound = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (notFound, Data())
        }

        let token = "beta-\(UUID().uuidString)"
        let client = ExternalSTTClient(
            baseURL: try #require(URL(string: "http://\(host)")),
            modelID: "model-a",
            apiToken: token,
            timeoutSeconds: 15,
            maxRetries: 2,
            retryBaseDelaySeconds: 0.01,
            session: session
        )

        let models = try await client.testConnection()
        #expect(models == ["model-a", "model-b"])
        #expect(attemptsLock.withLock { seenAuthHeader } == "Bearer \(token)")

        let segs = try await client.transcribeChunk(at: wavURL, locale: Locale(identifier: "en_US"))
        #expect(attemptsLock.withLock { uploadAttempts } == 2)
        #expect(attemptsLock.withLock { seenContentType }?.hasPrefix("multipart/form-data; boundary=") == true)
        let capturedBody = attemptsLock.withLock { seenMultipartBody }
        #expect(capturedBody.contains("name=\"model\"\r\n\r\nmodel-a"))
        #expect(capturedBody.contains("name=\"response_format\"\r\n\r\nverbose_json"))
        #expect(capturedBody.contains("name=\"file\"; filename=\"chunk.wav\""))
        #expect(segs.count == 1)
        #expect(segs.first?.text == "Climb and maintain 5000")
        #expect(segs.first?.startOffset == 0.1)
        #expect(segs.first?.endOffset == 0.45)

        // 401 must fail immediately with .unauthorized without retrying or leaking token in error text
        attemptsLock.withLock { uploadAttempts = 0 }
        MockSTTURLProtocol.registerHandler(forHost: host) { req in
            attemptsLock.withLock { uploadAttempts += 1 }
            let unauth = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (unauth, Data("invalid token \(token)".utf8))
        }
        do {
            _ = try await client.transcribeChunk(at: wavURL, locale: Locale(identifier: "en_US"))
            Issue.record("Expected ExternalSTTError.unauthorized")
        } catch let error as ExternalSTTError {
            #expect(error == .unauthorized)
            #expect((error.errorDescription ?? "").contains(token) == false)
        }
        #expect(attemptsLock.withLock { uploadAttempts } == 1)

        // Timed out requests exhaust retries and surface .networkError without leaking token
        attemptsLock.withLock { uploadAttempts = 0 }
        MockSTTURLProtocol.registerHandler(forHost: host) { _ in
            attemptsLock.withLock { uploadAttempts += 1 }
            throw URLError(.timedOut)
        }
        do {
            _ = try await client.transcribeChunk(at: wavURL, locale: Locale(identifier: "en_US"))
            Issue.record("Expected ExternalSTTError.networkError on timeout")
        } catch let error as ExternalSTTError {
            guard case .networkError(let detail) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(!detail.isEmpty)
            #expect(detail.contains(token) == false)
        }
        #expect(attemptsLock.withLock { uploadAttempts } == 3)
    }

    @Test func abComparisonRunnerStoresBothPipelinesNonDestructivelyAndRespectsQuarantineAndDelete() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("openefb-abrun-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pool = try DatabasePool(path: dir.appendingPathComponent("recording.sqlite").path)
        defer { try? pool.close() }
        let db = try RecordingDatabase(dbPool: pool)

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_700_000)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let writer = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: flightID,
            sessionID: "20261207T121000Z_AB",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false,
            aircraftTail: "N123AB"
        )
        let wavURL = try makeTestWAVFile(in: dir, sampleCount: 16_000)
        let chunkData = try Data(contentsOf: wavURL)
        _ = chunkData
        let chunker = try ChunkedWAVRecorder(directoryURL: writer.bundleURL, chunkDurationSeconds: 1)
        let pcmFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let buf = AVAudioPCMBuffer(pcmFormat: pcmFmt, frameCapacity: 16_000)!
        buf.frameLength = 16_000
        try await chunker.appendPCMBuffer(buf)
        _ = try await chunker.finish(at: t0.addingTimeInterval(1))
        try await writer.seal(endedAt: t0.addingTimeInterval(1))

        // Seed primary post-flight analysis rows that MUST remain untouched by A/B comparison runs
        let primarySeg = TranscriptSegmentRecord(
            flightID: flightID,
            timestamp: t0,
            text: "Primary analysis must remain untouched",
            confidence: 0.99,
            audioStartTime: 0.0,
            audioEndTime: 0.9,
            flightPhase: "climb",
            speaker: "atc"
        )
        let primaryScore = RadioScoreRecord(
            flightID: flightID,
            pipelineID: "on_device",
            overallScore: 91.0,
            brevityScore: 95.0,
            phraseologyScore: 90.0,
            readbackScore: 90.0,
            responseLatencyScore: 88.0,
            segmentCount: 1,
            pilotSegmentCount: 0,
            atcSegmentCount: 1,
            diarizationProvider: "PrimaryProvider"
        )
        try db.savePostFlightAnalysis(flightID: flightID, segments: [primarySeg], radioScore: primaryScore)
        let revBeforeAB = try db.transcriptRevision(forFlight: flightID)

        struct StubChunkTranscriber: ChunkAudioTranscriber {
            let line: String
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                [RawChunkTranscriptSegment(text: line, confidence: 0.94, startOffset: 0.0, endOffset: 0.8)]
            }
        }
        struct NoOpDiarizer: DiarizationProvider {
            let name = "StubDiarizer"
            var isAvailable: Bool { get async { true } }
            func prepare() async throws {}
            func diarize(audioURL: URL, maxSpeakers: Int, progressHandler: @Sendable (Double) -> Void) async throws -> DiarizationResult {
                DiarizationResult(
                    segments: [DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 0.9, confidence: 0.95)],
                    processingDuration: 0.01,
                    providerName: name,
                    usedFallback: false
                )
            }
        }
        let passthroughNoise = NoisePreprocessor(stageAudio: { src, dst in
            try Data(contentsOf: src).write(to: dst, options: .atomic)
        })
        let allowCommit: @Sendable (UUID, () throws -> Void) throws -> Void = { _, op in try op() }

        let runA = try await ABComparisonRunner.run(
            flightID: flightID,
            startedAt: t0,
            fallbackAudioURL: nil,
            trustedAudioRoot: dir,
            ownAircraftTail: "N123AB",
            pipelineKind: .onDevice,
            modelID: "apple-on-device",
            recordingDB: db,
            bundlesDirectory: bundleRoot,
            chunkTranscriber: StubChunkTranscriber(line: "Climb and maintain 5000"),
            diarizer: NoOpDiarizer(),
            noisePreprocessor: passthroughNoise,
            commitCriticalSection: allowCommit
        )

        let runB = try await ABComparisonRunner.run(
            flightID: flightID,
            startedAt: t0,
            fallbackAudioURL: nil,
            trustedAudioRoot: dir,
            ownAircraftTail: "N123AB",
            pipelineKind: .externalSTT,
            modelID: "external-stt-v1",
            recordingDB: db,
            bundlesDirectory: bundleRoot,
            chunkTranscriber: StubChunkTranscriber(line: "N123AB climb and maintain 5000"),
            diarizer: NoOpDiarizer(),
            noisePreprocessor: passthroughNoise,
            commitCriticalSection: allowCommit
        )

        #expect(runA.pipelineID == ABPipelineKind.onDevice.rawValue)
        #expect(runB.pipelineID == ABPipelineKind.externalSTT.rawValue)
        #expect(runA.decodedSegments().first?.text == "climb and maintain 5000")
        #expect(runB.decodedSegments().first?.text == "n123ab climb and maintain 5000")

        let allRuns = try db.abComparisonRuns(forFlight: flightID)
        #expect(allRuns.count == 2)
        #expect(Set(allRuns.map(\.pipelineID)) == [ABPipelineKind.onDevice.rawValue, ABPipelineKind.externalSTT.rawValue])

        // Re-running Pipeline B updates ONLY Pipeline B without clobbering Pipeline A
        _ = try await ABComparisonRunner.run(
            flightID: flightID,
            startedAt: t0,
            fallbackAudioURL: nil,
            trustedAudioRoot: dir,
            ownAircraftTail: "N123AB",
            pipelineKind: .externalSTT,
            modelID: "external-stt-v2",
            recordingDB: db,
            bundlesDirectory: bundleRoot,
            chunkTranscriber: StubChunkTranscriber(line: "Updated external transcript"),
            diarizer: NoOpDiarizer(),
            noisePreprocessor: passthroughNoise,
            commitCriticalSection: allowCommit
        )
        let storedA = try db.abComparisonRun(forFlight: flightID, pipelineID: ABPipelineKind.onDevice.rawValue)
        let storedB = try db.abComparisonRun(forFlight: flightID, pipelineID: ABPipelineKind.externalSTT.rawValue)
        #expect(storedA?.decodedSegments().first?.text == "climb and maintain 5000")
        #expect(storedB?.modelID == "external-stt-v2")
        #expect(storedB?.decodedSegments().first?.text == "updated external transcript")

        // Primary analysis tables and transcript revision remained completely untouched
        #expect(try db.transcriptSegments(forFlight: flightID) == [primarySeg])
        let currentScores = try db.radioScores(forFlight: flightID)
        #expect(currentScores.count == 1)
        #expect(currentScores.first?.overallScore == 91.0)
        #expect(currentScores.first?.diarizationProvider == "PrimaryProvider")
        #expect(try db.transcriptRevision(forFlight: flightID) == revBeforeAB)

        // Quarantine critical section blocks A/B commit without touching existing A/B rows
        struct QuarantineError: Error {}
        await #expect(throws: QuarantineError.self) {
            _ = try await ABComparisonRunner.run(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: nil,
                trustedAudioRoot: dir,
                pipelineKind: .externalSTT,
                modelID: "blocked-run",
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: StubChunkTranscriber(line: "Blocked"),
                diarizer: NoOpDiarizer(),
                noisePreprocessor: passthroughNoise,
                commitCriticalSection: { _, _ in throw QuarantineError() }
            )
        }
        #expect(try db.abComparisonRun(forFlight: flightID, pipelineID: ABPipelineKind.externalSTT.rawValue)?.modelID == "external-stt-v2")

        // Provider switch integration check: switching host sends NO Authorization header to provider B until B has its own token
        let switchSuite = "openefb.test.switch.\(UUID().uuidString)"
        let switchDefaults = try #require(UserDefaults(suiteName: switchSuite))
        defer { switchDefaults.removePersistentDomain(forName: switchSuite) }
        let switchStore = ExternalTranscriptionSettingsStore(defaults: switchDefaults, keychain: InMemoryKeychainStore())
        let hostA = "mock-a-\(UUID().uuidString).local"
        let hostB = "mock-b-\(UUID().uuidString).local"
        defer {
            MockSTTURLProtocol.unregisterHandler(forHost: hostA)
            MockSTTURLProtocol.unregisterHandler(forHost: hostB)
        }
        let seenHeaders = NSLock()
        var authSentToA: String?
        var authSentToB: String?
        var bCalls = 0
        MockSTTURLProtocol.registerHandler(forHost: hostA) { req in
            seenHeaders.withLock { authSentToA = req.value(forHTTPHeaderField: "Authorization") }
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"data":[{"id":"m-a"}]}"#.utf8))
        }
        MockSTTURLProtocol.registerHandler(forHost: hostB) { req in
            seenHeaders.withLock {
                bCalls += 1
                authSentToB = req.value(forHTTPHeaderField: "Authorization")
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"data":[{"id":"m-b"}]}"#.utf8))
        }
        let session = makeMockSession()
        let urlA = try #require(URL(string: "http://\(hostA)"))
        let urlB = try #require(URL(string: "http://\(hostB)"))
        let valA = "prov-a"
        try switchStore.saveToken(valA, for: urlA)
        switchStore.saveConfig(ExternalTranscriptionConfig(isEnabled: true, baseURLString: urlA.absoluteString, modelID: "m-a"))
        #expect(try await switchStore.buildClient(session: session).testConnection() == ["m-a"])
        #expect(seenHeaders.withLock { authSentToA } == "Bearer \(valA)")
        // Switch baseURL to hostB without saving a token for hostB (nor enabling External STT requirement on Test Connection)
        switchStore.saveConfig(ExternalTranscriptionConfig(isEnabled: false, baseURLString: urlB.absoluteString, modelID: "m-b"))
        let connClientB = ExternalSTTClient(baseURL: urlB, modelID: "m-b", apiToken: try switchStore.loadToken(for: urlB), session: session)
        #expect(try await connClientB.testConnection() == ["m-b"])
        #expect(seenHeaders.withLock { bCalls } == 1)
        #expect(seenHeaders.withLock { authSentToB } == nil)
        switchStore.saveConfig(ExternalTranscriptionConfig(isEnabled: true, baseURLString: urlB.absoluteString, modelID: "m-b"))
        #expect(try await switchStore.buildClient(session: session).testConnection() == ["m-b"])
        #expect(seenHeaders.withLock { bCalls } == 2)
        #expect(seenHeaders.withLock { authSentToB } == nil)

        // Mid-run deletion must prevent ABComparisonRunner from resurrecting deleted ab_comparison_runs
        struct DeletingDuringTranscribe: ChunkAudioTranscriber {
            let db: RecordingDatabase
            let flightID: UUID
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                try db.deleteFlightData(flightID: flightID)
                return [RawChunkTranscriptSegment(text: "Must not resurrect A/B row", confidence: 0.9, startOffset: 0.0, endOffset: 0.5)]
            }
        }
        do {
            _ = try await ABComparisonRunner.run(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: nil,
                trustedAudioRoot: dir,
                pipelineKind: .externalSTT,
                modelID: "stale-after-delete",
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: DeletingDuringTranscribe(db: db, flightID: flightID),
                diarizer: NoOpDiarizer(),
                noisePreprocessor: passthroughNoise,
                commitCriticalSection: allowCommit
            )
            Issue.record("Expected RecordingDatabaseError.staleTranscriptRevision when flight is deleted mid-A/B-run")
        } catch let error as RecordingDatabase.RecordingDatabaseError {
            guard case .staleTranscriptRevision = error else {
                Issue.record("Unexpected RecordingDatabaseError: \(error)")
                return
            }
        }
        let remainingABRuns = try db.abComparisonRuns(forFlight: flightID)
        #expect(remainingABRuns.isEmpty)
    }
}
