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
import Darwin
import CoreLocation
import Foundation
import GRDB
import Speech
import SwiftData
import Testing
@testable import efb_212

struct PostFlightPipelineTests {

    private static let allowCommit: @Sendable (UUID, () throws -> Void) throws -> Void = { _, operation in
        try operation()
    }

    private nonisolated final class CommitGateBox: @unchecked Sendable {
        private let targetEntry: Int
        private let lock = NSLock()
        private var entries = 0
        private var commitEntered = false
        private var workerFinished = false
        private var enteredCont: CheckedContinuation<Bool, Never>?
        let releaseSemaphore = DispatchSemaphore(value: 0)

        init(targetEntry: Int = 2) {
            self.targetEntry = targetEntry
        }

        private func timeoutEntryWait() {
            let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                guard !commitEntered else { return nil }
                let c = enteredCont
                enteredCont = nil
                return c
            }
            cont?.resume(returning: false)
        }

        func markWorkerFinished() {
            let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                workerFinished = true
                let c = enteredCont
                enteredCont = nil
                return c
            }
            cont?.resume(returning: false)
        }

        func waitUntilCommitEntered(timeout: Duration = .seconds(5)) async -> Bool {
            await withCheckedContinuation { cont in
                let immediate: Bool? = lock.withLock {
                    if commitEntered { return true }
                    if workerFinished { return false }
                    enteredCont = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                    return
                }
                Task.detached { [self] in
                    try? await Task.sleep(for: timeout)
                    self.timeoutEntryWait()
                }
            }
        }

        func enterAndRun(_ operation: () throws -> Void) throws {
            let shouldWait: Bool = lock.withLock {
                entries += 1
                if entries == targetEntry {
                    commitEntered = true
                    enteredCont?.resume(returning: true)
                    enteredCont = nil
                    return true
                }
                return false
            }
            if shouldWait {
                if releaseSemaphore.wait(timeout: .now() + 10) == .timedOut {
                    throw NSError(domain: "CommitGateBox", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for releaseSemaphore"])
                }
            }
            try operation()
        }
    }

    private func overwriteFileInPlace(at targetURL: URL, with sourceURL: URL) throws {
        let replacement = try Data(contentsOf: sourceURL)
        let beforeID = try targetURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let handle = try FileHandle(forUpdating: targetURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: replacement)
        try handle.truncate(atOffset: UInt64(replacement.count))
        try handle.synchronize()
        try handle.close()
        let afterID = try targetURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        if let b = beforeID as? NSObject, let a = afterID as? NSObject {
            #expect(b == a, "In-place overwrite unexpectedly changed file inode")
        }
    }

    private nonisolated final class MutexBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ initial: Value) {
            self.value = initial
        }
        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.withLock { body(&value) }
        }
    }

    private nonisolated final class BoundedBoolBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        private var waiter: CheckedContinuation<Bool, Never>?

        @discardableResult
        func resolve(_ outcome: Bool) -> Bool {
            let (won, cont): (Bool, CheckedContinuation<Bool, Never>?) = lock.withLock {
                guard value == nil else { return (false, nil) }
                value = outcome
                let c = waiter
                waiter = nil
                return (true, c)
            }
            cont?.resume(returning: outcome)
            return won
        }

        func awaitResult() async -> Bool {
            await withCheckedContinuation { cont in
                let immediate: Bool? = lock.withLock {
                    if let existing = value { return existing }
                    waiter = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        }
    }

    private nonisolated final class BoundedResultBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Result<Value, any Error>?
        private var didTimeOut = false
        private var waiter: CheckedContinuation<Result<Value, any Error>?, Never>?

        func resolveWorker(_ result: Result<Value, any Error>) {
            let cont: CheckedContinuation<Result<Value, any Error>?, Never>? = lock.withLock {
                guard outcome == nil && !didTimeOut else { return nil }
                outcome = result
                let c = waiter
                waiter = nil
                return c
            }
            cont?.resume(returning: result)
        }

        @discardableResult
        func resolveTimeout() -> Bool {
            let (won, cont): (Bool, CheckedContinuation<Result<Value, any Error>?, Never>?) = lock.withLock {
                guard outcome == nil && !didTimeOut else { return (false, nil) }
                didTimeOut = true
                let c = waiter
                waiter = nil
                return (true, c)
            }
            cont?.resume(returning: nil)
            return won
        }

        func awaitResult() async -> Result<Value, any Error>? {
            await withCheckedContinuation { cont in
                let immediate: (done: Bool, value: Result<Value, any Error>?) = lock.withLock {
                    if let outcome { return (true, outcome) }
                    if didTimeOut { return (true, nil) }
                    waiter = cont
                    return (false, nil)
                }
                if immediate.done {
                    cont.resume(returning: immediate.value)
                }
            }
        }
    }

    private nonisolated static func nanoseconds(for timeout: Duration) -> Int {
        let comps = timeout.components
        let nanosDouble = Double(comps.seconds) * 1_000_000_000.0 + Double(comps.attoseconds) / 1_000_000_000.0
        return max(1, Int(nanosDouble.rounded()))
    }

    @Sendable private func runThrowingTaskBounded<T: Sendable>(
        timeout: Duration = .seconds(5),
        onTimeoutClaimed: (@Sendable () -> Void)? = nil,
        body: @escaping @Sendable () async throws -> T
    ) async -> Result<T, any Error>? {
        let box = BoundedResultBox<T>()
        let worker = Task<Void, Never> {
            do {
                box.resolveWorker(.success(try await body()))
            } catch {
                box.resolveWorker(.failure(error))
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + .nanoseconds(Self.nanoseconds(for: timeout)))
        timer.setEventHandler {
            if box.resolveTimeout() {
                onTimeoutClaimed?()
                worker.cancel()
            }
        }
        timer.resume()
        let result = await box.awaitResult()
        timer.cancel()
        if result == nil {
            worker.cancel()
        }
        return result
    }

    @Sendable private func awaitVoidTaskBounded(
        _ task: Task<Void, Never>,
        timeout: Duration = .seconds(2),
        onTimeoutClaimed: (@Sendable () -> Void)? = nil
    ) async -> Bool {
        let box = BoundedBoolBox()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + .nanoseconds(Self.nanoseconds(for: timeout)))
        timer.setEventHandler {
            if box.resolve(false) {
                onTimeoutClaimed?()
                task.cancel()
            }
        }
        timer.resume()
        let observer = Task.detached {
            await task.value
            box.resolve(true)
        }
        let finished = await box.awaitResult()
        timer.cancel()
        observer.cancel()
        return finished
    }

    @Sendable private func awaitThrowingTaskBounded<T: Sendable>(
        _ task: Task<T, any Error>,
        timeout: Duration = .seconds(2),
        onTimeoutClaimed: (@Sendable () -> Void)? = nil
    ) async -> Result<T, any Error>? {
        let box = BoundedBoolBox()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + .nanoseconds(Self.nanoseconds(for: timeout)))
        timer.setEventHandler {
            if box.resolve(false) {
                onTimeoutClaimed?()
                task.cancel()
            }
        }
        timer.resume()
        let observer = Task.detached {
            _ = try? await task.value
            box.resolve(true)
        }
        let finished = await box.awaitResult()
        timer.cancel()
        observer.cancel()
        guard finished else { return nil }
        return await task.result
    }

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

    private func readWAVInt16Samples(at url: URL) throws -> [Int16] {
        let data = try Data(contentsOf: url)
        guard data.count >= 12,
              String(data: data.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: data.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            return []
        }
        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii)
            let rawSize = data.subdata(in: (offset + 4)..<(offset + 8)).withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
            }
            let payloadStart = offset + 8
            let chunkSize = Int(rawSize)
            if chunkID == "data" {
                let payloadEnd = min(data.count, payloadStart + chunkSize)
                guard payloadEnd > payloadStart else { return [] }
                let pcm = data.subdata(in: payloadStart..<payloadEnd)
                let count = pcm.count / MemoryLayout<Int16>.size
                return pcm.withUnsafeBytes { raw in
                    (0..<count).map {
                        Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Int16>.size, as: Int16.self))
                    }
                }
            }
            let paddedSize = (chunkSize + 1) & ~1
            offset = payloadStart + paddedSize
        }
        return []
    }

    private nonisolated final class CancelOrderProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Int, Never>?
        private var events: [String] = []
        private var cancelWaiters: [CheckedContinuation<Bool, Never>] = []
        private var finishedWaiters: [CheckedContinuation<Bool, Never>] = []
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var hasEntered = false
        private var resolved = false
        private var sawCancel = false
        private var workerFinished = false

        var didObserveCancel: Bool {
            lock.withLock { sawCancel }
        }

        var recordedEvents: [String] {
            lock.withLock { events }
        }

        func recordTimeoutClaim() {
            lock.withLock {
                events.append("timeoutClaim")
            }
        }

        func awaitEntered() async {
            await withCheckedContinuation { cont in
                let already: Bool = lock.withLock {
                    if hasEntered || sawCancel || resolved { return true }
                    enteredWaiters.append(cont)
                    return false
                }
                if already {
                    cont.resume()
                }
            }
        }

        func waitUntilResumed() async -> Int {
            defer { markWorkerFinished() }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    let (immediate, eWaiters): (Int?, [CheckedContinuation<Void, Never>]) = lock.withLock {
                        hasEntered = true
                        let ew = enteredWaiters
                        enteredWaiters.removeAll()
                        if sawCancel { return (999, ew) }
                        if resolved { return (-1, ew) }
                        self.cont = cont
                        return (nil, ew)
                    }
                    for w in eWaiters {
                        w.resume()
                    }
                    if let immediate {
                        cont.resume(returning: immediate)
                    }
                }
            } onCancel: {
                let (c, cWaiters): (CheckedContinuation<Int, Never>?, [CheckedContinuation<Bool, Never>]) = self.lock.withLock {
                    self.sawCancel = true
                    self.events.append("cancel")
                    let continuation: CheckedContinuation<Int, Never>?
                    if !self.resolved {
                        self.resolved = true
                        continuation = self.cont
                        self.cont = nil
                    } else {
                        continuation = nil
                    }
                    let cw = self.cancelWaiters
                    self.cancelWaiters.removeAll()
                    return (continuation, cw)
                }
                c?.resume(returning: 999)
                for w in cWaiters {
                    w.resume(returning: true)
                }
            }
        }

        private func markWorkerFinished() {
            let fWaiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
                workerFinished = true
                let fw = finishedWaiters
                finishedWaiters.removeAll()
                return fw
            }
            for w in fWaiters {
                w.resume(returning: true)
            }
        }

        func awaitCancelObserved(timeout: Duration = .milliseconds(500)) async -> Bool {
            await awaitFlag(isCancel: true, timeout: timeout)
        }

        func awaitWorkerFinished(timeout: Duration = .milliseconds(500)) async -> Bool {
            await awaitFlag(isCancel: false, timeout: timeout)
        }

        private func awaitFlag(isCancel: Bool, timeout: Duration) async -> Bool {
            await withCheckedContinuation { cont in
                let already: Bool = lock.withLock {
                    if isCancel ? sawCancel : workerFinished {
                        return true
                    }
                    if isCancel {
                        cancelWaiters.append(cont)
                    } else {
                        finishedWaiters.append(cont)
                    }
                    return false
                }
                if already {
                    cont.resume(returning: true)
                    return
                }
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                timer.schedule(deadline: .now() + .nanoseconds(PostFlightPipelineTests.nanoseconds(for: timeout)))
                timer.setEventHandler { [self] in
                    let timedOutWaiters: [CheckedContinuation<Bool, Never>] = self.lock.withLock {
                        if isCancel {
                            guard !self.sawCancel, !self.cancelWaiters.isEmpty else { return [] }
                            let list = self.cancelWaiters
                            self.cancelWaiters.removeAll()
                            return list
                        } else {
                            guard !self.workerFinished, !self.finishedWaiters.isEmpty else { return [] }
                            let list = self.finishedWaiters
                            self.finishedWaiters.removeAll()
                            return list
                        }
                    }
                    for w in timedOutWaiters {
                        w.resume(returning: false)
                    }
                    timer.cancel()
                }
                timer.resume()
            }
        }

        func releaseFallback() {
            let c: CheckedContinuation<Int, Never>? = lock.withLock {
                guard !resolved else { return nil }
                resolved = true
                let continuation = cont
                cont = nil
                return continuation
            }
            c?.resume(returning: -1)
        }
    }

    @Test func boundedTimeoutHelpersClaimTimeoutBeforeCancelAndWAVParserIgnoresMetadataChunks() async throws {
        let voidProbe = CancelOrderProbe()
        defer { voidProbe.releaseFallback() }
        let cancelOnlyVoidTask = Task<Void, Never> {
            _ = await voidProbe.waitUntilResumed()
        }
        #expect(await awaitVoidTaskBounded(
            cancelOnlyVoidTask,
            timeout: .milliseconds(30),
            onTimeoutClaimed: { voidProbe.recordTimeoutClaim() }
        ) == false)
        #expect(await voidProbe.awaitCancelObserved())
        #expect(voidProbe.didObserveCancel)
        #expect(await voidProbe.awaitWorkerFinished())
        #expect(voidProbe.recordedEvents == ["timeoutClaim", "cancel"])

        let throwingProbe = CancelOrderProbe()
        defer { throwingProbe.releaseFallback() }
        let cancelOnlyThrowingTask = Task<Int, any Error> {
            return await throwingProbe.waitUntilResumed()
        }
        let throwingBoundedOutcome = await awaitThrowingTaskBounded(
            cancelOnlyThrowingTask,
            timeout: .milliseconds(30),
            onTimeoutClaimed: { throwingProbe.recordTimeoutClaim() }
        )
        #expect(throwingBoundedOutcome == nil)
        #expect(await throwingProbe.awaitCancelObserved())
        #expect(throwingProbe.didObserveCancel)
        #expect(await throwingProbe.awaitWorkerFinished())
        #expect(throwingProbe.recordedEvents == ["timeoutClaim", "cancel"])

        let runProbe = CancelOrderProbe()
        defer { runProbe.releaseFallback() }
        let cancelOnlyRunBounded = await runThrowingTaskBounded(
            timeout: .milliseconds(30),
            onTimeoutClaimed: { runProbe.recordTimeoutClaim() }
        ) {
            return await runProbe.waitUntilResumed()
        }
        #expect(cancelOnlyRunBounded == nil)
        #expect(await runProbe.awaitCancelObserved())
        #expect(runProbe.didObserveCancel)
        #expect(await runProbe.awaitWorkerFinished())
        #expect(runProbe.recordedEvents == ["timeoutClaim", "cancel"])

        // Control: reversing order (cancel before claim) produces ["cancel", "timeoutClaim"], not ["timeoutClaim", "cancel"]
        let reversedProbe = CancelOrderProbe()
        defer { reversedProbe.releaseFallback() }
        let reversedTask = Task<Void, Never> {
            _ = await reversedProbe.waitUntilResumed()
        }
        await reversedProbe.awaitEntered()
        reversedTask.cancel()
        reversedProbe.recordTimeoutClaim()
        #expect(await reversedProbe.awaitCancelObserved())
        #expect(await reversedProbe.awaitWorkerFinished())
        #expect(reversedProbe.recordedEvents == ["cancel", "timeoutClaim"])

        // Silent WAV with leading JUNK chunk before data AND trailing LIST metadata chunk after data
        let dir = try makeTempDir("wav-meta-chunks")
        defer { try? FileManager.default.removeItem(at: dir) }
        let metaPayload = Data("METADATA_NONZERO".utf8)
        let pcmByteCount = 32
        func le32(_ v: UInt32) -> Data {
            var x = v.littleEndian
            return Data(bytes: &x, count: 4)
        }
        func le16(_ v: UInt16) -> Data {
            var x = v.littleEndian
            return Data(bytes: &x, count: 2)
        }
        var body = Data("WAVE".utf8)
        body.append(Data("fmt ".utf8))
        body.append(le32(16))
        body.append(le16(1))
        body.append(le16(1))
        body.append(le32(16_000))
        body.append(le32(32_000))
        body.append(le16(2))
        body.append(le16(16))
        body.append(Data("JUNK".utf8))
        body.append(le32(UInt32(metaPayload.count)))
        body.append(metaPayload)
        body.append(Data("data".utf8))
        body.append(le32(UInt32(pcmByteCount)))
        body.append(Data(count: pcmByteCount))
        body.append(Data("LIST".utf8))
        body.append(le32(UInt32(metaPayload.count)))
        body.append(metaPayload)
        var wavBytes = Data("RIFF".utf8)
        wavBytes.append(le32(UInt32(body.count)))
        wavBytes.append(body)
        let metaWAVURL = dir.appendingPathComponent("silent-with-metadata.wav")
        try wavBytes.write(to: metaWAVURL)
        let parsedSamples = try readWAVInt16Samples(at: metaWAVURL)
        #expect(parsedSamples.count == 16)
        #expect(parsedSamples.allSatisfy { $0 == 0 })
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

        // Unequal length with identical pilot cue favors earlier speaker when speaker 0 has extra neutral words (proves not "pick last")
        let earlierLongerSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Roger loud and clear sir", confidence: 0.9, audioStartTime: 0.5, audioEndTime: 1.5, flightPhase: "takeoff"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.9, audioStartTime: 5.2, audioEndTime: 8.5, flightPhase: "departure"),
        ]
        let earlierWins = mapper.mapSpeakers(diarizationSegments: diarSegments, transcriptSegments: earlierLongerSegs)
        #expect(earlierWins[0] == .pilot)
        #expect(earlierWins[1] == .unknown)

        // Swapped equal-cue IDs: speaker 2 has longer text than speaker 0 -> higher-ID speaker 2 must win (proves length beats lowest-ID)
        let swappedIDsDiar = [
            DiarizationSegment(speakerID: 2, startTime: 0, endTime: 4, confidence: 0.92),
            DiarizationSegment(speakerID: 0, startTime: 5, endTime: 9, confidence: 0.90),
        ]
        let swappedWins = mapper.mapSpeakers(diarizationSegments: swappedIDsDiar, transcriptSegments: earlierLongerSegs)
        #expect(swappedWins[2] == .pilot)
        #expect(swappedWins[0] == .unknown)

        // Exact text-length tie between two pilot-like speakers deterministically picks lowest speakerID in BOTH orderings
        let tieSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Roger wilco", confidence: 0.9, audioStartTime: 0.2, audioEndTime: 1.8, flightPhase: "cruise"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger wilco", confidence: 0.9, audioStartTime: 3.2, audioEndTime: 4.8, flightPhase: "cruise"),
        ]
        let tieFixtures = [
            [
                DiarizationSegment(speakerID: 3, startTime: 0, endTime: 2, confidence: 0.9),
                DiarizationSegment(speakerID: 1, startTime: 3, endTime: 5, confidence: 0.9),
            ],
            [
                DiarizationSegment(speakerID: 1, startTime: 0, endTime: 2, confidence: 0.9),
                DiarizationSegment(speakerID: 3, startTime: 3, endTime: 5, confidence: 0.9),
            ],
        ]
        for tieDiar in tieFixtures {
            for orderedDiar in [tieDiar, Array(tieDiar.reversed())] {
                let tieMap = mapper.mapSpeakers(diarizationSegments: orderedDiar, transcriptSegments: tieSegs)
                #expect(tieMap[1] == .pilot)
                #expect(tieMap[3] == .unknown)
            }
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

        // Splitting speaker 0's interval into multiple overlapping segments must NOT double-count its text
        let splitDiarSegments = [
            DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 1.0, confidence: 0.92),
            DiarizationSegment(speakerID: 0, startTime: 1.0, endTime: 4.0, confidence: 0.92),
            DiarizationSegment(speakerID: 1, startTime: 5.0, endTime: 9.0, confidence: 0.90),
            DiarizationSegment(speakerID: 2, startTime: 10.0, endTime: 13.0, confidence: 0.88),
        ]
        let splitResolved = mapper.mapSpeakers(diarizationSegments: splitDiarSegments, transcriptSegments: transcripts)
        #expect(splitResolved[1] == .pilot)
        #expect(splitResolved[0] == .unknown)
        #expect(splitResolved[2] == .atc)

        let splitAnnotated = mapper.applySpeakerMapping(
            segments: transcripts,
            diarization: DiarizationResult(
                segments: splitDiarSegments,
                processingDuration: 0.1,
                providerName: "Split Interval Diarizer",
                usedFallback: false
            )
        )
        try #require(splitAnnotated.count == 3)
        #expect(splitAnnotated[0].speaker == SpeakerRole.unknown.rawValue)
        #expect(splitAnnotated[1].speaker == SpeakerRole.pilot.rawValue)
        #expect(splitAnnotated[2].speaker == SpeakerRole.atc.rawValue)

        // Competing neighbor: speaker 0 has tiny 0.1s overlap and speaker 1 has 3.9s overlap on "Roger".
        // mapSpeakers MUST NOT grant "Roger" to speaker 0; both mapSpeakers & applySpeakerMapping pick speaker 1 = .pilot.
        let rogerSeg = TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.95, audioStartTime: 0.0, audioEndTime: 4.0, flightPhase: "cruise")
        let neighborDiar = [
            DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 0.1, confidence: 0.9),
            DiarizationSegment(speakerID: 1, startTime: 0.1, endTime: 4.0, confidence: 0.9),
        ]
        let neighborMap = mapper.mapSpeakers(diarizationSegments: neighborDiar, transcriptSegments: [rogerSeg])
        #expect(neighborMap[1] == .pilot)
        #expect(neighborMap[0] == .unknown)
        let neighborAnnotated = mapper.applySpeakerMapping(
            segments: [rogerSeg],
            diarization: DiarizationResult(segments: neighborDiar, processingDuration: 0.01, providerName: "Neighbor", usedFallback: false)
        )
        try #require(neighborAnnotated.count == 1)
        #expect(neighborAnnotated[0].speaker == SpeakerRole.pilot.rawValue)
        #expect(RadioScoreCalculator().score(segments: neighborAnnotated).pilotSegmentCount == 1)

        // Duplicate-counting reversal check: "Roger" (len 5) overlapped by 3 intervals of speaker 0 (15 if triple-counted) vs "Roger wilco" (len 11) for speaker 1
        let dupCountSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.9, audioStartTime: 0.0, audioEndTime: 3.0, flightPhase: "cruise"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger wilco", confidence: 0.9, audioStartTime: 5.0, audioEndTime: 9.0, flightPhase: "cruise"),
        ]
        let dupCountDiar = [
            DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 1.0, confidence: 0.9),
            DiarizationSegment(speakerID: 0, startTime: 1.0, endTime: 2.0, confidence: 0.9),
            DiarizationSegment(speakerID: 0, startTime: 2.0, endTime: 3.0, confidence: 0.9),
            DiarizationSegment(speakerID: 1, startTime: 5.0, endTime: 9.0, confidence: 0.9),
        ]
        let dupCountMap = mapper.mapSpeakers(diarizationSegments: dupCountDiar, transcriptSegments: dupCountSegs)
        #expect(dupCountMap[1] == .pilot)
        #expect(dupCountMap[0] == .unknown)

        // Overlapping windows for speaker 0 ([0, 1.5] + [0.5, 1.5] = 1.5s union, 2.5s naive sum) must lose to speaker 1 ([1.5, 3.5] = 2.0s)
        let overlappingDiar = [
            DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 1.5, confidence: 0.9),
            DiarizationSegment(speakerID: 0, startTime: 0.5, endTime: 1.5, confidence: 0.9),
            DiarizationSegment(speakerID: 1, startTime: 1.5, endTime: 3.5, confidence: 0.9),
        ]
        let unionMap = mapper.mapSpeakers(diarizationSegments: overlappingDiar, transcriptSegments: [rogerSeg])
        #expect(unionMap[1] == .pilot)
        #expect(unionMap[0] == .unknown)
        let unionAnnotated = mapper.applySpeakerMapping(
            segments: [rogerSeg],
            diarization: DiarizationResult(segments: overlappingDiar, processingDuration: 0.01, providerName: "Union", usedFallback: false)
        )
        try #require(unionAnnotated.count == 1)
        #expect(unionAnnotated[0].speaker == SpeakerRole.pilot.rawValue)

        // Disjoint intervals summed for speaker 1 ([0, 1] + [2.5, 4] = 2.5s, max single 1.5s) beat speaker 0 ([1.0, 2.6] = 1.6s)
        let disjointDiar = [
            DiarizationSegment(speakerID: 0, startTime: 1.0, endTime: 2.6, confidence: 0.9),
            DiarizationSegment(speakerID: 1, startTime: 0.0, endTime: 1.0, confidence: 0.9),
            DiarizationSegment(speakerID: 1, startTime: 2.5, endTime: 4.0, confidence: 0.9),
        ]
        let disjointMap = mapper.mapSpeakers(diarizationSegments: disjointDiar, transcriptSegments: [rogerSeg])
        #expect(disjointMap[1] == .pilot)
        #expect(disjointMap[0] == .unknown)
        let disjointAnnotated = mapper.applySpeakerMapping(
            segments: [rogerSeg],
            diarization: DiarizationResult(segments: disjointDiar, processingDuration: 0.01, providerName: "Disjoint", usedFallback: false)
        )
        try #require(disjointAnnotated.count == 1)
        #expect(disjointAnnotated[0].speaker == SpeakerRole.pilot.rawValue)

        // R32: Distinct explicit aircraft callsigns on consecutive ATC instructions must keep .atc attribution,
        // while matching/implicit readbacks still resolve [.atc, .pilot] on the fallback path.
        let fallbackDiar = DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        let twoAircraftSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "N456CD, maintain 6000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
        ]
        let mappedTwoAircraft = mapper.applySpeakerMapping(segments: twoAircraftSegs, diarization: fallbackDiar)
        #expect(mappedTwoAircraft.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.atc.rawValue])
        #expect(RadioScoreCalculator().score(segments: mappedTwoAircraft).readbackAccuracyScore == nil)

        let spokenCallsignSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Skyhawk 734SP, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Skyhawk 892AB, maintain 6000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
        ]
        #expect(mapper.applySpeakerMapping(segments: spokenCallsignSegs, diarization: fallbackDiar).map(\.speaker)
            == [SpeakerRole.atc.rawValue, SpeakerRole.atc.rawValue])

        let wrongAltitudeReadbackSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 6000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
        ]
        let mappedWrongAlt = mapper.applySpeakerMapping(segments: wrongAltitudeReadbackSegs, diarization: fallbackDiar)
        #expect(mappedWrongAlt.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(RadioScoreCalculator().score(segments: mappedWrongAlt).readbackAccuracyScore == 0.0)

        let matchingCallsignReadbackSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Skyhawk 123AB, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
        ]
        let mappedMatchedCallsign = mapper.applySpeakerMapping(segments: matchingCallsignReadbackSegs, diarization: fallbackDiar)
        #expect(mappedMatchedCallsign.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(RadioScoreCalculator().score(segments: mappedMatchedCallsign).readbackAccuracyScore == 100.0)

        // Identical verb wording ("maintaining 5000"), changing ONLY the explicit callsign
        let identicalVerbMismatchSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Skyhawk 456CD, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
        ]
        let mappedIdenticalVerbMismatch = mapper.applySpeakerMapping(segments: identicalVerbMismatchSegs, diarization: fallbackDiar)
        #expect(mappedIdenticalVerbMismatch.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.unknown.rawValue])
        #expect(RadioScoreCalculator().score(segments: mappedIdenticalVerbMismatch).readbackAccuracyScore == nil)

        // Abbreviated GA callsign suffix matching preceding full callsign still attributes as readback (.pilot)
        let abbreviatedMatchSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Skyhawk 3AB, maintain 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
        ]
        let mappedAbbreviatedMatch = mapper.applySpeakerMapping(segments: abbreviatedMatchSegs, diarization: fallbackDiar)
        #expect(mappedAbbreviatedMatch.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(RadioScoreCalculator().score(segments: mappedAbbreviatedMatch).readbackAccuracyScore == 100.0)

        let abbreviatedMismatchSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Skyhawk 4CD, maintain 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
        ]
        let mappedAbbreviatedMismatch = mapper.applySpeakerMapping(segments: abbreviatedMismatchSegs, diarization: fallbackDiar)
        #expect(mappedAbbreviatedMismatch.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.atc.rawValue])
        #expect(RadioScoreCalculator().score(segments: mappedAbbreviatedMismatch).readbackAccuracyScore == nil)

        // R34: Explicit N-prefix on type registration ("Skyhawk N3AB") must conflict with "N123AB" (unlike abbreviated "Skyhawk 3AB")
        #expect(SpeakerMapper.hasConflictingExplicitCallsigns(atcText: "N123AB, maintain 5000", replyText: "Skyhawk N3AB, maintaining 5000") == true)
        #expect(SpeakerMapper.hasConflictingExplicitCallsigns(atcText: "N123AB, maintain 5000", replyText: "Skyhawk 3AB, maintaining 5000") == false)
        let explicitNPilotConflictSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000, Skyhawk N3AB", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 6000, Skyhawk 3AB", confidence: 0.95, audioStartTime: 6, audioEndTime: 8, flightPhase: "climb", speaker: "pilot"),
        ]
        #expect(RadioScoreCalculator().calculateReadbackAccuracy(segments: explicitNPilotConflictSegs) == 0.0)

        // R34: Unrelated explicit pilot turn does not clear pending ATC clearance during fallback speaker mapping
        let threeTurnPendingATCSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, N456CD", confidence: 0.95, audioStartTime: 3, audioEndTime: 4, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, Skyhawk 3AB", confidence: 0.95, audioStartTime: 5, audioEndTime: 7, flightPhase: "climb"),
        ]
        let mappedThreeTurn = mapper.applySpeakerMapping(segments: threeTurnPendingATCSegs, diarization: fallbackDiar)
        #expect(mappedThreeTurn.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue, SpeakerRole.pilot.rawValue])
        #expect(RadioScoreCalculator().score(segments: mappedThreeTurn).readbackAccuracyScore == 100.0)

        // R35: Diarized .unknown turn with conflicting callsign leaves pending ATC clearance active for fallback readback
        let diarMixedConflictSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, climb and maintain 5000", confidence: 0.95, audioStartTime: 0.0, audioEndTime: 2.0, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Skyhawk 456CD, maintaining 6000", confidence: 0.95, audioStartTime: 3.0, audioEndTime: 5.0, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 6.0, audioEndTime: 8.0, flightPhase: "climb"),
        ]
        let diarMixedConflictDiar = DiarizationResult(
            segments: [
                DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 2.0, confidence: 0.95),
                DiarizationSegment(speakerID: 1, startTime: 3.0, endTime: 5.0, confidence: 0.95),
            ],
            processingDuration: 0.05,
            providerName: "MockDiarizer",
            usedFallback: false
        )
        let mappedDiarUnknownConflict = mapper.applySpeakerMapping(segments: diarMixedConflictSegs, diarization: diarMixedConflictDiar)
        #expect(mappedDiarUnknownConflict.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.unknown.rawValue, SpeakerRole.pilot.rawValue])
        #expect(RadioScoreCalculator().score(segments: mappedDiarUnknownConflict).readbackAccuracyScore == 100.0)

        // Control: diarized .unknown without conflicting callsign clears pending ATC clearance
        let diarMixedNeutralSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, climb and maintain 5000", confidence: 0.95, audioStartTime: 0.0, audioEndTime: 2.0, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Background cabin noise", confidence: 0.95, audioStartTime: 3.0, audioEndTime: 4.0, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 5.0, audioEndTime: 7.0, flightPhase: "climb"),
        ]
        let mappedDiarUnknownNeutral = mapper.applySpeakerMapping(segments: diarMixedNeutralSegs, diarization: diarMixedConflictDiar)
        #expect(mappedDiarUnknownNeutral.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.unknown.rawValue, SpeakerRole.atc.rawValue])

        // R35: Valid single-digit US tail numbers (N1, N2, November 1, November 2) participate in callsign matching; N0 excluded
        #expect(SpeakerMapper.extractNormalizedCallsigns(in: "N1, climb and maintain 5000") == [.gaFull("1")])
        #expect(SpeakerMapper.extractNormalizedCallsigns(in: "November 2, roger") == [.gaFull("2")])
        #expect(SpeakerMapper.extractNormalizedCallsigns(in: "N0, roger").isEmpty)
        #expect(SpeakerMapper.hasConflictingExplicitCallsigns(atcText: "N1, maintain 5000", replyText: "N2, maintaining 5000") == true)
        #expect(SpeakerMapper.hasConflictingExplicitCallsigns(atcText: "N1, maintain 5000", replyText: "November 1, maintaining 5000") == false)
        #expect(RadioScoreCalculator().calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "N1, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000, N2", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == nil)
    }

    @Test func radioScoreCalculatorDimensionsAndNilSemantics() throws {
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
        let brevityClean = try #require(calc.calculateBrevity(segments: [cleanPilot]))
        #expect(brevityClean == 100.0)
        let uhPrefixedPilot = TranscriptSegmentRecord(
            flightID: flightID,
            text: "Uh, roger heading 270 N81234",
            confidence: 0.95,
            audioStartTime: 0,
            audioEndTime: 2,
            flightPhase: "departure",
            speaker: SpeakerRole.pilot.rawValue
        )
        let brevityWithUhPrefix = try #require(calc.calculateBrevity(segments: [uhPrefixedPilot]))
        #expect(brevityWithUhPrefix < brevityClean)
        let cleanPilotWithoutTail = TranscriptSegmentRecord(
            flightID: flightID,
            text: "Roger heading 270",
            confidence: 0.95,
            audioStartTime: 0,
            audioEndTime: 2,
            flightPhase: "departure",
            speaker: SpeakerRole.pilot.rawValue
        )
        let pWithTail = calc.calculatePhraseology(segments: [cleanPilot], ownAircraftTail: "N81234")
        let pWithoutTail = calc.calculatePhraseology(segments: [cleanPilotWithoutTail], ownAircraftTail: "N81234")
        #expect(pWithTail != nil && pWithoutTail != nil && pWithTail! > pWithoutTail!)
        #expect(calc.calculatePhraseology(segments: [cleanPilot], ownAircraftTail: "N999ZZ") == nil)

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
            text: "Left heading 270 roger N81234",
            confidence: 0.95,
            audioStartTime: 15,
            audioEndTime: 18,
            flightPhase: "departure",
            speaker: SpeakerRole.pilot.rawValue
        )
        let partialAcc = try #require(calc.calculateReadbackAccuracy(segments: [atcClearance, partialReadback]))
        #expect(abs(partialAcc - (100.0 / 3.0)) < 0.5)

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

        let punctuatedFreq = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Over to 124.7.", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ])
        #expect(punctuatedFreq == 100.0)

        let upperAirbandWrongFreq = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, contact approach 132.45", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, over to 133.45.", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ])
        #expect(upperAirbandWrongFreq == 50.0)

        let threeDigitFracExact = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, contact tower 124.725", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, tower 124.725.", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ])
        #expect(threeDigitFracExact == 100.0)

        let threeDigitFracWrong = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, contact tower 124.725", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, tower 124.750.", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ])
        #expect(threeDigitFracWrong == 50.0)

        // Equivalent decimal spellings (124.7 <-> 124.700) match in both directions
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Over to 124.700.", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.700", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Over to 124.7.", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)

        // Exact VHF airband upper limit: 136.975 accepted, 136.976 & 136.999 excluded
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, contact 136.975", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, contact 136.976", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, contact 136.999", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)

        // Complete altitude token matching: decimals must not bleed into altitude credit
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 3500", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Over to 122.3500", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 3500", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 3500.5", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 3500", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 3500.", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // Phraseology frequency scoring: equivalent spellings score equally, out-of-band scores baseline 50.0
        let pFreqShort = calc.calculatePhraseology(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "pilot")
        ])
        let pFreqPadded = calc.calculatePhraseology(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact 124.700", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "pilot")
        ])
        let pValidFreq = calc.calculatePhraseology(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact 136.975", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "pilot")
        ])
        let pOutOfBandFreq = calc.calculatePhraseology(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact 136.976", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "pilot")
        ])
        #expect(pFreqShort == 55.0)
        #expect(pFreqPadded == 55.0)
        #expect(pValidFreq == 55.0)
        #expect(pOutOfBandFreq == 50.0)

        // ATC decimal prefix must NOT extract incomplete altitude; sentence-final period MUST still extract; attached unit MHz must score baseline 50.0
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 3500.5", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 3500.", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 3500.", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, maintaining 3500.", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculatePhraseology(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact 136.976MHz", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "pilot")
        ]) == 50.0)

        // In-band frequency with attached MHz unit extracts properly in both readback & phraseology
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, contact 124.725MHz", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, contact 124.725MHz", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, over to 124.725", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculatePhraseology(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact 124.725MHz", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "pilot")
        ]) == 55.0)

        // Heading turn direction must match when specified; opposite or omitted direction gets 0%
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn left heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "departure", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Turn left heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "departure", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn left heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "departure", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Turn right heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "departure", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn left heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "departure", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "departure", speaker: "pilot"),
        ]) == 0.0)

        // Spoken vs abbreviated runway L/R/C qualifiers normalize equivalently and preserve instruction action
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 left", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27L", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27L", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 left", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27L", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 right", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 left", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 right", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 right", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27R", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27R", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 right", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 center", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27C", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27C", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 center", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27C", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27 right", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 0.0)

        // Runway actions must match: Hold short vs Cross must get 0% credit
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Holding short of runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)

        // Fallback speaker classification must label acknowledged readback ("Roger, climb and maintain 3500") as .pilot
        let fallbackReadbackSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 3500", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, climb and maintain 3500", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
        ]
        let mappedFallback = SpeakerMapper().applySpeakerMapping(
            segments: fallbackReadbackSegs,
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedFallback.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: mappedFallback) == 100.0)

        // Runway-first clearances bind trailing action and reject opposite action readbacks
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Runway 27, cleared for takeoff", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "takeoff", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Runway 27, cleared to land", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "takeoff", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Runway 27, cleared for takeoff", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "takeoff", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared for takeoff runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "takeoff", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Runway 27, cleared for takeoff", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "takeoff", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Runway 27, cleared for takeoff", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "takeoff", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, hold short of runway 36", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, holding short of runway 36", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, hold short of runway 36", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, hold short of runway 36", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 27, crossing runway 36", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        // Leading-zero runway equivalence across numeric and L/R/C side forms
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 09 left", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, holding short of runway 9 left", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 09L", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Holding short of runway 9 left", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 9", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 09", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        // Spaced single-letter runway suffixes (e.g. "09 L" vs "09 R") and trailing action keyword guard ("09, line up...")
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 09 L", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Holding short of runway 09 R", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 09 L", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Holding short of runway 9 left", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 09 L, correction, 09 R", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Holding short of runway 09 R", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 09 L, correction, 09 R", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Holding short of runway 09 L", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Runway 09 line up and wait", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "takeoff", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Line up and wait runway 9", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "takeoff", speaker: "pilot"),
        ]) == 100.0)
        // Explicit callsign mismatch during readback pairing skips wrong-aircraft .pilot segment and pairs with matching aircraft
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000, N456CD", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == nil)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000, N456CD", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 6000, N123AB", confidence: 0.95, audioStartTime: 6, audioEndTime: 8, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 6000, N456CD", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000, Skyhawk 3AB", confidence: 0.95, audioStartTime: 6, audioEndTime: 8, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // R34: Airline flight number ("United 5000") must not satisfy altitude readback ("maintain 5000")
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "United 5000, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, United 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "United 5000, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 5000, United 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // Explicit refusal on fallback path must retain .pilot label without earning readback credit
        let refusalSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to cross runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
        ]
        let mappedRefusal = SpeakerMapper().applySpeakerMapping(
            segments: refusalSegs,
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedRefusal.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedRefusal).readbackAccuracyScore == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn right heading 270, climb and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Right heading 270, unable 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)

        // Comma-after-unable must also deny credit over full altitude phrases ("Unable, maintain 5000", etc.)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable, maintain 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable, climb to 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain flight level 240", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable, maintain flight level 240", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Fallback attribution for "Negative, cannot cross runway 27" must retain .pilot label and 0.0 readback score
        let negRefusalSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
            TranscriptSegmentRecord(flightID: flightID, text: "Negative, cannot cross runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
        ]
        let mappedNegRefusal = SpeakerMapper().applySpeakerMapping(
            segments: negRefusalSegs,
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedNegRefusal.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedNegRefusal).readbackAccuracyScore == 0.0)

        // Prohibited ATC instruction ("Do not cross runway 27") must give 0% for affirmative crossing and 100% for refusal
        let prohibitSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
        ]
        let mappedProhibitBad = SpeakerMapper().applySpeakerMapping(
            segments: prohibitSegs,
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedProhibitBad.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedProhibitBad).readbackAccuracyScore == 0.0)
        let prohibitGoodSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
            TranscriptSegmentRecord(flightID: flightID, text: "Will not cross runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
        ]
        let mappedProhibitGood = SpeakerMapper().applySpeakerMapping(
            segments: prohibitGoodSegs,
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedProhibitGood.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedProhibitGood).readbackAccuracyScore == 100.0)

        // Denied landing clearance ("Not cleared to land runway 27") must give 0% for affirmative landing readback and 100% for echoing denial
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Not cleared to land runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared to land runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Not cleared to land runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Not cleared to land runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)

        // Pilot self-correction retracts earlier same-kind mention while preserving unaffected clearance kinds
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 27, correction, holding short of runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 27, correction, holding short of runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn right heading 270, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Right heading 270, maintain 4000, correction, maintain 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        // Sequential two-marker correction must keep first runway retraction retracted even when last correction updates altitude
        let seqCorrectionPilot = "Roger, crossing runway 27, correction, holding short of runway 27, maintain 4000, correction, maintain 5000"
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: seqCorrectionPilot, confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: seqCorrectionPilot, confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: seqCorrectionPilot, confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        // Cross-kind correction isolation: heading correction must not erase altitude; squawk correction must not erase altitude; altitude correction must not erase squawk
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, turn right heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000, right heading 260, correction, right heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, squawk 1200", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 5000, squawk 1201, correction, squawk 1200", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1200, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1200, maintaining 4000, correction, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // Pilot request/query must not earn affirmative readback credit via fallback path
        let reqCrossingSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
            TranscriptSegmentRecord(flightID: flightID, text: "Request permission to cross runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
        ]
        let mappedReqCrossing = SpeakerMapper().applySpeakerMapping(
            segments: reqCrossingSegs,
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedReqCrossing.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: mappedReqCrossing) == 0.0)

        // Interrogative landing question via fallback path must label .pilot and earn 0% credit
        let questionLandingSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, are we cleared to land runway 27?", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing"),
        ]
        let mappedQuestionLanding = SpeakerMapper().applySpeakerMapping(
            segments: questionLandingSegs,
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedQuestionLanding.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedQuestionLanding).readbackAccuracyScore == 0.0)

        // Bare numeric squawk corrections inherit preceding clearance kind in both directions
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1200", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, squawk 1200, correction, 1201", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1200", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, squawk 1201, correction, 1200", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, squawk 1200", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000, squawk 1201, correction, 1200", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // ATC-side corrections resolve before forming expected tokens
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 4000, correction, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 4000, correction, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 4000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Multi-runway correction preserves independent valid runway readbacks and still requires crossing runway 27
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, hold short of runway 36", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 27, holding short of runway 35, correction, holding short of runway 36", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, hold short of runway 36", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Holding short of runway 35, correction, holding short of runway 36", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 50.0)
        // Retracted runway 35 earns zero credit even when ATC instructed hold short of runway 35
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, hold short of runway 35", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 27, holding short of runway 35, correction, holding short of runway 36", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 50.0)

        // Interrogative question on prohibited runway action must earn 0% via fallback path (while explicit refusal keeps 100%)
        let prohibitQuestionSegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, are we not cleared to cross runway 27?", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
        ]
        let mappedProhibitQuestion = SpeakerMapper().applySpeakerMapping(
            segments: prohibitQuestionSegs,
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedProhibitQuestion.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedProhibitQuestion).readbackAccuracyScore == 0.0)

        // ATC flight-level bare numeric correction preserves governing altitude instruction
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain flight level 240, correction, 250", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain flight level 240, correction, 250", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, flight level 240", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain flight level 240, correction, 250", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, flight level 250", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // Bare runway designator correction carries preceding action on BOTH ATC and pilot correction paths
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared to land runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared to land runway 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared to land runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared to land runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)

        // Prohibited bare runway corrections preserve negative polarity (explicit speakers AND fallback SpeakerMapper)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, will not cross runway 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        let mappedProhibitCorrectedViolation = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedProhibitCorrectedViolation.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedProhibitCorrectedViolation).readbackAccuracyScore == 0.0)

        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Not cleared to land runway 27, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared to land runway 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Not cleared to land runway 27, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, not cleared to land runway 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)

        // Pilot-side refused bare runway corrections keep refusal semantics
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, unable to cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, unable to cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)

        // FL-abbreviated flight-level clearances and corrections canonicalize cleanly
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain flight level 240, correction, FL250", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, flight level 240", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain flight level 240, correction, FL250", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, FL250", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain FL250", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintain flight level 250", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain FL250", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintain FL240", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Comma-separated refusal & request openers preserve sentence polarity across bare runway corrections (via SpeakerMapper fallback)
        let mappedCommaRefusalRunway = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
                TranscriptSegmentRecord(flightID: flightID, text: "Unable, cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedCommaRefusalRunway.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedCommaRefusalRunway).readbackAccuracyScore == 0.0)

        let mappedCommaRequestRunway = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
                TranscriptSegmentRecord(flightID: flightID, text: "Request, cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedCommaRequestRunway.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedCommaRequestRunway).readbackAccuracyScore == 0.0)

        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable, cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)

        // Refusal & request context preserved across FL, squawk, heading, and altitude bare corrections
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain FL250", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain FL240, correction, FL250", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain FL250", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintain FL240, correction, FL250", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain FL250", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain FL240, correction, 250", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain FL250", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintain FL240, correction, 250", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1200", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable squawk 1201, correction, 1200", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1200", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, squawk 1201, correction, 1200", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn right heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable turn right heading 260, correction, 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn right heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, turn right heading 260, correction, 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Request maintain 4000, correction, 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintain 4000, correction, 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // Comma-separated runway action ("Runway 27, cleared for takeoff, correction, 28") resolves across the comma via SpeakerMapper fallback
        let mappedRunwayFirstWrong = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Runway 27, cleared for takeoff, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "takeoff"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared for takeoff runway 27", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "takeoff"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedRunwayFirstWrong.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedRunwayFirstWrong).readbackAccuracyScore == 0.0)

        let mappedRunwayFirstRight = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Runway 27, cleared for takeoff, correction, 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "takeoff"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared for takeoff runway 28", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "takeoff"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(mappedRunwayFirstRight.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: mappedRunwayFirstRight).readbackAccuracyScore == 100.0)

        // Thousands-separator comma ("maintain 4,000, correction, 5000") normalizes before clause splitting
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 4,000, correction, 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 4,000, correction, 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, maintain 4,000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 4,000, correction, 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, maintain 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 4,000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 4000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 4000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 4,000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // Corrected negative query ("confirm we should not...") keeps 0%, while negative commitment ("will not...") keeps 100%
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, confirm we should not cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, will not cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)
        let fallbackCorrectedNegStatement = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, will not cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(fallbackCorrectedNegStatement.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: fallbackCorrectedNegStatement).readbackAccuracyScore == 100.0)

        // Clause-scoped heading correction must NOT let a later runway instruction retract an earlier unrelated runway instruction
        let partialMixedScore = calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, fly heading 260, correction, 270, hold short of runway 36", confidence: 0.95, audioStartTime: 0, audioEndTime: 4, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, holding short of runway 36", confidence: 0.95, audioStartTime: 5, audioEndTime: 8, flightPhase: "taxi", speaker: "pilot"),
        ])
        #expect(abs((partialMixedScore ?? -1) - (200.0 / 3.0)) < 0.01)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 27, fly heading 260, correction, 270, hold short of runway 36", confidence: 0.95, audioStartTime: 0, audioEndTime: 4, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, crossing runway 27, heading 270, holding short of runway 36", confidence: 0.95, audioStartTime: 5, audioEndTime: 8, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)

        // 3-digit ATC altitudes ("maintain 900 feet") are tokenized while airspeeds ("maintain 180 knots") are ignored
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 900 feet", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 900 feet", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, maintaining 900 feet", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 180 knots", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.95, audioStartTime: 3, audioEndTime: 4, flightPhase: "approach", speaker: "pilot"),
        ]) == nil)

        // Both explicit AND bare corrected negative questions score 0% via SpeakerMapper fallback, while statement keeps 100%
        let explicitNegQuestion = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, confirm we should not cross runway 27, correction, do not cross runway 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 6, flightPhase: "taxi"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(explicitNegQuestion.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: explicitNegQuestion).readbackAccuracyScore == 0.0)

        let bareNegQuestion = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, confirm we should not cross runway 27, correction, 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 6, flightPhase: "taxi"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(bareNegQuestion.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: bareNegQuestion).readbackAccuracyScore == 0.0)

        let negStatement = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Do not cross runway 28", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, will not cross runway 28", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi"),
            ],
            diarization: DiarizationResult(segments: [], processingDuration: 0, providerName: "Fallback", usedFallback: true)
        )
        #expect(negStatement.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.score(segments: negStatement).readbackAccuracyScore == 100.0)

        // Decimal frequencies inside corrections (e.g., 124.75) are not truncated at the decimal dot
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, 124.7, correction, 124.75", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, 124.75, correction, 124.7", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.75", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, 124.7, correction, 124.75", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)

        // Pilot speed readback ("maintaining 180 knots") cannot satisfy altitude clearance ("Maintain 180 feet")
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 180 feet", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 180 knots", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 180 feet", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 180 feet", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)

        // Runway-first replacement with explicit action ("runway 28, cleared to land") preserves the explicit action
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 27, correction, runway 28, cleared to land", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, holding short of runway 28", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "landing", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Hold short of runway 27, correction, runway 28, cleared to land", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, cleared to land runway 28", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "landing", speaker: "pilot"),
        ]) == 100.0)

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

        // Inclusive 0.0...10.0s latency boundary: 0.0s & 10.0s qualify; -0.1s & 10.05s are excluded
        func thirdPairGap(_ gap: Double) -> [TranscriptSegmentRecord] {
            twoPairs + [
                TranscriptSegmentRecord(flightID: flightID, text: "Turn left taxiway alpha", confidence: 0.9, audioStartTime: 20, audioEndTime: 22, flightPhase: "taxi", speaker: "atc"),
                TranscriptSegmentRecord(flightID: flightID, text: "Wilco left alpha", confidence: 0.9, audioStartTime: 22.0 + gap, audioEndTime: 23.0 + gap, flightPhase: "taxi", speaker: "pilot"),
            ]
        }
        // Gaps [1.0, 1.0, 10.0] average 4.0s -> 80.0 tier; reversed order [10.0, 1.0, 1.0] must also return 80.0
        #expect(calc.calculateResponseLatency(segments: thirdPairGap(10.0)) == 80.0)
        let firstSlowPair = [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn left taxiway alpha", confidence: 0.9, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Wilco left alpha", confidence: 0.9, audioStartTime: 12, audioEndTime: 13, flightPhase: "taxi", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower", confidence: 0.9, audioStartTime: 20, audioEndTime: 22, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger", confidence: 0.9, audioStartTime: 23, audioEndTime: 24, flightPhase: "approach", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27", confidence: 0.9, audioStartTime: 30, audioEndTime: 32, flightPhase: "landing", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Cleared to land runway 27", confidence: 0.9, audioStartTime: 33, audioEndTime: 34, flightPhase: "landing", speaker: "pilot"),
        ]
        #expect(calc.calculateResponseLatency(segments: firstSlowPair) == 80.0)
        #expect(calc.calculateResponseLatency(segments: thirdPairGap(10.05)) == nil)
        #expect(calc.calculateResponseLatency(segments: thirdPairGap(0.0)) != nil)
        #expect(calc.calculateResponseLatency(segments: thirdPairGap(-0.1)) == nil)
        // Three slow 10.0s responses exercise the slow-response tier (40.0 for avg > 6.0s)
        let threeSlowPairs = [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 3000", confidence: 0.9, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "3000", confidence: 0.9, audioStartTime: 12, audioEndTime: 13, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Turn right heading 270", confidence: 0.9, audioStartTime: 20, audioEndTime: 22, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "270", confidence: 0.9, audioStartTime: 32, audioEndTime: 33, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower", confidence: 0.9, audioStartTime: 40, audioEndTime: 42, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Tower", confidence: 0.9, audioStartTime: 52, audioEndTime: 53, flightPhase: "approach", speaker: "pilot"),
        ]
        #expect(calc.calculateResponseLatency(segments: threeSlowPairs) == 40.0)
        // Intervening non-adjacent segment breaks ATC->Pilot adjacency even within 10.0s
        let nonAdjacentThirdPair = twoPairs + [
            TranscriptSegmentRecord(flightID: flightID, text: "Turn left taxiway alpha", confidence: 0.9, audioStartTime: 20, audioEndTime: 22, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unattributed radio click", confidence: 0.4, audioStartTime: 22.5, audioEndTime: 23.0, flightPhase: "taxi", speaker: "unknown"),
            TranscriptSegmentRecord(flightID: flightID, text: "Wilco left alpha", confidence: 0.9, audioStartTime: 24.0, audioEndTime: 25.0, flightPhase: "taxi", speaker: "pilot"),
        ]
        #expect(calc.calculateResponseLatency(segments: nonAdjacentThirdPair) == nil)

        // R34: Latency pairing skips conflicting-callsign pilot replies (+1s N456CD) and measures addressed aircraft (+6s Skyhawk 3AB -> 60.0)
        let callsignFilteredLatencySegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.9, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, N456CD", confidence: 0.9, audioStartTime: 3, audioEndTime: 4, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000, Skyhawk 3AB", confidence: 0.9, audioStartTime: 8, audioEndTime: 9, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, fly heading 270", confidence: 0.9, audioStartTime: 20, audioEndTime: 22, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Wilco, N456CD", confidence: 0.9, audioStartTime: 23, audioEndTime: 24, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, N123AB", confidence: 0.9, audioStartTime: 28, audioEndTime: 29, flightPhase: "climb", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, contact tower 118.5", confidence: 0.9, audioStartTime: 40, audioEndTime: 42, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Copy, N456CD", confidence: 0.9, audioStartTime: 43, audioEndTime: 44, flightPhase: "approach", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Tower 118.5, Skyhawk 3AB", confidence: 0.9, audioStartTime: 48, audioEndTime: 49, flightPhase: "approach", speaker: "pilot"),
        ]
        #expect(calc.calculateResponseLatency(segments: callsignFilteredLatencySegs) == 60.0)

        // R35: Latency pairing skips conflicting-callsign .unknown turns while neutral .unknown still breaks pairing
        let unknownConflictLatencySegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.9, audioStartTime: 0, audioEndTime: 2, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "United 456, roger", confidence: 0.9, audioStartTime: 2.5, audioEndTime: 3.0, flightPhase: "cruise", speaker: "unknown"),
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintaining 5000", confidence: 0.9, audioStartTime: 3.5, audioEndTime: 5.0, flightPhase: "cruise", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270", confidence: 0.9, audioStartTime: 10, audioEndTime: 12, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.9, audioStartTime: 13.5, audioEndTime: 15, flightPhase: "cruise", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 118.5", confidence: 0.9, audioStartTime: 20, audioEndTime: 22, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Tower 118.5", confidence: 0.9, audioStartTime: 23.5, audioEndTime: 25, flightPhase: "approach", speaker: "pilot"),
        ]
        #expect(calc.calculateResponseLatency(segments: unknownConflictLatencySegs) == 100.0)
        var neutralUnknownLatencySegs = unknownConflictLatencySegs
        neutralUnknownLatencySegs[1] = TranscriptSegmentRecord(flightID: flightID, text: "Static break", confidence: 0.9, audioStartTime: 2.5, audioEndTime: 3.0, flightPhase: "cruise", speaker: "unknown")
        #expect(calc.calculateResponseLatency(segments: neutralUnknownLatencySegs) == nil)

        // Bare 180 heading or FL180 must not satisfy 180 feet altitude readback
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 180 feet", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, turn right 180", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 180 feet", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintain flight level 180", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 0.0)

        // Speed correction ("maintain 190 knots") must not retract cleared altitude ("maintain 5000 feet")
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 5000 feet, maintain 180 knots, correction, maintain 190 knots", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, fly heading 270, maintain 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "cruise", speaker: "pilot"),
        ]) == 100.0)
        // Heading-only readback must score 50.0, proving 5000 feet remained expected after speed correction
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270, maintain 5000 feet, maintain 180 knots, correction, maintain 190 knots", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, fly heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "cruise", speaker: "pilot"),
        ]) == 50.0)

        // Speed/feet unit corrections after a flight-level clause must not inherit "maintain flight level"
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain flight level 190", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintain flight level 180, correction, 190 knots", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "cruise", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain flight level 180", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintain flight level 170, correction, 180 feet", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "cruise", speaker: "pilot"),
        ]) == 0.0)

        // Bare replacement after ", correction, " inherits preceding refusal or query, whereas explicit "affirmative"/"wilco" resets it
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.75, correction, 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to contact tower 124.75, correction, 124.7", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.75, correction, 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to contact tower 124.75, correction, affirmative 124.7", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Confirm 124.75, correction, wilco 124.7", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Contact tower 124.7", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Confirm 124.75, correction, 124.7", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 0.0)

        // Speed unit after runway correction must not expand as runway replacement
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Cross runway 25", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, cross runway 24, correction, 25 knots", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)

        // Active request spans comma-separated request phrase unless an explicit acknowledgment resets it
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 180, correction, requesting left turn, heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 180, correction, requesting left turn, wilco heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // Question mark applies only to the clause it terminates, across both comma and period separators
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, can we climb?", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270. Can we climb?", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270?", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Trailing confirmation question referring back to preceding clause still forfeits credit
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, is that correct?", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Distance units neither earn altitude credit nor trigger altitude correction retraction
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 500", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, 500 miles", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 500", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 500, correction, 300 miles", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)

        // Compound request carries request state across coordinated clauses until an explicit acknowledgment resets it
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Requesting heading 270, maintain 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Requesting heading 270, wilco maintain 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)

        // ATC distance token exclusion: only heading 270 is scorable
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 120 miles, heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)

        // Compound trailing confirmation applies across coordinated items in the same sentence
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, maintain 5000, is that correct?", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Question containing "able" ("are we able to...") preserves query state across subsequent comma clause (with or without "?")
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Are we able to maintain 5000, heading 270?", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Are we able to maintain 5000, heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Coordinated refusal alternative (", or ...") carries refusal across commas, unlike independent non-"or" items
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain 5000, or fly heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, right heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain 5000, right heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)

        // Interrogative ATC utterances produce no scorable clearance pair
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Can you maintain 5000?", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Affirm", confidence: 0.95, audioStartTime: 3, audioEndTime: 4, flightPhase: "climb", speaker: "pilot"),
        ]) == nil)

        // Status question before imperative ATC instruction ("contact tower 118.5" or "maintain 5000") remains scorable
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Do you have the field in sight, contact tower 118.5", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, 118.5", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Do you have the field in sight, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "approach", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "approach", speaker: "pilot"),
        ]) == 100.0)

        // Contrast/acknowledgment in spoken order inside a refusal clause ("but able") credits accepted heading (50.0 vs combined ATC),
        // while negated ability ("but not able", "but won't be able to") earns 0.0
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, fly heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain 5000 but able to fly heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 7, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain 5000 but able to fly heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, fly heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain 5000 but not able to fly heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 7, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, fly heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain 5000 but won't be able to fly heading 270", confidence: 0.95, audioStartTime: 4, audioEndTime: 7, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Unable to maintain 5000 but won't be able to fly heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // 3-item compound request preserves request state across intermediate items ("squawk 1234")
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Requesting heading 270, squawk 1234, maintain 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Fallback speaker mapping disambiguates consecutive verbatim readback pairs before scoring
        let fallbackDiar = DiarizationResult(segments: [], processingDuration: 0, providerName: "Text Heuristic Fallback", usedFallback: true)
        let verbatimSquawkSegs = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1234", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1234", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(verbatimSquawkSegs.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: verbatimSquawkSegs) == 100.0)

        let wrongSquawkFallback = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1234", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Squawk 4321", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(wrongSquawkFallback.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: wrongSquawkFallback) == 0.0)

        let multiClearanceATCFallback = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Fly heading 270", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(multiClearanceATCFallback.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.atc.rawValue])

        // Callsign + correction ATC amendment stays .atc while pilot mid-readback self-correction stays .pilot
        let callsignCorrectionATC = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "N123AB, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "N123AB, correction, maintain 6000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, 6000", confidence: 0.95, audioStartTime: 7, audioEndTime: 9, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(callsignCorrectionATC.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: callsignCorrectionATC) == 100.0)

        let pilotSelfCorrectionFallback = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1234", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Squawk 1235, correction, 1234", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(pilotSelfCorrectionFallback.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: pilotSelfCorrectionFallback) == 100.0)

        // Repeated value paired with a newly introduced clearance kind stays .atc
        let repeatedWithNewKindExact = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, contact tower 118.5", confidence: 0.95, audioStartTime: 3, audioEndTime: 6, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, 5000, 118.5", confidence: 0.95, audioStartTime: 7, audioEndTime: 9, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(repeatedWithNewKindExact.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: repeatedWithNewKindExact) == 100.0)

        let repeatedWithNewKindGerund = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 5000, contact tower 118.5", confidence: 0.95, audioStartTime: 3, audioEndTime: 6, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, 5000, 118.5", confidence: 0.95, audioStartTime: 7, audioEndTime: 9, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(repeatedWithNewKindGerund.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: repeatedWithNewKindGerund) == 100.0)

        // Pilot wording without new clearance tokens still falls through to matchesReadback
        let pilotMaintainingOnlyFallback = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Cleared for the approach, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(pilotMaintainingOnlyFallback.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: pilotMaintainingOnlyFallback) == 100.0)

        // Noun "request" inside a status question does not suppress a following directive (mapping + scoring)
        let nounRequestMapped = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Do you have my request, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Wilco, maintaining 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(nounRequestMapped.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: nounRequestMapped) == 100.0)

        let approvedRequestMapped = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "N123AB request is approved, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Roger, 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(approvedRequestMapped.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: approvedRequestMapped) == 100.0)

        // Default text fallback accepts .unknown "Maintaining 5000" readback following ATC "Maintain 5000"
        let unknownMaintainingMapped = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(unknownMaintainingMapped.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: unknownMaintainingMapped) == 100.0)

        // Callsign-prefixed compound requests emit no clearance tokens and yield 0% when treated as a pilot request
        #expect(RadioScoreCalculator.extractClearanceTokens(from: "N123AB requesting heading 270, squawk 1234, maintain 5000").isEmpty)
        #expect(RadioScoreCalculator.extractClearanceTokens(from: "Skyhawk 734SP requesting heading 270, squawk 1234, maintain 5000").isEmpty)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "N123AB requesting heading 270, squawk 1234, maintain 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // Angle-qualified correction ("280 degrees") retracts prior heading 270
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, heading 270, correction, 280 degrees", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)

        // R31 regression checks: wrong-value "Maintaining 6000", noun "Request received", and curly-apostrophe prohibition
        let mixedIncorrectAltMapped = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 6000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Maintain 3000", confidence: 0.95, audioStartTime: 10, audioEndTime: 12, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Maintaining 3000", confidence: 0.95, audioStartTime: 13, audioEndTime: 15, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(mixedIncorrectAltMapped.map(\.speaker) == [
            SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue,
            SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue,
        ])
        #expect(calc.calculateReadbackAccuracy(segments: mixedIncorrectAltMapped) == 50.0)

        let requestReceivedMapped = SpeakerMapper().applySpeakerMapping(
            segments: [
                TranscriptSegmentRecord(flightID: flightID, text: "Request received, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb"),
                TranscriptSegmentRecord(flightID: flightID, text: "Wilco, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb"),
            ],
            diarization: fallbackDiar
        )
        #expect(requestReceivedMapped.map(\.speaker) == [SpeakerRole.atc.rawValue, SpeakerRole.pilot.rawValue])
        #expect(calc.calculateReadbackAccuracy(segments: requestReceivedMapped) == 100.0)

        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Don\u{2019}t cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Crossing runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Don\u{2019}t cross runway 27", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "taxi", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Won\u{2019}t cross runway 27", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "taxi", speaker: "pilot"),
        ]) == 100.0)

        let summary = calc.score(segments: threeFastPairs, ownAircraftTail: "N81234")
        #expect(summary.overallScore != nil && summary.overallScore! > 80.0)
        #expect(summary.pilotSegmentCount == 3)
        #expect(summary.atcSegmentCount == 3)

        // Unequal dimension weighting with nil responseLatency renormalizes weights (0.20 brevity, 0.30 phraseology, 0.35 readback)
        let mixedSegments = [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000, fly heading 270", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Uh well basically maintain 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]
        let mixedSummary = calc.score(segments: mixedSegments, ownAircraftTail: "N81234")
        let bScore = try #require(mixedSummary.brevityScore)
        let pScore = try #require(mixedSummary.phraseologyScore)
        let rScore = try #require(mixedSummary.readbackAccuracyScore)
        #expect(mixedSummary.responseLatencyScore == nil)
        #expect(rScore == 50.0)
        #expect(bScore < 100.0)
        let expectedWeightedOverall = (bScore * 0.20 + pScore * 0.30 + rScore * 0.35) / 0.85
        let mixedOverall = try #require(mixedSummary.overallScore)
        #expect(mixedOverall < 95.0)
        #expect(abs(mixedOverall - expectedWeightedOverall) < 0.01)

        // Four-dimension fixture where slow latency (40.0) differs cleanly from other dimensions, verifying 0.15 latency weight
        let fourDimSummary = calc.score(segments: threeSlowPairs, ownAircraftTail: "N81234")
        let fdB = try #require(fourDimSummary.brevityScore)
        let fdP = try #require(fourDimSummary.phraseologyScore)
        let fdR = try #require(fourDimSummary.readbackAccuracyScore)
        let fdL = try #require(fourDimSummary.responseLatencyScore)
        #expect(fdL == 40.0)
        let threeDimAvg = (fdB * 0.20 + fdP * 0.30 + fdR * 0.35) / 0.85
        #expect(abs(fdL - threeDimAvg) > 10.0)
        let expectedFourDimOverall = fdB * 0.20 + fdP * 0.30 + fdR * 0.35 + fdL * 0.15
        let actualFourDimOverall = try #require(fourDimSummary.overallScore)
        #expect(abs(actualFourDimOverall - expectedFourDimOverall) < 0.01)

        // R35: Climb vs descend vertical direction enforcement on altitude and flight-level readbacks
        #expect(RadioScoreCalculator.extractClearanceTokens(from: "Climb and maintain 5000") == [
            RadioScoreCalculator.ClearanceToken(kind: .altitude, value: "climb:5000")
        ])
        #expect(RadioScoreCalculator.extractClearanceTokens(from: "Descend and maintain FL180") == [
            RadioScoreCalculator.ClearanceToken(kind: .altitude, value: "descend:flight level 180")
        ])
        // Opposite vertical directions must be rejected (0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Descend and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "descent", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, climbing 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "descent", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain FL180", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending flight level 180", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Descend and maintain flight level 240", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "descent", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, climbing to FL240", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "descent", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending out of 7000 for 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        // Matching or neutral readbacks score 100.0
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, climbing 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain FL180", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, FL180", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, climbing 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        // Corrections preserve vertical direction
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 4000, correction, 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 4000, correction, 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, climbing 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending 4000, correction, 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 3, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending 5000, correction, climbing 5000", confidence: 0.95, audioStartTime: 4, audioEndTime: 6, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)

        // R36: Passing/departing altitudes must not earn credit as cleared target altitudes
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Descend and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "descent", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending through 5000 for 3000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "descent", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Descend and maintain 3000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "descent", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending through 5000 for 3000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "descent", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Descend and maintain FL240", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "descent", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending through FL240 for FL180", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "descent", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Descend and maintain FL180", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "descent", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, descending through FL240 for FL180", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "descent", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Climb and maintain 3000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, climbing from 3000 to 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 0.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Descend and maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "descent", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, leaving 5000 for 3000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "descent", speaker: "pilot"),
        ]) == 0.0)

        // R36: Direct "climb to" and "descend to" clearances emit directional altitude tokens
        #expect(RadioScoreCalculator.extractClearanceTokens(from: "N1, climb to flight level 230, contact center 125.5") == [
            RadioScoreCalculator.ClearanceToken(kind: .altitude, value: "climb:flight level 230"),
            RadioScoreCalculator.ClearanceToken(kind: .frequency, value: "125500"),
        ])
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "N1, climb to flight level 230, contact center 125.5", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger N1, descending to flight level 230, 125.5", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 50.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "N1, climb to flight level 230, contact center 125.5", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger N1, climbing to flight level 230, 125.5", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
        ]) == 100.0)
        #expect(calc.calculateReadbackAccuracy(segments: [
            TranscriptSegmentRecord(flightID: flightID, text: "Descend to 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "descent", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, climbing to 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "descent", speaker: "pilot"),
        ]) == 0.0)

        // R36: When ownAircraftTail is known, other-aircraft exchanges are excluded from all ownship scores and counts
        let otherAircraftOnlySegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N2, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger N2, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "cruise", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "N2, heading 270", confidence: 0.95, audioStartTime: 10, audioEndTime: 12, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger N2, heading 270", confidence: 0.95, audioStartTime: 13, audioEndTime: 15, flightPhase: "cruise", speaker: "pilot"),
            TranscriptSegmentRecord(flightID: flightID, text: "N2, squawk 1234", confidence: 0.95, audioStartTime: 20, audioEndTime: 22, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger N2, squawk 1234", confidence: 0.95, audioStartTime: 23, audioEndTime: 25, flightPhase: "cruise", speaker: "pilot"),
        ]
        let otherOnlyForN1 = calc.score(segments: otherAircraftOnlySegs, ownAircraftTail: "N1")
        #expect(otherOnlyForN1.overallScore == nil)
        #expect(otherOnlyForN1.brevityScore == nil)
        #expect(otherOnlyForN1.phraseologyScore == nil)
        #expect(otherOnlyForN1.readbackAccuracyScore == nil)
        #expect(otherOnlyForN1.responseLatencyScore == nil)
        #expect(otherOnlyForN1.pilotSegmentCount == 0)
        #expect(otherOnlyForN1.atcSegmentCount == 0)

        let mixedOwnAndOtherSegs = otherAircraftOnlySegs + [
            TranscriptSegmentRecord(flightID: flightID, text: "N1, climb and maintain 5000", confidence: 0.95, audioStartTime: 30, audioEndTime: 32, flightPhase: "climb", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger N1, descending 5000", confidence: 0.95, audioStartTime: 33, audioEndTime: 35, flightPhase: "climb", speaker: "pilot"),
        ]
        let mixedForN1 = calc.score(segments: mixedOwnAndOtherSegs, ownAircraftTail: "N1")
        #expect(mixedForN1.readbackAccuracyScore == 0.0)
        #expect(mixedForN1.responseLatencyScore == nil)
        #expect(mixedForN1.pilotSegmentCount == 1)
        #expect(mixedForN1.atcSegmentCount == 1)

        // Untagged pilot reply directly following another aircraft's ATC call is also excluded for ownship
        let otherUntaggedReplySegs = [
            TranscriptSegmentRecord(flightID: flightID, text: "N2, maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "cruise", speaker: "atc"),
            TranscriptSegmentRecord(flightID: flightID, text: "Roger, maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "cruise", speaker: "pilot"),
        ]
        #expect(calc.score(segments: otherUntaggedReplySegs, ownAircraftTail: "N1").overallScore == nil)

        // Unparseable UUID profile ID does not exclude ownship transmissions
        #expect(calc.score(segments: otherAircraftOnlySegs, ownAircraftTail: UUID().uuidString).readbackAccuracyScore == 100.0)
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
        let expectedSymlinkDest = try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path)
        do {
            try await noise.denoise(inputURL: wavURL, outputURL: symlinkURL) { _ in }
            Issue.record("Expected NoisePreprocessorError.aliasedInputOutput for symlink alias")
        } catch let error as NoisePreprocessorError {
            guard case .aliasedInputOutput = error else {
                Issue.record("Unexpected NoisePreprocessorError: \(error)")
                return
            }
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path) == expectedSymlinkDest)
        #expect(try Data(contentsOf: wavURL) == originalBytes)

        // Happy-path passthrough copy succeeds
        try await noise.denoise(inputURL: wavURL, outputURL: outWAV) { _ in }
        #expect(try Data(contentsOf: outWAV) == originalBytes)

        // Failed staging write preserves existing outWAV bytes and cleans the exact captured temp artifact
        let existingSentinel = Data([0xAA, 0xBB, 0xCC, 0xDD])
        try existingSentinel.write(to: outWAV)
        struct SimulatedStageFailure: Error {}
        let capturedTempURL = MutexBox<URL?>(nil)
        let failingNoise = NoisePreprocessor(stageAudio: { _, tempURL in
            try Data([0x11, 0x22]).write(to: tempURL)
            #expect(FileManager.default.fileExists(atPath: tempURL.path))
            capturedTempURL.withLock { $0 = tempURL }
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
        let stagedTempURL = try #require(capturedTempURL.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: stagedTempURL.path))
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

        // Synthetic coordinates
        try await writer.appendTrackPoint(
            TrackPointRecord(flightID: flightID, timestamp: t0, latitude: 10.00, longitude: 20.00, altitudeFeet: 100, groundSpeedKnots: 15, verticalSpeedFPM: 0, courseDegrees: 280)
        )
        try await writer.appendTrackPoint(
            TrackPointRecord(flightID: flightID, timestamp: t0.addingTimeInterval(2), latitude: 10.01, longitude: 20.01, altitudeFeet: 500, groundSpeedKnots: 75, verticalSpeedFPM: 600, courseDegrees: 280)
        )
        try await writer.appendPhaseMarker(
            PhaseMarkerRecord(flightID: flightID, phase: FlightPhaseType.takeoff.rawValue, startTimestamp: t0, endTimestamp: t0.addingTimeInterval(1.1), latitude: 10.00, longitude: 20.00)
        )
        try await writer.appendPhaseMarker(
            PhaseMarkerRecord(flightID: flightID, phase: FlightPhaseType.departure.rawValue, startTimestamp: t0.addingTimeInterval(1.1), endTimestamp: t0.addingTimeInterval(5), latitude: 10.01, longitude: 20.01)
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
        #expect(importRes.stitchedAudioURL != nil)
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
            ownAircraftTail: "N81234",
            chunkTranscriber: StubChunkTranscriber(),
            diarizer: mockDiarizer,
            commitCriticalSection: Self.allowCommit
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

        // Replay loads imported flight with stitched audio URL and highlights second pipeline turn on seek
        let importedStitchedURL = try #require(importRes.stitchedAudioURL)
        try await MainActor.run {
            let e2eReplay = ReplayEngine()
            try e2eReplay.loadFlight(
                flightID: flightID,
                recordingDB: db,
                audioURL: importedStitchedURL,
                trustedAudioRoot: recordingsDir,
                flightStartDate: t0
            )
            #expect(e2eReplay.activeAudioURL != nil)
            e2eReplay.seekTo(1.4)
            #expect(e2eReplay.currentTranscriptIndex == 1)
            e2eReplay.cleanup()
        }

        // Graceful fallback when diarizer throws .modelNotFound still persists distinguishable text, speaker labels & fallback score to DB
        struct FallbackStubChunkTranscriber: ChunkAudioTranscriber {
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                if audioURL.lastPathComponent.contains("00000000") {
                    return [RawChunkTranscriptSegment(text: "Climb and maintain 4000", confidence: 0.92, startOffset: 0.1, endOffset: 0.8)]
                } else {
                    return [RawChunkTranscriptSegment(text: "Roger, climb and maintain 4000 N81234", confidence: 0.94, startOffset: 0.2, endOffset: 0.9)]
                }
            }
        }
        let failingDiarizer = MockDiarizer(prepareError: .modelNotFound("Sortformer.mlmodelc"))
        let fallbackRun = try await PostFlightPipeline.run(
            bundle: loaded,
            recordingDB: db,
            ownAircraftTail: "N81234",
            chunkTranscriber: FallbackStubChunkTranscriber(),
            diarizer: failingDiarizer,
            commitCriticalSection: Self.allowCommit
        )
        #expect(fallbackRun.usedDiarizationFallback == true)
        #expect(fallbackRun.diarizationFallbackReason != nil)
        let persistedFallbackSegs = try db.transcriptSegments(forFlight: flightID)
        try #require(persistedFallbackSegs.count == 2)
        #expect(persistedFallbackSegs[0].text == "climb and maintain 4000")
        #expect(persistedFallbackSegs[0].speaker == SpeakerRole.atc.rawValue)
        #expect(persistedFallbackSegs[1].text.contains("4000"))
        #expect(persistedFallbackSegs[1].speaker == SpeakerRole.pilot.rawValue)
        let persistedFallbackScore = try #require(try db.radioScore(forFlight: flightID))
        #expect(persistedFallbackScore.diarizationProvider == fallbackRun.diarization.providerName)
        #expect(persistedFallbackScore.diarizationProvider == "Mock Diarizer (Fallback)")
        #expect(persistedFallbackScore.readbackScore == 100.0)

        // Diarization overlap (not text alone) governs speaker role for ambiguous turns
        struct AmbiguousTurnTranscriber: ChunkAudioTranscriber {
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                if audioURL.lastPathComponent.contains("00000000") {
                    return [
                        RawChunkTranscriptSegment(text: "Cleared for takeoff runway two seven", confidence: 0.95, startOffset: 0.1, endOffset: 0.45),
                        RawChunkTranscriptSegment(text: "Standing by", confidence: 0.9, startOffset: 0.55, endOffset: 0.90),
                    ]
                }
                return [
                    RawChunkTranscriptSegment(text: "Roger wilco november eight one two three four", confidence: 0.95, startOffset: 0.1, endOffset: 0.8),
                ]
            }
        }
        let overlapPilotResult = try await PostFlightPipeline.run(
            bundle: loaded,
            recordingDB: db,
            ownAircraftTail: "N81234",
            chunkTranscriber: AmbiguousTurnTranscriber(),
            diarizer: MockDiarizer(
                name: "Mock Overlap Pilot",
                segmentsToReturn: [
                    DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 0.50, confidence: 0.95),
                    DiarizationSegment(speakerID: 1, startTime: 0.52, endTime: 2.00, confidence: 0.95),
                ]
            ),
            commitCriticalSection: Self.allowCommit
        )
        #expect(overlapPilotResult.usedDiarizationFallback == false)
        let overlapPilotSegs = try db.transcriptSegments(forFlight: flightID)
        try #require(overlapPilotSegs.count == 3)
        #expect(overlapPilotSegs[1].text.contains("standing by"))
        #expect(overlapPilotSegs[1].speaker == SpeakerRole.pilot.rawValue)

        let overlapATCResult = try await PostFlightPipeline.run(
            bundle: loaded,
            recordingDB: db,
            ownAircraftTail: "N81234",
            chunkTranscriber: AmbiguousTurnTranscriber(),
            diarizer: MockDiarizer(
                name: "Mock Overlap ATC",
                segmentsToReturn: [
                    DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 0.95, confidence: 0.95),
                    DiarizationSegment(speakerID: 1, startTime: 1.00, endTime: 2.00, confidence: 0.95),
                ]
            ),
            commitCriticalSection: Self.allowCommit
        )
        #expect(overlapATCResult.usedDiarizationFallback == false)
        let overlapATCSegs = try db.transcriptSegments(forFlight: flightID)
        try #require(overlapATCSegs.count == 3)
        #expect(overlapATCSegs[1].text.contains("standing by"))
        #expect(overlapATCSegs[1].speaker == SpeakerRole.atc.rawValue)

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
                latitude: 10.0,
                longitude: 20.0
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

        let firstChunk = try #require(loaded.chunks.first)
        let fallbackWAV = dir.appendingPathComponent("fallback.wav")
        try FileManager.default.copyItem(at: firstChunk.fileURL, to: fallbackWAV)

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
        let seededBaselineSegs = try db.transcriptSegments(forFlight: flightID)
        let seededBaselineScores = try db.radioScores(forFlight: flightID)
        let seededBaselineRev = try db.transcriptRevision(forFlight: flightID)
        #expect(seededBaselineSegs.count == 1)
        #expect(seededBaselineSegs.first?.text == "Prior cleared for takeoff")
        #expect(seededBaselineSegs.first?.speaker == SpeakerRole.atc.rawValue)
        #expect(seededBaselineScores.count == 1)
        #expect(seededBaselineScores.first?.overallScore == 88.0)
        #expect(seededBaselineScores.first?.diarizationProvider == "Prior Provider")

        struct WorkingStubTranscriber: ChunkAudioTranscriber {
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                [RawChunkTranscriptSegment(text: "New overwrite attempt roger", confidence: 0.9, startOffset: 0.0, endOffset: 0.8)]
            }
        }

        // 1) Denoise failure must NOT clobber prior transcript, radio score, or revision
        struct DenoiseBoom: Error {}
        let badNoise = NoisePreprocessor(stageAudio: { _, _ in throw DenoiseBoom() })
        await #expect(throws: NoisePreprocessorError.self) {
            _ = try await PostFlightPipeline.run(
                bundle: loaded,
                recordingDB: db,
                chunkTranscriber: WorkingStubTranscriber(),
                noisePreprocessor: badNoise,
                commitCriticalSection: Self.allowCommit
            )
        }
        #expect(try db.transcriptSegments(forFlight: flightID) == seededBaselineSegs)
        #expect(try db.radioScores(forFlight: flightID) == seededBaselineScores)
        #expect(try db.transcriptRevision(forFlight: flightID) == seededBaselineRev)

        // 2) Simulated DB score-insert failure inside single transaction rolls back transcript replacement and revision too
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
                chunkTranscriber: WorkingStubTranscriber(),
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected SQLite trigger error during radio_scores insert")
        } catch let dbError as DatabaseError {
            #expect((dbError.message ?? "").contains("simulated score insert failure"))
        }
        try await pool.write { rawDB in
            try rawDB.execute(sql: "DROP TRIGGER IF EXISTS fail_radio_score_insert")
        }
        #expect(try db.transcriptSegments(forFlight: flightID) == seededBaselineSegs)
        #expect(try db.radioScores(forFlight: flightID) == seededBaselineScores)
        #expect(try db.transcriptRevision(forFlight: flightID) == seededBaselineRev)

        // 3) Tampered sealed bundle blocks runForFlight before transcription even when fallbackAudioURL exists
        let chunkHandle = try FileHandle(forUpdating: firstChunk.fileURL)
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

        let tamperCountingTranscriber = CallCounterTranscriber(text: "Must never transcribe fallback on tampered bundle")
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: fallbackWAV,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: tamperCountingTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(await tamperCountingTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == seededBaselineSegs)
        #expect(try db.radioScores(forFlight: flightID) == seededBaselineScores)
        #expect(try db.transcriptRevision(forFlight: flightID) == seededBaselineRev)
    }

    @Test func streamingAnalyzerFinalizationErrorsAndMultiTurnStandaloneFile() async throws {
        let dir = try makeTempDir("streaming")
        let shouldRemoveFixture = MutexBox(true)
        defer {
            if shouldRemoveFixture.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: dir)
            }
        }

        let db = try makeTestDatabase(in: dir)
        let wavURL = dir.appendingPathComponent("exchange.wav")
        let chunker = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 60)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 13 * 16_000, amplitude: 350))
        _ = try await chunker.finish()
        try FileManager.default.copyItem(at: dir.appendingPathComponent("chunk-00000000.wav"), to: wavURL)

        // 1) runStreamingAnalysis holds producer at capacity limit before consumer drains and preserves exact buffer order
        actor StreamState {
            var yieldedCount = 0
            var outstanding = 0
            var maxOutstanding = 0
            var producerBlockedCount = 0
            var thirdSendCompleted = false
            var consumedFrameLengths: [Int] = []
            var streamEnded = false
            var finalized = false
            var canceled = false
            var collectorSawCancellation = false
            var firstBufferAcked = false
            private var consumerReleaseCont: CheckedContinuation<Void, Never>?
            private var consumerReleased = false
            private var ackWaiter: CheckedContinuation<Bool, Never>?
            private var blockedWaiter: CheckedContinuation<Bool, Never>?
            private var finalizedWaiter: CheckedContinuation<Bool, Never>?

            func recordSend() {
                yieldedCount += 1
                outstanding += 1
                maxOutstanding = max(maxOutstanding, outstanding)
            }
            func markProducerBlocked() {
                producerBlockedCount += 1
                blockedWaiter?.resume(returning: true)
                blockedWaiter = nil
            }
            func waitUntilProducerBlocked(timeout: Duration = .seconds(5)) async -> Bool {
                if producerBlockedCount > 0 { return true }
                return await withCheckedContinuation { cont in
                    if producerBlockedCount > 0 {
                        cont.resume(returning: true)
                        return
                    }
                    blockedWaiter = cont
                    Task {
                        try? await Task.sleep(for: timeout)
                        await self.timeoutBlockedWaiter()
                    }
                }
            }
            private func timeoutBlockedWaiter() {
                blockedWaiter?.resume(returning: false)
                blockedWaiter = nil
            }
            func markThirdSendCompleted() { thirdSendCompleted = true }
            func waitConsumerGate() async {
                if consumerReleased { return }
                await withCheckedContinuation { consumerReleaseCont = $0 }
            }
            func releaseConsumer() {
                consumerReleased = true
                consumerReleaseCont?.resume()
                consumerReleaseCont = nil
            }
            func recordConsume(frameLength: Int) {
                outstanding -= 1
                consumedFrameLengths.append(frameLength)
            }
            func ackFirstBuffer() {
                firstBufferAcked = true
                ackWaiter?.resume(returning: true)
                ackWaiter = nil
            }
            func waitFirstBufferAcked(timeout: Duration = .seconds(5)) async -> Bool {
                if firstBufferAcked { return true }
                return await withCheckedContinuation { cont in
                    if firstBufferAcked {
                        cont.resume(returning: true)
                        return
                    }
                    ackWaiter = cont
                    Task {
                        try? await Task.sleep(for: timeout)
                        await self.timeoutAckWaiter()
                    }
                }
            }
            private func timeoutAckWaiter() {
                ackWaiter?.resume(returning: false)
                ackWaiter = nil
            }
            func markEnded() { streamEnded = true }
            func markFinalized() {
                finalized = true
                finalizedWaiter?.resume(returning: true)
                finalizedWaiter = nil
            }
            func waitFinalized(timeout: Duration = .seconds(5)) async -> Bool {
                if finalized { return true }
                return await withCheckedContinuation { cont in
                    if finalized {
                        cont.resume(returning: true)
                        return
                    }
                    finalizedWaiter = cont
                    Task {
                        try? await Task.sleep(for: timeout)
                        await self.timeoutFinalizedWaiter()
                    }
                }
            }
            private func timeoutFinalizedWaiter() {
                finalizedWaiter?.resume(returning: false)
                finalizedWaiter = nil
            }
            func markCanceled() { canceled = true }
            func markCollectorCanceled() { collectorSawCancellation = true }
            func abortWaiters() {
                releaseConsumer()
                timeoutBlockedWaiter()
                timeoutAckWaiter()
                timeoutFinalizedWaiter()
            }
        }
        let normalState = StreamState()
        let buffers: [AVAudioPCMBuffer] = (1...12).map { idx in
            makePCMBuffer(sampleCount: 100 + idx, amplitude: Int16(100 + idx))
        }
        guard let normalRunResult = await runThrowingTaskBounded(timeout: .seconds(10), body: {
            try await AppleOnDeviceChunkTranscriber.runStreamingAnalysis(
                maxBufferedChunks: 2,
                onProducerBlocked: { Task { await normalState.markProducerBlocked() } },
                feed: { channel in
                    for (idx, buf) in buffers.enumerated() {
                        let accepted = await channel.send(AnalyzerInput(buffer: buf))
                        #expect(accepted == true)
                        await normalState.recordSend()
                        if idx == 2 {
                            await normalState.markThirdSendCompleted()
                        }
                    }
                },
                analyze: { channel in
                    // Hold consumer until both buffer slots are full AND 3rd send blocks, verifying backpressure before draining
                    let blockedBeforeConsume = await normalState.waitUntilProducerBlocked()
                    #expect(blockedBeforeConsume == true)
                    #expect(await normalState.yieldedCount == 2)
                    #expect(await normalState.thirdSendCompleted == false)
                    await normalState.releaseConsumer()
                    for await item in channel {
                        await normalState.recordConsume(frameLength: Int(item.buffer.frameLength))
                    }
                    await normalState.markEnded()
                },
                finalize: {
                    #expect(await normalState.streamEnded == true)
                    #expect(await normalState.consumedFrameLengths == (1...12).map { 100 + $0 })
                    await normalState.markFinalized()
                },
                cancelAnalyzer: {
                    await normalState.markCanceled()
                },
                collect: {
                    let didFinalize = await normalState.waitFinalized()
                    #expect(didFinalize == true)
                    return [RawChunkTranscriptSegment(text: "Finalized turn", confidence: 0.9, startOffset: 0.0, endOffset: 0.8)]
                }
            )
        }) else {
            await normalState.abortWaiters()
            Issue.record("runStreamingAnalysis normal path hung past 10-second watchdog")
            return
        }
        let normalSegs = try normalRunResult.get()
        #expect(normalSegs.count == 1)
        #expect(await normalState.thirdSendCompleted == true)
        #expect(await normalState.producerBlockedCount >= 1)
        #expect(await normalState.consumedFrameLengths == (1...12).map { 100 + $0 })
        #expect(await normalState.streamEnded == true)
        #expect(await normalState.finalized == true)
        #expect(await normalState.canceled == false)

        // 2) Feeder read error after analyzer acknowledges accepted buffer 1 aborts bounded channel, cancels analyzer, propagates error,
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

        let pcm = makePCMBuffer(sampleCount: 1600, amplitude: 300)
        struct FailingStreamTranscriber: ChunkAudioTranscriber {
            let state: StreamState
            let sampleBuffer: AVAudioPCMBuffer
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                try await AppleOnDeviceChunkTranscriber.runStreamingAnalysis(
                    maxBufferedChunks: 2,
                    feed: { channel in
                        let accepted = await channel.send(AnalyzerInput(buffer: sampleBuffer))
                        #expect(accepted == true)
                        if accepted {
                            await state.recordSend()
                        }
                        let acked = await state.waitFirstBufferAcked()
                        #expect(acked == true)
                        throw AudioBatchTranscriptionError.audioConversionFailed("simulated conversion error after partial buffer")
                    },
                    analyze: { channel in
                        var iter = channel.makeAsyncIterator()
                        if await iter.next() != nil {
                            await state.ackFirstBuffer()
                        }
                        while await iter.next() != nil {}
                        await state.markEnded()
                    },
                    finalize: {
                        await state.markFinalized()
                    },
                    cancelAnalyzer: {
                        await state.markCanceled()
                    },
                    collect: {
                        let deadline = ContinuousClock.now + .seconds(5)
                        while !Task.isCancelled && ContinuousClock.now < deadline {
                            try? await Task.sleep(nanoseconds: 5_000_000)
                        }
                        if Task.isCancelled {
                            await state.markCollectorCanceled()
                        } else {
                            Issue.record("FailingStreamTranscriber collector reached 5s deadline without observing task cancellation")
                        }
                        return []
                    }
                )
            }
        }
        let seededSegsSnapshot = try db.transcriptSegments(forFlight: flightID)
        let seededScoresSnapshot = try db.radioScores(forFlight: flightID)
        let seededRevSnapshot = try db.transcriptRevision(forFlight: flightID)

        // Watchdog self-test: if a stuck channel receiver never finishes, runThrowingTaskBounded aborts within 50ms
        let stuckGate = MutexBox<(released: Bool, cont: CheckedContinuation<Void, Never>?)>((false, nil))
        let watchdogStuckOutcome = await runThrowingTaskBounded(timeout: .milliseconds(50)) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResumeNow = stuckGate.withLock { state -> Bool in
                    if state.released { return true }
                    state.cont = cont
                    return false
                }
                if shouldResumeNow {
                    cont.resume()
                }
            }
            return true
        }
        #expect(watchdogStuckOutcome == nil)
        stuckGate.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            let held = state.cont
            state.cont = nil
            return held
        }?.resume()

        let failState = StreamState()
        let streamFailWorker = Task<PostFlightPipelineResult, any Error> {
            try await PostFlightPipeline.runOnAudioFile(
                flightID: flightID,
                audioURL: wavURL,
                trustedAudioRoot: dir,
                startedAt: t0,
                recordingDB: db,
                chunkTranscriber: FailingStreamTranscriber(state: failState, sampleBuffer: pcm),
                commitCriticalSection: Self.allowCommit
            )
        }
        guard let streamFailResult = await awaitThrowingTaskBounded(streamFailWorker, timeout: .seconds(5)) else {
            streamFailWorker.cancel()
            await failState.abortWaiters()
            if await awaitThrowingTaskBounded(streamFailWorker, timeout: .seconds(2)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("FailingStreamTranscriber hung past 5-second watchdog")
            return
        }
        do {
            _ = try streamFailResult.get()
            Issue.record("Expected AudioBatchTranscriptionError.audioConversionFailed")
        } catch let err as AudioBatchTranscriptionError {
            #expect(err == .audioConversionFailed("simulated conversion error after partial buffer"))
        }
        await failState.abortWaiters()
        #expect(await failState.yieldedCount == 1)
        #expect(await failState.firstBufferAcked == true)
        #expect(await failState.streamEnded == true)
        #expect(await failState.canceled == true)
        #expect(await failState.collectorSawCancellation == true)
        #expect(await failState.finalized == false)
        #expect(try db.transcriptSegments(forFlight: flightID) == seededSegsSnapshot)
        #expect(try db.radioScores(forFlight: flightID) == seededScoresSnapshot)
        #expect(try db.transcriptRevision(forFlight: flightID) == seededRevSnapshot)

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
                    .init(text: "Roger", startTime: 2.5, duration: 0.25, confidence: 0.95),
                    .init(text: "left", startTime: 2.75, duration: 0.2, confidence: 0.95),
                    .init(text: "heading", startTime: 2.95, duration: 0.25, confidence: 0.95),
                    .init(text: "270", startTime: 3.20, duration: 0.40, confidence: 0.95),
                    // Turn 3 (ATC): 5.0 - 6.3s (gap 1.4s)
                    .init(text: "Cleared", startTime: 5.0, duration: 0.3, confidence: 0.9),
                    .init(text: "to", startTime: 5.35, duration: 0.2, confidence: 0.9),
                    .init(text: "land", startTime: 5.60, duration: 0.2, confidence: 0.9),
                    .init(text: "runway", startTime: 5.85, duration: 0.2, confidence: 0.9),
                    .init(text: "27.", startTime: 6.10, duration: 0.2, confidence: 0.9),
                    // Turn 4 (Pilot): 7.2 - 8.4s (gap 0.9s)
                    .init(text: "Wilco", startTime: 7.2, duration: 0.2, confidence: 0.95),
                    .init(text: "cleared", startTime: 7.45, duration: 0.2, confidence: 0.95),
                    .init(text: "to", startTime: 7.65, duration: 0.1, confidence: 0.95),
                    .init(text: "land", startTime: 7.75, duration: 0.15, confidence: 0.95),
                    .init(text: "runway", startTime: 7.90, duration: 0.2, confidence: 0.95),
                    .init(text: "27", startTime: 8.15, duration: 0.25, confidence: 0.95),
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
            trustedAudioRoot: dir,
            startedAt: t0,
            recordingDB: db,
            chunkTranscriber: MultiTurnStandaloneTranscriber(),
            diarizer: multiDiarizer,
            commitCriticalSection: Self.allowCommit
        )
        let persistedMultiTurn = try db.transcriptSegments(forFlight: standaloneFlightID)
        try #require(persistedMultiTurn.count == 6)
        #expect((persistedMultiTurn.map(\.audioEndTime).max() ?? 0) <= 13.0)
        #expect(standaloneResult.segments.count == 6)
        #expect(standaloneResult.radioScore.atcSegmentCount == 3)
        #expect(standaloneResult.radioScore.pilotSegmentCount == 3)
        #expect(standaloneResult.radioScore.readbackAccuracyScore == 100.0)
        #expect(standaloneResult.radioScore.responseLatencyScore == 100.0)
    }

    @Test func bundleFailureBlocksFallbackVerifiedAudioIgnoresStaleFallbackAndCancelPreservesDB() async throws {
        let dir = try makeTempDir("bundle-cancel-r3")
        let shouldRemoveFixture = MutexBox(true)
        defer {
            if shouldRemoveFixture.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: dir)
            }
        }

        let db = try makeTestDatabase(in: dir)
        let bundleRoot = dir.appendingPathComponent("Bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_762_003_000)
        let writer = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: flightID,
            sessionID: "20261207T030000Z_R3",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false,
            aircraftTail: "N81234"
        )
        // Two 1s chunks = 32,000 frames total in verified bundle
        let chunker = try ChunkedWAVRecorder(directoryURL: writer.bundleURL, chunkDurationSeconds: 1)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 300))
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 450))
        _ = try await chunker.finish(at: t0.addingTimeInterval(2))
        try await writer.seal(endedAt: t0.addingTimeInterval(2))

        // Distinct shorter stale WAV (1,600 frames) that must NEVER be passed to diarizer when bundle is verified
        let staleWAV = dir.appendingPathComponent("stale-fallback.wav")
        let staleChunker = try ChunkedWAVRecorder(directoryURL: dir.appendingPathComponent("stale-tmp", isDirectory: true), chunkDurationSeconds: 10)
        try await staleChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 1_600, amplitude: 200))
        _ = try await staleChunker.finish()
        try FileManager.default.copyItem(
            at: dir.appendingPathComponent("stale-tmp", isDirectory: true).appendingPathComponent("chunk-00000000.wav"),
            to: staleWAV
        )

        actor InspectingState {
            var recordedURL: URL?
            var recordedFrames: AVAudioFramePosition = 0
            func record(url: URL, frames: AVAudioFramePosition) {
                recordedURL = url
                recordedFrames = frames
            }
        }
        struct InspectingDiarizer: DiarizationProvider {
            let name = "Inspecting Diarizer"
            let state: InspectingState
            let readSamples: @Sendable (URL) throws -> [Int16]
            var isAvailable: Bool { get async { true } }
            func prepare() async throws {}
            func diarize(audioURL: URL, maxSpeakers: Int, progressHandler: @Sendable (Double) -> Void) async throws -> DiarizationResult {
                let file = try AVAudioFile(forReading: audioURL)
                let samples = try readSamples(audioURL)
                let midFirstHalf = samples.count > 100 ? samples[100] : 0
                let midSecondHalf = samples.count > 16_100 ? samples[16_100] : 0
                #expect(midFirstHalf.magnitude == 300)
                #expect(midSecondHalf.magnitude == 450)
                await state.record(url: audioURL, frames: file.length)
                progressHandler(1.0)
                return DiarizationResult(
                    segments: [
                        DiarizationSegment(speakerID: 0, startTime: 0.0, endTime: 0.9, confidence: 0.95),
                        DiarizationSegment(speakerID: 1, startTime: 1.0, endTime: 2.0, confidence: 0.95),
                    ],
                    processingDuration: 0.01,
                    providerName: name,
                    usedFallback: false
                )
            }
        }
        struct SimpleStubTranscriber: ChunkAudioTranscriber {
            actor Counter {
                var count = 0
                func increment() { count += 1 }
            }
            let counter = Counter()
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                await counter.increment()
                return [RawChunkTranscriptSegment(text: "Cleared to land runway 27", confidence: 0.9, startOffset: 0.1, endOffset: 0.8)]
            }
        }

        // 1) Verified bundle uses stitched bundle audio (32,000 frames), NEVER stale fallback WAV (1,600 frames)
        let inspState = InspectingState()
        _ = try await PostFlightPipeline.runForFlight(
            flightID: flightID,
            startedAt: t0,
            fallbackAudioURL: staleWAV,
            recordingDB: db,
            bundlesDirectory: bundleRoot,
            chunkTranscriber: SimpleStubTranscriber(),
            diarizer: InspectingDiarizer(state: inspState, readSamples: { try self.readWAVInt16Samples(at: $0) }),
            commitCriticalSection: Self.allowCommit
        )
        #expect(await inspState.recordedURL?.standardizedFileURL != staleWAV.standardizedFileURL)
        #expect(await inspState.recordedFrames == 32_000)

        // Seed known baseline before testing cancellation & unreadable bundle payload
        let baselineSeg = TranscriptSegmentRecord(
            flightID: flightID,
            timestamp: t0,
            text: "Baseline preserved clearance",
            confidence: 0.99,
            audioStartTime: 0.0,
            audioEndTime: 1.0,
            flightPhase: "cruise",
            speaker: "atc"
        )
        let baselineScore = RadioScoreRecord(
            flightID: flightID,
            pipelineID: "on_device",
            overallScore: 95.0,
            brevityScore: 95.0,
            phraseologyScore: 95.0,
            readbackScore: 95.0,
            responseLatencyScore: 95.0,
            segmentCount: 1,
            pilotSegmentCount: 0,
            atcSegmentCount: 1,
            diarizationProvider: "Baseline"
        )
        try db.savePostFlightAnalysis(flightID: flightID, segments: [baselineSeg], radioScore: baselineScore)
        let baselineSegsSnapshot = try db.transcriptSegments(forFlight: flightID)
        let baselineScoresSnapshot = try db.radioScores(forFlight: flightID)
        let baselineRevSnapshot = try db.transcriptRevision(forFlight: flightID)

        // 2) Cancellation while diarizer is suspended (both normal return and error return) must throw CancellationError and preserve DB
        actor SuspendGate {
            private var enteredCont: CheckedContinuation<Bool, Never>?
            private var releaseCont: CheckedContinuation<Void, Never>?
            private var entryOutcome: Bool?
            private var isReleased = false

            private func resolveEntry(_ entered: Bool) {
                guard entryOutcome == nil else { return }
                entryOutcome = entered
                let cont = enteredCont
                enteredCont = nil
                cont?.resume(returning: entered)
            }

            func markWorkerFinished() {
                resolveEntry(false)
            }

            func waitUntilEntered(timeout: Duration = .seconds(5)) async -> Bool {
                if let entryOutcome { return entryOutcome }
                return await withCheckedContinuation { cont in
                    if let entryOutcome {
                        cont.resume(returning: entryOutcome)
                        return
                    }
                    enteredCont = cont
                    Task {
                        try? await Task.sleep(for: timeout)
                        await self.resolveEntry(false)
                    }
                }
            }

            func enterAndWaitRelease() async {
                resolveEntry(true)
                await withTaskCancellationHandler {
                    await waitForRelease()
                } onCancel: {
                    Task { await self.release() }
                }
            }

            private func waitForRelease() async {
                if isReleased || Task.isCancelled {
                    isReleased = true
                    return
                }
                await withCheckedContinuation { cont in
                    if isReleased || Task.isCancelled {
                        isReleased = true
                        cont.resume()
                        return
                    }
                    releaseCont = cont
                }
            }

            func release() {
                isReleased = true
                releaseCont?.resume()
                releaseCont = nil
            }
        }
        struct SuspendedDiarizer: DiarizationProvider {
            let name = "Suspended Diarizer"
            let gate: SuspendGate
            let throwOnRelease: Bool
            var isAvailable: Bool { get async { true } }
            func prepare() async throws {}
            func diarize(audioURL: URL, maxSpeakers: Int, progressHandler: @Sendable (Double) -> Void) async throws -> DiarizationResult {
                await gate.enterAndWaitRelease()
                if throwOnRelease {
                    throw DiarizationError.processingFailed("provider error after cancel")
                }
                return DiarizationResult(segments: [], processingDuration: 0.01, providerName: name, usedFallback: false)
            }
        }

        for throwOnRelease in [false, true] {
            let gate = SuspendGate()
            let task = Task<PostFlightPipelineResult, any Error> {
                do {
                    let result = try await PostFlightPipeline.runForFlight(
                        flightID: flightID,
                        startedAt: t0,
                        fallbackAudioURL: staleWAV,
                        recordingDB: db,
                        bundlesDirectory: bundleRoot,
                        chunkTranscriber: SimpleStubTranscriber(),
                        diarizer: SuspendedDiarizer(gate: gate, throwOnRelease: throwOnRelease),
                        commitCriticalSection: Self.allowCommit
                    )
                    await gate.markWorkerFinished()
                    return result
                } catch {
                    await gate.markWorkerFinished()
                    throw error
                }
            }
            let entered = await gate.waitUntilEntered()
            if !entered {
                task.cancel()
                await gate.release()
                if let earlyResult = await awaitThrowingTaskBounded(task) {
                    if case .failure(let err) = earlyResult {
                        Issue.record("runForFlight exited before SuspendGate: \(err)")
                    } else {
                        Issue.record("runForFlight completed without entering SuspendGate")
                    }
                } else {
                    if await awaitThrowingTaskBounded(task, timeout: .seconds(1)) == nil {
                        shouldRemoveFixture.withLock { $0 = false }
                    }
                    Issue.record("Timed out waiting for SuspendGate entry")
                }
                return
            }
            task.cancel()
            await gate.release()
            guard let cancelResult = await awaitThrowingTaskBounded(task, timeout: .seconds(5)) else {
                task.cancel()
                if await awaitThrowingTaskBounded(task, timeout: .seconds(1)) == nil {
                    shouldRemoveFixture.withLock { $0 = false }
                }
                Issue.record("SuspendGate worker did not finish within 5s after release (throwOnRelease=\(throwOnRelease))")
                return
            }
            do {
                _ = try cancelResult.get()
                Issue.record("Expected CancellationError for throwOnRelease=\(throwOnRelease)")
            } catch is CancellationError {
                // Expected
            }
            #expect(try db.transcriptSegments(forFlight: flightID) == baselineSegsSnapshot)
            #expect(try db.radioScores(forFlight: flightID) == baselineScoresSnapshot)
            #expect(try db.transcriptRevision(forFlight: flightID) == baselineRevSnapshot)
        }

        // 3) Matching readable manifest + unreadable payload blocks fallback WITHOUT starting transcription
        let manifestURL = writer.bundleURL.appendingPathComponent("manifest.json")
        let originalManifestData = try Data(contentsOf: manifestURL)
        let protocolURL = writer.bundleURL.appendingPathComponent("protocol.json")
        let originalProtocolData = try Data(contentsOf: protocolURL)
        try Data("{corrupt_protocol_json".utf8).write(to: protocolURL)
        let countedTranscriber = SimpleStubTranscriber()
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: staleWAV,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: countedTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed for unreadable payload")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(await countedTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == baselineSegsSnapshot)
        #expect(try db.radioScores(forFlight: flightID) == baselineScoresSnapshot)
        #expect(try db.transcriptRevision(forFlight: flightID) == baselineRevSnapshot)

        // Restore valid protocol.json and corrupt manifest.json with truncated JSON -> must still fail closed without calling transcriber
        try originalProtocolData.write(to: protocolURL)
        try Data("{\"schemaVersion\":1,\"flightID\":".utf8).write(to: writer.bundleURL.appendingPathComponent("manifest.json"))

        switch PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: bundleRoot) {
        case .verificationFailed:
            break
        default:
            Issue.record("Expected .verificationFailed for truncated manifest.json")
        }

        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: staleWAV,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: countedTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed for damaged manifest.json")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(await countedTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID).map(\.text) == ["Baseline preserved clearance"])
        #expect(try db.radioScore(forFlight: flightID)?.overallScore == 95.0)

        // Delete manifest.json while protocol.json and WAV chunks remain -> must still fail closed without calling transcriber
        try FileManager.default.removeItem(at: writer.bundleURL.appendingPathComponent("manifest.json"))
        switch PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: bundleRoot) {
        case .verificationFailed:
            break
        default:
            Issue.record("Expected .verificationFailed when manifest.json is missing alongside bundle artifacts")
        }

        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: staleWAV,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: countedTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed for missing manifest.json")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(await countedTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID).map(\.text) == ["Baseline preserved clearance"])
        #expect(try db.radioScore(forFlight: flightID)?.overallScore == 95.0)

        // Unsealed matching manifest for this flight must fail closed rather than fall back to standalone audio
        let unsealedManifest = BundleManifestV1(
            schemaVersion: 1,
            flightID: flightID,
            sessionID: "20261207T030000Z_R3",
            source: .iphone,
            startedAtUTC: BundleFormatting.utcString(from: t0),
            endedAtUTC: nil,
            timeTrusted: true,
            hasGPS: false,
            aircraftTail: "N81234",
            sealed: false
        )
        try JSONEncoder().encode(unsealedManifest).write(to: writer.bundleURL.appendingPathComponent("manifest.json"))
        switch PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: bundleRoot) {
        case .verificationFailed:
            break
        default:
            Issue.record("Expected .verificationFailed for matching unsealed manifest")
        }
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: staleWAV,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: countedTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed for matching unsealed manifest")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(await countedTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID).map(\.text) == ["Baseline preserved clearance"])
        #expect(try db.radioScore(forFlight: flightID)?.overallScore == 95.0)

        // Restore valid sealed manifest and assert .found before locking permissions to prove chmod 0o000 drives failure
        try originalManifestData.write(to: manifestURL)
        switch PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: bundleRoot) {
        case .found:
            break
        default:
            Issue.record("Expected .found after restoring valid manifest.json before chmod 0o000")
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: writer.bundleURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: writer.bundleURL.path) }
        if Darwin.access(writer.bundleURL.path, R_OK) != 0 {
            do {
                _ = try await PostFlightPipeline.runForFlight(
                    flightID: flightID,
                    startedAt: t0,
                    fallbackAudioURL: staleWAV,
                    recordingDB: db,
                    bundlesDirectory: bundleRoot,
                    chunkTranscriber: countedTranscriber,
                    commitCriticalSection: Self.allowCommit
                )
                Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed on unreadable bundle directory")
            } catch let error as PostFlightPipelineError {
                guard case .bundleVerificationFailed = error else {
                    Issue.record("Unexpected PostFlightPipelineError: \(error)")
                    return
                }
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: writer.bundleURL.path)
        switch PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: bundleRoot) {
        case .found:
            break
        default:
            Issue.record("Expected .found again after restoring 0o755 permissions on valid sealed bundle")
        }

        // Deterministic permission-denied lookup failure regardless of runner UID privileges
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightID,
                startedAt: t0,
                fallbackAudioURL: staleWAV,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                bundleReader: { _ in
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXErrorCode.EACCES.rawValue))
                },
                chunkTranscriber: countedTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed on injected EACCES bundle read")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError on injected EACCES: \(error)")
                return
            }
        }
        #expect(await countedTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == baselineSegsSnapshot)
        #expect(try db.radioScores(forFlight: flightID) == baselineScoresSnapshot)
        #expect(try db.transcriptRevision(forFlight: flightID) == baselineRevSnapshot)

        let lockedParent = dir.appendingPathComponent("LockedParent", isDirectory: true)
        let lockedBundles = lockedParent.appendingPathComponent("Bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedBundles, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedParent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedParent.path) }
        if Darwin.access(lockedParent.path, R_OK | X_OK) != 0 {
            do {
                _ = try await PostFlightPipeline.runForFlight(
                    flightID: flightID,
                    startedAt: t0,
                    fallbackAudioURL: staleWAV,
                    recordingDB: db,
                    bundlesDirectory: lockedBundles,
                    chunkTranscriber: countedTranscriber,
                    commitCriticalSection: Self.allowCommit
                )
                Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed on unreadable bundlesDirectory parent")
            } catch let error as PostFlightPipelineError {
                guard case .bundleVerificationFailed = error else {
                    Issue.record("Unexpected PostFlightPipelineError: \(error)")
                    return
                }
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedParent.path)
        #expect(await countedTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == baselineSegsSnapshot)
        #expect(try db.radioScores(forFlight: flightID) == baselineScoresSnapshot)
        #expect(try db.transcriptRevision(forFlight: flightID) == baselineRevSnapshot)

        // Non-directory bundlesDirectory also fails closed rather than falling back to local WAV
        switch PostFlightPipeline.locateSealedBundle(forFlightID: flightID, bundlesDirectory: staleWAV) {
        case .verificationFailed:
            break
        default:
            Issue.record("Expected .verificationFailed when bundlesDirectory is a file")
        }
    }

    @Test func transcriptReplacementInvalidatesStaleRadioScoresAcrossPipelinesAndDirectWrites() async throws {
        let dir = try makeTempDir("score-invalidation")
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try makeTestDatabase(in: dir)
        let wavURL = dir.appendingPathComponent("audio.wav")
        let chunker = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 10)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 300))
        _ = try await chunker.finish()
        try FileManager.default.copyItem(at: dir.appendingPathComponent("chunk-00000000.wav"), to: wavURL)

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_762_004_000)
        try db.insertPhaseMarker(
            PhaseMarkerRecord(
                flightID: flightID,
                phase: FlightPhaseType.cruise.rawValue,
                startTimestamp: t0,
                endTimestamp: t0.addingTimeInterval(10),
                // Synthetic coordinates
                latitude: 10.0,
                longitude: 20.0
            )
        )
        let metadata = FlightMetadata(
            aircraftType: "C172",
            pilotName: nil,
            departureICAO: nil,
            arrivalICAO: nil,
            date: t0,
            durationSeconds: 10.0
        )

        struct DynamicTranscriber: ChunkAudioTranscriber {
            let line: String
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                [RawChunkTranscriptSegment(text: line, confidence: 0.95, startOffset: 0.0, endOffset: 1.0)]
            }
        }

        // Seed a second flight with a distinct score to verify invalidation never deletes scores across other flights
        let otherFlightID = UUID()
        let otherSeedSeg = TranscriptSegmentRecord(flightID: otherFlightID, timestamp: t0, text: "Other flight clearance", confidence: 0.95, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let otherSeedScore = RadioScoreRecord(flightID: otherFlightID, pipelineID: "on_device", overallScore: 76.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "OtherFlight")
        try db.savePostFlightAnalysis(flightID: otherFlightID, segments: [otherSeedSeg], radioScore: otherSeedScore)
        let otherSeedScoresBefore = try db.radioScores(forFlight: otherFlightID)
        #expect(otherSeedScoresBefore.count == 1)

        let otherAltFlightID = UUID()
        let otherAltSeg = TranscriptSegmentRecord(flightID: otherAltFlightID, timestamp: t0, text: "Other alt flight clearance", confidence: 0.95, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let otherAltScore = RadioScoreRecord(flightID: otherAltFlightID, pipelineID: "alt_pipeline", overallScore: 84.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "OtherAltFlight")
        try db.savePostFlightAnalysis(flightID: otherAltFlightID, segments: [otherAltSeg], radioScore: otherAltScore)
        let otherAltScoresBefore = try db.radioScores(forFlight: otherAltFlightID)
        #expect(otherAltScoresBefore.count == 1)

        // Path A: Run pipeline 1 ("on_device"), then switch to pipeline 2 ("alt_pipeline")
        _ = try await PostFlightPipeline.runOnAudioFile(
            flightID: flightID,
            audioURL: wavURL,
            trustedAudioRoot: dir,
            startedAt: t0,
            pipelineID: "on_device",
            recordingDB: db,
            chunkTranscriber: DynamicTranscriber(line: "Roger pipeline one N81234"),
            commitCriticalSection: Self.allowCommit
        )
        #expect(try db.radioScore(forFlight: flightID, pipelineID: "on_device") != nil)

        _ = try await PostFlightPipeline.runOnAudioFile(
            flightID: flightID,
            audioURL: wavURL,
            trustedAudioRoot: dir,
            startedAt: t0,
            pipelineID: "alt_pipeline",
            recordingDB: db,
            chunkTranscriber: DynamicTranscriber(line: "Wilco pipeline two N81234"),
            commitCriticalSection: Self.allowCommit
        )
        #expect(try db.radioScore(forFlight: flightID, pipelineID: "on_device") == nil)
        #expect(try db.radioScore(forFlight: flightID, pipelineID: "alt_pipeline") != nil)
        #expect(try db.radioScores(forFlight: flightID).count == 1)
        #expect(try db.radioScores(forFlight: otherFlightID) == otherSeedScoresBefore)
        #expect(try db.radioScores(forFlight: otherAltFlightID) == otherAltScoresBefore)
        let promptAfterAlt = try FlightSummaryBuilder.buildPrompt(flightID: flightID, recordingDB: db, metadata: metadata)
        #expect(promptAfterAlt.localizedCaseInsensitiveContains("wilco pipeline two"))
        #expect(!promptAfterAlt.contains("pipeline one"))
        #expect(promptAfterAlt.contains("Radio Technique:"))

        // Path B: Direct TranscriptionService persist=true replacement clears all derived radio scores for target flight only
        let service = TranscriptionService(recordingDB: db)
        _ = try await service.transcribeAudioFile(
            flightID: flightID,
            audioURL: wavURL,
            trustedAudioRoot: dir,
            startedAt: t0,
            chunkTranscriber: DynamicTranscriber(line: "Direct transcription three N81234"),
            persist: true,
            commitCriticalSection: { _, operation in try operation() }
        )
        #expect(try db.transcriptSegments(forFlight: flightID).map(\.text) == ["direct transcription three n81234"])
        #expect(try db.radioScores(forFlight: flightID).isEmpty)
        #expect(try db.radioScores(forFlight: otherFlightID) == otherSeedScoresBefore)
        #expect(try db.radioScores(forFlight: otherAltFlightID) == otherAltScoresBefore)
        let promptAfterDirect = try FlightSummaryBuilder.buildPrompt(flightID: flightID, recordingDB: db, metadata: metadata)
        #expect(promptAfterDirect.localizedCaseInsensitiveContains("direct transcription three"))
        #expect(!promptAfterDirect.contains("Radio Technique:"))
    }

    @Test func blockedProducerShutdownEarlyConsumerExitDirectCancelAndSnapshotConsistency() async throws {
        let dir = try makeTempDir("concurrency-r4")
        let shouldRemoveFixture = MutexBox(true)
        defer {
            if shouldRemoveFixture.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: dir)
            }
        }

        let db = try makeTestDatabase(in: dir)
        let wavURL = dir.appendingPathComponent("audio.wav")
        let chunker = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 10)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 300))
        _ = try await chunker.finish()
        try FileManager.default.copyItem(at: dir.appendingPathComponent("chunk-00000000.wav"), to: wavURL)

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_762_005_000)
        try db.insertPhaseMarker(
            PhaseMarkerRecord(
                flightID: flightID,
                phase: FlightPhaseType.cruise.rawValue,
                startTimestamp: t0,
                endTimestamp: t0.addingTimeInterval(10),
                latitude: 10.0,
                longitude: 20.0
            )
        )
        let seedSeg = TranscriptSegmentRecord(
            flightID: flightID,
            timestamp: t0,
            text: "Original clearance preserved",
            confidence: 0.99,
            audioStartTime: 0.0,
            audioEndTime: 1.0,
            flightPhase: "cruise",
            speaker: "atc"
        )
        let seedScore = RadioScoreRecord(
            flightID: flightID,
            pipelineID: "on_device",
            overallScore: 93.0,
            brevityScore: 93.0,
            phraseologyScore: 93.0,
            readbackScore: 93.0,
            responseLatencyScore: 93.0,
            segmentCount: 1,
            pilotSegmentCount: 0,
            atcSegmentCount: 1,
            diarizationProvider: "Seeded"
        )
        try db.savePostFlightAnalysis(flightID: flightID, segments: [seedSeg], radioScore: seedScore)
        let preStreamSegs = try db.transcriptSegments(forFlight: flightID)
        let preStreamScores = try db.radioScores(forFlight: flightID)
        let preStreamRev = try db.transcriptRevision(forFlight: flightID)

        actor BlockedSignal {
            private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
            private var aborted = false
            private(set) var blockedCount = 0
            private(set) var cancelCalled = false
            private(set) var finalizeCalled = false
            private(set) var sendResults: [Bool] = []
            private(set) var feederCompleted = false

            func markProducerBlocked() {
                blockedCount += 1
                let waiters = blockedWaiters
                blockedWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }

            func waitUntilProducerBlocked() async {
                if blockedCount > 0 || aborted { return }
                await withCheckedContinuation { cont in
                    blockedWaiters.append(cont)
                }
            }

            func abortWaitersForTeardown() {
                aborted = true
                let waiters = blockedWaiters
                blockedWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }

            func recordSendResult(_ accepted: Bool) { sendResults.append(accepted) }
            func markFeederCompleted() { feederCompleted = true }
            func markCanceled() { cancelCalled = true }
            func markFinalized() { finalizeCalled = true }
        }

        enum TimeoutError: Error { case timedOut }
        final class WatchdogState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
        }
        /// Unstructured watchdog claiming `state.finished` before cancelling the timer and confirming worker drain on timeout.
        @Sendable func runWithWatchdog<T: Sendable>(
            seconds: Double = 2.0,
            onTimeout: (@Sendable () async -> Void)? = nil,
            operation: @escaping @Sendable () async throws -> T
        ) async throws -> T {
            let state = WatchdogState()
            let timerBox = MutexBox<Task<Void, Never>?>(nil)
            let opTask = Task<T, any Error> {
                try await operation()
            }
            return try await withCheckedThrowingContinuation { cont in
                let tTask = Task<Void, Never> {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let shouldResume = state.lock.withLock { () -> Bool in
                        if state.finished { return false }
                        state.finished = true
                        return true
                    }
                    if shouldResume {
                        opTask.cancel()
                        if let onTimeout {
                            await onTimeout()
                        }
                        let drained = await awaitThrowingTaskBounded(opTask, timeout: .seconds(2)) != nil
                        if !drained {
                            shouldRemoveFixture.withLock { $0 = false }
                            Issue.record("runWithWatchdog worker did not drain within 2s after timeout cancellation")
                        }
                        cont.resume(throwing: TimeoutError.timedOut)
                    }
                }
                timerBox.withLock { $0 = tTask }
                Task<Void, Never> {
                    let result = await opTask.result
                    let shouldResume = state.lock.withLock { () -> Bool in
                        if state.finished { return false }
                        state.finished = true
                        return true
                    }
                    if shouldResume {
                        timerBox.withLock { $0 }?.cancel()
                        cont.resume(with: result)
                    }
                }
            }
        }

        // 1) Blocked producer wakes when consumer/analyzer throws after waitingProducers registration
        struct ConsumerBoom: Error, Equatable {}
        let pcm = makePCMBuffer(sampleCount: 400, amplitude: 200)
        do {
            let sig = BlockedSignal()
            struct BlockedFailTranscriber: ChunkAudioTranscriber {
                let sig: BlockedSignal
                let pcm: AVAudioPCMBuffer
                func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                    try await AppleOnDeviceChunkTranscriber.runStreamingAnalysis(
                        maxBufferedChunks: 1,
                        onProducerBlocked: { Task { await sig.markProducerBlocked() } },
                        feed: { channel in
                            let first = await channel.send(AnalyzerInput(buffer: pcm))
                            await sig.recordSendResult(first)
                            let second = await channel.send(AnalyzerInput(buffer: pcm)) // suspends in waitingProducers
                            await sig.recordSendResult(second)
                            await sig.markFeederCompleted()
                        },
                        analyze: { _ in
                            await sig.waitUntilProducerBlocked()
                            throw ConsumerBoom()
                        },
                        finalize: { await sig.markFinalized() },
                        cancelAnalyzer: { await sig.markCanceled() },
                        collect: { [] }
                    )
                }
            }
            try await runWithWatchdog(onTimeout: { await sig.abortWaitersForTeardown() }) {
                do {
                    _ = try await PostFlightPipeline.runOnAudioFile(
                        flightID: flightID,
                        audioURL: wavURL,
                        trustedAudioRoot: dir,
                        startedAt: t0,
                        recordingDB: db,
                        chunkTranscriber: BlockedFailTranscriber(sig: sig, pcm: pcm),
                        commitCriticalSection: Self.allowCommit
                    )
                    Issue.record("Expected ConsumerBoom")
                } catch is ConsumerBoom {
                    // Expected
                }
            }
            #expect(await sig.blockedCount >= 1)
            #expect(await sig.cancelCalled == true)
            #expect(await sig.finalizeCalled == false)
            #expect(await sig.feederCompleted == true)
            #expect(await sig.sendResults == [true, false])
            #expect(try db.transcriptSegments(forFlight: flightID) == preStreamSegs)
            #expect(try db.radioScores(forFlight: flightID) == preStreamScores)
            #expect(try db.transcriptRevision(forFlight: flightID) == preStreamRev)
        }

        // 2) Blocked producer wakes when parent task is cancelled after waitingProducers registration
        do {
            let sig = BlockedSignal()
            struct BlockedCancelTranscriber: ChunkAudioTranscriber {
                let sig: BlockedSignal
                let pcm: AVAudioPCMBuffer
                func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                    try await AppleOnDeviceChunkTranscriber.runStreamingAnalysis(
                        maxBufferedChunks: 1,
                        onProducerBlocked: { Task { await sig.markProducerBlocked() } },
                        feed: { channel in
                            let first = await channel.send(AnalyzerInput(buffer: pcm))
                            await sig.recordSendResult(first)
                            let second = await channel.send(AnalyzerInput(buffer: pcm))
                            await sig.recordSendResult(second)
                            await sig.markFeederCompleted()
                        },
                        analyze: { _ in
                            while !Task.isCancelled {
                                try await Task.sleep(nanoseconds: 5_000_000)
                            }
                            throw CancellationError()
                        },
                        finalize: { await sig.markFinalized() },
                        cancelAnalyzer: { await sig.markCanceled() },
                        collect: { [] }
                    )
                }
            }
            let parentTask = Task {
                try await PostFlightPipeline.runOnAudioFile(
                    flightID: flightID,
                    audioURL: wavURL,
                    trustedAudioRoot: dir,
                    startedAt: t0,
                    recordingDB: db,
                    chunkTranscriber: BlockedCancelTranscriber(sig: sig, pcm: pcm),
                    commitCriticalSection: Self.allowCommit
                )
            }
            try await runWithWatchdog(onTimeout: {
                parentTask.cancel()
                await sig.abortWaitersForTeardown()
            }) {
                await sig.waitUntilProducerBlocked()
                parentTask.cancel()
                do {
                    _ = try await parentTask.value
                    Issue.record("Expected CancellationError")
                } catch is CancellationError {
                    // Expected
                }
            }
            #expect(await sig.blockedCount >= 1)
            #expect(await sig.cancelCalled == true)
            #expect(await sig.finalizeCalled == false)
            #expect(await sig.feederCompleted == true)
            #expect(await sig.sendResults == [true, false])
            #expect(try db.transcriptSegments(forFlight: flightID) == preStreamSegs)
            #expect(try db.radioScores(forFlight: flightID) == preStreamScores)
            #expect(try db.transcriptRevision(forFlight: flightID) == preStreamRev)
        }

        // 3) Early consumer completion gates feeder after first receive so send 3 is guaranteed parked at consumer exit
        do {
            let sig = BlockedSignal()
            actor ReceiveGate {
                private var waiters: [CheckedContinuation<Void, Never>] = []
                private var didReceive = false
                func markFirstReceived() {
                    didReceive = true
                    let list = waiters
                    waiters.removeAll()
                    for w in list { w.resume() }
                }
                func waitForFirstReceive() async {
                    if didReceive { return }
                    await withCheckedContinuation { cont in waiters.append(cont) }
                }
                func abortForTeardown() { markFirstReceived() }
            }
            let receiveGate = ReceiveGate()
            struct EarlyConsumerExitTranscriber: ChunkAudioTranscriber {
                let sig: BlockedSignal
                let receiveGate: ReceiveGate
                let pcm: AVAudioPCMBuffer
                func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                    try await AppleOnDeviceChunkTranscriber.runStreamingAnalysis(
                        maxBufferedChunks: 1,
                        onProducerBlocked: { Task { await sig.markProducerBlocked() } },
                        feed: { channel in
                            // Send 1 fills capacity-1 queue without blocking, then wait for consumer to pop it
                            guard await channel.send(AnalyzerInput(buffer: pcm)) else { return }
                            await receiveGate.waitForFirstReceive()
                            // Queue is now empty: send 2 refills queue, send 3 MUST park in waitingProducers
                            for _ in 0..<3 {
                                let ok = await channel.send(AnalyzerInput(buffer: pcm))
                                await sig.recordSendResult(ok)
                                if !ok { break }
                            }
                            await sig.markFeederCompleted()
                        },
                        analyze: { channel in
                            var iter = channel.makeAsyncIterator()
                            _ = await iter.next()
                            await receiveGate.markFirstReceived()
                            await sig.waitUntilProducerBlocked()
                            // Consumer exits while send 3 is parked and no further next() will ever run!
                        },
                        finalize: { await sig.markFinalized() },
                        cancelAnalyzer: { await sig.markCanceled() },
                        collect: { [] }
                    )
                }
            }
            try await runWithWatchdog(onTimeout: {
                await receiveGate.abortForTeardown()
                await sig.abortWaitersForTeardown()
            }) {
                do {
                    _ = try await PostFlightPipeline.runOnAudioFile(
                        flightID: flightID,
                        audioURL: wavURL,
                        trustedAudioRoot: dir,
                        startedAt: t0,
                        recordingDB: db,
                        chunkTranscriber: EarlyConsumerExitTranscriber(sig: sig, receiveGate: receiveGate, pcm: pcm),
                        commitCriticalSection: Self.allowCommit
                    )
                    Issue.record("Expected AudioBatchTranscriptionError.incompleteAnalysis")
                } catch let error as AudioBatchTranscriptionError {
                    guard case .incompleteAnalysis = error else {
                        Issue.record("Unexpected AudioBatchTranscriptionError: \(error)")
                        return
                    }
                }
            }
            #expect(await sig.blockedCount == 1)
            #expect(await sig.cancelCalled == true)
            #expect(await sig.finalizeCalled == false)
            #expect(await sig.feederCompleted == true)
            #expect(await sig.sendResults == [true, false])
            #expect(try db.transcriptSegments(forFlight: flightID) == preStreamSegs)
            #expect(try db.radioScores(forFlight: flightID) == preStreamScores)
            #expect(try db.transcriptRevision(forFlight: flightID) == preStreamRev)
        }

        // 4) Direct persist=true transcribeAudioFile & transcribeBundle preserve transcript & score when cancelled mid-transcription
        actor TranscribeGate {
            private var enteredCont: CheckedContinuation<Bool, Never>?
            private var releaseCont: CheckedContinuation<Void, Never>?
            private var entryOutcome: Bool?
            private var released = false

            private func resolveEntry(_ entered: Bool) {
                guard entryOutcome == nil else { return }
                entryOutcome = entered
                let cont = enteredCont
                enteredCont = nil
                cont?.resume(returning: entered)
            }
            func markWorkerFinished() {
                resolveEntry(false)
            }
            func waitEntered(timeout: Duration = .seconds(5)) async -> Bool {
                if let entryOutcome { return entryOutcome }
                return await withCheckedContinuation { cont in
                    if let entryOutcome {
                        cont.resume(returning: entryOutcome)
                        return
                    }
                    enteredCont = cont
                    Task {
                        try? await Task.sleep(for: timeout)
                        await self.resolveEntry(false)
                    }
                }
            }
            func enterAndWait() async {
                resolveEntry(true)
                await withTaskCancellationHandler {
                    await waitForRelease()
                } onCancel: {
                    Task { await self.release() }
                }
            }
            private func waitForRelease() async {
                if released || Task.isCancelled {
                    released = true
                    return
                }
                await withCheckedContinuation { cont in
                    if released || Task.isCancelled {
                        released = true
                        cont.resume()
                        return
                    }
                    releaseCont = cont
                }
            }
            func release() {
                released = true
                releaseCont?.resume()
                releaseCont = nil
            }
        }
        struct SuspendedTranscriber: ChunkAudioTranscriber {
            let gate: TranscribeGate
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                await gate.enterAndWait()
                return [RawChunkTranscriptSegment(text: "Cancelled overwrite segment", confidence: 0.9, startOffset: 0, endOffset: 1)]
            }
        }

        let service = TranscriptionService(recordingDB: db)
        let preAudioCancelSegs = try db.transcriptSegments(forFlight: flightID)
        let preAudioCancelScores = try db.radioScores(forFlight: flightID)
        let preAudioCancelRev = try db.transcriptRevision(forFlight: flightID)
        let audioGate = TranscribeGate()
        let audioCancelTask = Task<[TranscriptSegmentRecord], any Error> {
            do {
                let res = try await service.transcribeAudioFile(
                    flightID: flightID,
                    audioURL: wavURL,
                    trustedAudioRoot: dir,
                    startedAt: t0,
                    chunkTranscriber: SuspendedTranscriber(gate: audioGate),
                    persist: true,
                    commitCriticalSection: { _, operation in try operation() }
                )
                await audioGate.markWorkerFinished()
                return res
            } catch {
                await audioGate.markWorkerFinished()
                throw error
            }
        }
        let enteredAudioGate = await audioGate.waitEntered()
        if !enteredAudioGate {
            audioCancelTask.cancel()
            await audioGate.release()
            if let early = await awaitThrowingTaskBounded(audioCancelTask) {
                if case .failure(let err) = early {
                    Issue.record("transcribeAudioFile exited before TranscribeGate: \(err)")
                } else {
                    Issue.record("transcribeAudioFile finished without entering TranscribeGate")
                }
            } else {
                if await awaitThrowingTaskBounded(audioCancelTask, timeout: .seconds(1)) == nil {
                    shouldRemoveFixture.withLock { $0 = false }
                }
                Issue.record("Timed out waiting for audioGate entry")
            }
            return
        }
        audioCancelTask.cancel()
        await audioGate.release()
        guard let audioCancelResult = await awaitThrowingTaskBounded(audioCancelTask, timeout: .seconds(5)) else {
            audioCancelTask.cancel()
            if await awaitThrowingTaskBounded(audioCancelTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("audioCancelTask did not finish within 5s after audioGate release")
            return
        }
        await #expect(throws: CancellationError.self) {
            _ = try audioCancelResult.get()
        }
        #expect(try db.transcriptSegments(forFlight: flightID) == preAudioCancelSegs)
        #expect(try db.radioScores(forFlight: flightID) == preAudioCancelScores)
        #expect(try db.transcriptRevision(forFlight: flightID) == preAudioCancelRev)

        let bundleRoot = dir.appendingPathComponent("CancelBundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
        let cancelWriter = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: flightID,
            sessionID: "20261207T040000Z_CANCEL",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let cancelChunker = try ChunkedWAVRecorder(directoryURL: cancelWriter.bundleURL, chunkDurationSeconds: 10)
        try await cancelChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 300))
        _ = try await cancelChunker.finish(at: t0.addingTimeInterval(1))
        try await cancelWriter.seal(endedAt: t0.addingTimeInterval(1))
        let cancelBundle = try FlightBundleReader.read(bundleURL: cancelWriter.bundleURL, verifyChecksums: true)

        let preBundleCancelSegs = try db.transcriptSegments(forFlight: flightID)
        let preBundleCancelScores = try db.radioScores(forFlight: flightID)
        let preBundleCancelRev = try db.transcriptRevision(forFlight: flightID)
        let bundleGate = TranscribeGate()
        let bundleCancelTask = Task<[TranscriptSegmentRecord], any Error> {
            do {
                let res = try await service.transcribeBundle(
                    cancelBundle,
                    chunkTranscriber: SuspendedTranscriber(gate: bundleGate),
                    persist: true,
                    commitCriticalSection: { _, operation in try operation() }
                )
                await bundleGate.markWorkerFinished()
                return res
            } catch {
                await bundleGate.markWorkerFinished()
                throw error
            }
        }
        let enteredBundleGate = await bundleGate.waitEntered()
        if !enteredBundleGate {
            bundleCancelTask.cancel()
            await bundleGate.release()
            if let early = await awaitThrowingTaskBounded(bundleCancelTask) {
                if case .failure(let err) = early {
                    Issue.record("transcribeBundle exited before TranscribeGate: \(err)")
                } else {
                    Issue.record("transcribeBundle finished without entering TranscribeGate")
                }
            } else {
                if await awaitThrowingTaskBounded(bundleCancelTask, timeout: .seconds(1)) == nil {
                    shouldRemoveFixture.withLock { $0 = false }
                }
                Issue.record("Timed out waiting for bundleGate entry")
            }
            return
        }
        bundleCancelTask.cancel()
        await bundleGate.release()
        guard let bundleCancelResult = await awaitThrowingTaskBounded(bundleCancelTask, timeout: .seconds(5)) else {
            bundleCancelTask.cancel()
            if await awaitThrowingTaskBounded(bundleCancelTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("bundleCancelTask did not finish within 5s after bundleGate release")
            return
        }
        await #expect(throws: CancellationError.self) {
            _ = try bundleCancelResult.get()
        }
        #expect(try db.transcriptSegments(forFlight: flightID) == preBundleCancelSegs)
        #expect(try db.radioScores(forFlight: flightID) == preBundleCancelScores)
        #expect(try db.transcriptRevision(forFlight: flightID) == preBundleCancelRev)

        // 5) Concurrent FlightSummaryBuilder.buildPrompt always reads one consistent snapshot
        let metadata = FlightMetadata(
            aircraftType: "C172",
            pilotName: nil,
            departureICAO: nil,
            arrivalICAO: nil,
            date: t0,
            durationSeconds: 10.0
        )
        let segA = TranscriptSegmentRecord(flightID: flightID, timestamp: t0, text: "Alpha clearance", confidence: 0.99, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let scoreA = RadioScoreRecord(flightID: flightID, pipelineID: "pA", overallScore: 100.0, brevityScore: 100.0, phraseologyScore: 100.0, readbackScore: 100.0, responseLatencyScore: 100.0, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "A")
        let segB = TranscriptSegmentRecord(flightID: flightID, timestamp: t0, text: "Bravo clearance", confidence: 0.99, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let scoreB = RadioScoreRecord(flightID: flightID, pipelineID: "pB", overallScore: 40.0, brevityScore: 40.0, phraseologyScore: 40.0, readbackScore: 40.0, responseLatencyScore: 40.0, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "B")
        try db.savePostFlightAnalysis(flightID: flightID, segments: [segA], radioScore: scoreA)

        // Deterministic mid-snapshot interleaving: read transcripts under Alpha, commit Bravo before radioScore read,
        // and verify buildPrompt sees Alpha + Overall 100/100 consistently from its single snapshot.
        let bravoCommitError = MutexBox<String?>(nil)
        let bravoCommitGroup = DispatchGroup()
        defer {
            if bravoCommitGroup.wait(timeout: .now() + 5) == .timedOut {
                shouldRemoveFixture.withLock { $0 = false }
                Issue.record("bravoCommitGroup worker failed to drain within 5s before fixture cleanup")
            }
        }
        let interleavedPrompt = try FlightSummaryBuilder.buildPrompt(
            flightID: flightID,
            recordingDB: db,
            metadata: metadata,
            afterTranscriptRead: {
                let done = DispatchSemaphore(value: 0)
                bravoCommitGroup.enter()
                DispatchQueue.global().async {
                    defer { bravoCommitGroup.leave() }
                    do {
                        try db.savePostFlightAnalysis(flightID: flightID, segments: [segB], radioScore: scoreB)
                    } catch {
                        bravoCommitError.withLock { $0 = "\(error)" }
                    }
                    done.signal()
                }
                if done.wait(timeout: .now() + 5) == .timedOut {
                    bravoCommitError.withLock { $0 = "Timed out committing Bravo mid-snapshot" }
                }
            }
        )
        if bravoCommitGroup.wait(timeout: .now() + 5) == .timedOut {
            shouldRemoveFixture.withLock { $0 = false }
            Issue.record("Timed out draining bravoCommitGroup")
            return
        }
        try #require(bravoCommitError.withLock { $0 } == nil)
        #expect(interleavedPrompt.contains("Alpha clearance"))
        #expect(interleavedPrompt.contains("Overall 100/100"))
        #expect(!interleavedPrompt.contains("Bravo clearance"))
        #expect(!interleavedPrompt.contains("Overall 40/100"))

        let postCommitPrompt = try FlightSummaryBuilder.buildPrompt(flightID: flightID, recordingDB: db, metadata: metadata)
        #expect(postCommitPrompt.contains("Bravo clearance"))
        #expect(postCommitPrompt.contains("Overall 40/100"))
        #expect(!postCommitPrompt.contains("Alpha clearance"))
        #expect(!postCommitPrompt.contains("Overall 100/100"))
    }

    @Test func v4MigrationPreservesExistingV3TranscriptsAndSupportsScoredAnalysis() throws {
        let dir = try makeTempDir("v3-upgrade")
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("recording.sqlite").path
        let pool = try DatabasePool(path: dbPath)

        // Seed schema at v3 (exact v1, v2_debrief, v3_bundle_events tables without speaker or radio_scores)
        var v3Migrator = DatabaseMigrator()
        v3Migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS track_points (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    latitude REAL NOT NULL,
                    longitude REAL NOT NULL,
                    altitudeFeet REAL NOT NULL,
                    groundSpeedKnots REAL NOT NULL,
                    verticalSpeedFPM REAL NOT NULL,
                    courseDegrees REAL NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS transcript_segments (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    text TEXT NOT NULL,
                    confidence REAL NOT NULL,
                    audioStartTime REAL NOT NULL,
                    audioEndTime REAL NOT NULL,
                    flightPhase TEXT NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS phase_markers (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    phase TEXT NOT NULL,
                    startTimestamp REAL NOT NULL,
                    endTimestamp REAL,
                    latitude REAL NOT NULL,
                    longitude REAL NOT NULL
                )
                """)
        }
        v3Migrator.registerMigration("v2_debrief") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS debrief_results (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    narrativeSummary TEXT NOT NULL,
                    phaseObservationsJSON TEXT NOT NULL,
                    improvementsJSON TEXT NOT NULL,
                    overallRating INTEGER NOT NULL,
                    generatedAt REAL NOT NULL,
                    promptTokensEstimate INTEGER,
                    responseTokensEstimate INTEGER
                )
                """)
        }
        v3Migrator.registerMigration("v3_bundle_events") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS bundle_events (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    eventType TEXT NOT NULL,
                    detail TEXT NOT NULL
                )
                """)
        }
        try v3Migrator.migrate(pool)

        let flightID = UUID()
        let segID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_762_006_000)
        try pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO transcript_segments (id, flightID, timestamp, text, confidence, audioStartTime, audioEndTime, flightPhase)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [segID, flightID, t0, "Pre-upgrade radio call", 0.91, 1.0, 3.0, "cruise"]
            )
        }

        // Reopen through RecordingDatabase -> triggers v4_speaker_and_radio_scores migration
        let upgradedDB = try RecordingDatabase(dbPool: pool)
        let migratedSegs = try upgradedDB.transcriptSegments(forFlight: flightID)
        try #require(migratedSegs.count == 1)
        #expect(migratedSegs[0].id == segID)
        #expect(migratedSegs[0].text == "Pre-upgrade radio call")
        #expect(abs(migratedSegs[0].timestamp.timeIntervalSince(t0)) < 0.001)
        #expect(abs(migratedSegs[0].confidence - 0.91) < 0.001)
        #expect(migratedSegs[0].audioStartTime == 1.0)
        #expect(migratedSegs[0].audioEndTime == 3.0)
        #expect(migratedSegs[0].flightPhase == "cruise")
        #expect(migratedSegs[0].speaker == nil)
        #expect(try upgradedDB.radioScores(forFlight: flightID).isEmpty)

        // Save scored analysis onto upgraded DB and reload
        let scoredSeg = TranscriptSegmentRecord(
            id: segID,
            flightID: flightID,
            timestamp: t0,
            text: "Post-upgrade scored call",
            confidence: 0.96,
            audioStartTime: 1.0,
            audioEndTime: 3.0,
            flightPhase: "cruise",
            speaker: SpeakerRole.pilot.rawValue
        )
        let score = RadioScoreRecord(
            flightID: flightID,
            pipelineID: "on_device",
            overallScore: 89.0,
            brevityScore: 90.0,
            phraseologyScore: 88.0,
            readbackScore: nil,
            responseLatencyScore: nil,
            segmentCount: 1,
            pilotSegmentCount: 1,
            atcSegmentCount: 0,
            diarizationProvider: "Upgraded Provider"
        )
        try upgradedDB.savePostFlightAnalysis(flightID: flightID, segments: [scoredSeg], radioScore: score)

        let reloadedSegs = try upgradedDB.transcriptSegments(forFlight: flightID)
        let reloadedScore = try #require(try upgradedDB.radioScore(forFlight: flightID))
        let snapshot = try upgradedDB.flightSummarySnapshot(forFlight: flightID)
        #expect(reloadedSegs.map(\.speaker) == [SpeakerRole.pilot.rawValue])
        #expect(reloadedSegs.map(\.text) == ["Post-upgrade scored call"])
        #expect(reloadedScore.overallScore == 89.0)
        #expect(snapshot.transcriptSegments.map(\.text) == ["Post-upgrade scored call"])
        #expect(snapshot.transcriptSegments.map(\.speaker) == [SpeakerRole.pilot.rawValue])
        #expect(snapshot.radioScore?.overallScore == 89.0)
    }

    private nonisolated struct DynamicRecordingTranscriber: ChunkAudioTranscriber {
        actor State {
            var recordedURLs: [URL] = []
            var recordedFirstSamples: [Int16] = []
            func record(_ url: URL, firstSample: Int16?) {
                recordedURLs.append(url)
                if let firstSample {
                    recordedFirstSamples.append(firstSample)
                }
            }
        }
        let text: String
        let sampleReader: (@Sendable (URL) throws -> [Int16])?
        let state = State()
        init(text: String, sampleReader: (@Sendable (URL) throws -> [Int16])? = nil) {
            self.text = text
            self.sampleReader = sampleReader
        }
        func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
            let sample = try sampleReader?(audioURL).first
            await state.record(audioURL, firstSample: sample)
            return [RawChunkTranscriptSegment(text: text, confidence: 0.95, startOffset: 0.0, endOffset: 1.2)]
        }
    }

    private nonisolated struct CallCounterTranscriber: ChunkAudioTranscriber {
        actor Counter {
            var count = 0
            func bump() { count += 1 }
        }
        let counter = Counter()
        let text: String
        func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
            await counter.bump()
            return [RawChunkTranscriptSegment(text: text, confidence: 0.95, startOffset: 0.1, endOffset: 0.8)]
        }
    }

    private actor AsyncStageGate {
        private var enteredCont: CheckedContinuation<Bool, Never>?
        private var releaseCont: CheckedContinuation<Void, Never>?
        private var entryOutcome: Bool?
        private var released = false
        private(set) var stagedRootURL: URL?

        private func resolveEntry(_ outcome: Bool) {
            guard entryOutcome == nil else { return }
            entryOutcome = outcome
            let cont = enteredCont
            enteredCont = nil
            cont?.resume(returning: outcome)
        }
        func waitEntered(timeout: Duration = .seconds(5)) async -> Bool {
            if let entryOutcome { return entryOutcome }
            return await withCheckedContinuation { cont in
                if let entryOutcome {
                    cont.resume(returning: entryOutcome)
                    return
                }
                enteredCont = cont
                Task {
                    try? await Task.sleep(for: timeout)
                    await self.resolveEntry(false)
                }
            }
        }
        func failEnteredIfPending() {
            resolveEntry(false)
        }
        func recordStagedRoot(_ url: URL?) async {
            guard let url else {
                resolveEntry(false)
                return
            }
            stagedRootURL = url
            resolveEntry(true)
            if released { return }
            await withCheckedContinuation { releaseCont = $0 }
        }
        func release() {
            released = true
            releaseCont?.resume()
            releaseCont = nil
        }
    }

    @Sendable private func cancelAndAwaitBounded(_ task: Task<Void, Never>, timeout: Duration = .seconds(2)) async -> Bool {
        task.cancel()
        return await awaitVoidTaskBounded(task, timeout: timeout)
    }

    private actor Gate {
        private var enteredCont: CheckedContinuation<Bool, Never>?
        private var releaseCont: CheckedContinuation<Void, Never>?
        private var entryOutcome: Bool?
        private var isReleased = false

        private func resolveEntry(_ entered: Bool) {
            guard entryOutcome == nil else { return }
            entryOutcome = entered
            let cont = enteredCont
            enteredCont = nil
            cont?.resume(returning: entered)
        }
        func markWorkerFinished() {
            resolveEntry(false)
        }
        func waitUntilEntered(timeout: Duration = .seconds(5)) async -> Bool {
            if let entryOutcome { return entryOutcome }
            return await withCheckedContinuation { cont in
                if let entryOutcome {
                    cont.resume(returning: entryOutcome)
                    return
                }
                enteredCont = cont
                Task {
                    try? await Task.sleep(for: timeout)
                    await self.resolveEntry(false)
                }
            }
        }
        func enterAndWaitRelease() async {
            resolveEntry(true)
            await withTaskCancellationHandler {
                await waitForRelease()
            } onCancel: {
                Task { await self.release() }
            }
        }
        private func waitForRelease() async {
            if isReleased || Task.isCancelled {
                isReleased = true
                return
            }
            await withCheckedContinuation { cont in
                if isReleased || Task.isCancelled {
                    isReleased = true
                    cont.resume()
                    return
                }
                releaseCont = cont
            }
        }
        func release() {
            isReleased = true
            releaseCont?.resume()
            releaseCont = nil
        }
    }

    private nonisolated struct PausingDiarizer: DiarizationProvider {
        let name = "Pausing Diarizer"
        let gate: Gate
        var isAvailable: Bool { get async { true } }
        func prepare() async throws {}
        func diarize(audioURL: URL, maxSpeakers: Int, progressHandler: @Sendable (Double) -> Void) async throws -> DiarizationResult {
            await gate.enterAndWaitRelease()
            return DiarizationResult(
                segments: [DiarizationSegment(speakerID: 0, startTime: 0, endTime: 2, confidence: 0.95)],
                processingDuration: 0.01,
                providerName: name,
                usedFallback: false
            )
        }
    }

    private nonisolated struct PausingTranscriber: ChunkAudioTranscriber {
        let gate: Gate
        let text: String
        func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
            await gate.enterAndWaitRelease()
            return [RawChunkTranscriptSegment(text: text, confidence: 0.95, startOffset: 0.1, endOffset: 0.8)]
        }
    }

    private nonisolated enum WatchdogOutcome<Value: Sendable>: Sendable {
        case finished(Result<Value, any Error>)
        case timedOut
    }

    private nonisolated final class IndependentWatchdogBox<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false
        private var winningOutcome: WatchdogOutcome<Value>?
        private var workerDone = false
        private var outcomeCont: CheckedContinuation<WatchdogOutcome<Value>, Never>?
        private var teardownCont: (id: UUID, cont: CheckedContinuation<Bool, Never>)?
        private var unblockLoopDone = false
        private var unblockAttempts = 0
        private var unblockDidExhaust = false
        private var unblockCont: (id: UUID, cont: CheckedContinuation<Bool, Never>)?
        private var currentAttempts = 0
        private var firstAttemptCont: (target: Int, sem: DispatchSemaphore)?

        var isWorkerDone: Bool {
            lock.withLock { workerDone }
        }

        var unblockStats: (attempts: Int, exhausted: Bool, finished: Bool) {
            lock.withLock { (unblockAttempts, unblockDidExhaust, unblockLoopDone) }
        }

        func markUnblockLoopFinished(attempts: Int, exhausted: Bool) {
            let (cont, attemptSem): (CheckedContinuation<Bool, Never>?, DispatchSemaphore?) = lock.withLock {
                unblockAttempts = attempts
                unblockDidExhaust = exhausted
                unblockLoopDone = true
                let c = unblockCont?.cont
                unblockCont = nil
                let sem = firstAttemptCont?.sem
                firstAttemptCont = nil
                return (c, sem)
            }
            attemptSem?.signal()
            cont?.resume(returning: true)
        }

        private func resolveUnblockWaitTimeout(waiterID: UUID) {
            let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                guard let current = unblockCont, current.id == waiterID else { return nil }
                unblockCont = nil
                return current.cont
            }
            cont?.resume(returning: false)
        }

        func recordUnblockAttempt(_ attempt: Int) {
            let sem: DispatchSemaphore? = lock.withLock {
                currentAttempts = attempt
                if let waiter = firstAttemptCont, attempt >= waiter.target {
                    firstAttemptCont = nil
                    return waiter.sem
                }
                return nil
            }
            sem?.signal()
        }

        func waitForUnblockAttemptCount(atLeast target: Int, timeout: TimeInterval = 2.0) -> Bool {
            let sem = DispatchSemaphore(value: 0)
            let immediate: Bool? = lock.withLock {
                if unblockLoopDone { return false }
                if currentAttempts >= target { return true }
                firstAttemptCont = (target, sem)
                return nil
            }
            if let immediate {
                return immediate
            }
            let signaled = sem.wait(timeout: .now() + timeout) == .success
            return lock.withLock {
                if let current = firstAttemptCont, current.sem === sem {
                    firstAttemptCont = nil
                }
                return signaled && currentAttempts >= target && !unblockLoopDone
            }
        }

        func waitForUnblockLoopFinished(timeout: Duration = .seconds(3)) async -> Bool {
            let waiterID = UUID()
            var timerTask: Task<Void, Never>?
            let done = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = lock.withLock {
                    if unblockLoopDone { return true }
                    unblockCont = (waiterID, cont)
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                } else {
                    timerTask = Task.detached { [weak self] in
                        if timeout > .zero {
                            try? await Task.sleep(for: timeout)
                        }
                        self?.resolveUnblockWaitTimeout(waiterID: waiterID)
                    }
                }
            }
            timerTask?.cancel()
            return done
        }

        func resolveWorker(_ result: Result<Value, any Error>) {
            let (outCont, tdCont): (CheckedContinuation<WatchdogOutcome<Value>, Never>?, CheckedContinuation<Bool, Never>?) = lock.withLock {
                workerDone = true
                var oCont: CheckedContinuation<WatchdogOutcome<Value>, Never>?
                if !settled {
                    settled = true
                    winningOutcome = .finished(result)
                    oCont = outcomeCont
                    outcomeCont = nil
                }
                let tCont = teardownCont?.cont
                teardownCont = nil
                return (oCont, tCont)
            }
            outCont?.resume(returning: .finished(result))
            tdCont?.resume(returning: true)
        }

        @discardableResult
        func resolveTimeout() -> Bool {
            let (won, cont): (Bool, CheckedContinuation<WatchdogOutcome<Value>, Never>?) = lock.withLock {
                if !settled {
                    settled = true
                    winningOutcome = .timedOut
                    let c = outcomeCont
                    outcomeCont = nil
                    return (true, c)
                }
                return (false, nil)
            }
            cont?.resume(returning: .timedOut)
            return won
        }

        private func resolveTeardownTimeout(waiterID: UUID) {
            let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                guard let current = teardownCont, current.id == waiterID else { return nil }
                teardownCont = nil
                return current.cont
            }
            cont?.resume(returning: false)
        }

        func awaitOutcome() async -> WatchdogOutcome<Value> {
            await withCheckedContinuation { cont in
                let immediate: WatchdogOutcome<Value>? = lock.withLock {
                    if let existing = winningOutcome {
                        return existing
                    }
                    outcomeCont = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        }

        func waitForWorkerCleanup(timeout: Duration = .seconds(5)) async -> Bool {
            let waiterID = UUID()
            var timerTask: Task<Void, Never>?
            let completed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = lock.withLock {
                    if workerDone {
                        return true
                    }
                    teardownCont = (waiterID, cont)
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                } else {
                    timerTask = Task.detached { [weak self] in
                        if timeout > .zero {
                            try? await Task.sleep(for: timeout)
                        }
                        self?.resolveTeardownTimeout(waiterID: waiterID)
                    }
                }
            }
            timerTask?.cancel()
            return completed
        }
    }

    private nonisolated static func startFIFOUnblockThread<Value: Sendable>(
        fifoPath: String,
        box: IndependentWatchdogBox<Value>,
        maxAttempts: Int,
        intervalMicroseconds: useconds_t
    ) {
        Thread {
            var attempts = 0
            var unblocked = false
            for attemptIdx in 0..<maxAttempts {
                if box.isWorkerDone { break }
                attempts += 1
                let wfd = fifoPath.withCString { Darwin.open($0, O_WRONLY | O_NONBLOCK) }
                if wfd >= 0 {
                    _ = Darwin.close(wfd)
                    unblocked = true
                    break
                }
                box.recordUnblockAttempt(attempts)
                if attemptIdx + 1 < maxAttempts {
                    usleep(intervalMicroseconds)
                }
            }
            box.markUnblockLoopFinished(
                attempts: attempts,
                exhausted: !unblocked && !box.isWorkerDone && attempts >= maxAttempts
            )
        }.start()
    }

    private nonisolated static func armDispatchDeadline<Value: Sendable>(
        timeout: Duration,
        box: IndependentWatchdogBox<Value>,
        onTimeout: (@Sendable () -> Void)? = nil
    ) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + .nanoseconds(Self.nanoseconds(for: timeout)))
        timer.setEventHandler {
            if box.resolveTimeout() {
                onTimeout?()
            }
        }
        timer.resume()
        return timer
    }

    private nonisolated func runWithIndependentFIFOWatchdog<Value: Sendable>(
        fifoPath: String,
        timeout: Duration,
        unblockMaxAttempts: Int = 200,
        unblockIntervalMicroseconds: useconds_t = 10_000,
        work: @escaping @Sendable () async throws -> Value
    ) async -> (outcome: WatchdogOutcome<Value>, box: IndependentWatchdogBox<Value>) {
        let box = IndependentWatchdogBox<Value>()
        Task.detached {
            do {
                box.resolveWorker(.success(try await work()))
            } catch {
                box.resolveWorker(.failure(error))
            }
        }
        let deadlineTimer = Self.armDispatchDeadline(timeout: timeout, box: box) {
            Self.startFIFOUnblockThread(
                fifoPath: fifoPath,
                box: box,
                maxAttempts: unblockMaxAttempts,
                intervalMicroseconds: unblockIntervalMicroseconds
            )
        }
        let outcome = await box.awaitOutcome()
        deadlineTimer.cancel()
        if case .finished = outcome {
            box.markUnblockLoopFinished(attempts: 0, exhausted: false)
        }
        return (outcome, box)
    }

    private nonisolated func runBlockingFIFOWatchdogOnThread<Value: Sendable>(
        fifoPath: String,
        timeout: Duration,
        unblockMaxAttempts: Int = 200,
        unblockIntervalMicroseconds: useconds_t = 10_000,
        existingBox: IndependentWatchdogBox<Value>? = nil,
        work: @escaping @Sendable () throws -> Value
    ) async -> (outcome: WatchdogOutcome<Value>, box: IndependentWatchdogBox<Value>) {
        let box = existingBox ?? IndependentWatchdogBox<Value>()
        let deadlineTimer = Self.armDispatchDeadline(timeout: timeout, box: box) {
            Self.startFIFOUnblockThread(
                fifoPath: fifoPath,
                box: box,
                maxAttempts: unblockMaxAttempts,
                intervalMicroseconds: unblockIntervalMicroseconds
            )
        }
        Thread {
            do {
                box.resolveWorker(.success(try work()))
            } catch {
                box.resolveWorker(.failure(error))
            }
        }.start()
        let outcome = await box.awaitOutcome()
        deadlineTimer.cancel()
        if case .finished = outcome {
            box.markUnblockLoopFinished(attempts: 0, exhausted: false)
        }
        return (outcome, box)
    }

    private nonisolated func startTestOwnedFIFOWriter<Value: Sendable>(
        path: String,
        box: IndependentWatchdogBox<Value>,
        maxWaitSeconds: TimeInterval = 5.0
    ) {
        Thread {
            let deadline = Date().addingTimeInterval(maxWaitSeconds)
            while !box.isWorkerDone && Date() < deadline {
                let wfd = path.withCString { Darwin.open($0, O_WRONLY | O_NONBLOCK) }
                if wfd >= 0 {
                    _ = Darwin.close(wfd)
                }
                usleep(5_000)
            }
        }.start()
    }

    private func makeDirectIntegrityBundleFixture(
        in dir: URL,
        bundleRoot: URL,
        flightID: UUID,
        t0: Date
    ) async throws -> (sealedBundle: LoadedFlightBundle, altSwapWAV: URL, origChunk1: URL) {
        let writer = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: flightID,
            sessionID: "20261207T060000Z_DIRECT_\(flightID.uuidString.prefix(8))",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let chunker = try ChunkedWAVRecorder(directoryURL: writer.bundleURL, chunkDurationSeconds: 1)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 500))
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 900))
        _ = try await chunker.finish(at: t0.addingTimeInterval(2))
        try await writer.seal(endedAt: t0.addingTimeInterval(2))

        let altSwapWAV = dir.appendingPathComponent("alt-swap.wav")
        let altTmpDir = dir.appendingPathComponent("alt-tmp", isDirectory: true)
        let altChunker = try ChunkedWAVRecorder(directoryURL: altTmpDir, chunkDurationSeconds: 10)
        try await altChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: -8000))
        _ = try await altChunker.finish()
        try FileManager.default.copyItem(
            at: altTmpDir.appendingPathComponent("chunk-00000000.wav"),
            to: altSwapWAV
        )

        let sealedBundle = try FlightBundleReader.read(bundleURL: writer.bundleURL, verifyChecksums: true)
        let secondSealedChunk = try #require(sealedBundle.chunks.dropFirst().first)
        let origChunk1 = dir.appendingPathComponent("orig-direct-chunk1.wav")
        try FileManager.default.copyItem(at: secondSealedChunk.fileURL, to: origChunk1)
        return (sealedBundle, altSwapWAV, origChunk1)
    }

    @Test func interruptionMarkerAndBundleMismatchContract() async throws {
        let dir = try makeTempDir("r7-contracts")
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try makeTestDatabase(in: dir)
        let wavURL = dir.appendingPathComponent("standalone.wav")
        let chunker = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 10)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 320))
        _ = try await chunker.finish()
        try FileManager.default.copyItem(at: dir.appendingPathComponent("chunk-00000000.wav"), to: wavURL)

        let flightA = UUID()
        let flightB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_762_007_000)

        // 1) Interruption marker preservation across both savePostFlightAnalysis and replaceTranscriptSegments
        let oldSpeech = TranscriptSegmentRecord(
            flightID: flightA,
            timestamp: t0.addingTimeInterval(1.0),
            text: "Old speech segment",
            confidence: 0.9,
            audioStartTime: 1.0,
            audioEndTime: 2.0,
            flightPhase: "cruise",
            speaker: "pilot"
        )
        let interruptionID = UUID()
        let interruptionTime = t0.addingTimeInterval(5.0)
        let interruptionText = "[INTERRUPTION: phoneCall]"
        let interruptionSeg = TranscriptSegmentRecord(
            id: interruptionID,
            flightID: flightA,
            timestamp: interruptionTime,
            text: interruptionText,
            confidence: 1.0,
            audioStartTime: 5.0,
            audioEndTime: 5.0,
            flightPhase: "cruise"
        )
        try db.insertTranscript(oldSpeech)
        try db.insertTranscript(interruptionSeg)



        // 1a) savePostFlightAnalysis path via PostFlightPipeline.runOnAudioFile
        let pipelineRes = try await PostFlightPipeline.runOnAudioFile(
            flightID: flightA,
            audioURL: wavURL,
            trustedAudioRoot: dir,
            startedAt: t0,
            recordingDB: db,
            chunkTranscriber: DynamicRecordingTranscriber(text: "Roger pipeline speech N81234"),
            commitCriticalSection: Self.allowCommit
        )
        #expect(pipelineRes.persistedSegmentCount == 2) // 1 speech + 1 retained interruption marker
        #expect(pipelineRes.radioScore.totalSegmentCount == 1) // interruption excluded from score
        #expect(pipelineRes.radioScoreRecord.segmentCount == 1)

        // When 0 speech segments are returned alongside 1 preserved interruption marker, persistedSegmentCount == 1 keeps Replay openable
        let markerOnlyFlight = UUID()
        let markerOnlyID = UUID()
        let markerOnlyText = "[INTERRUPTION: audioSession]"
        try db.insertTranscript(TranscriptSegmentRecord(
            id: markerOnlyID,
            flightID: markerOnlyFlight,
            timestamp: t0,
            text: markerOnlyText,
            confidence: 1.0,
            audioStartTime: 0.0,
            audioEndTime: 0.0,
            flightPhase: "cruise"
        ))
        struct EmptySpeechTranscriber: ChunkAudioTranscriber {
            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] { [] }
        }
        let markerOnlyRes = try await PostFlightPipeline.runOnAudioFile(
            flightID: markerOnlyFlight,
            audioURL: wavURL,
            trustedAudioRoot: dir,
            startedAt: t0,
            recordingDB: db,
            chunkTranscriber: EmptySpeechTranscriber(),
            commitCriticalSection: Self.allowCommit
        )
        #expect(markerOnlyRes.segments.isEmpty)
        #expect(markerOnlyRes.persistedSegmentCount == 1)
        #expect(markerOnlyRes.radioScore.totalSegmentCount == 0)
        #expect(markerOnlyRes.radioScoreRecord.segmentCount == 0)
        let markerOnlyPersisted = try db.transcriptSegments(forFlight: markerOnlyFlight)
        #expect(markerOnlyPersisted.count == 1)
        #expect(markerOnlyPersisted.first?.id == markerOnlyID)
        #expect(markerOnlyPersisted.first?.text == markerOnlyText)
        await MainActor.run {
            let rec = SchemaV1.FlightRecord()
            rec.id = markerOnlyFlight
            rec.trackPointCount = 0
            rec.audioFileURL = nil
            rec.transcriptSegmentCount = markerOnlyRes.persistedSegmentCount
            #expect(FlightDetailView.canOpenReplay(for: rec, recordingStatus: .idle, isQuarantined: false) == true)
        }
        let afterPipelineSegs = try db.transcriptSegments(forFlight: flightA)
        try #require(afterPipelineSegs.count == 2)
        let keptAfterPipeline = try #require(afterPipelineSegs.first { $0.id == interruptionID })
        let speechAfterPipeline = try #require(afterPipelineSegs.first { $0.id != interruptionID })
        #expect(abs(keptAfterPipeline.timestamp.timeIntervalSince(interruptionTime)) < 0.001)
        #expect(keptAfterPipeline.text == interruptionText)
        #expect(keptAfterPipeline.confidence == interruptionSeg.confidence)
        #expect(keptAfterPipeline.audioStartTime == interruptionSeg.audioStartTime)
        #expect(keptAfterPipeline.audioEndTime == interruptionSeg.audioEndTime)
        #expect(keptAfterPipeline.flightPhase == interruptionSeg.flightPhase)
        #expect(speechAfterPipeline.text == "roger pipeline speech n81234")
        #expect(!afterPipelineSegs.contains { $0.text == "Old speech segment" })

        // 1b) replaceTranscriptSegments path via TranscriptionService(persist: true)
        #expect(try db.radioScores(forFlight: flightA).count == 1)
        let ts = TranscriptionService(recordingDB: db)
        _ = try await ts.transcribeAudioFile(
            flightID: flightA,
            audioURL: wavURL,
            trustedAudioRoot: dir,
            startedAt: t0,
            chunkTranscriber: DynamicRecordingTranscriber(text: "Direct replaced speech N81234"),
            persist: true,
            commitCriticalSection: { _, operation in try operation() }
        )
        let afterReplaceSegs = try db.transcriptSegments(forFlight: flightA)
        try #require(afterReplaceSegs.count == 2)
        let keptAfterReplace = try #require(afterReplaceSegs.first { $0.id == interruptionID })
        let speechAfterReplace = try #require(afterReplaceSegs.first { $0.id != interruptionID })
        #expect(abs(keptAfterReplace.timestamp.timeIntervalSince(interruptionTime)) < 0.001)
        #expect(keptAfterReplace.text == interruptionText)
        #expect(keptAfterReplace.confidence == interruptionSeg.confidence)
        #expect(keptAfterReplace.audioStartTime == interruptionSeg.audioStartTime)
        #expect(keptAfterReplace.audioEndTime == interruptionSeg.audioEndTime)
        #expect(keptAfterReplace.flightPhase == interruptionSeg.flightPhase)
        #expect(speechAfterReplace.text == "direct replaced speech n81234")
        #expect(!afterReplaceSegs.contains { $0.text.contains("pipeline speech") })
        #expect(try db.radioScores(forFlight: flightA).isEmpty)

        // 2) Bundle lookup/verification identity mismatch blocks execution with 0 transcriber calls and preserves both flights
        let bundleRoot = dir.appendingPathComponent("IdentityBundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        func makeSealedBundle(for id: UUID, session: String) async throws -> LoadedFlightBundle {
            let w = try FlightBundleWriter(
                rootDirectory: bundleRoot,
                flightID: id,
                sessionID: session,
                source: .iphone,
                startedAt: t0,
                timeTrusted: true,
                hasGPS: false
            )
            let c = try ChunkedWAVRecorder(directoryURL: w.bundleURL, chunkDurationSeconds: 10)
            try await c.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 300))
            _ = try await c.finish(at: t0.addingTimeInterval(1))
            try await w.seal(endedAt: t0.addingTimeInterval(1))
            return try FlightBundleReader.read(bundleURL: w.bundleURL, verifyChecksums: true)
        }
        let loadedAInitial = try await makeSealedBundle(for: flightA, session: "20261207T050000Z_A")
        let expectedBundleURLA = loadedAInitial.directoryURL.standardizedFileURL
        let loadedB = try await makeSealedBundle(for: flightB, session: "20261207T050100Z_B")

        let seedASeg = TranscriptSegmentRecord(flightID: flightA, timestamp: t0, text: "Seed A", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let seedAScore = RadioScoreRecord(flightID: flightA, pipelineID: "on_device", overallScore: 81.0, brevityScore: 81.0, phraseologyScore: 81.0, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "SeedA")
        try db.savePostFlightAnalysis(flightID: flightA, segments: [seedASeg], radioScore: seedAScore)

        let seedBSeg = TranscriptSegmentRecord(flightID: flightB, timestamp: t0, text: "Seed B", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "atc")
        let seedBScore = RadioScoreRecord(flightID: flightB, pipelineID: "on_device", overallScore: 77.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 0, atcSegmentCount: 1, diarizationProvider: "SeedB")
        try db.savePostFlightAnalysis(flightID: flightB, segments: [seedBSeg], radioScore: seedBScore)

        let preMismatchSegsA = try db.transcriptSegments(forFlight: flightA)
        let preMismatchScoreA = try #require(try db.radioScore(forFlight: flightA))
        let preMismatchRevA = try db.transcriptRevision(forFlight: flightA)
        let preMismatchSegsB = try db.transcriptSegments(forFlight: flightB)
        let preMismatchScoreB = try #require(try db.radioScore(forFlight: flightB))
        let preMismatchRevB = try db.transcriptRevision(forFlight: flightB)

        let mismatchTranscriber = DynamicRecordingTranscriber(text: "Should never run")
        let requestedURLsCase2 = MutexBox<[URL]>([])
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightA,
                startedAt: t0,
                fallbackAudioURL: wavURL,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                bundleReader: { url in
                    requestedURLsCase2.withLock { $0.append(url.standardizedFileURL) }
                    return loadedB
                },
                chunkTranscriber: mismatchTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed for identity mismatch")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(requestedURLsCase2.withLock { $0 } == [expectedBundleURLA])
        #expect(await mismatchTranscriber.state.recordedURLs.isEmpty)
        #expect(try db.transcriptSegments(forFlight: flightA) == preMismatchSegsA)
        #expect(try db.radioScore(forFlight: flightA) == preMismatchScoreA)
        #expect(try db.transcriptRevision(forFlight: flightA) == preMismatchRevA)
        #expect(try db.transcriptSegments(forFlight: flightB) == preMismatchSegsB)
        #expect(try db.radioScore(forFlight: flightB) == preMismatchScoreB)
        #expect(try db.transcriptRevision(forFlight: flightB) == preMismatchRevB)

        // 2b) Verified bundle returning SAME flightID with sealed == false must also fail closed at verified guard
        let loadedA = try FlightBundleReader.read(
            bundleURL: bundleRoot.appendingPathComponent("20261207T050000Z_A"),
            verifyChecksums: true
        )
        let unsealedSameFlight = LoadedFlightBundle(
            directoryURL: loadedA.directoryURL,
            manifest: BundleManifestV1(
                schemaVersion: loadedA.manifest.schemaVersion,
                flightID: flightA,
                sessionID: loadedA.manifest.sessionID,
                source: loadedA.manifest.source,
                startedAtUTC: loadedA.manifest.startedAtUTC,
                endedAtUTC: loadedA.manifest.endedAtUTC,
                timeTrusted: loadedA.manifest.timeTrusted,
                hasGPS: loadedA.manifest.hasGPS,
                aircraftTail: loadedA.manifest.aircraftTail,
                sealed: false
            ),
            audioProtocol: loadedA.audioProtocol,
            chunks: loadedA.chunks,
            trackPoints: loadedA.trackPoints,
            phaseMarkers: loadedA.phaseMarkers,
            events: loadedA.events,
            files: loadedA.files,
            totalAudioDurationSeconds: loadedA.totalAudioDurationSeconds,
            totalBytes: loadedA.totalBytes
        )
        let requestedURLsCase2b = MutexBox<[URL]>([])
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: flightA,
                startedAt: t0,
                fallbackAudioURL: wavURL,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                bundleReader: { url in
                    requestedURLsCase2b.withLock { $0.append(url.standardizedFileURL) }
                    return unsealedSameFlight
                },
                chunkTranscriber: mismatchTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed when verified.manifest.sealed == false")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(requestedURLsCase2b.withLock { $0 } == [expectedBundleURLA])
        #expect(await mismatchTranscriber.state.recordedURLs.isEmpty)
        #expect(try db.transcriptSegments(forFlight: flightA) == preMismatchSegsA)
        #expect(try db.radioScore(forFlight: flightA) == preMismatchScoreA)
        #expect(try db.transcriptRevision(forFlight: flightA) == preMismatchRevA)

        // Control run with genuine loadedA succeeds using the same pipeline setup
        let requestedURLsControl = MutexBox<[URL]>([])
        let controlTranscriber = DynamicRecordingTranscriber(text: "Roger control loaded A N81234")
        let controlRes = try await PostFlightPipeline.runForFlight(
            flightID: flightA,
            startedAt: t0,
            fallbackAudioURL: wavURL,
            recordingDB: db,
            bundlesDirectory: bundleRoot,
            bundleReader: { url in
                requestedURLsControl.withLock { $0.append(url.standardizedFileURL) }
                return loadedA
            },
            chunkTranscriber: controlTranscriber,
            commitCriticalSection: Self.allowCommit
        )
        #expect(requestedURLsControl.withLock { $0 } == [expectedBundleURLA])
        #expect(controlRes.flightID == flightA)
        #expect(await controlTranscriber.state.recordedURLs.count == 1)
    }

    @Test func stagedBundleAndTrustedRootBoundariesContract() async throws {
        let dir = try makeTempDir("r7-staged-boundaries")
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try makeTestDatabase(in: dir)
        let bundleRoot = dir.appendingPathComponent("StagedBundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
        let t0 = Date(timeIntervalSince1970: 1_762_007_000)

        // 2c) Staged bundle regular-file bytes prevent mid-transcription mutation (regular & symlink) and detect same-length pre-staging tamper
        let flightStage = UUID()
        let stageWriter = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: flightStage,
            sessionID: "20261207T050200Z_STAGE",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let stageChunker = try ChunkedWAVRecorder(directoryURL: stageWriter.bundleURL, chunkDurationSeconds: 1)
        try await stageChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 500))
        try await stageChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1200))
        _ = try await stageChunker.finish(at: t0.addingTimeInterval(2))
        try await stageWriter.seal(endedAt: t0.addingTimeInterval(2))
        let loadedStage = try FlightBundleReader.read(bundleURL: stageWriter.bundleURL, verifyChecksums: true)
        try #require(loadedStage.chunks.count >= 2)

        // Exact same frame count (16,000 frames / 32,044 bytes) with different PCM amplitude (-9500) so size-only checks fail
        let sameLengthSwapWAV = dir.appendingPathComponent("same-length-swap.wav")
        let swapChunker = try ChunkedWAVRecorder(directoryURL: dir.appendingPathComponent("swap-tmp", isDirectory: true), chunkDurationSeconds: 10)
        try await swapChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: -9500))
        _ = try await swapChunker.finish()
        let builtSwapURL = dir.appendingPathComponent("swap-tmp", isDirectory: true).appendingPathComponent("chunk-00000000.wav")
        try FileManager.default.copyItem(at: builtSwapURL, to: sameLengthSwapWAV)
        #expect(try FileManager.default.attributesOfItem(atPath: loadedStage.chunks[1].fileURL.path)[.size] as? Int ==
                FileManager.default.attributesOfItem(atPath: sameLengthSwapWAV.path)[.size] as? Int)

        actor StageSampleInspector {
            var transcriberChunk1FirstSample: Int16 = 0
            var transcriberChunk1IsSymlink: Bool?
            var diarizedTotalSamples: Int = 0
            var diarizedChunk1FirstSample: Int16 = 0
            var diarizedIsSymlink: Bool?
            func recordChunk1(sample: Int16, isSymlink: Bool?) {
                transcriberChunk1FirstSample = sample
                transcriberChunk1IsSymlink = isSymlink
            }
            func recordDiarized(totalSamples: Int, chunk1FirstSample: Int16, isSymlink: Bool?) {
                diarizedTotalSamples = totalSamples
                diarizedChunk1FirstSample = chunk1FirstSample
                diarizedIsSymlink = isSymlink
            }
        }
        struct SourceMutatingTranscriber: ChunkAudioTranscriber {
            let sourceChunk1ToMutate: URL
            let sameLengthSwapWAV: URL
            let inspector: StageSampleInspector
            let readSamples: @Sendable (URL) throws -> [Int16]
            let overwriteInPlace: @Sendable (URL, URL) throws -> Void

            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                if audioURL.lastPathComponent.contains("00000000"),
                   FileManager.default.fileExists(atPath: sourceChunk1ToMutate.path) {
                    // Mutate original source chunk 1 IN PLACE (same inode) DURING chunk 0 callback
                    try overwriteInPlace(sourceChunk1ToMutate, sameLengthSwapWAV)
                } else if audioURL.lastPathComponent.contains("00000001") {
                    let vals = try audioURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                    let samples = try readSamples(audioURL)
                    await inspector.recordChunk1(sample: samples.first ?? 0, isSymlink: vals.isSymbolicLink)
                }
                return [RawChunkTranscriptSegment(text: "Roger climb and maintain 3500 N81234", confidence: 0.95, startOffset: 0.1, endOffset: 0.8)]
            }
        }
        struct StageFrameDiarizer: DiarizationProvider {
            let name = "Stage Inspector"
            let inspector: StageSampleInspector
            let readSamples: @Sendable (URL) throws -> [Int16]
            var isAvailable: Bool { get async { true } }
            func prepare() async throws {}
            func diarize(audioURL: URL, maxSpeakers: Int, progressHandler: @Sendable (Double) -> Void) async throws -> DiarizationResult {
                let vals = try audioURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                let samples = try readSamples(audioURL)
                let secondHalfFirst = samples.count > 16_000 ? samples[16_000] : 0
                await inspector.recordDiarized(totalSamples: samples.count, chunk1FirstSample: secondHalfFirst, isSymlink: vals.isSymbolicLink)
                progressHandler(1.0)
                return DiarizationResult(
                    segments: [DiarizationSegment(speakerID: 0, startTime: 0, endTime: 2, confidence: 0.95)],
                    processingDuration: 0.01,
                    providerName: name,
                    usedFallback: false
                )
            }
        }

        let sampleReader: @Sendable (URL) throws -> [Int16] = { url in
            try self.readWAVInt16Samples(at: url)
        }

        let originalChunk1Backup = dir.appendingPathComponent("orig-chunk1.wav")
        try FileManager.default.copyItem(at: loadedStage.chunks[1].fileURL, to: originalChunk1Backup)

        let regularInspector = StageSampleInspector()
        _ = try await PostFlightPipeline.run(
            bundle: loadedStage,
            recordingDB: db,
            chunkTranscriber: SourceMutatingTranscriber(
                sourceChunk1ToMutate: loadedStage.chunks[1].fileURL,
                sameLengthSwapWAV: sameLengthSwapWAV,
                inspector: regularInspector,
                readSamples: sampleReader,
                overwriteInPlace: { target, src in try self.overwriteFileInPlace(at: target, with: src) }
            ),
            diarizer: StageFrameDiarizer(inspector: regularInspector, readSamples: sampleReader),
            commitCriticalSection: Self.allowCommit
        )
        #expect(try sampleReader(loadedStage.chunks[1].fileURL).first == -9500)
        #expect(await regularInspector.transcriberChunk1FirstSample == 1200)
        #expect(await regularInspector.transcriberChunk1IsSymlink == false)
        #expect(await regularInspector.diarizedIsSymlink == false)
        #expect(await regularInspector.diarizedTotalSamples == 32_000)
        #expect(await regularInspector.diarizedChunk1FirstSample == 1200)

        // Pre-staging check with same-length substitution: must fail BEFORE calling transcriber and preserve DB rows, score, and revision
        let preTamperSeg = TranscriptSegmentRecord(flightID: flightStage, timestamp: t0, text: "Preserved stage seed", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let preTamperScore = RadioScoreRecord(flightID: flightStage, pipelineID: "on_device", overallScore: 84.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "Stage")
        try db.savePostFlightAnalysis(flightID: flightStage, segments: [preTamperSeg], radioScore: preTamperScore)
        let preTamperSegsSnapshot = try db.transcriptSegments(forFlight: flightStage)
        let preTamperScoreSnapshot = try #require(try db.radioScore(forFlight: flightStage))
        let preTamperRevSnapshot = try db.transcriptRevision(forFlight: flightStage)
        let preTamperTranscriber = DynamicRecordingTranscriber(text: "Should never transcribe swapped chunk")
        do {
            _ = try await PostFlightPipeline.run(
                bundle: loadedStage,
                recordingDB: db,
                chunkTranscriber: preTamperTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed when source chunk mismatches sealed receipt at staging")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(await preTamperTranscriber.state.recordedURLs.isEmpty)
        #expect(try db.transcriptSegments(forFlight: flightStage) == preTamperSegsSnapshot)
        #expect(try db.radioScore(forFlight: flightStage) == preTamperScoreSnapshot)
        #expect(try db.transcriptRevision(forFlight: flightStage) == preTamperRevSnapshot)

        // 2d) insertTranscript preserves score on [INTERRUPTION: append but invalidates score on speech append
        let interruptionRouteSeg = TranscriptSegmentRecord(
            flightID: flightStage,
            timestamp: t0.addingTimeInterval(2),
            text: "[INTERRUPTION: routeChange]",
            confidence: 1.0,
            audioStartTime: 2.0,
            audioEndTime: 2.0,
            flightPhase: "cruise"
        )
        try db.insertTranscript(interruptionRouteSeg)
        let segsAfterRouteInterruption = try db.transcriptSegments(forFlight: flightStage)
        #expect(segsAfterRouteInterruption == [preTamperSeg, interruptionRouteSeg])
        #expect(try db.radioScore(forFlight: flightStage) == preTamperScoreSnapshot)
        #expect(try db.flightSummarySnapshot(forFlight: flightStage).radioScore == preTamperScoreSnapshot)

        let lateAppendedSpeech = TranscriptSegmentRecord(
            flightID: flightStage,
            timestamp: t0.addingTimeInterval(3),
            text: "Late appended speech",
            confidence: 0.9,
            audioStartTime: 3.0,
            audioEndTime: 4.0,
            flightPhase: "cruise",
            speaker: "pilot"
        )
        try db.insertTranscript(lateAppendedSpeech)
        #expect(try db.transcriptSegments(forFlight: flightStage) == [preTamperSeg, interruptionRouteSeg, lateAppendedSpeech])
        #expect(try db.radioScores(forFlight: flightStage).isEmpty)
        #expect(try db.flightSummarySnapshot(forFlight: flightStage).radioScore == nil)

        // 2e) Symlink source chunk (even with identical bytes) must be rejected BEFORE transcription or stitch and preserve DB
        let symlinkSeedSeg = TranscriptSegmentRecord(flightID: flightStage, timestamp: t0, text: "Preserved before symlink chunk rejection", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let symlinkSeedScore = RadioScoreRecord(flightID: flightStage, pipelineID: "on_device", overallScore: 85.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "SymlinkSeed")
        try db.savePostFlightAnalysis(flightID: flightStage, segments: [symlinkSeedSeg], radioScore: symlinkSeedScore)
        let symlinkSegsBefore = try db.transcriptSegments(forFlight: flightStage)
        let symlinkScoresBefore = try db.radioScores(forFlight: flightStage)
        let symlinkRevBefore = try db.transcriptRevision(forFlight: flightStage)

        let mutableTargetWAV = dir.appendingPathComponent("external-mutable-target.wav")
        try FileManager.default.copyItem(at: originalChunk1Backup, to: mutableTargetWAV)
        try FileManager.default.removeItem(at: loadedStage.chunks[1].fileURL)
        try FileManager.default.createSymbolicLink(at: loadedStage.chunks[1].fileURL, withDestinationURL: mutableTargetWAV)

        let symlinkBundleTranscriber = DynamicRecordingTranscriber(text: "Must never transcribe symlinked bundle chunk")
        do {
            _ = try await PostFlightPipeline.run(
                bundle: loadedStage,
                recordingDB: db,
                chunkTranscriber: symlinkBundleTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed when bundle chunk is a symlink")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError for symlink chunk: \(error)")
                return
            }
        }
        #expect(await symlinkBundleTranscriber.state.recordedURLs.isEmpty)
        #expect(try db.transcriptSegments(forFlight: flightStage) == symlinkSegsBefore)
        #expect(try db.radioScores(forFlight: flightStage) == symlinkScoresBefore)
        #expect(try db.transcriptRevision(forFlight: flightStage) == symlinkRevBefore)

        let symlinkStitchDest = dir.appendingPathComponent("symlink-stitch-dest.wav")
        let symlinkSentinel = Data("SENTINEL_UNTOUCHED".utf8)
        try symlinkSentinel.write(to: symlinkStitchDest)
        do {
            _ = try FlightBundleReader.stitchVerifiedChunks(
                loadedStage.chunks,
                audioProtocol: loadedStage.audioProtocol,
                destinationURL: symlinkStitchDest,
                bundleDirectoryURL: loadedStage.directoryURL
            )
            Issue.record("Expected FlightBundleError.invalidManifest when stitching symlinked chunk")
        } catch let error as FlightBundleError {
            guard case .invalidManifest = error else {
                Issue.record("Unexpected FlightBundleError stitching symlink chunk: \(error)")
                return
            }
        }
        #expect(try Data(contentsOf: symlinkStitchDest) == symlinkSentinel)

        // 3) Successful standalone fallback via runForFlight (both missing root and existing empty root)
        let missingRoot = dir.appendingPathComponent("DoesNotExistBundles", isDirectory: true)
        let emptyRoot = dir.appendingPathComponent("EmptyBundles", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyRoot, withIntermediateDirectories: true)

        actor StandaloneInspector {
            var transcriberURL: URL?
            var transcriberIsSymlink: Bool?
            var transcriberFirstSample: Int16 = 0
            var diarizerIsSymlink: Bool?
            var diarizerTotalSamples: Int = 0
            var diarizerFirstSample: Int16 = 0
            func recordTranscriber(url: URL, isSymlink: Bool?, firstSample: Int16) {
                transcriberURL = url
                transcriberIsSymlink = isSymlink
                transcriberFirstSample = firstSample
            }
            func recordDiarizer(isSymlink: Bool?, totalSamples: Int, firstSample: Int16) {
                diarizerIsSymlink = isSymlink
                diarizerTotalSamples = totalSamples
                diarizerFirstSample = firstSample
            }
        }
        struct StandaloneMutatingTranscriber: ChunkAudioTranscriber {
            let sourceToMutate: URL
            let sameLengthSwapWAV: URL
            let text: String
            let inspector: StandaloneInspector
            let readSamples: @Sendable (URL) throws -> [Int16]
            let overwriteInPlace: @Sendable (URL, URL) throws -> Void

            func transcribeChunk(at audioURL: URL, locale: Locale) async throws -> [RawChunkTranscriptSegment] {
                try overwriteInPlace(sourceToMutate, sameLengthSwapWAV)
                let sourceSamplesAfterMutation = try readSamples(sourceToMutate)
                #expect(sourceSamplesAfterMutation.first == -9500)
                let vals = try audioURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                let samples = try readSamples(audioURL)
                await inspector.recordTranscriber(
                    url: audioURL,
                    isSymlink: vals.isSymbolicLink,
                    firstSample: samples.first ?? 0
                )
                return [RawChunkTranscriptSegment(text: text, confidence: 0.95, startOffset: 0.1, endOffset: 0.8)]
            }
        }
        struct StandaloneDiarizer: DiarizationProvider {
            let name = "Standalone Stage Inspector"
            let inspector: StandaloneInspector
            let readSamples: @Sendable (URL) throws -> [Int16]
            var isAvailable: Bool { get async { true } }
            func prepare() async throws {}
            func diarize(audioURL: URL, maxSpeakers: Int, progressHandler: @Sendable (Double) -> Void) async throws -> DiarizationResult {
                let vals = try audioURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                let samples = try readSamples(audioURL)
                await inspector.recordDiarizer(
                    isSymlink: vals.isSymbolicLink,
                    totalSamples: samples.count,
                    firstSample: samples.first ?? 0
                )
                progressHandler(1.0)
                return DiarizationResult(
                    segments: [DiarizationSegment(speakerID: 0, startTime: 0, endTime: 1, confidence: 0.95)],
                    processingDuration: 0.01,
                    providerName: name,
                    usedFallback: false
                )
            }
        }

        let trustedRecordingsDir = dir.appendingPathComponent("trusted-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: trustedRecordingsDir, withIntermediateDirectories: true)

        for (idx, root) in [missingRoot, emptyRoot].enumerated() {
            let standaloneFlight = UUID()
            let standaloneWAV = trustedRecordingsDir.appendingPathComponent("standalone-src-\(idx).wav")
            try FileManager.default.copyItem(at: originalChunk1Backup, to: standaloneWAV)
            let inspector = StandaloneInspector()
            switch PostFlightPipeline.locateSealedBundle(forFlightID: standaloneFlight, bundlesDirectory: root) {
            case .notFound:
                break
            default:
                Issue.record("Expected .notFound for standalone root \(root.lastPathComponent)")
            }
            let res = try await PostFlightPipeline.runForFlight(
                flightID: standaloneFlight,
                startedAt: t0,
                fallbackAudioURL: standaloneWAV,
                trustedAudioRoot: trustedRecordingsDir,
                recordingDB: db,
                bundlesDirectory: root,
                chunkTranscriber: StandaloneMutatingTranscriber(
                    sourceToMutate: standaloneWAV,
                    sameLengthSwapWAV: sameLengthSwapWAV,
                    text: "Roger standalone call \(idx) N81234",
                    inspector: inspector,
                    readSamples: sampleReader,
                    overwriteInPlace: { target, src in try self.overwriteFileInPlace(at: target, with: src) }
                ),
                diarizer: StandaloneDiarizer(inspector: inspector, readSamples: sampleReader),
                commitCriticalSection: Self.allowCommit
            )
            #expect(res.flightID == standaloneFlight)
            let transcriberURL = try #require(await inspector.transcriberURL)
            #expect(transcriberURL.standardizedFileURL != standaloneWAV.standardizedFileURL)
            #expect(!FileManager.default.fileExists(atPath: transcriberURL.path))
            #expect(FileManager.default.fileExists(atPath: standaloneWAV.path))
            #expect(try sampleReader(standaloneWAV).first == -9500)
            #expect(await inspector.transcriberIsSymlink == false)
            #expect(await inspector.transcriberFirstSample == 1200)
            #expect(await inspector.diarizerIsSymlink == false)
            #expect(await inspector.diarizerTotalSamples == 16_000)
            #expect(await inspector.diarizerFirstSample == 1200)
            let storedSegs = try db.transcriptSegments(forFlight: standaloneFlight)
            try #require(storedSegs.count == 1)
            #expect(storedSegs[0].flightID == standaloneFlight)
            let storedScore = try #require(try db.radioScore(forFlight: standaloneFlight))
            #expect(storedScore.flightID == standaloneFlight)
        }

        // 3b) Trusted recordings boundary: pre-staging symlink swap (outside or intra-root) & external path fail before transcription and preserve DB
        let outsideWAV = dir.appendingPathComponent("outside-trusted-root.wav")
        try FileManager.default.copyItem(at: originalChunk1Backup, to: outsideWAV)
        let otherFlightWAV = trustedRecordingsDir.appendingPathComponent("other-flight.wav")
        try FileManager.default.copyItem(at: sameLengthSwapWAV, to: otherFlightWAV)
        let symlinkOutside = trustedRecordingsDir.appendingPathComponent("swapped-outside.wav")
        try FileManager.default.createSymbolicLink(at: symlinkOutside, withDestinationURL: outsideWAV)
        let symlinkCrossFlight = trustedRecordingsDir.appendingPathComponent("swapped-other-flight.wav")
        try FileManager.default.createSymbolicLink(at: symlinkCrossFlight, withDestinationURL: otherFlightWAV)

        let trustedGuardFlight = UUID()
        let trustedSeedSeg = TranscriptSegmentRecord(flightID: trustedGuardFlight, timestamp: t0, text: "Preserved trusted guard speech", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let trustedSeedScore = RadioScoreRecord(flightID: trustedGuardFlight, pipelineID: "on_device", overallScore: 88.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "TrustedGuard")
        try db.savePostFlightAnalysis(flightID: trustedGuardFlight, segments: [trustedSeedSeg], radioScore: trustedSeedScore)
        let trustedSegsBefore = try db.transcriptSegments(forFlight: trustedGuardFlight)
        let trustedScoresBefore = try db.radioScores(forFlight: trustedGuardFlight)
        let trustedRevBefore = try db.transcriptRevision(forFlight: trustedGuardFlight)

        for rejectedAudio in [symlinkOutside, symlinkCrossFlight, outsideWAV] {
            let blockedTranscriber = DynamicRecordingTranscriber(text: "Must never run on symlink or out-of-root audio")
            do {
                _ = try await PostFlightPipeline.runForFlight(
                    flightID: trustedGuardFlight,
                    startedAt: t0,
                    fallbackAudioURL: rejectedAudio,
                    trustedAudioRoot: trustedRecordingsDir,
                    recordingDB: db,
                    bundlesDirectory: emptyRoot,
                    chunkTranscriber: blockedTranscriber,
                    commitCriticalSection: Self.allowCommit
                )
                Issue.record("Expected FlightBundleError.invalidManifest for unsafe standalone audio \(rejectedAudio.lastPathComponent)")
            } catch let error as FlightBundleError {
                guard case .invalidManifest = error else {
                    Issue.record("Unexpected FlightBundleError: \(error)")
                    return
                }
            }
            #expect(await blockedTranscriber.state.recordedURLs.isEmpty)
            #expect(try db.transcriptSegments(forFlight: trustedGuardFlight) == trustedSegsBefore)
            #expect(try db.radioScores(forFlight: trustedGuardFlight) == trustedScoresBefore)
            #expect(try db.transcriptRevision(forFlight: trustedGuardFlight) == trustedRevBefore)

            // Direct persist: true TranscriptionService.transcribeAudioFile also rejects unsafe audio before transcription
            let directBlockedTranscriber = DynamicRecordingTranscriber(text: "Must never directly transcribe unsafe audio")
            let directService = TranscriptionService(recordingDB: db)
            do {
                _ = try await directService.transcribeAudioFile(
                    flightID: trustedGuardFlight,
                    audioURL: rejectedAudio,
                    trustedAudioRoot: trustedRecordingsDir,
                    startedAt: t0,
                    chunkTranscriber: directBlockedTranscriber,
                    persist: true,
                    commitCriticalSection: Self.allowCommit
                )
                Issue.record("Expected FlightBundleError.invalidManifest for direct transcribeAudioFile on \(rejectedAudio.lastPathComponent)")
            } catch let error as FlightBundleError {
                guard case .invalidManifest = error else {
                    Issue.record("Unexpected FlightBundleError: \(error)")
                    return
                }
            }
            #expect(await directBlockedTranscriber.state.recordedURLs.isEmpty)
            #expect(try db.transcriptSegments(forFlight: trustedGuardFlight) == trustedSegsBefore)
            #expect(try db.radioScores(forFlight: trustedGuardFlight) == trustedScoresBefore)
            #expect(try db.transcriptRevision(forFlight: trustedGuardFlight) == trustedRevBefore)
        }

        // Omitting trustedAudioRoot defaults to app-owned recordings root and rejects external path
        let defaultRootTranscriber = DynamicRecordingTranscriber(text: "Must never transcribe outside default root")
        do {
            _ = try await TranscriptionService(recordingDB: db).transcribeAudioFile(
                flightID: trustedGuardFlight,
                audioURL: outsideWAV,
                startedAt: t0,
                chunkTranscriber: defaultRootTranscriber,
                persist: true,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected FlightBundleError.invalidManifest when omitting trustedAudioRoot on external WAV")
        } catch let error as FlightBundleError {
            guard case .invalidManifest = error else {
                Issue.record("Unexpected FlightBundleError with default root: \(error)")
                return
            }
        }
        #expect(await defaultRootTranscriber.state.recordedURLs.isEmpty)
        #expect(try db.transcriptSegments(forFlight: trustedGuardFlight) == trustedSegsBefore)
        #expect(try db.radioScores(forFlight: trustedGuardFlight) == trustedScoresBefore)
        #expect(try db.transcriptRevision(forFlight: trustedGuardFlight) == trustedRevBefore)

        // 3c) Production ReplayViewModel.resolveTrustedAudioURL -> PostFlightPipeline.runForFlight sequence
        let prodAppSupport = dir.appendingPathComponent("AppSupportProd", isDirectory: true)
        let prodRecordings = prodAppSupport.appendingPathComponent("efb-212/recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: prodRecordings, withIntermediateDirectories: true)
        let prodValidWAV = prodRecordings.appendingPathComponent("prod-valid.wav")
        let prodOtherWAV = prodRecordings.appendingPathComponent("prod-other.wav")
        let prodAliasLink = prodRecordings.appendingPathComponent("prod-alias.wav")
        try FileManager.default.copyItem(at: originalChunk1Backup, to: prodValidWAV)
        try FileManager.default.copyItem(at: sameLengthSwapWAV, to: prodOtherWAV)
        try FileManager.default.createSymbolicLink(at: prodAliasLink, withDestinationURL: prodOtherWAV)

        let resolvedValid = try #require(
            ReplayViewModel.resolveTrustedAudioURL(
                storedPath: "efb-212/recordings/prod-valid.wav",
                recordingsRoot: prodRecordings,
                appSupportRoot: prodAppSupport
            )
        )
        #expect(resolvedValid.standardizedFileURL == prodValidWAV.standardizedFileURL)
        let prodValidTranscriber = DynamicRecordingTranscriber(
            text: "Roger resolved standalone N81234",
            sampleReader: sampleReader
        )
        let prodValidFlight = UUID()
        let prodValidRes = try await PostFlightPipeline.runForFlight(
            flightID: prodValidFlight,
            startedAt: t0,
            fallbackAudioURL: resolvedValid,
            trustedAudioRoot: prodRecordings,
            recordingDB: db,
            bundlesDirectory: emptyRoot,
            chunkTranscriber: prodValidTranscriber,
            commitCriticalSection: Self.allowCommit
        )
        #expect(prodValidRes.flightID == prodValidFlight)
        #expect(await prodValidTranscriber.state.recordedFirstSamples == [1200])
        #expect(try db.transcriptSegments(forFlight: prodValidFlight).count == 1)

        // Intra-root cross-flight symlink is rejected by resolveTrustedAudioURL (returns nil) and never falls back to another flight's WAV
        let prodGuardFlight = UUID()
        let prodGuardSeg = TranscriptSegmentRecord(flightID: prodGuardFlight, timestamp: t0, text: "Preserved prod resolver guard", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let prodGuardScore = RadioScoreRecord(flightID: prodGuardFlight, pipelineID: "on_device", overallScore: 91.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "ProdGuard")
        try db.savePostFlightAnalysis(flightID: prodGuardFlight, segments: [prodGuardSeg], radioScore: prodGuardScore)
        let prodGuardSegsBefore = try db.transcriptSegments(forFlight: prodGuardFlight)
        let prodGuardScoresBefore = try db.radioScores(forFlight: prodGuardFlight)
        let prodGuardRev = try db.transcriptRevision(forFlight: prodGuardFlight)

        let resolvedAlias = ReplayViewModel.resolveTrustedAudioURL(
            storedPath: "efb-212/recordings/prod-alias.wav",
            recordingsRoot: prodRecordings,
            appSupportRoot: prodAppSupport
        )
        #expect(resolvedAlias == nil)
        let prodBlockedTranscriber = DynamicRecordingTranscriber(text: "Must never transcribe rejected intra-root alias")
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: prodGuardFlight,
                startedAt: t0,
                fallbackAudioURL: resolvedAlias,
                trustedAudioRoot: prodRecordings,
                recordingDB: db,
                bundlesDirectory: emptyRoot,
                chunkTranscriber: prodBlockedTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.noAudioSourceAvailable when resolveTrustedAudioURL rejects alias")
        } catch let error as PostFlightPipelineError {
            #expect(error == .noAudioSourceAvailable)
        }
        #expect(await prodBlockedTranscriber.state.recordedURLs.isEmpty)
        #expect(try db.transcriptSegments(forFlight: prodGuardFlight) == prodGuardSegsBefore)
        #expect(try db.radioScores(forFlight: prodGuardFlight) == prodGuardScoresBefore)
        #expect(try db.transcriptRevision(forFlight: prodGuardFlight) == prodGuardRev)

        // Post-resolution TOCTOU symlink swap inside recordings root is caught by stageRegularFile before transcription
        try FileManager.default.removeItem(at: prodValidWAV)
        try FileManager.default.createSymbolicLink(at: prodValidWAV, withDestinationURL: prodOtherWAV)
        let toctouTranscriber = DynamicRecordingTranscriber(text: "Must never transcribe TOCTOU symlink swap")
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: prodGuardFlight,
                startedAt: t0,
                fallbackAudioURL: resolvedValid,
                trustedAudioRoot: prodRecordings,
                recordingDB: db,
                bundlesDirectory: emptyRoot,
                chunkTranscriber: toctouTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected FlightBundleError.invalidManifest on post-resolution symlink swap")
        } catch let error as FlightBundleError {
            guard case .invalidManifest = error else {
                Issue.record("Unexpected FlightBundleError on TOCTOU swap: \(error)")
                return
            }
        }
        #expect(await toctouTranscriber.state.recordedURLs.isEmpty)
        #expect(try db.transcriptSegments(forFlight: prodGuardFlight) == prodGuardSegsBefore)
        #expect(try db.radioScores(forFlight: prodGuardFlight) == prodGuardScoresBefore)
        #expect(try db.transcriptRevision(forFlight: prodGuardFlight) == prodGuardRev)
    }

    @Test func replayStagingCancellationAndFailureContract() async throws {
        let dir = try makeTempDir("r7-replay-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try makeTestDatabase(in: dir)
        let prodAppSupport = dir.appendingPathComponent("AppSupportProd", isDirectory: true)
        let prodRecordings = prodAppSupport.appendingPathComponent("efb-212/recordings", isDirectory: true)
        let emptyRoot = dir.appendingPathComponent("empty-bundles-3d", isDirectory: true)
        try FileManager.default.createDirectory(at: prodRecordings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyRoot, withIntermediateDirectories: true)

        let backupTmpDir = dir.appendingPathComponent("backup-tmp", isDirectory: true)
        let backupChunker = try ChunkedWAVRecorder(directoryURL: backupTmpDir, chunkDurationSeconds: 10)
        try await backupChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1200))
        _ = try await backupChunker.finish()
        let originalChunk1Backup = dir.appendingPathComponent("orig-chunk1.wav")
        try FileManager.default.copyItem(
            at: backupTmpDir.appendingPathComponent("chunk-00000000.wav"),
            to: originalChunk1Backup
        )

        // 3d) Replay staging holds a private regular copy across source overwrites/symlinks and rejects aliases
        let replayA = prodRecordings.appendingPathComponent("replay-flight-a.wav")
        let replayB = prodRecordings.appendingPathComponent("replay-flight-b.wav")
        let replayAlias = prodRecordings.appendingPathComponent("replay-flight-alias.wav")
        try FileManager.default.copyItem(at: originalChunk1Backup, to: replayA)
        let replayBTmpDir = dir.appendingPathComponent("replay-b-tmp", isDirectory: true)
        let replayBChunker = try ChunkedWAVRecorder(directoryURL: replayBTmpDir, chunkDurationSeconds: 10)
        try await replayBChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 32_000, amplitude: -9500))
        _ = try await replayBChunker.finish()
        try FileManager.default.copyItem(at: replayBTmpDir.appendingPathComponent("chunk-00000000.wav"), to: replayB)
        try FileManager.default.createSymbolicLink(at: replayAlias, withDestinationURL: replayB)

        #expect(throws: FlightBundleError.self) {
            _ = try ReplayViewModel.stageTrustedAudio(
                storedPath: "efb-212/recordings/replay-flight-alias.wav",
                recordingsRoot: prodRecordings,
                appSupportRoot: prodAppSupport
            )
        }

        let stagedReplayA = try #require(
            try ReplayViewModel.stageTrustedAudio(
                storedPath: "efb-212/recordings/replay-flight-a.wav",
                recordingsRoot: prodRecordings,
                appSupportRoot: prodAppSupport
            )
        )
        // Overwrite replayA on disk IN PLACE (same inode) with flightB's 2-second -9500 WAV after staging but before ReplayEngine loads
        try overwriteFileInPlace(at: replayA, with: replayB)
        #expect(try readWAVInt16Samples(at: replayA).first == -9500)

        var stagedStat = Darwin.stat()
        let lstatRC = stagedReplayA.fileURL.path.withCString { Darwin.lstat($0, &stagedStat) }
        #expect(lstatRC == 0)
        #expect((stagedStat.st_mode & S_IFMT) == S_IFREG)

        let replayFlightID = UUID()
        let (activeReplayURL, replayDuration): (URL?, TimeInterval) = try await MainActor.run {
            let replayEngine = ReplayEngine()
            try replayEngine.loadFlight(flightID: replayFlightID, recordingDB: db, stagedAudio: stagedReplayA)
            let url = replayEngine.activeAudioURL
            let duration = replayEngine.totalDuration
            let stagedSamples = try url.map { try readWAVInt16Samples(at: $0) } ?? []
            #expect(stagedSamples.count == 16_000)
            #expect(stagedSamples.first == 1200)
            replayEngine.cleanup()
            #expect(replayEngine.activeAudioURL == nil)
            return (url, duration)
        }
        let activeURLUnwrapped = try #require(activeReplayURL)
        #expect(activeURLUnwrapped.standardizedFileURL == stagedReplayA.fileURL.standardizedFileURL)
        #expect(activeURLUnwrapped.standardizedFileURL != replayA.standardizedFileURL)
        #expect(abs(replayDuration - 1.0) < 0.05)
        #expect(!FileManager.default.fileExists(atPath: stagedReplayA.stagingRootURL.path))

        // Gated async ReplayViewModel.loadFlight stages off MainActor and releases staged audio if cleanup() cancels load
        let cancelSrc = prodRecordings.appendingPathComponent("replay-cancel-src.wav")
        try FileManager.default.copyItem(at: originalChunk1Backup, to: cancelSrc)

        // Verify cancelAndAwaitBounded returns true for already-completed task and false >=50ms / <2s when parked at a gate
        let completedProbeTask = Task<Void, Never> {}
        await completedProbeTask.value
        let completedProbeResult = await cancelAndAwaitBounded(completedProbeTask, timeout: .seconds(1))
        #expect(completedProbeResult == true)

        let stallGate = AsyncStageGate()
        let stalledTask = Task<Void, Never> {
            await stallGate.recordStagedRoot(dir)
        }
        let stallEntered = await stallGate.waitEntered()
        #expect(stallEntered == true)
        if !stallEntered {
            await stallGate.release()
            await stalledTask.value
            return
        }
        enum OuterWatchdogOutcome: Sendable {
            case probeCompleted(timedOut: Bool, elapsed: Duration)
            case outerTimedOut
        }
        final class OuterWatchdogBox: @unchecked Sendable {
            private let lock = NSLock()
            private var outcome: OuterWatchdogOutcome?
            private var waiter: CheckedContinuation<OuterWatchdogOutcome, Never>?
            func resolve(_ value: OuterWatchdogOutcome) {
                let cont: CheckedContinuation<OuterWatchdogOutcome, Never>? = lock.withLock {
                    guard outcome == nil else { return nil }
                    outcome = value
                    let c = waiter
                    waiter = nil
                    return c
                }
                cont?.resume(returning: value)
            }
            func awaitOutcome() async -> OuterWatchdogOutcome {
                await withCheckedContinuation { cont in
                    let existing: OuterWatchdogOutcome? = lock.withLock {
                        if let o = outcome { return o }
                        waiter = cont
                        return nil
                    }
                    if let existing { cont.resume(returning: existing) }
                }
            }
        }
        let outerWatchdogBox = OuterWatchdogBox()
        let probeTask = Task.detached {
            let start = ContinuousClock.now
            let timedOutOnStall = await cancelAndAwaitBounded(stalledTask, timeout: .milliseconds(50))
            let elapsed = ContinuousClock.now - start
            outerWatchdogBox.resolve(.probeCompleted(timedOut: timedOutOnStall == false, elapsed: elapsed))
        }
        let outerTimer = Task.detached {
            try? await Task.sleep(for: .seconds(2))
            outerWatchdogBox.resolve(.outerTimedOut)
        }
        let outerOutcome = await outerWatchdogBox.awaitOutcome()
        outerTimer.cancel()
        await stallGate.release()
        await stalledTask.value
        switch outerOutcome {
        case .outerTimedOut:
            Issue.record("cancelAndAwaitBounded self-test exceeded 2-second outer watchdog")
            return
        case .probeCompleted(let timedOut, let elapsed):
            #expect(timedOut == true)
            #expect(elapsed >= .milliseconds(50))
            #expect(elapsed < .seconds(2))
            await probeTask.value
        }

        let stageGate = AsyncStageGate()
        let cancelRecordID = UUID()
        let cancelContainer = try ModelContainer(
            for: SchemaV1.FlightRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let cancelAppState = await MainActor.run { AppState() }
        await cancelAppState.runStartupRecoveryIfNeeded(
            modelContainer: cancelContainer,
            recordingsDirectory: prodRecordings,
            bundlesDirectory: emptyRoot,
            recordingDatabase: db
        )
        let vm = await MainActor.run { ReplayViewModel() }
        let cancelRecord = await MainActor.run { () -> SchemaV1.FlightRecord in
            let r = SchemaV1.FlightRecord()
            r.id = cancelRecordID
            r.audioFileURL = "efb-212/recordings/replay-cancel-src.wav"
            return r
        }

        let stagedCopyRanOffMain = MutexBox<Bool?>(nil)
        let activeLoadTask = try #require(
            await MainActor.run {
                vm.loadFlight(flightRecord: cancelRecord, appState: cancelAppState, recordingDatabase: db) { storedPath in
                    do {
                        let staged = try ReplayViewModel.stageTrustedAudio(
                            storedPath: storedPath,
                            recordingsRoot: prodRecordings,
                            appSupportRoot: prodAppSupport,
                            onBlockCopied: { blockIndex in
                                if blockIndex == 0 {
                                    stagedCopyRanOffMain.withLock { $0 = !Thread.isMainThread }
                                }
                            }
                        )
                        await stageGate.recordStagedRoot(staged?.stagingRootURL)
                        return staged
                    } catch {
                        await stageGate.failEnteredIfPending()
                        throw error
                    }
                }
            }
        )
        let enteredCancelGate = await stageGate.waitEntered()
        #expect(enteredCancelGate == true)
        if !enteredCancelGate {
            await stageGate.release()
            let tornDown = await cancelAndAwaitBounded(activeLoadTask)
            #expect(tornDown == true)
            return
        }
        #expect(stagedCopyRanOffMain.withLock { $0 } == true)
        guard let lateStagedRoot = await stageGate.stagedRootURL else {
            await stageGate.release()
            let tornDown = await cancelAndAwaitBounded(activeLoadTask)
            #expect(tornDown == true)
            Issue.record("Expected non-nil stagedRootURL before cleanup cancellation check")
            return
        }
        #expect(FileManager.default.fileExists(atPath: lateStagedRoot.path))
        #expect(await MainActor.run { vm.isLoading } == true)

        await MainActor.run {
            vm.cleanup()
        }
        #expect(activeLoadTask.isCancelled == true)
        await stageGate.release()
        let activeLoadFinished = await awaitVoidTaskBounded(activeLoadTask)
        if !activeLoadFinished {
            activeLoadTask.cancel()
            Issue.record("activeLoadTask failed to finish within bounded wait after vm.cleanup()")
            return
        }

        #expect(await MainActor.run { vm.isLoading } == false)
        #expect(await MainActor.run { vm.replayEngine.activeAudioURL } == nil)
        #expect(!FileManager.default.fileExists(atPath: lateStagedRoot.path))

        // 3e) Direct task cancellation clears isLoading and stops multi-block stageRegularFile mid-copy
        let multiBlockSrc = prodRecordings.appendingPathComponent("replay-cancel-multiblock.wav")
        try Data(repeating: 0x5A, count: 200_000).write(to: multiBlockSrc)
        let controlMultiStagingParent = dir.appendingPathComponent("staging-parent-3e-control", isDirectory: true)
        try FileManager.default.createDirectory(at: controlMultiStagingParent, withIntermediateDirectories: true)
        let controlBlocks = MutexBox<[Int]>([])
        let controlMultiStaged = try #require(
            try FlightBundleReader.stageRegularFile(
                from: multiBlockSrc,
                trustedRoot: prodRecordings,
                fileNamePrefix: "replay-control-multi",
                stagingParentDirectory: controlMultiStagingParent,
                onBlockCopied: { blockIndex in
                    controlBlocks.withLock { $0.append(blockIndex) }
                }
            )
        )
        let observedControlBlocks = controlBlocks.withLock { $0 }
        #expect(observedControlBlocks.contains(0))
        #expect(observedControlBlocks.contains(1))
        try? FileManager.default.removeItem(at: controlMultiStaged.stagingRootURL)
        enum MultiBlockGateError: Error {
            case releaseTimedOut
        }
        final class MultiBlockCopyGate: @unchecked Sendable {
            let block0Release = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var entered = false
            private var enteredCont: CheckedContinuation<Bool, Never>?
            private var copiedBlockIndices: [Int] = []
            private var sawCancellationError = false
            private var releaseTimedOut = false

            func recordBlock(_ idx: Int) {
                lock.withLock {
                    copiedBlockIndices.append(idx)
                }
            }
            func signalBlock0Entered() {
                let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                    entered = true
                    let c = enteredCont
                    enteredCont = nil
                    return c
                }
                cont?.resume(returning: true)
            }
            private func timeoutWait() {
                let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                    let c = enteredCont
                    enteredCont = nil
                    return c
                }
                cont?.resume(returning: false)
            }
            func waitForBlock0Entered(timeout: Duration = .seconds(5)) async -> Bool {
                await withCheckedContinuation { cont in
                    let alreadyEntered: Bool = lock.withLock {
                        if entered {
                            return true
                        }
                        enteredCont = cont
                        return false
                    }
                    if alreadyEntered {
                        cont.resume(returning: true)
                        return
                    }
                    Task.detached { [self] in
                        try? await Task.sleep(for: timeout)
                        self.timeoutWait()
                    }
                }
            }
            func markCancelledError() {
                lock.withLock {
                    sawCancellationError = true
                }
            }
            func markReleaseTimedOut() {
                lock.withLock {
                    releaseTimedOut = true
                }
            }
            var snapshot: (blocks: [Int], sawCancelled: Bool, releaseTimedOut: Bool) {
                lock.withLock {
                    (copiedBlockIndices, sawCancellationError, releaseTimedOut)
                }
            }
        }
        let multiStagingParent = dir.appendingPathComponent("staging-parent-3e", isDirectory: true)
        try FileManager.default.createDirectory(at: multiStagingParent, withIntermediateDirectories: true)
        let multiGate = MultiBlockCopyGate()
        let multiVM = await MainActor.run { ReplayViewModel() }
        let multiRecord = await MainActor.run { () -> SchemaV1.FlightRecord in
            let r = SchemaV1.FlightRecord()
            r.id = UUID()
            r.audioFileURL = "efb-212/recordings/replay-cancel-multiblock.wav"
            return r
        }
        let multiLoadTask = try #require(
            await MainActor.run {
                multiVM.loadFlight(flightRecord: multiRecord, appState: cancelAppState, recordingDatabase: db) { _ in
                    do {
                        return try FlightBundleReader.stageRegularFile(
                            from: multiBlockSrc,
                            trustedRoot: prodRecordings,
                            fileNamePrefix: "replay-cancel-multi",
                            stagingParentDirectory: multiStagingParent,
                            onBlockCopied: { blockIndex in
                                multiGate.recordBlock(blockIndex)
                                if blockIndex == 0 {
                                    multiGate.signalBlock0Entered()
                                    if multiGate.block0Release.wait(timeout: .now() + 5) == .timedOut {
                                        multiGate.markReleaseTimedOut()
                                        throw MultiBlockGateError.releaseTimedOut
                                    }
                                }
                            }
                        )
                    } catch let cancelErr as CancellationError {
                        multiGate.markCancelledError()
                        throw cancelErr
                    }
                }
            }
        )
        defer { multiGate.block0Release.signal() }
        let enteredBlock0 = await multiGate.waitForBlock0Entered()
        #expect(enteredBlock0 == true)
        if !enteredBlock0 {
            multiGate.block0Release.signal()
            let tornDown = await cancelAndAwaitBounded(multiLoadTask)
            #expect(tornDown == true)
            return
        }
        multiLoadTask.cancel()
        multiGate.block0Release.signal()
        let multiLoadFinished = await awaitVoidTaskBounded(multiLoadTask)
        if !multiLoadFinished {
            multiGate.block0Release.signal()
            let tornDown = await cancelAndAwaitBounded(multiLoadTask)
            #expect(tornDown == true)
            Issue.record("multiLoadTask failed to finish within bounded wait after direct cancellation")
            return
        }
        let multiSnap = multiGate.snapshot
        #expect(multiSnap.releaseTimedOut == false)
        #expect(multiSnap.sawCancelled == true)
        #expect(multiSnap.blocks == [0])
        #expect(await MainActor.run { multiVM.isLoading } == false)
        #expect(await MainActor.run { multiVM.loadError } == nil)
        #expect(await MainActor.run { multiVM.replayEngine.activeAudioURL } == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: multiStagingParent.path).isEmpty)

        // 3f) Mid-load quarantine clears isLoading and populates loadError while cleaning staged file
        let qGate = AsyncStageGate()
        let qVM = await MainActor.run { ReplayViewModel() }
        let qFlightID = UUID()
        let qRecord = await MainActor.run { () -> SchemaV1.FlightRecord in
            let r = SchemaV1.FlightRecord()
            r.id = qFlightID
            r.audioFileURL = "efb-212/recordings/replay-cancel-src.wav"
            return r
        }
        let qTask = try #require(
            await MainActor.run {
                qVM.loadFlight(flightRecord: qRecord, appState: cancelAppState, recordingDatabase: db) { storedPath in
                    do {
                        let staged = try ReplayViewModel.stageTrustedAudio(
                            storedPath: storedPath,
                            recordingsRoot: prodRecordings,
                            appSupportRoot: prodAppSupport
                        )
                        await qGate.recordStagedRoot(staged?.stagingRootURL)
                        return staged
                    } catch {
                        await qGate.failEnteredIfPending()
                        throw error
                    }
                }
            }
        )
        let enteredQGate = await qGate.waitEntered()
        #expect(enteredQGate == true)
        if !enteredQGate {
            await qGate.release()
            let tornDown = await cancelAndAwaitBounded(qTask)
            #expect(tornDown == true)
            return
        }
        guard let qStagedRoot = await qGate.stagedRootURL else {
            await qGate.release()
            _ = await cancelAndAwaitBounded(qTask)
            Issue.record("Expected non-nil stagedRootURL before simulating quarantine")
            return
        }
        #expect(FileManager.default.fileExists(atPath: qStagedRoot.path))
        await MainActor.run {
            cancelAppState.quarantineFlight(qFlightID, reason: "mid-load quarantine test")
        }
        await qGate.release()
        let qFinished = await awaitVoidTaskBounded(qTask)
        if !qFinished {
            _ = await cancelAndAwaitBounded(qTask)
            Issue.record("Case 3f qTask timed out waiting to finish")
            return
        }
        #expect(await MainActor.run { qVM.isLoading } == false)
        #expect(await MainActor.run { qVM.loadError } == "Flight replay is unavailable while recovery quarantine is active.")
        #expect(await MainActor.run { qVM.replayEngine.activeAudioURL } == nil)
        #expect(!FileManager.default.fileExists(atPath: qStagedRoot.path))

        // 3g) Ordinary staging copy error surfaces loadError instead of opening silent zero-audio replay;
        //     track-only flight (audioFileURL == nil) still loads seeded track points without error.
        let errStagingParent = dir.appendingPathComponent("staging-parent-3g", isDirectory: true)
        try FileManager.default.createDirectory(at: errStagingParent, withIntermediateDirectories: true)
        final class CallbackProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var invoked = false
            func markInvoked() {
                lock.withLock { invoked = true }
            }
            var wasInvoked: Bool {
                lock.withLock { invoked }
            }
        }
        let errProbe = CallbackProbe()
        let errVM = await MainActor.run { ReplayViewModel() }
        let errRecord = await MainActor.run { () -> SchemaV1.FlightRecord in
            let r = SchemaV1.FlightRecord()
            r.id = UUID()
            r.audioFileURL = "efb-212/recordings/replay-cancel-src.wav"
            return r
        }
        let errTask = try #require(
            await MainActor.run {
                errVM.loadFlight(flightRecord: errRecord, appState: cancelAppState, recordingDatabase: db) { storedPath in
                    try ReplayViewModel.stageTrustedAudio(
                        storedPath: storedPath,
                        recordingsRoot: prodRecordings,
                        appSupportRoot: prodAppSupport,
                        stagingParentDirectory: errStagingParent,
                        onBlockCopied: { _ in
                            errProbe.markInvoked()
                            throw POSIXError(.ENOSPC)
                        }
                    )
                }
            }
        )
        let errFinished = await awaitVoidTaskBounded(errTask)
        if !errFinished {
            _ = await cancelAndAwaitBounded(errTask)
            Issue.record("Case 3g errTask timed out waiting to finish")
            return
        }
        #expect(errProbe.wasInvoked == true)
        #expect(await MainActor.run { errVM.isLoading } == false)
        #expect(await MainActor.run { errVM.loadError } != nil)
        #expect(await MainActor.run { errVM.replayEngine.activeAudioURL } == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: errStagingParent.path).isEmpty)

        let trackOnlyFlightID = UUID()
        try db.insertTrackPoint(TrackPointRecord(
            flightID: trackOnlyFlightID,
            timestamp: Date(timeIntervalSince1970: 1_760_650_000),
            latitude: 10.5,
            longitude: 20.2,
            altitudeFeet: 3500.0,
            groundSpeedKnots: 115.0,
            verticalSpeedFPM: 0.0,
            courseDegrees: 270.0
        ))
        let trackOnlyVM = await MainActor.run { ReplayViewModel() }
        let trackOnlyRecord = await MainActor.run { () -> SchemaV1.FlightRecord in
            let r = SchemaV1.FlightRecord()
            r.id = trackOnlyFlightID
            r.audioFileURL = nil
            return r
        }
        let trackOnlyTask = try #require(
            await MainActor.run {
                trackOnlyVM.loadFlight(flightRecord: trackOnlyRecord, appState: cancelAppState, recordingDatabase: db)
            }
        )
        let trackOnlyFinished = await awaitVoidTaskBounded(trackOnlyTask)
        if !trackOnlyFinished {
            _ = await cancelAndAwaitBounded(trackOnlyTask)
            Issue.record("Case 3g trackOnlyTask timed out waiting to finish")
            return
        }
        #expect(await MainActor.run { trackOnlyVM.isLoading } == false)
        #expect(await MainActor.run { trackOnlyVM.loadError } == nil)
        #expect(await MainActor.run { trackOnlyVM.replayEngine.activeAudioURL } == nil)
        #expect(await MainActor.run { trackOnlyVM.replayEngine.trackPointCount } == 1)

        // 3g-2) Missing regular audio file inside trusted root degrades to unavailable audio without blocking track replay,
        //       while a dangling symlink inside trusted root still fails with invalidManifest and loadError.
        let missingAudioFlightID = UUID()
        try db.insertTrackPoint(TrackPointRecord(
            flightID: missingAudioFlightID,
            timestamp: Date(timeIntervalSince1970: 1_760_650_010),
            latitude: 10.6,
            longitude: 20.3,
            altitudeFeet: 4000.0,
            groundSpeedKnots: 120.0,
            verticalSpeedFPM: 0.0,
            courseDegrees: 280.0
        ))
        let missingAudioVM = await MainActor.run { ReplayViewModel() }
        let missingAudioRecord = await MainActor.run { () -> SchemaV1.FlightRecord in
            let r = SchemaV1.FlightRecord()
            r.id = missingAudioFlightID
            r.audioFileURL = "efb-212/recordings/deleted-optional-audio.wav"
            return r
        }
        let capturedMissingPaths = MutexBox<[String?]>([])
        let missingAudioTask = try #require(
            await MainActor.run {
                missingAudioVM.loadFlight(flightRecord: missingAudioRecord, appState: cancelAppState, recordingDatabase: db) { storedPath in
                    capturedMissingPaths.withLock { $0.append(storedPath) }
                    return try ReplayViewModel.stageTrustedAudio(
                        storedPath: storedPath,
                        recordingsRoot: prodRecordings,
                        appSupportRoot: prodAppSupport
                    )
                }
            }
        )
        let missingAudioFinished = await awaitVoidTaskBounded(missingAudioTask)
        if !missingAudioFinished {
            _ = await cancelAndAwaitBounded(missingAudioTask)
            Issue.record("Case 3g-2 missingAudioTask timed out waiting to finish")
            return
        }
        #expect(capturedMissingPaths.withLock { $0 } == ["efb-212/recordings/deleted-optional-audio.wav"])
        #expect(await MainActor.run { missingAudioVM.isLoading } == false)
        #expect(await MainActor.run { missingAudioVM.loadError } == nil)
        #expect(await MainActor.run { missingAudioVM.replayEngine.activeAudioURL } == nil)
        #expect(await MainActor.run { missingAudioVM.replayEngine.trackPointCount } == 1)

        let missingAudioURL = prodRecordings.appendingPathComponent("deleted-optional-audio.wav")
        try await MainActor.run {
            let directMissingEngine = ReplayEngine()
            try directMissingEngine.loadFlight(
                flightID: missingAudioFlightID,
                recordingDB: db,
                audioURL: missingAudioURL,
                trustedAudioRoot: prodRecordings
            )
            #expect(directMissingEngine.activeAudioURL == nil)
            #expect(directMissingEngine.trackPointCount == 1)
            directMissingEngine.cleanup()
        }

        let danglingLink = prodRecordings.appendingPathComponent("dangling-replay-link.wav")
        try FileManager.default.createSymbolicLink(
            at: danglingLink,
            withDestinationURL: prodRecordings.appendingPathComponent("nonexistent-in-root-target.wav")
        )
        do {
            _ = try ReplayViewModel.stageTrustedAudio(
                storedPath: "efb-212/recordings/dangling-replay-link.wav",
                recordingsRoot: prodRecordings,
                appSupportRoot: prodAppSupport
            )
            Issue.record("Expected FlightBundleError.invalidManifest for dangling symlink")
        } catch let error as FlightBundleError {
            guard case .invalidManifest = error else {
                Issue.record("Expected .invalidManifest for dangling symlink, got \(error)")
                return
            }
        }
        do {
            try await MainActor.run {
                let directDanglingEngine = ReplayEngine()
                try directDanglingEngine.loadFlight(
                    flightID: missingAudioFlightID,
                    recordingDB: db,
                    audioURL: danglingLink,
                    trustedAudioRoot: prodRecordings
                )
            }
            Issue.record("Expected FlightBundleError.invalidManifest in ReplayEngine.loadFlight(audioURL:) for dangling symlink")
        } catch let error as FlightBundleError {
            guard case .invalidManifest = error else {
                Issue.record("Expected .invalidManifest from ReplayEngine for dangling symlink, got \(error)")
                return
            }
        }
        let danglingVM = await MainActor.run { ReplayViewModel() }
        let danglingRecord = await MainActor.run { () -> SchemaV1.FlightRecord in
            let r = SchemaV1.FlightRecord()
            r.id = missingAudioFlightID
            r.audioFileURL = "efb-212/recordings/dangling-replay-link.wav"
            return r
        }
        let capturedDanglingPaths = MutexBox<[String?]>([])
        let capturedDanglingInvalidManifest = MutexBox(false)
        let danglingTask = try #require(
            await MainActor.run {
                danglingVM.loadFlight(flightRecord: danglingRecord, appState: cancelAppState, recordingDatabase: db) { storedPath in
                    capturedDanglingPaths.withLock { $0.append(storedPath) }
                    do {
                        return try ReplayViewModel.stageTrustedAudio(
                            storedPath: storedPath,
                            recordingsRoot: prodRecordings,
                            appSupportRoot: prodAppSupport
                        )
                    } catch let err as FlightBundleError {
                        if case .invalidManifest = err {
                            capturedDanglingInvalidManifest.withLock { $0 = true }
                        }
                        throw err
                    }
                }
            }
        )
        let danglingFinished = await awaitVoidTaskBounded(danglingTask)
        if !danglingFinished {
            _ = await cancelAndAwaitBounded(danglingTask)
            Issue.record("Case 3g-2 danglingTask timed out waiting to finish")
            return
        }
        #expect(capturedDanglingPaths.withLock { $0 } == ["efb-212/recordings/dangling-replay-link.wav"])
        #expect(capturedDanglingInvalidManifest.withLock { $0 } == true)
        #expect(await MainActor.run { danglingVM.isLoading } == false)
        #expect(await MainActor.run { danglingVM.loadError } != nil)
        #expect(await MainActor.run { danglingVM.replayEngine.activeAudioURL } == nil)
        #expect(await MainActor.run { danglingVM.replayEngine.trackPointCount } == 0)
    }

    @Test func flightDetailMetadataAndReplayTimelineContract() async throws {
        let dir = try makeTempDir("r7-metadata-timeline")
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try makeTestDatabase(in: dir)
        let prodAppSupport = dir.appendingPathComponent("AppSupportTimeline", isDirectory: true)
        let prodRecordings = prodAppSupport.appendingPathComponent("efb-212/recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: prodRecordings, withIntermediateDirectories: true)

        let cancelTmpDir = dir.appendingPathComponent("cancel-src-tmp", isDirectory: true)
        let cancelChunker = try ChunkedWAVRecorder(directoryURL: cancelTmpDir, chunkDurationSeconds: 10)
        try await cancelChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1200))
        _ = try await cancelChunker.finish()
        let cancelSrc = prodRecordings.appendingPathComponent("replay-cancel-src.wav")
        try FileManager.default.copyItem(
            at: cancelTmpDir.appendingPathComponent("chunk-00000000.wav"),
            to: cancelSrc
        )

        // 3g-3) FlightDetailView metadata reconciliation, canOpenReplay transcript gating,
        //       and ReplayEngine timeline alignment across track, audio, and transcript bounds.
        let reconcileFlightID = UUID()
        let ltBase = Date(timeIntervalSince1970: 1_760_660_000)
        try db.savePostFlightAnalysis(
            flightID: reconcileFlightID,
            segments: [
                TranscriptSegmentRecord(flightID: reconcileFlightID, timestamp: ltBase, text: "Maintain 5000", confidence: 0.95, audioStartTime: 0, audioEndTime: 2, flightPhase: "climb", speaker: "atc"),
                TranscriptSegmentRecord(flightID: reconcileFlightID, timestamp: ltBase.addingTimeInterval(3), text: "Maintaining 5000", confidence: 0.95, audioStartTime: 3, audioEndTime: 5, flightPhase: "climb", speaker: "pilot"),
            ],
            radioScore: RadioScoreRecord(
                flightID: reconcileFlightID,
                pipelineID: "on_device",
                overallScore: 95.0,
                brevityScore: 100.0,
                phraseologyScore: 100.0,
                readbackScore: 100.0,
                responseLatencyScore: 80.0,
                segmentCount: 2,
                pilotSegmentCount: 1,
                atcSegmentCount: 1,
                diarizationProvider: "Reconcile"
            )
        )
        await MainActor.run {
            let staleMetaRecord = SchemaV1.FlightRecord()
            staleMetaRecord.id = reconcileFlightID
            staleMetaRecord.trackPointCount = 0
            staleMetaRecord.transcriptSegmentCount = 0
            staleMetaRecord.audioFileURL = nil
            #expect(FlightDetailView.canOpenReplay(for: staleMetaRecord, recordingStatus: .idle, isQuarantined: false) == false)

            let metaSnapshot = try? db.flightMetadataSnapshot(forFlight: reconcileFlightID)
            #expect(metaSnapshot?.transcriptSegmentCount == 2)
            #expect(metaSnapshot?.latestRadioScore?.overallScore == 95.0)
            #expect(metaSnapshot?.latestRadioScore?.diarizationProvider == "Reconcile")
            let emptySnapshot = try? db.flightMetadataSnapshot(forFlight: UUID())
            #expect(emptySnapshot?.transcriptSegmentCount == 0)
            #expect(emptySnapshot?.latestRadioScore == nil)

            let reloadedScore = FlightDetailView.reconcilePersistedFlightMetadata(for: staleMetaRecord, recordingDB: db)
            #expect(reloadedScore?.overallScore == 95.0)
            #expect(reloadedScore == metaSnapshot?.latestRadioScore)
            #expect(staleMetaRecord.transcriptSegmentCount == 2)
            #expect(FlightDetailView.canOpenReplay(for: staleMetaRecord, recordingStatus: .idle, isQuarantined: false) == true)
            #expect(FlightDetailView.canOpenReplay(for: staleMetaRecord, recordingStatus: .idle, isQuarantined: true) == false)
            #expect(FlightDetailView.canOpenReplay(for: staleMetaRecord, recordingStatus: .recording, isQuarantined: false) == false)

            let emptyRecord = SchemaV1.FlightRecord()
            emptyRecord.id = UUID()
            emptyRecord.trackPointCount = 0
            emptyRecord.transcriptSegmentCount = 3
            emptyRecord.audioFileURL = nil
            #expect(FlightDetailView.canOpenReplay(for: emptyRecord, recordingStatus: .idle, isQuarantined: false) == true)
            let clearedScore = FlightDetailView.reconcilePersistedFlightMetadata(for: emptyRecord, recordingDB: db)
            #expect(clearedScore == nil)
            #expect(emptyRecord.transcriptSegmentCount == 0)
            #expect(FlightDetailView.canOpenReplay(for: emptyRecord, recordingStatus: .idle, isQuarantined: false) == false)
        }

        func seedSyntheticTrack(
            for id: UUID,
            startOffsets: (TimeInterval, TimeInterval),
            latitudes: (Double, Double)
        ) throws {
            let pts: [(TimeInterval, Double, Double)] = [
                (startOffsets.0, latitudes.0, 20.0),
                (startOffsets.1, latitudes.1, 20.9),
            ]
            for (offset, lat, lon) in pts {
                try db.insertTrackPoint(TrackPointRecord(
                    flightID: id,
                    timestamp: ltBase.addingTimeInterval(offset),
                    latitude: lat,
                    longitude: lon,
                    altitudeFeet: 3000.0,
                    groundSpeedKnots: 110.0,
                    verticalSpeedFPM: 0.0,
                    courseDegrees: 270.0
                ))
            }
        }

        let longTailFlightID = UUID()
        try seedSyntheticTrack(for: longTailFlightID, startOffsets: (0.0, 60.0), latitudes: (10.5, 10.55))
        try db.insertTranscript(TranscriptSegmentRecord(
            flightID: longTailFlightID,
            timestamp: ltBase.addingTimeInterval(85.0),
            text: "Clear of active",
            confidence: 0.95,
            audioStartTime: 85.0,
            audioEndTime: 90.0,
            flightPhase: "taxi",
            speaker: "pilot"
        ))
        try await MainActor.run {
            let longTailEngine = ReplayEngine()
            try longTailEngine.loadFlight(flightID: longTailFlightID, recordingDB: db, audioURL: nil)
            #expect(abs(longTailEngine.totalDuration - 90.0) < 0.01)
            longTailEngine.cleanup()
        }

        let shortTrackAudioFlightID = UUID()
        try seedSyntheticTrack(for: shortTrackAudioFlightID, startOffsets: (0.0, 0.5), latitudes: (10.5, 10.51))
        try await MainActor.run {
            let shortTrackEngine = ReplayEngine()
            try shortTrackEngine.loadFlight(
                flightID: shortTrackAudioFlightID,
                recordingDB: db,
                audioURL: cancelSrc,
                trustedAudioRoot: prodRecordings
            )
            #expect(abs(shortTrackEngine.totalDuration - 1.0) < 0.05)
            shortTrackEngine.cleanup()
        }

        let lateGPSFlightID = UUID()
        try db.insertTranscript(TranscriptSegmentRecord(
            flightID: lateGPSFlightID,
            timestamp: ltBase,
            text: "Ready for departure",
            confidence: 0.95,
            audioStartTime: 0.0,
            audioEndTime: 100.0,
            flightPhase: "taxi",
            speaker: "pilot"
        ))
        try seedSyntheticTrack(for: lateGPSFlightID, startOffsets: (30.0, 120.0), latitudes: (10.0, 10.9))
        try await MainActor.run {
            let lateGPSEngine = ReplayEngine()
            try lateGPSEngine.loadFlight(flightID: lateGPSFlightID, recordingDB: db, audioURL: nil, flightStartDate: ltBase)
            #expect(abs(lateGPSEngine.totalDuration - 120.0) < 0.01)
            #expect(abs(lateGPSEngine.interpolatedPosition(at: 30.0).coordinate.latitude - 10.0) < 0.001)
            #expect(abs(lateGPSEngine.interpolatedPosition(at: 75.0).coordinate.latitude - 10.45) < 0.001)
            lateGPSEngine.cleanup()
        }

        let gpsOnlyLateID = UUID()
        try seedSyntheticTrack(for: gpsOnlyLateID, startOffsets: (30.0, 120.0), latitudes: (10.0, 10.9))
        try await MainActor.run {
            let gpsOnlyEngine = ReplayEngine()
            try gpsOnlyEngine.loadFlight(flightID: gpsOnlyLateID, recordingDB: db, audioURL: nil, flightStartDate: ltBase)
            #expect(abs(gpsOnlyEngine.totalDuration - 120.0) < 0.01)
            #expect(abs(gpsOnlyEngine.interpolatedPosition(at: 30.0).coordinate.latitude - 10.0) < 0.001)
            #expect(abs(gpsOnlyEngine.interpolatedPosition(at: 75.0).coordinate.latitude - 10.45) < 0.001)
            gpsOnlyEngine.cleanup()
        }

        let delayed45sWAV = prodRecordings.appendingPathComponent("delayed-45s.wav")
        let delayed45sPCMBytes = 45 * 32_000
        var delayed45sData = FlightBundleReader.makeWAVHeader(
            dataByteCount: UInt32(delayed45sPCMBytes),
            sampleRate: 16_000,
            channels: 1,
            bitsPerSample: 16
        )
        delayed45sData.append(Data(count: delayed45sPCMBytes))
        try delayed45sData.write(to: delayed45sWAV)

        let delayedAudioFlightID = UUID()
        try seedSyntheticTrack(for: delayedAudioFlightID, startOffsets: (0.0, 5.0), latitudes: (10.0, 10.05))
        try db.insertTranscript(TranscriptSegmentRecord(
            flightID: delayedAudioFlightID,
            timestamp: ltBase.addingTimeInterval(40.0),
            text: "Tower cleared for takeoff",
            confidence: 0.95,
            audioStartTime: 10.0,
            audioEndTime: 30.0,
            flightPhase: "takeoff",
            speaker: "atc"
        ))
        try await MainActor.run {
            let delayedEngine = ReplayEngine()
            try delayedEngine.loadFlight(flightID: delayedAudioFlightID, recordingDB: db, audioURL: delayed45sWAV, trustedAudioRoot: prodRecordings)
            #expect(abs(delayedEngine.totalDuration - 75.0) < 0.05)
            delayedEngine.seekTo(20.0)
            #expect(delayedEngine.currentTranscriptIndex == nil)
            #expect(abs((delayedEngine.currentAudioTime ?? -1) - 0.0) < 0.05)
            delayedEngine.seekTo(40.0)
            #expect(delayedEngine.currentTranscriptIndex == 0)
            #expect(abs((delayedEngine.currentAudioTime ?? -1) - 10.0) < 0.05)
            delayedEngine.seekTo(59.5)
            #expect(delayedEngine.currentTranscriptIndex == 0)
            delayedEngine.seekTo(60.0)
            #expect(delayedEngine.currentTranscriptIndex == nil)
            #expect(abs((delayedEngine.currentAudioTime ?? -1) - 30.0) < 0.05)
            delayedEngine.cleanup()
        }

        let emptyTranscriptDelayedID = UUID()
        try seedSyntheticTrack(for: emptyTranscriptDelayedID, startOffsets: (0.0, 5.0), latitudes: (10.0, 10.05))
        try await MainActor.run {
            let emptyTranscriptEngine = ReplayEngine()
            try emptyTranscriptEngine.loadFlight(
                flightID: emptyTranscriptDelayedID,
                recordingDB: db,
                audioURL: delayed45sWAV,
                trustedAudioRoot: prodRecordings,
                flightStartDate: ltBase.addingTimeInterval(30.0)
            )
            #expect(abs(emptyTranscriptEngine.totalDuration - 75.0) < 0.05)
            emptyTranscriptEngine.seekTo(20.0)
            #expect(abs((emptyTranscriptEngine.currentAudioTime ?? -1) - 0.0) < 0.05)
            emptyTranscriptEngine.seekTo(40.0)
            #expect(abs((emptyTranscriptEngine.currentAudioTime ?? -1) - 10.0) < 0.05)
            emptyTranscriptEngine.cleanup()
        }
    }

    @Test @MainActor func directBundleVerificationAndCommitRaceContract() async throws {
        let dir = try makeTempDir("integrity-rev-quarantine")
        let shouldRemoveFixture = MutexBox(true)
        defer {
            if shouldRemoveFixture.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        let db = try makeTestDatabase(in: dir)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
        let t0 = Date(timeIntervalSince1970: 1_760_650_000)

        // Build sealed bundle with 2 one-second chunks
        let flightID = UUID()
        let writer = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: flightID,
            sessionID: "20261207T060000Z_DIRECT",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let chunker = try ChunkedWAVRecorder(directoryURL: writer.bundleURL, chunkDurationSeconds: 1)
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 500))
        try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 900))
        _ = try await chunker.finish(at: t0.addingTimeInterval(2))
        try await writer.seal(endedAt: t0.addingTimeInterval(2))

        // Build alternate chunk with exact same size/frames and different PCM samples
        let altSwapWAV = dir.appendingPathComponent("alt-swap.wav")
        let altChunker = try ChunkedWAVRecorder(directoryURL: dir.appendingPathComponent("alt-tmp", isDirectory: true), chunkDurationSeconds: 10)
        try await altChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: -8000))
        _ = try await altChunker.finish()
        try FileManager.default.copyItem(
            at: dir.appendingPathComponent("alt-tmp", isDirectory: true).appendingPathComponent("chunk-00000000.wav"),
            to: altSwapWAV
        )

        let sealedBundle = try FlightBundleReader.read(bundleURL: writer.bundleURL, verifyChecksums: true)
        let seedSeg = TranscriptSegmentRecord(flightID: flightID, timestamp: t0, text: "Seed preserved", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let seedScore = RadioScoreRecord(flightID: flightID, pipelineID: "on_device", overallScore: 88.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "Seed")
        try db.savePostFlightAnalysis(flightID: flightID, segments: [seedSeg], radioScore: seedScore)
        let case1SegsBefore = try db.transcriptSegments(forFlight: flightID)
        let case1ScoresBefore = try db.radioScores(forFlight: flightID)
        let case1RevBefore = try db.transcriptRevision(forFlight: flightID)

        // 1) Direct TranscriptionService.transcribeBundle rejects unsealed manifest BEFORE calling transcriber or touching DB
        var unsealedManifest = sealedBundle.manifest
        unsealedManifest.sealed = false
        let unsealedBundle = LoadedFlightBundle(
            directoryURL: sealedBundle.directoryURL,
            manifest: unsealedManifest,
            audioProtocol: sealedBundle.audioProtocol,
            chunks: sealedBundle.chunks,
            trackPoints: sealedBundle.trackPoints,
            phaseMarkers: sealedBundle.phaseMarkers,
            events: sealedBundle.events,
            files: sealedBundle.files,
            totalAudioDurationSeconds: sealedBundle.totalAudioDurationSeconds,
            totalBytes: sealedBundle.totalBytes
        )
        let transcriptionService = TranscriptionService(recordingDB: db)
        let unsealedTXTranscriber = CallCounterTranscriber(text: "Should never run unsealed")
        do {
            _ = try await transcriptionService.transcribeBundle(
                unsealedBundle,
                chunkTranscriber: unsealedTXTranscriber,
                commitCriticalSection: { _, operation in try operation() }
            )
            Issue.record("Expected TranscriptionService.transcribeBundle to reject unsealed bundle")
        } catch let error as FlightBundleError {
            guard case .invalidManifest = error else {
                Issue.record("Unexpected FlightBundleError: \(error)")
                return
            }
        }
        #expect(await unsealedTXTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == case1SegsBefore)
        #expect(try db.radioScores(forFlight: flightID) == case1ScoresBefore)
        #expect(try db.transcriptRevision(forFlight: flightID) == case1RevBefore)

        // Direct PostFlightPipeline.run(bundle:, commitCriticalSection: Self.allowCommit) also rejects unsealed manifest BEFORE calling transcriber or touching DB
        let unsealedPipelineTranscriber = CallCounterTranscriber(text: "Should never run unsealed pipeline")
        do {
            _ = try await PostFlightPipeline.run(bundle: unsealedBundle, recordingDB: db, chunkTranscriber: unsealedPipelineTranscriber, commitCriticalSection: Self.allowCommit)
            Issue.record("Expected PostFlightPipeline.run to reject unsealed bundle")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected PostFlightPipelineError: \(error)")
                return
            }
        }
        #expect(await unsealedPipelineTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == case1SegsBefore)
        #expect(try db.radioScores(forFlight: flightID) == case1ScoresBefore)
        #expect(try db.transcriptRevision(forFlight: flightID) == case1RevBefore)

        // Direct TranscriptionService.transcribeBundle rejects chunk mutated after FlightBundleReader.read
        let origChunk1 = dir.appendingPathComponent("orig-direct-chunk1.wav")
        try FileManager.default.copyItem(at: sealedBundle.chunks[1].fileURL, to: origChunk1)
        try Data(contentsOf: altSwapWAV).write(to: sealedBundle.chunks[1].fileURL, options: .atomic)
        let tamperedTXTranscriber = CallCounterTranscriber(text: "Should never transcribe tampered chunk")
        do {
            _ = try await transcriptionService.transcribeBundle(
                sealedBundle,
                chunkTranscriber: tamperedTXTranscriber,
                commitCriticalSection: { _, operation in try operation() }
            )
            Issue.record("Expected TranscriptionService.transcribeBundle to reject tampered chunk")
        } catch let error as FlightBundleError {
            guard case .checksumMismatch = error else {
                Issue.record("Unexpected FlightBundleError on tampered chunk: \(error)")
                return
            }
        }
        #expect(await tamperedTXTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == case1SegsBefore)
        #expect(try db.radioScores(forFlight: flightID) == case1ScoresBefore)
        #expect(try db.transcriptRevision(forFlight: flightID) == case1RevBefore)
        try Data(contentsOf: origChunk1).write(to: sealedBundle.chunks[1].fileURL, options: .atomic)

        // 2) Concurrent speech append while diarizer is suspended prevents stale analysis from deleting newer row or publishing stale score
        let appendGate = Gate()
        let appendTask = Task<PostFlightPipelineResult, any Error> {
            do {
                let res = try await PostFlightPipeline.run(
                    bundle: sealedBundle,
                    recordingDB: db,
                    chunkTranscriber: CallCounterTranscriber(text: "Stale analysis text N81234"),
                    diarizer: PausingDiarizer(gate: appendGate),
                    commitCriticalSection: Self.allowCommit
                )
                await appendGate.markWorkerFinished()
                return res
            } catch {
                await appendGate.markWorkerFinished()
                throw error
            }
        }
        let enteredAppend = await appendGate.waitUntilEntered()
        if !enteredAppend {
            appendTask.cancel()
            await appendGate.release()
            if await awaitThrowingTaskBounded(appendTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Timed out or exited early waiting for appendGate")
            return
        }
        let revAfterCase2Append: Int64
        do {
            try db.insertTranscript(
                TranscriptSegmentRecord(
                    flightID: flightID,
                    timestamp: t0.addingTimeInterval(5),
                    text: "Newer appended live speech",
                    confidence: 0.95,
                    audioStartTime: 5,
                    audioEndTime: 6,
                    flightPhase: "cruise",
                    speaker: "pilot"
                )
            )
            #expect(try db.radioScores(forFlight: flightID).isEmpty)
            revAfterCase2Append = try db.transcriptRevision(forFlight: flightID)
            await appendGate.release()
        } catch {
            appendTask.cancel()
            await appendGate.release()
            if await awaitThrowingTaskBounded(appendTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            throw error
        }
        guard let appendTaskResult = await awaitThrowingTaskBounded(appendTask, timeout: .seconds(5)) else {
            appendTask.cancel()
            await appendGate.release()
            if await awaitThrowingTaskBounded(appendTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 2 appendTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try appendTaskResult.get()
            Issue.record("Expected RecordingDatabaseError.staleTranscriptRevision when speech appended mid-analysis")
        } catch let error as RecordingDatabase.RecordingDatabaseError {
            guard case .staleTranscriptRevision = error else {
                Issue.record("Unexpected RecordingDatabaseError: \(error)")
                return
            }
        }
        let postRaceTexts = try db.transcriptSegments(forFlight: flightID).map(\.text)
        #expect(postRaceTexts == ["Seed preserved", "Newer appended live speech"])
        #expect(try db.radioScores(forFlight: flightID).isEmpty)
        #expect(try db.transcriptRevision(forFlight: flightID) == revAfterCase2Append)

        // 3) Mid-run quarantine transition while diarizer is suspended blocks commit and preserves prior DB transcript & score
        let modelContainer = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let appState = AppState(isCompactWidth: false)
        let emptyRecordings = dir.appendingPathComponent("empty-rec", isDirectory: true)
        let emptyBundles = dir.appendingPathComponent("empty-bnd", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyRecordings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyBundles, withIntermediateDirectories: true)
        _ = await appState.runStartupRecoveryIfNeeded(
            modelContainer: modelContainer,
            recordingsDirectory: emptyRecordings,
            bundlesDirectory: emptyBundles,
            recordingDatabase: db
        )
        #expect(!appState.isFlightQuarantined(flightID))

        let qSeedSeg = TranscriptSegmentRecord(flightID: flightID, timestamp: t0, text: "Quarantine preserved transcript", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let qSeedScore = RadioScoreRecord(flightID: flightID, pipelineID: "on_device", overallScore: 93.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "Baseline")
        try db.savePostFlightAnalysis(flightID: flightID, segments: [qSeedSeg], radioScore: qSeedScore)
        let segsBeforeCase3 = try db.transcriptSegments(forFlight: flightID)
        let scoresBeforeCase3 = try db.radioScores(forFlight: flightID)
        let revBeforeCase3 = try db.transcriptRevision(forFlight: flightID)

        let quarantineGate = Gate()
        let quarantineTask = Task<PostFlightPipelineResult, any Error> {
            do {
                let res = try await PostFlightPipeline.run(
                    bundle: sealedBundle,
                    recordingDB: db,
                    chunkTranscriber: CallCounterTranscriber(text: "Blocked quarantined write N81234"),
                    diarizer: PausingDiarizer(gate: quarantineGate),
                    commitCriticalSection: appState.makeQuarantineCriticalSection()
                )
                await quarantineGate.markWorkerFinished()
                return res
            } catch {
                await quarantineGate.markWorkerFinished()
                throw error
            }
        }
        let enteredQuarantineGate = await quarantineGate.waitUntilEntered()
        if !enteredQuarantineGate {
            quarantineTask.cancel()
            await quarantineGate.release()
            if await awaitThrowingTaskBounded(quarantineTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Timed out or exited early waiting for quarantineGate")
            return
        }
        appState.quarantineFlight(flightID, reason: "Simulated mid-run quarantine")
        await quarantineGate.release()

        guard let quarantineTaskResult = await awaitThrowingTaskBounded(quarantineTask, timeout: .seconds(5)) else {
            quarantineTask.cancel()
            await quarantineGate.release()
            if await awaitThrowingTaskBounded(quarantineTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 3 quarantineTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try quarantineTaskResult.get()
            Issue.record("Expected FlightImportError.flightQuarantined when quarantine begins mid-analysis")
        } catch let error as FlightImportError {
            guard case .flightQuarantined(let qID) = error, qID == flightID else {
                Issue.record("Unexpected FlightImportError: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: flightID) == segsBeforeCase3)
        #expect(try db.radioScores(forFlight: flightID) == scoresBeforeCase3)
        #expect(try db.transcriptRevision(forFlight: flightID) == revBeforeCase3)

        // 4) Direct TranscriptionService.transcribeBundle and transcribeAudioFile (persist: true) reject stale writes after concurrent speech/score append
        // 4a) transcribeBundle suspended -> concurrent speech + score written -> resume -> staleTranscriptRevision & newer rows preserved
        appState.clearQuarantine(for: flightID)
        let txBundleGate = Gate()
        let txBundleTask = Task<[TranscriptSegmentRecord], any Error> {
            do {
                let res = try await transcriptionService.transcribeBundle(
                    sealedBundle,
                    chunkTranscriber: PausingTranscriber(gate: txBundleGate, text: "Stale bundle tx"),
                    commitCriticalSection: appState.makeQuarantineCriticalSection()
                )
                await txBundleGate.markWorkerFinished()
                return res
            } catch {
                await txBundleGate.markWorkerFinished()
                throw error
            }
        }
        let enteredTxBundleGate = await txBundleGate.waitUntilEntered()
        if !enteredTxBundleGate {
            txBundleTask.cancel()
            await txBundleGate.release()
            if await awaitThrowingTaskBounded(txBundleTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Timed out or exited early waiting for txBundleGate")
            return
        }
        let segsAfterCase4aAppend: [TranscriptSegmentRecord]
        let scoresAfterCase4aAppend: [RadioScoreRecord]
        let revAfterCase4aAppend: Int64
        do {
            let newerBundleSpeech = TranscriptSegmentRecord(flightID: flightID, timestamp: t0.addingTimeInterval(6), text: "Newer speech during bundle tx", confidence: 0.95, audioStartTime: 6, audioEndTime: 7, flightPhase: "cruise", speaker: "pilot")
            let newerBundleScore = RadioScoreRecord(flightID: flightID, pipelineID: "on_device", overallScore: 97.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "Live")
            try db.savePostFlightAnalysis(flightID: flightID, segments: [newerBundleSpeech], radioScore: newerBundleScore)
            segsAfterCase4aAppend = try db.transcriptSegments(forFlight: flightID)
            scoresAfterCase4aAppend = try db.radioScores(forFlight: flightID)
            revAfterCase4aAppend = try db.transcriptRevision(forFlight: flightID)
            await txBundleGate.release()
        } catch {
            txBundleTask.cancel()
            await txBundleGate.release()
            if await awaitThrowingTaskBounded(txBundleTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            throw error
        }
        guard let txBundleTaskResult = await awaitThrowingTaskBounded(txBundleTask, timeout: .seconds(5)) else {
            txBundleTask.cancel()
            await txBundleGate.release()
            if await awaitThrowingTaskBounded(txBundleTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 4a txBundleTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try txBundleTaskResult.get()
            Issue.record("Expected RecordingDatabaseError.staleTranscriptRevision for direct transcribeBundle race")
        } catch let error as RecordingDatabase.RecordingDatabaseError {
            guard case .staleTranscriptRevision = error else {
                Issue.record("Unexpected RecordingDatabaseError: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: flightID) == segsAfterCase4aAppend)
        #expect(try db.radioScores(forFlight: flightID) == scoresAfterCase4aAppend)
        #expect(try db.transcriptRevision(forFlight: flightID) == revAfterCase4aAppend)

        // 4b) transcribeAudioFile suspended -> concurrent speech + score written -> resume -> staleTranscriptRevision & newer rows preserved
        let txAudioGate = Gate()
        let txAudioTask = Task<[TranscriptSegmentRecord], any Error> {
            do {
                let res = try await transcriptionService.transcribeAudioFile(
                    flightID: flightID,
                    audioURL: sealedBundle.chunks[0].fileURL,
                    trustedAudioRoot: dir,
                    startedAt: t0,
                    chunkTranscriber: PausingTranscriber(gate: txAudioGate, text: "Stale audio tx"),
                    commitCriticalSection: appState.makeQuarantineCriticalSection()
                )
                await txAudioGate.markWorkerFinished()
                return res
            } catch {
                await txAudioGate.markWorkerFinished()
                throw error
            }
        }
        let enteredTxAudioGate = await txAudioGate.waitUntilEntered()
        if !enteredTxAudioGate {
            txAudioTask.cancel()
            await txAudioGate.release()
            if await awaitThrowingTaskBounded(txAudioTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Timed out or exited early waiting for txAudioGate")
            return
        }
        let segsAfterCase4bAppend: [TranscriptSegmentRecord]
        let scoresAfterCase4bAppend: [RadioScoreRecord]
        let revAfterCase4bAppend: Int64
        do {
            let newerAudioSpeech = TranscriptSegmentRecord(flightID: flightID, timestamp: t0.addingTimeInterval(8), text: "Newer speech during audio tx", confidence: 0.95, audioStartTime: 8, audioEndTime: 9, flightPhase: "cruise", speaker: "pilot")
            let newerAudioScore = RadioScoreRecord(flightID: flightID, pipelineID: "on_device", overallScore: 99.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "Live2")
            try db.savePostFlightAnalysis(flightID: flightID, segments: [newerAudioSpeech], radioScore: newerAudioScore)
            segsAfterCase4bAppend = try db.transcriptSegments(forFlight: flightID)
            scoresAfterCase4bAppend = try db.radioScores(forFlight: flightID)
            revAfterCase4bAppend = try db.transcriptRevision(forFlight: flightID)
            await txAudioGate.release()
        } catch {
            txAudioTask.cancel()
            await txAudioGate.release()
            if await awaitThrowingTaskBounded(txAudioTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            throw error
        }
        guard let txAudioTaskResult = await awaitThrowingTaskBounded(txAudioTask, timeout: .seconds(5)) else {
            txAudioTask.cancel()
            await txAudioGate.release()
            if await awaitThrowingTaskBounded(txAudioTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 4b txAudioTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try txAudioTaskResult.get()
            Issue.record("Expected RecordingDatabaseError.staleTranscriptRevision for direct transcribeAudioFile race")
        } catch let error as RecordingDatabase.RecordingDatabaseError {
            guard case .staleTranscriptRevision = error else {
                Issue.record("Unexpected RecordingDatabaseError: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: flightID) == segsAfterCase4bAppend)
        #expect(try db.radioScores(forFlight: flightID) == scoresAfterCase4bAppend)
        #expect(try db.transcriptRevision(forFlight: flightID) == revAfterCase4bAppend)

        // 5) deleteFlightData retains & increments revision so stale analysis starting at rev 0 cannot recreate deleted flight
        let deleteFlightID = UUID()
        let delWriter = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: deleteFlightID,
            sessionID: "20261207T061000Z_DEL",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let delChunker = try ChunkedWAVRecorder(directoryURL: delWriter.bundleURL, chunkDurationSeconds: 1)
        try await delChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 600))
        _ = try await delChunker.finish(at: t0.addingTimeInterval(1))
        try await delWriter.seal(endedAt: t0.addingTimeInterval(1))
        let delBundle = try FlightBundleReader.read(bundleURL: delWriter.bundleURL, verifyChecksums: true)

        let deleteGate = Gate()
        let deleteTask = Task<PostFlightPipelineResult, any Error> {
            do {
                let res = try await PostFlightPipeline.run(
                    bundle: delBundle,
                    recordingDB: db,
                    chunkTranscriber: CallCounterTranscriber(text: "Must not resurrect deleted flight"),
                    diarizer: PausingDiarizer(gate: deleteGate),
                    commitCriticalSection: Self.allowCommit
                )
                await deleteGate.markWorkerFinished()
                return res
            } catch {
                await deleteGate.markWorkerFinished()
                throw error
            }
        }
        let enteredDeleteGate = await deleteGate.waitUntilEntered()
        if !enteredDeleteGate {
            deleteTask.cancel()
            await deleteGate.release()
            if await awaitThrowingTaskBounded(deleteTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Timed out or exited early waiting for deleteGate")
            return
        }
        let revStartCase5: Int64
        let revAfterDeleteCase5: Int64
        do {
            revStartCase5 = try db.transcriptRevision(forFlight: deleteFlightID)
            #expect(revStartCase5 == 0)
            try db.deleteFlightData(flightID: deleteFlightID)
            revAfterDeleteCase5 = try db.transcriptRevision(forFlight: deleteFlightID)
            #expect(revAfterDeleteCase5 > revStartCase5)
            await deleteGate.release()
        } catch {
            deleteTask.cancel()
            await deleteGate.release()
            if await awaitThrowingTaskBounded(deleteTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            throw error
        }
        guard let deleteTaskResult = await awaitThrowingTaskBounded(deleteTask, timeout: .seconds(5)) else {
            deleteTask.cancel()
            await deleteGate.release()
            if await awaitThrowingTaskBounded(deleteTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 5 deleteTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try deleteTaskResult.get()
            Issue.record("Expected RecordingDatabaseError.staleTranscriptRevision after deleteFlightData")
        } catch let error as RecordingDatabase.RecordingDatabaseError {
            guard case .staleTranscriptRevision = error else {
                Issue.record("Unexpected RecordingDatabaseError after delete: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: deleteFlightID).isEmpty)
        #expect(try db.radioScores(forFlight: deleteFlightID).isEmpty)
        #expect(try db.transcriptRevision(forFlight: deleteFlightID) == revAfterDeleteCase5)

        // 6) Cancellation while waiting for commitCriticalSection gate admission aborts without DB mutation

        let commitGateBox = CommitGateBox()
        let preCancelSeg = TranscriptSegmentRecord(flightID: flightID, timestamp: t0, text: "Preserved before commit gate", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let preCancelScore = RadioScoreRecord(flightID: flightID, pipelineID: "on_device", overallScore: 91.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "Gate")
        try db.savePostFlightAnalysis(flightID: flightID, segments: [preCancelSeg], radioScore: preCancelScore)
        let segsBeforeCase6 = try db.transcriptSegments(forFlight: flightID)
        let scoresBeforeCase6 = try db.radioScores(forFlight: flightID)
        let revBeforeCase6 = try db.transcriptRevision(forFlight: flightID)

        let cancelCommitTask = Task<PostFlightPipelineResult, any Error>.detached {
            defer { commitGateBox.markWorkerFinished() }
            return try await PostFlightPipeline.run(
                bundle: sealedBundle,
                recordingDB: db,
                chunkTranscriber: CallCounterTranscriber(text: "Cancelled at commit gate N81234"),
                commitCriticalSection: { _, operation in
                    try commitGateBox.enterAndRun(operation)
                }
            )
        }
        let enteredCommitGate = await commitGateBox.waitUntilCommitEntered()
        if !enteredCommitGate {
            cancelCommitTask.cancel()
            commitGateBox.releaseSemaphore.signal()
            if await awaitThrowingTaskBounded(cancelCommitTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Timed out or exited early waiting for commitGateBox")
            return
        }
        cancelCommitTask.cancel()
        commitGateBox.releaseSemaphore.signal()
        guard let cancelCommitTaskResult = await awaitThrowingTaskBounded(cancelCommitTask, timeout: .seconds(5)) else {
            cancelCommitTask.cancel()
            if await awaitThrowingTaskBounded(cancelCommitTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 6 cancelCommitTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try cancelCommitTaskResult.get()
            Issue.record("Expected CancellationError when cancelled while waiting on commitCriticalSection")
        } catch is CancellationError {
            // Expected
        }
        #expect(try db.transcriptSegments(forFlight: flightID) == segsBeforeCase6)
        #expect(try db.radioScores(forFlight: flightID) == scoresBeforeCase6)
        #expect(try db.transcriptRevision(forFlight: flightID) == revBeforeCase6)

        // 7) FlightBundleReader.stitchVerifiedChunks rejects source swapped after read and leaves sentinel destination untouched
        let stitchDest = dir.appendingPathComponent("stitched-sentinel.wav")
        let sentinelData = Data("SENTINEL_UNTOUCHED".utf8)
        try sentinelData.write(to: stitchDest)
        try Data(contentsOf: altSwapWAV).write(to: sealedBundle.chunks[1].fileURL, options: .atomic)
        do {
            _ = try FlightBundleReader.stitchVerifiedChunks(
                sealedBundle.chunks,
                audioProtocol: sealedBundle.audioProtocol,
                destinationURL: stitchDest
            )
            Issue.record("Expected FlightBundleError.checksumMismatch when chunk tampered before stitch")
        } catch let error as FlightBundleError {
            guard case .checksumMismatch = error else {
                Issue.record("Unexpected FlightBundleError: \(error)")
                return
            }
        }
        #expect(try Data(contentsOf: stitchDest) == sentinelData)

        // 8) PostFlightPipeline.runForFlight captures revision BEFORE bundle verification so deleteFlightData during bundleReader is caught
        let rffFlightID = UUID()
        let rffWriter = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: rffFlightID,
            sessionID: "20261207T062000Z_RFF",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let rffChunker = try ChunkedWAVRecorder(directoryURL: rffWriter.bundleURL, chunkDurationSeconds: 1)
        try await rffChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 700))
        _ = try await rffChunker.finish(at: t0.addingTimeInterval(1))
        try await rffWriter.seal(endedAt: t0.addingTimeInterval(1))

        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: rffFlightID,
                startedAt: t0,
                fallbackAudioURL: nil,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                bundleReader: { url in
                    try db.deleteFlightData(flightID: rffFlightID)
                    return try FlightBundleReader.read(bundleURL: url, verifyChecksums: true)
                },
                chunkTranscriber: CallCounterTranscriber(text: "Must not resurrect via runForFlight"),
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected RecordingDatabaseError.staleTranscriptRevision when deleteFlightData runs inside bundleReader")
        } catch let error as RecordingDatabase.RecordingDatabaseError {
            guard case .staleTranscriptRevision = error else {
                Issue.record("Unexpected RecordingDatabaseError from runForFlight delete race: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: rffFlightID).isEmpty)
        #expect(try db.radioScores(forFlight: rffFlightID).isEmpty)
    }

    @Test @MainActor func fifoWatchdogAndManifestReceiptBoundsContract() async throws {
        let dir = try makeTempDir("fifo-watchdog-bounds")
        let shouldRemoveFixture = MutexBox(true)
        defer {
            if shouldRemoveFixture.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        let db = try makeTestDatabase(in: dir)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
        let t0 = Date(timeIntervalSince1970: 1_760_650_000)
        let flightID = UUID()
        let (sealedBundle, _, origChunk1) = try await makeDirectIntegrityBundleFixture(
            in: dir,
            bundleRoot: bundleRoot,
            flightID: flightID,
            t0: t0
        )
        let stitchDest = dir.appendingPathComponent("stitched-sentinel.wav")
        let sentinelData = Data("SENTINEL_UNTOUCHED".utf8)
        try sentinelData.write(to: stitchDest)

        // 9) Nonblocking openat + fstat rejects FIFO at exact declared bundle chunk path immediately under bounded watchdog
        let fifoDirectBundleDir = dir.appendingPathComponent("fifo-direct-bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: fifoDirectBundleDir, withIntermediateDirectories: true)
        let refChunk0 = sealedBundle.chunks[0]
        let fifoChunkURL = fifoDirectBundleDir.appendingPathComponent(refChunk0.fileName)
        #expect(fifoChunkURL.path.withCString { Darwin.mkfifo($0, 0o600) } == 0)

        let fifoChunk = VerifiedChunkInfo(
            fileName: refChunk0.fileName,
            fileURL: fifoChunkURL,
            receipt: refChunk0.receipt,
            frames: refChunk0.frames,
            bytes: refChunk0.bytes,
            sha256: refChunk0.sha256,
            receiptVerified: refChunk0.receiptVerified
        )
        let fifoBundle = LoadedFlightBundle(
            directoryURL: fifoDirectBundleDir,
            manifest: sealedBundle.manifest,
            audioProtocol: sealedBundle.audioProtocol,
            chunks: [fifoChunk],
            trackPoints: [],
            phaseMarkers: [],
            events: [],
            files: [],
            totalAudioDurationSeconds: 1.0,
            totalBytes: refChunk0.bytes
        )

        let (stageFIFOOutcome, stageFIFOBox) = await runWithIndependentFIFOWatchdog(
            fifoPath: fifoChunkURL.path,
            timeout: .seconds(5)
        ) {
            _ = try FlightBundleReader.stageVerifiedBundle(fifoBundle)
            return true
        }
        let stageFIFOCleaned = await stageFIFOBox.waitForWorkerCleanup(timeout: .seconds(2))
        let stageFIFOLoopDone = await stageFIFOBox.waitForUnblockLoopFinished(timeout: .seconds(2))
        #expect(stageFIFOCleaned == true)
        #expect(stageFIFOLoopDone == true)
        if !stageFIFOCleaned || !stageFIFOLoopDone {
            shouldRemoveFixture.withLock { $0 = false }
            Issue.record("stageVerifiedBundle FIFO worker or unblocker loop failed to finish cleanup within 2s")
            return
        }
        switch stageFIFOOutcome {
        case .timedOut:
            Issue.record("stageVerifiedBundle blocked past 5-second watchdog deadline on FIFO chunk")
        case .finished(.success):
            Issue.record("Expected FlightBundleError.invalidManifest when staging FIFO chunk")
        case .finished(.failure(let error)):
            guard let fbError = error as? FlightBundleError,
                  case .invalidManifest(let detail) = fbError else {
                Issue.record("Unexpected error staging FIFO chunk: \(error)")
                return
            }
            #expect(detail.localizedCaseInsensitiveContains("not a regular file"))
        }

        let (stitchFIFOOutcome, stitchFIFOBox) = await runWithIndependentFIFOWatchdog(
            fifoPath: fifoChunkURL.path,
            timeout: .seconds(5)
        ) {
            _ = try FlightBundleReader.stitchVerifiedChunks(
                [fifoChunk],
                audioProtocol: sealedBundle.audioProtocol,
                destinationURL: stitchDest,
                bundleDirectoryURL: fifoDirectBundleDir
            )
            return true
        }
        let stitchFIFOCleaned = await stitchFIFOBox.waitForWorkerCleanup(timeout: .seconds(2))
        let stitchFIFOLoopDone = await stitchFIFOBox.waitForUnblockLoopFinished(timeout: .seconds(2))
        #expect(stitchFIFOCleaned == true)
        #expect(stitchFIFOLoopDone == true)
        if !stitchFIFOCleaned || !stitchFIFOLoopDone {
            shouldRemoveFixture.withLock { $0 = false }
            Issue.record("stitchVerifiedChunks FIFO worker or unblocker loop failed to finish cleanup within 2s")
            return
        }
        switch stitchFIFOOutcome {
        case .timedOut:
            Issue.record("stitchVerifiedChunks blocked past 5-second watchdog deadline on FIFO chunk")
        case .finished(.success):
            Issue.record("Expected FlightBundleError.invalidManifest when stitching FIFO chunk")
        case .finished(.failure(let error)):
            guard let fbError = error as? FlightBundleError,
                  case .invalidManifest(let detail) = fbError else {
                Issue.record("Unexpected error stitching FIFO chunk: \(error)")
                return
            }
            #expect(detail.localizedCaseInsensitiveContains("not a regular file"))
        }
        #expect(try Data(contentsOf: stitchDest) == sentinelData)

        // Oversize non-WAV sparse file (128,000,000 bytes, no RIFF header) verifies fstat byte-count error precedence over WAV header validation without allocating 128 MB on disk
        let sparseSize: off_t = 128_000_000
        let expectedChunk1Bytes = try #require(sealedBundle.chunks[1].receipt?.bytes)
        let sparseOversizeFD = sealedBundle.chunks[1].fileURL.path.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        }
        try #require(sparseOversizeFD >= 0)
        #expect(Darwin.ftruncate(sparseOversizeFD, sparseSize) == 0)
        _ = Darwin.close(sparseOversizeFD)
        do {
            _ = try FlightBundleReader.stageVerifiedBundle(sealedBundle)
            Issue.record("Expected FlightBundleError.invalidManifest when staging oversize chunk")
        } catch let error as FlightBundleError {
            guard case .invalidManifest(let detail) = error else {
                Issue.record("Unexpected error staging oversize chunk: \(error)")
                return
            }
            #expect(detail.localizedCaseInsensitiveContains("byte count"))
            #expect(detail.contains("\(sparseSize)"))
            #expect(detail.contains("\(expectedChunk1Bytes)"))
        }
        do {
            _ = try FlightBundleReader.stitchVerifiedChunks(sealedBundle.chunks, audioProtocol: sealedBundle.audioProtocol, destinationURL: stitchDest)
            Issue.record("Expected FlightBundleError.invalidManifest when stitching oversize chunk")
        } catch let error as FlightBundleError {
            guard case .invalidManifest(let detail) = error else {
                Issue.record("Unexpected error stitching oversize chunk: \(error)")
                return
            }
            #expect(detail.localizedCaseInsensitiveContains("byte count"))
            #expect(detail.contains("\(sparseSize)"))
            #expect(detail.contains("\(expectedChunk1Bytes)"))
        }
        #expect(try Data(contentsOf: stitchDest) == sentinelData)
        try Data(contentsOf: origChunk1).write(to: sealedBundle.chunks[1].fileURL, options: .atomic)

        // 10) Non-stalling independent watchdog + retrying FIFO unblock teardown + timeout self-test + FIFO manifest discovery

        // 10a) Early-resolution watchdog determinism (settled before awaitOutcome), synchronized delayed FIFO reader, and bounded cleanup failure
        let earlyFinishBox = IndependentWatchdogBox<Int>()
        earlyFinishBox.resolveWorker(.success(42))
        let earlyFinishOutcome = await earlyFinishBox.awaitOutcome()
        switch earlyFinishOutcome {
        case .finished(.success(let val)):
            #expect(val == 42)
        default:
            Issue.record("Expected pre-resolved .finished(.success(42)) from awaitOutcome()")
        }
        #expect(await earlyFinishBox.waitForWorkerCleanup(timeout: .milliseconds(50)) == true)

        let earlyTimeoutBox = IndependentWatchdogBox<Int>()
        earlyTimeoutBox.resolveTimeout()
        guard case .timedOut = await earlyTimeoutBox.awaitOutcome() else {
            Issue.record("Expected pre-resolved .timedOut from awaitOutcome()")
            return
        }

        // Deterministic immediate-timeout waiter while worker is gated, followed by successful cleanup wait after worker finishes
        let immediateCleanupBox = IndependentWatchdogBox<Bool>()
        let immediateCleanupGate = Gate()
        Task.detached {
            await immediateCleanupGate.enterAndWaitRelease()
            immediateCleanupBox.resolveWorker(.success(true))
            await immediateCleanupGate.markWorkerFinished()
        }
        let enteredImmediateGate = await immediateCleanupGate.waitUntilEntered()
        if !enteredImmediateGate {
            await immediateCleanupGate.release()
            _ = await immediateCleanupBox.waitForWorkerCleanup(timeout: .seconds(2))
            Issue.record("immediateCleanupGate did not enter within 5s")
            return
        }
        let immediateTimedOut = await immediateCleanupBox.waitForWorkerCleanup(timeout: .zero)
        #expect(immediateTimedOut == false)
        #expect(!immediateCleanupBox.isWorkerDone)
        await immediateCleanupGate.release()
        let immediateCleaned = await immediateCleanupBox.waitForWorkerCleanup(timeout: .seconds(2))
        #expect(immediateCleaned == true)
        #expect(immediateCleanupBox.isWorkerDone)

        let delayedFIFOPath = dir.appendingPathComponent("delayed-timeout-fifo").path
        #expect(delayedFIFOPath.withCString { Darwin.mkfifo($0, 0o600) } == 0)
        let delayedInputBox = IndependentWatchdogBox<Bool>()
        let (timeoutTestOutcome, timeoutBox) = await runBlockingFIFOWatchdogOnThread(
            fifoPath: delayedFIFOPath,
            timeout: .milliseconds(40),
            existingBox: delayedInputBox
        ) {
            // Gate FIFO reader until the watchdog records >= 1 failed non-blocking writer attempt
            guard delayedInputBox.waitForUnblockAttemptCount(atLeast: 1, timeout: 2.0) else {
                return false
            }
            let rfd = delayedFIFOPath.withCString { Darwin.open($0, O_RDONLY | O_NONBLOCK) }
            guard rfd >= 0 else {
                return false
            }
            defer {
                _ = Darwin.close(rfd)
            }
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline {
                var pfd = pollfd(fd: rfd, events: Int16(POLLIN), revents: 0)
                let rc = Darwin.poll(&pfd, 1, 20)
                if rc > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                    var byte: UInt8 = 0
                    if Darwin.read(rfd, &byte, 1) == 1 {
                        return true
                    }
                }
                if delayedInputBox.unblockStats.finished {
                    return false
                }
            }
            return false
        }
        guard case .timedOut = timeoutTestOutcome else {
            startTestOwnedFIFOWriter(path: delayedFIFOPath, box: timeoutBox)
            if await timeoutBox.waitForWorkerCleanup(timeout: .seconds(5)) == false {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Expected .timedOut for dedicated-thread FIFO reader self-test")
            return
        }
        let delayedLoopFinished = await timeoutBox.waitForUnblockLoopFinished(timeout: .seconds(2))
        let delayedStats = timeoutBox.unblockStats
        #expect(delayedLoopFinished == true)
        #expect(delayedStats.exhausted == false)
        #expect(delayedStats.attempts >= 2)
        let delayedCleaned = await timeoutBox.waitForWorkerCleanup(timeout: .seconds(5))
        #expect(delayedCleaned == true)
        #expect(timeoutBox.isWorkerDone)
        if !delayedCleaned {
            shouldRemoveFixture.withLock { $0 = false }
            startTestOwnedFIFOWriter(path: delayedFIFOPath, box: timeoutBox)
            return
        }

        // When unblock retries exhaust before reader opens FIFO, waitForWorkerCleanup returns false boundedly without hanging
        let exhaustedFIFOPath = dir.appendingPathComponent("exhausted-unblock-fifo").path
        #expect(exhaustedFIFOPath.withCString { Darwin.mkfifo($0, 0o600) } == 0)
        let exhaustedGate = DispatchSemaphore(value: 0)
        let (exhaustedOutcome, exhaustedBox) = await runBlockingFIFOWatchdogOnThread(
            fifoPath: exhaustedFIFOPath,
            timeout: .milliseconds(25),
            unblockMaxAttempts: 2,
            unblockIntervalMicroseconds: 5_000
        ) {
            exhaustedGate.wait()
            let rfd = exhaustedFIFOPath.withCString { Darwin.open($0, O_RDONLY) }
            if rfd >= 0 {
                var byte: UInt8 = 0
                _ = Darwin.read(rfd, &byte, 1)
                _ = Darwin.close(rfd)
            }
            return true
        }
        guard case .timedOut = exhaustedOutcome else {
            exhaustedGate.signal()
            startTestOwnedFIFOWriter(path: exhaustedFIFOPath, box: exhaustedBox)
            if await exhaustedBox.waitForWorkerCleanup(timeout: .seconds(5)) == false {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Expected .timedOut for retry-exhaustion self-test")
            return
        }
        let unblockLoopFinished = await exhaustedBox.waitForUnblockLoopFinished(timeout: .seconds(2))
        if !unblockLoopFinished {
            exhaustedGate.signal()
            startTestOwnedFIFOWriter(path: exhaustedFIFOPath, box: exhaustedBox)
            if await exhaustedBox.waitForWorkerCleanup(timeout: .seconds(5)) == false {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("unblock loop did not finish within 2s")
            return
        }
        let unblockStats = exhaustedBox.unblockStats
        #expect(unblockStats.attempts == 2)
        #expect(unblockStats.exhausted == true)
        let cleanedWhileExhausted = await exhaustedBox.waitForWorkerCleanup(timeout: .milliseconds(20))
        #expect(cleanedWhileExhausted == false)
        #expect(!exhaustedBox.isWorkerDone)
        exhaustedGate.signal()
        startTestOwnedFIFOWriter(path: exhaustedFIFOPath, box: exhaustedBox)
        let exhaustedFinalClean = await exhaustedBox.waitForWorkerCleanup(timeout: .seconds(5))
        if !exhaustedFinalClean {
            shouldRemoveFixture.withLock { $0 = false }
        }
        #expect(exhaustedFinalClean == true)
        #expect(exhaustedBox.isWorkerDone)

        // 10b) Real FIFO manifest.json discovery via runForFlight fails immediately under 5s watchdog, skips fallback, and preserves DB rows
        let fifoBundlesRoot = dir.appendingPathComponent("fifo-manifest-bundles", isDirectory: true)
        let fifoCandidateDir = fifoBundlesRoot.appendingPathComponent("20261207T063000Z_FIFOMANIFEST", isDirectory: true)
        try FileManager.default.createDirectory(at: fifoCandidateDir, withIntermediateDirectories: true)
        let fifoManifestPath = fifoCandidateDir.appendingPathComponent("manifest.json").path
        #expect(fifoManifestPath.withCString { Darwin.mkfifo($0, 0o600) } == 0)

        let fifoDiscoveryFlightID = UUID()
        let fifoSeedSeg = TranscriptSegmentRecord(flightID: fifoDiscoveryFlightID, timestamp: t0, text: "Preserved before FIFO discovery", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let fifoSeedScore = RadioScoreRecord(flightID: fifoDiscoveryFlightID, pipelineID: "on_device", overallScore: 86.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "FIFOSeed")
        try db.savePostFlightAnalysis(flightID: fifoDiscoveryFlightID, segments: [fifoSeedSeg], radioScore: fifoSeedScore)

        let fifoDiscoverySegsBefore = try db.transcriptSegments(forFlight: fifoDiscoveryFlightID)
        let fifoDiscoveryScoresBefore = try db.radioScores(forFlight: fifoDiscoveryFlightID)
        let fifoDiscoveryRevBefore = try db.transcriptRevision(forFlight: fifoDiscoveryFlightID)
        let fifoDiscoveryTranscriber = CallCounterTranscriber(text: "Must never transcribe on FIFO manifest failure")
        let fallbackAudioURL = sealedBundle.chunks[0].fileURL
        let (discoveryOutcome, discoveryBox) = await runWithIndependentFIFOWatchdog(
            fifoPath: fifoManifestPath,
            timeout: .seconds(5)
        ) {
            try await PostFlightPipeline.runForFlight(
                flightID: fifoDiscoveryFlightID,
                startedAt: t0,
                fallbackAudioURL: fallbackAudioURL,
                recordingDB: db,
                bundlesDirectory: fifoBundlesRoot,
                chunkTranscriber: fifoDiscoveryTranscriber,
                commitCriticalSection: Self.allowCommit
            )
        }
        let discoveryCleaned = await discoveryBox.waitForWorkerCleanup(timeout: .seconds(2))
        let discoveryLoopDone = await discoveryBox.waitForUnblockLoopFinished(timeout: .seconds(2))
        #expect(discoveryCleaned == true)
        #expect(discoveryLoopDone == true)
        if !discoveryCleaned {
            shouldRemoveFixture.withLock { $0 = false }
            Issue.record("FIFO manifest discovery worker failed to clean up within 2s")
            return
        }
        switch discoveryOutcome {
        case .timedOut:
            Issue.record("FIFO manifest discovery blocked past 5-second watchdog deadline")
        case .finished(.success):
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed when manifest.json is a FIFO")
        case .finished(.failure(let error)):
            guard let pipeError = error as? PostFlightPipelineError,
                  case .bundleVerificationFailed = pipeError else {
                Issue.record("Unexpected error on FIFO manifest: \(error)")
                return
            }
        }
        #expect(await fifoDiscoveryTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: fifoDiscoveryFlightID) == fifoDiscoverySegsBefore)
        #expect(try db.radioScores(forFlight: fifoDiscoveryFlightID) == fifoDiscoveryScoresBefore)
        #expect(try db.transcriptRevision(forFlight: fifoDiscoveryFlightID) == fifoDiscoveryRevBefore)

        // 10c) Real writer-produced sealed bundle verifies cleanly, then replacing chunk-00000000.wav with a FIFO
        //      fails specifically with non-regular-file error under 5s watchdog, skips fallback, and preserves DB rows.
        let fifoChunkFlightID = UUID()
        let fifoChunkBundlesRoot = dir.appendingPathComponent("fifo-chunk-bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: fifoChunkBundlesRoot, withIntermediateDirectories: true)
        let fcWriter = try FlightBundleWriter(
            rootDirectory: fifoChunkBundlesRoot,
            flightID: fifoChunkFlightID,
            sessionID: "20261207T063100Z_FIFOCHUNK",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let fcChunker = try ChunkedWAVRecorder(directoryURL: fcWriter.bundleURL, chunkDurationSeconds: 1)
        try await fcChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 600))
        _ = try await fcChunker.finish(at: t0.addingTimeInterval(1))
        try await fcWriter.seal(endedAt: t0.addingTimeInterval(1))
        let verifiedBeforeFIFOSwap = try FlightBundleReader.read(bundleURL: fcWriter.bundleURL, verifyChecksums: true)
        #expect(verifiedBeforeFIFOSwap.chunks.count == 1)

        let fifoSwapChunkURL = fcWriter.bundleURL.appendingPathComponent("chunk-00000000.wav")
        try FileManager.default.removeItem(at: fifoSwapChunkURL)
        let fifoChunkPath = fifoSwapChunkURL.path
        #expect(fifoChunkPath.withCString { Darwin.mkfifo($0, 0o600) } == 0)

        let (directFIFOOutcome, directFIFOBox) = await runBlockingFIFOWatchdogOnThread(
            fifoPath: fifoChunkPath,
            timeout: .seconds(5)
        ) {
            try FlightBundleReader.read(bundleURL: fcWriter.bundleURL, verifyChecksums: true)
        }
        let directFIFOCleaned = await directFIFOBox.waitForWorkerCleanup(timeout: .seconds(2))
        let directFIFOLoopDone = await directFIFOBox.waitForUnblockLoopFinished(timeout: .seconds(2))
        #expect(directFIFOCleaned == true)
        #expect(directFIFOLoopDone == true)
        if !directFIFOCleaned || !directFIFOLoopDone {
            shouldRemoveFixture.withLock { $0 = false }
            Issue.record("Direct FIFO chunk worker or unblocker loop failed to finish cleanup within 2s")
            return
        }
        switch directFIFOOutcome {
        case .timedOut:
            Issue.record("Direct FlightBundleReader.read blocked past 5s on FIFO chunk")
        case .finished(.success):
            Issue.record("Expected FlightBundleError.invalidManifest when chunk is a FIFO")
        case .finished(.failure(let error)):
            guard let bundleError = error as? FlightBundleError,
                  case .invalidManifest(let msg) = bundleError,
                  msg == "chunk-00000000.wav is not a regular file." else {
                Issue.record("Expected non-regular-file error for FIFO chunk, got: \(error)")
                return
            }
        }

        let fifoChunkSeedSeg = TranscriptSegmentRecord(flightID: fifoChunkFlightID, timestamp: t0, text: "Preserved before FIFO chunk", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let fifoChunkSeedScore = RadioScoreRecord(flightID: fifoChunkFlightID, pipelineID: "on_device", overallScore: 87.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "FIFOChunkSeed")
        try db.savePostFlightAnalysis(flightID: fifoChunkFlightID, segments: [fifoChunkSeedSeg], radioScore: fifoChunkSeedScore)
        let fifoChunkSegsBefore = try db.transcriptSegments(forFlight: fifoChunkFlightID)
        let fifoChunkScoresBefore = try db.radioScores(forFlight: fifoChunkFlightID)
        let fifoChunkRevBefore = try db.transcriptRevision(forFlight: fifoChunkFlightID)

        let fifoChunkTranscriber = CallCounterTranscriber(text: "Must never transcribe on FIFO chunk failure")
        let (chunkDiscoveryOutcome, chunkDiscoveryBox) = await runWithIndependentFIFOWatchdog(
            fifoPath: fifoChunkPath,
            timeout: .seconds(5)
        ) {
            try await PostFlightPipeline.runForFlight(
                flightID: fifoChunkFlightID,
                startedAt: t0,
                fallbackAudioURL: fallbackAudioURL,
                recordingDB: db,
                bundlesDirectory: fifoChunkBundlesRoot,
                chunkTranscriber: fifoChunkTranscriber,
                commitCriticalSection: Self.allowCommit
            )
        }
        let chunkDiscoveryCleaned = await chunkDiscoveryBox.waitForWorkerCleanup(timeout: .seconds(2))
        let chunkDiscoveryLoopDone = await chunkDiscoveryBox.waitForUnblockLoopFinished(timeout: .seconds(2))
        #expect(chunkDiscoveryCleaned == true)
        #expect(chunkDiscoveryLoopDone == true)
        if !chunkDiscoveryCleaned {
            shouldRemoveFixture.withLock { $0 = false }
            Issue.record("FIFO chunk discovery worker failed to clean up within 2s")
            return
        }
        switch chunkDiscoveryOutcome {
        case .timedOut:
            Issue.record("FIFO chunk bundle read blocked past 5-second watchdog deadline")
        case .finished(.success):
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed when bundle chunk is a FIFO")
        case .finished(.failure(let error)):
            guard let pipeError = error as? PostFlightPipelineError,
                  case .bundleVerificationFailed(let reason) = pipeError,
                  reason.contains("is not a regular file") else {
                Issue.record("Unexpected error on FIFO chunk bundle: \(error)")
                return
            }
        }
        #expect(await fifoChunkTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: fifoChunkFlightID) == fifoChunkSegsBefore)
        #expect(try db.radioScores(forFlight: fifoChunkFlightID) == fifoChunkScoresBefore)
        #expect(try db.transcriptRevision(forFlight: fifoChunkFlightID) == fifoChunkRevBefore)

        // 10d) Sealed bundle missing chunk .done.json receipt fails verification before transcription and preserves DB
        let missingReceiptBundlesRoot = dir.appendingPathComponent("bundles-10d-missing-receipt", isDirectory: true)
        try FileManager.default.createDirectory(at: missingReceiptBundlesRoot, withIntermediateDirectories: true)
        let missingReceiptFlightID = UUID()
        let mrWriter = try FlightBundleWriter(
            rootDirectory: missingReceiptBundlesRoot,
            flightID: missingReceiptFlightID,
            sessionID: "20261207T063200Z_MISSINGRECEIPT",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let mrChunker = try ChunkedWAVRecorder(directoryURL: mrWriter.bundleURL, chunkDurationSeconds: 1)
        try await mrChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 710))
        _ = try await mrChunker.finish(at: t0.addingTimeInterval(1))
        try await mrWriter.seal(endedAt: t0.addingTimeInterval(1))
        let intactMR = try FlightBundleReader.read(bundleURL: mrWriter.bundleURL, verifyChecksums: true)
        #expect(intactMR.chunks.count == 1)
        try FileManager.default.removeItem(at: mrWriter.bundleURL.appendingPathComponent("chunk-00000000.wav.done.json"))

        let mrSeedSeg = TranscriptSegmentRecord(flightID: missingReceiptFlightID, timestamp: t0, text: "Preserved before missing receipt", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let mrSeedScore = RadioScoreRecord(flightID: missingReceiptFlightID, pipelineID: "on_device", overallScore: 89.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "MRSeed")
        try db.savePostFlightAnalysis(flightID: missingReceiptFlightID, segments: [mrSeedSeg], radioScore: mrSeedScore)
        let mrSegsBefore = try db.transcriptSegments(forFlight: missingReceiptFlightID)
        let mrScoresBefore = try db.radioScores(forFlight: missingReceiptFlightID)
        let mrRevBefore = try db.transcriptRevision(forFlight: missingReceiptFlightID)

        let mrTranscriber = CallCounterTranscriber(text: "Must never transcribe missing-receipt sealed bundle")
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: missingReceiptFlightID,
                startedAt: t0,
                fallbackAudioURL: fallbackAudioURL,
                trustedAudioRoot: dir,
                recordingDB: db,
                bundlesDirectory: missingReceiptBundlesRoot,
                chunkTranscriber: mrTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed when sealed chunk receipt is missing")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected error for missing receipt: \(error)")
                return
            }
        }
        #expect(await mrTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: missingReceiptFlightID) == mrSegsBefore)
        #expect(try db.radioScores(forFlight: missingReceiptFlightID) == mrScoresBefore)
        #expect(try db.transcriptRevision(forFlight: missingReceiptFlightID) == mrRevBefore)

        // 10d-2) 2-chunk sealed bundle missing chunk-00000001.wav while retaining its .done.json receipt must fail verification
        let missingWavBundlesRoot = dir.appendingPathComponent("bundles-10d2-missing-wav", isDirectory: true)
        try FileManager.default.createDirectory(at: missingWavBundlesRoot, withIntermediateDirectories: true)
        let missingWavFlightID = UUID()
        let mwWriter = try FlightBundleWriter(
            rootDirectory: missingWavBundlesRoot,
            flightID: missingWavFlightID,
            sessionID: "20261207T063230Z_MISSINGWAV",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let mwChunker = try ChunkedWAVRecorder(directoryURL: mwWriter.bundleURL, chunkDurationSeconds: 1)
        try await mwChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 720))
        try await mwChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 730))
        _ = try await mwChunker.finish(at: t0.addingTimeInterval(2))
        try await mwWriter.seal(endedAt: t0.addingTimeInterval(2))
        let intactMW = try FlightBundleReader.read(bundleURL: mwWriter.bundleURL, verifyChecksums: true)
        #expect(intactMW.chunks.count == 2)
        try FileManager.default.removeItem(at: mwWriter.bundleURL.appendingPathComponent("chunk-00000001.wav"))
        #expect(FileManager.default.fileExists(atPath: mwWriter.bundleURL.appendingPathComponent("chunk-00000001.wav.done.json").path))

        do {
            _ = try FlightBundleReader.read(bundleURL: mwWriter.bundleURL, verifyChecksums: true)
            Issue.record("Expected FlightBundleError.invalidManifest when sealed receipt references deleted chunk WAV")
        } catch let error as FlightBundleError {
            guard case .invalidManifest = error else {
                Issue.record("Unexpected FlightBundleError on deleted sealed chunk WAV: \(error)")
                return
            }
        }

        let mwSeedSeg = TranscriptSegmentRecord(flightID: missingWavFlightID, timestamp: t0, text: "Preserved before missing wav", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let mwSeedScore = RadioScoreRecord(flightID: missingWavFlightID, pipelineID: "on_device", overallScore: 91.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "MWSeed")
        try db.savePostFlightAnalysis(flightID: missingWavFlightID, segments: [mwSeedSeg], radioScore: mwSeedScore)
        let mwSegsBefore = try db.transcriptSegments(forFlight: missingWavFlightID)
        let mwScoresBefore = try db.radioScores(forFlight: missingWavFlightID)
        let mwRevBefore = try db.transcriptRevision(forFlight: missingWavFlightID)

        let mwTranscriber = CallCounterTranscriber(text: "Must never transcribe bundle missing sealed chunk WAV")
        do {
            _ = try await PostFlightPipeline.runForFlight(
                flightID: missingWavFlightID,
                startedAt: t0,
                fallbackAudioURL: fallbackAudioURL,
                trustedAudioRoot: dir,
                recordingDB: db,
                bundlesDirectory: missingWavBundlesRoot,
                chunkTranscriber: mwTranscriber,
                commitCriticalSection: Self.allowCommit
            )
            Issue.record("Expected PostFlightPipelineError.bundleVerificationFailed when sealed chunk WAV is deleted")
        } catch let error as PostFlightPipelineError {
            guard case .bundleVerificationFailed = error else {
                Issue.record("Unexpected error on deleted sealed chunk WAV: \(error)")
                return
            }
        }
        #expect(await mwTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: missingWavFlightID) == mwSegsBefore)
        #expect(try db.radioScores(forFlight: missingWavFlightID) == mwScoresBefore)
        #expect(try db.transcriptRevision(forFlight: missingWavFlightID) == mwRevBefore)

        // 10e) Checked 64-bit WAV RIFF limit rejects overflows and preserves existing stitched destination
        let expectedMaxPCMBytes: Int64 = Int64(UInt32.max) - 36 // 44-byte RIFF/WAVE header minus 8-byte RIFF prefix
        #expect(FlightBundleReader.maxWAVPCMByteCount == expectedMaxPCMBytes)
        let exactLimitSum = try FlightBundleReader.checkedAccumulateWAVPCMBytes(
            current: expectedMaxPCMBytes - 10,
            adding: 10,
            context: "exact-riff-limit"
        )
        #expect(exactLimitSum == expectedMaxPCMBytes)

        do {
            _ = try FlightBundleReader.checkedAccumulateWAVPCMBytes(
                current: expectedMaxPCMBytes,
                adding: 1,
                context: "riff-overflow"
            )
            Issue.record("Expected FlightBundleError.invalidWAVHeader when exceeding RIFF 32-bit PCM limit")
        } catch let error as FlightBundleError {
            guard case .invalidWAVHeader = error else {
                Issue.record("Unexpected error on RIFF limit overflow: \(error)")
                return
            }
        }

        do {
            _ = try FlightBundleReader.checkedAccumulateWAVPCMBytes(
                current: Int64.max - 4,
                adding: 16,
                context: "int64-overflow"
            )
            Issue.record("Expected FlightBundleError.invalidWAVHeader on Int64 overflow")
        } catch let error as FlightBundleError {
            guard case .invalidWAVHeader = error else {
                Issue.record("Unexpected error on Int64 overflow: \(error)")
                return
            }
        }

        let refChunk1 = sealedBundle.chunks[1]
        let halfLimitFileBytes = (expectedMaxPCMBytes / 2) + 44 + 100
        let oversizedReceiptA = ChunkReceiptV1(bytes: halfLimitFileBytes, frames: 1, sha256: refChunk0.sha256, startedUTC: "2026-12-07T00:00:00Z", endedUTC: "2026-12-07T00:00:01Z", salvaged: nil)
        let oversizedReceiptB = ChunkReceiptV1(bytes: halfLimitFileBytes, frames: 1, sha256: refChunk1.sha256, startedUTC: "2026-12-07T00:00:01Z", endedUTC: "2026-12-07T00:00:02Z", salvaged: nil)
        let oversizedChunks = [
            VerifiedChunkInfo(fileName: refChunk0.fileName, fileURL: refChunk0.fileURL, receipt: oversizedReceiptA, frames: 1, bytes: halfLimitFileBytes, sha256: refChunk0.sha256, receiptVerified: true),
            VerifiedChunkInfo(fileName: refChunk1.fileName, fileURL: refChunk1.fileURL, receipt: oversizedReceiptB, frames: 1, bytes: halfLimitFileBytes, sha256: refChunk1.sha256, receiptVerified: true),
        ]
        do {
            _ = try FlightBundleReader.stitchVerifiedChunks(
                oversizedChunks,
                audioProtocol: sealedBundle.audioProtocol,
                destinationURL: stitchDest,
                bundleDirectoryURL: sealedBundle.directoryURL
            )
            Issue.record("Expected FlightBundleError.invalidWAVHeader when combined chunks exceed 4 GiB RIFF limit")
        } catch let error as FlightBundleError {
            guard case .invalidWAVHeader(let detail) = error else {
                Issue.record("Unexpected error stitching oversized RIFF chunks: \(error)")
                return
            }
            #expect(detail.localizedCaseInsensitiveContains("maximum RIFF WAV PCM byte limit"))
        }
        #expect(try Data(contentsOf: stitchDest) == sentinelData)

        // Positive control: receiptVerified: false with a valid non-empty receipt stitches successfully
        let controlUnverifiedDest = dir.appendingPathComponent("stitched-unverified-control.wav")
        let controlUnverifiedChunks = [
            VerifiedChunkInfo(
                fileName: refChunk0.fileName,
                fileURL: refChunk0.fileURL,
                receipt: refChunk0.receipt,
                frames: refChunk0.frames,
                bytes: refChunk0.bytes,
                sha256: refChunk0.sha256,
                receiptVerified: false
            ),
        ]
        let controlStitchedDuration = try FlightBundleReader.stitchVerifiedChunks(
            controlUnverifiedChunks,
            audioProtocol: sealedBundle.audioProtocol,
            destinationURL: controlUnverifiedDest,
            bundleDirectoryURL: sealedBundle.directoryURL
        )
        #expect(FileManager.default.fileExists(atPath: controlUnverifiedDest.path))
        let expectedControlSamples = try readWAVInt16Samples(at: refChunk0.fileURL)
        let stitchedControlSamples = try readWAVInt16Samples(at: controlUnverifiedDest)
        #expect(!expectedControlSamples.isEmpty)
        #expect(stitchedControlSamples == expectedControlSamples)
        let expectedPCMByteCount = expectedControlSamples.count * MemoryLayout<Int16>.size
        let controlStitchedData = try Data(contentsOf: controlUnverifiedDest)
        try #require(controlStitchedData.count >= 44)
        #expect(controlStitchedData.count == 44 + expectedPCMByteCount)
        #expect(abs(controlStitchedDuration - 1.0) < 0.05)
        let headerDataByteCount = controlStitchedData.withUnsafeBytes {
            Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self)))
        }
        #expect(headerDataByteCount == expectedPCMByteCount)

        // Varying only the receipt to missing or empty-SHA must throw invalidManifest and preserve destination
        let unverifiedMissingReceipts: [(receipt: ChunkReceiptV1?, chunkBytes: Int64)] = [
            (nil, refChunk0.bytes),
            (ChunkReceiptV1(bytes: refChunk0.bytes, frames: refChunk0.frames, sha256: "", startedUTC: "2026-12-07T00:00:00Z", endedUTC: "2026-12-07T00:00:01Z", salvaged: nil), refChunk0.bytes),
        ]
        for entry in unverifiedMissingReceipts {
            let badChunks = [
                VerifiedChunkInfo(
                    fileName: refChunk0.fileName,
                    fileURL: refChunk0.fileURL,
                    receipt: entry.receipt,
                    frames: refChunk0.frames,
                    bytes: entry.chunkBytes,
                    sha256: refChunk0.sha256,
                    receiptVerified: false
                ),
            ]
            do {
                _ = try FlightBundleReader.stitchVerifiedChunks(
                    badChunks,
                    audioProtocol: sealedBundle.audioProtocol,
                    destinationURL: stitchDest,
                    bundleDirectoryURL: sealedBundle.directoryURL
                )
                Issue.record("Expected FlightBundleError.invalidManifest for missing/empty receipt")
            } catch let error as FlightBundleError {
                guard case .invalidManifest = error else {
                    Issue.record("Unexpected error for missing/empty receipt: \(error)")
                    return
                }
            }
            #expect(try Data(contentsOf: stitchDest) == sentinelData)
        }

        // Verified-receipt lower-bound byte counts (<44, negative, Int64.min) must throw invalidManifest without trapping
        let invalidVerifiedBytePairs: [(receiptBytes: Int64, chunkBytes: Int64)] = [
            (43, 43),
            (20, 20),
            (-100, -100),
            (Int64.min, Int64.min),
            (Int64.min, refChunk0.bytes),
            (refChunk0.bytes, -1),
        ]
        for pair in invalidVerifiedBytePairs {
            let badVerifiedReceipt = ChunkReceiptV1(
                bytes: pair.receiptBytes,
                frames: refChunk0.frames,
                sha256: refChunk0.sha256,
                startedUTC: refChunk0.receipt?.startedUTC ?? "2026-12-07T00:00:00Z",
                endedUTC: refChunk0.receipt?.endedUTC ?? "2026-12-07T00:00:01Z",
                salvaged: refChunk0.receipt?.salvaged
            )
            let badVerifiedChunks = [
                VerifiedChunkInfo(
                    fileName: refChunk0.fileName,
                    fileURL: refChunk0.fileURL,
                    receipt: badVerifiedReceipt,
                    frames: refChunk0.frames,
                    bytes: pair.chunkBytes,
                    sha256: refChunk0.sha256,
                    receiptVerified: true
                ),
            ]
            do {
                _ = try FlightBundleReader.stitchVerifiedChunks(
                    badVerifiedChunks,
                    audioProtocol: sealedBundle.audioProtocol,
                    destinationURL: stitchDest,
                    bundleDirectoryURL: sealedBundle.directoryURL
                )
                Issue.record("Expected FlightBundleError.invalidManifest for verified-receipt lower-bound bytes \(pair)")
            } catch let error as FlightBundleError {
                guard case .invalidManifest = error else {
                    Issue.record("Unexpected error for verified-receipt lower-bound bytes \(pair): \(error)")
                    return
                }
            }
            #expect(try Data(contentsOf: stitchDest) == sentinelData)
        }
    }

    @Test @MainActor func entryGateDeletionAndDirectQuarantineIsolationContract() async throws {
        let dir = try makeTempDir("entry-gate-quarantine")
        let shouldRemoveFixture = MutexBox(true)
        defer {
            if shouldRemoveFixture.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        let db = try makeTestDatabase(in: dir)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
        let t0 = Date(timeIntervalSince1970: 1_760_650_000)
        let flightID = UUID()
        let (sealedBundle, _, _) = try await makeDirectIntegrityBundleFixture(
            in: dir,
            bundleRoot: bundleRoot,
            flightID: flightID,
            t0: t0
        )
        let seedSeg = TranscriptSegmentRecord(flightID: flightID, timestamp: t0, text: "Seed preserved", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let seedScore = RadioScoreRecord(flightID: flightID, pipelineID: "on_device", overallScore: 88.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "Seed")
        try db.savePostFlightAnalysis(flightID: flightID, segments: [seedSeg], radioScore: seedScore)
        let transcriptionService = TranscriptionService(recordingDB: db)
        let fallbackAudioURL = sealedBundle.chunks[0].fileURL

        let modelContainer = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let appState = AppState(isCompactWidth: false)
        let emptyRecordings = dir.appendingPathComponent("empty-rec", isDirectory: true)
        let emptyBundles = dir.appendingPathComponent("empty-bnd", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyRecordings, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyBundles, withIntermediateDirectories: true)
        _ = await appState.runStartupRecoveryIfNeeded(
            modelContainer: modelContainer,
            recordingsDirectory: emptyRecordings,
            bundlesDirectory: emptyBundles,
            recordingDatabase: db
        )

        // 11) Deletion while the FIRST commitCriticalSection entry gate is held cannot resurrect deleted flight data
        let entryDeleteFlightID = UUID()
        let entrySeedSeg = TranscriptSegmentRecord(flightID: entryDeleteFlightID, timestamp: t0, text: "Pre-delete entry gate speech", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let entrySeedScore = RadioScoreRecord(flightID: entryDeleteFlightID, pipelineID: "on_device", overallScore: 83.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "EntrySeed")
        try db.savePostFlightAnalysis(flightID: entryDeleteFlightID, segments: [entrySeedSeg], radioScore: entrySeedScore)
        let persistedEntrySegs = try db.transcriptSegments(forFlight: entryDeleteFlightID)
        let persistedEntryScores = try db.radioScores(forFlight: entryDeleteFlightID)
        #expect(persistedEntrySegs == [entrySeedSeg])
        #expect(persistedEntryScores.count == 1)
        #expect(persistedEntryScores.first?.overallScore == 83.0)
        #expect(persistedEntryScores.first?.diarizationProvider == "EntrySeed")

        let edWriter = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: entryDeleteFlightID,
            sessionID: "20261207T063500Z_ENTRYDEL",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let edChunker = try ChunkedWAVRecorder(directoryURL: edWriter.bundleURL, chunkDurationSeconds: 1)
        try await edChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 750))
        _ = try await edChunker.finish(at: t0.addingTimeInterval(1))
        try await edWriter.seal(endedAt: t0.addingTimeInterval(1))

        let entryGateBox = CommitGateBox(targetEntry: 1)
        let entryDeleteTask = Task<PostFlightPipelineResult, any Error>.detached {
            defer { entryGateBox.markWorkerFinished() }
            return try await PostFlightPipeline.runForFlight(
                flightID: entryDeleteFlightID,
                startedAt: t0,
                fallbackAudioURL: nil,
                recordingDB: db,
                bundlesDirectory: bundleRoot,
                chunkTranscriber: CallCounterTranscriber(text: "Must not resurrect during entry gate"),
                commitCriticalSection: { _, operation in
                    try entryGateBox.enterAndRun(operation)
                }
            )
        }
        let enteredEntryGate = await entryGateBox.waitUntilCommitEntered()
        if !enteredEntryGate {
            entryDeleteTask.cancel()
            entryGateBox.releaseSemaphore.signal()
            if let early = await awaitThrowingTaskBounded(entryDeleteTask) {
                if case .failure(let err) = early {
                    Issue.record("Case 11 worker exited before CommitGateBox: \(err)")
                } else {
                    Issue.record("Case 11 worker finished without entering CommitGateBox")
                }
            } else {
                if await awaitThrowingTaskBounded(entryDeleteTask, timeout: .seconds(1)) == nil {
                    shouldRemoveFixture.withLock { $0 = false }
                }
                Issue.record("Timed out waiting for Case 11 CommitGateBox entry")
            }
            return
        }
        let dbDeleteTask = Task<Void, any Error>.detached {
            try db.deleteFlightData(flightID: entryDeleteFlightID)
        }
        guard let dbDeleteResult = await awaitThrowingTaskBounded(dbDeleteTask, timeout: .seconds(5)) else {
            dbDeleteTask.cancel()
            entryDeleteTask.cancel()
            entryGateBox.releaseSemaphore.signal()
            let delDrained = await awaitThrowingTaskBounded(dbDeleteTask, timeout: .seconds(2)) != nil
            let workerDrained = await awaitThrowingTaskBounded(entryDeleteTask, timeout: .seconds(2)) != nil
            if !delDrained || !workerDrained {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 11 deleteFlightData hung while entryDeleteTask was paused at CommitGateBox")
            return
        }
        do {
            try dbDeleteResult.get()
            #expect(try db.transcriptSegments(forFlight: entryDeleteFlightID).isEmpty)
            #expect(try db.radioScores(forFlight: entryDeleteFlightID).isEmpty)
            entryGateBox.releaseSemaphore.signal()
        } catch {
            entryDeleteTask.cancel()
            entryGateBox.releaseSemaphore.signal()
            if await awaitThrowingTaskBounded(entryDeleteTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            throw error
        }

        guard let entryDeleteResult = await awaitThrowingTaskBounded(entryDeleteTask, timeout: .seconds(5)) else {
            entryDeleteTask.cancel()
            entryGateBox.releaseSemaphore.signal()
            if await awaitThrowingTaskBounded(entryDeleteTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 11 worker failed to complete after release")
            return
        }
        do {
            _ = try entryDeleteResult.get()
            Issue.record("Expected RecordingDatabaseError.staleTranscriptRevision when deleted during first entry gate")
        } catch let error as RecordingDatabase.RecordingDatabaseError {
            guard case .staleTranscriptRevision = error else {
                Issue.record("Unexpected RecordingDatabaseError on entry gate delete: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: entryDeleteFlightID).isEmpty)
        #expect(try db.radioScores(forFlight: entryDeleteFlightID).isEmpty)

        // 12) Direct persist:true transcription requires commit authorization and blocks mid-run quarantine WITHOUT revision bumps
        let noAuthSegsBefore = try db.transcriptSegments(forFlight: flightID)
        let noAuthScoreBefore = try db.radioScore(forFlight: flightID)
        let noAuthRevBefore = try db.transcriptRevision(forFlight: flightID)
        let noAuthTranscriber = CallCounterTranscriber(text: "Blocked without gate")
        do {
            _ = try await transcriptionService.transcribeBundle(
                sealedBundle,
                chunkTranscriber: noAuthTranscriber,
                persist: true,
                commitCriticalSection: nil
            )
            Issue.record("Expected AudioBatchTranscriptionError.missingCommitAuthorization on transcribeBundle")
        } catch let error as AudioBatchTranscriptionError {
            #expect(error == .missingCommitAuthorization)
        }
        #expect(await noAuthTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == noAuthSegsBefore)
        #expect(try db.radioScore(forFlight: flightID) == noAuthScoreBefore)
        #expect(try db.transcriptRevision(forFlight: flightID) == noAuthRevBefore)

        do {
            _ = try await transcriptionService.transcribeAudioFile(
                flightID: flightID,
                audioURL: sealedBundle.chunks[0].fileURL,
                trustedAudioRoot: dir,
                startedAt: t0,
                chunkTranscriber: noAuthTranscriber,
                persist: true,
                commitCriticalSection: nil
            )
            Issue.record("Expected AudioBatchTranscriptionError.missingCommitAuthorization on transcribeAudioFile")
        } catch let error as AudioBatchTranscriptionError {
            #expect(error == .missingCommitAuthorization)
        }
        #expect(await noAuthTranscriber.counter.count == 0)
        #expect(try db.transcriptSegments(forFlight: flightID) == noAuthSegsBefore)
        #expect(try db.radioScore(forFlight: flightID) == noAuthScoreBefore)
        #expect(try db.transcriptRevision(forFlight: flightID) == noAuthRevBefore)

        let qDirectFlightID = UUID()
        let qDirectWriter = try FlightBundleWriter(
            rootDirectory: bundleRoot,
            flightID: qDirectFlightID,
            sessionID: "20261207T064500Z_QDIRECT",
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: false
        )
        let qDirectChunker = try ChunkedWAVRecorder(directoryURL: qDirectWriter.bundleURL, chunkDurationSeconds: 1)
        try await qDirectChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 820))
        _ = try await qDirectChunker.finish(at: t0.addingTimeInterval(1))
        try await qDirectWriter.seal(endedAt: t0.addingTimeInterval(1))
        let qDirectBundle = try FlightBundleReader.read(bundleURL: qDirectWriter.bundleURL, verifyChecksums: true)

        let qDirectSeedSeg = TranscriptSegmentRecord(flightID: qDirectFlightID, timestamp: t0, text: "Quarantine-only preserved speech", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let qDirectSeedScore = RadioScoreRecord(flightID: qDirectFlightID, pipelineID: "on_device", overallScore: 94.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "QDirect")
        try db.savePostFlightAnalysis(flightID: qDirectFlightID, segments: [qDirectSeedSeg], radioScore: qDirectSeedScore)

        // 12a) Quarantine begins while transcribeBundle is suspended (no other writer bumps revision)
        let segsBeforeQBundle = try db.transcriptSegments(forFlight: qDirectFlightID)
        let scoresBeforeQBundle = try db.radioScores(forFlight: qDirectFlightID)
        let revBeforeQBundle = try db.transcriptRevision(forFlight: qDirectFlightID)
        #expect(!appState.isFlightQuarantined(qDirectFlightID))
        let qBundleGate = Gate()
        let qBundleTask = Task<[TranscriptSegmentRecord], any Error> {
            do {
                let res = try await transcriptionService.transcribeBundle(
                    qDirectBundle,
                    chunkTranscriber: PausingTranscriber(gate: qBundleGate, text: "Blocked quarantined direct bundle"),
                    persist: true,
                    commitCriticalSection: appState.makeQuarantineCriticalSection()
                )
                await qBundleGate.markWorkerFinished()
                return res
            } catch {
                await qBundleGate.markWorkerFinished()
                throw error
            }
        }
        let enteredQBundleGate = await qBundleGate.waitUntilEntered()
        if !enteredQBundleGate {
            qBundleTask.cancel()
            await qBundleGate.release()
            if let early = await awaitThrowingTaskBounded(qBundleTask), case .failure(let err) = early {
                Issue.record("Case 12a exited before qBundleGate: \(err)")
            } else {
                if await awaitThrowingTaskBounded(qBundleTask, timeout: .seconds(1)) == nil {
                    shouldRemoveFixture.withLock { $0 = false }
                }
                Issue.record("Timed out or exited early waiting for Case 12a qBundleGate")
            }
            return
        }
        appState.quarantineFlight(qDirectFlightID, reason: "Quarantined mid direct transcribeBundle")
        await qBundleGate.release()
        guard let qBundleTaskResult = await awaitThrowingTaskBounded(qBundleTask, timeout: .seconds(5)) else {
            qBundleTask.cancel()
            await qBundleGate.release()
            if await awaitThrowingTaskBounded(qBundleTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 12a qBundleTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try qBundleTaskResult.get()
            Issue.record("Expected FlightImportError.flightQuarantined on mid-run quarantined transcribeBundle")
        } catch let error as FlightImportError {
            guard case .flightQuarantined(let qID) = error, qID == qDirectFlightID else {
                Issue.record("Unexpected FlightImportError: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: qDirectFlightID) == segsBeforeQBundle)
        #expect(try db.radioScores(forFlight: qDirectFlightID) == scoresBeforeQBundle)
        #expect(try db.transcriptRevision(forFlight: qDirectFlightID) == revBeforeQBundle)

        // 12b) Clear quarantine, then quarantine while transcribeAudioFile is suspended (no other writer bumps revision)
        appState.clearQuarantine(for: qDirectFlightID)
        #expect(!appState.isFlightQuarantined(qDirectFlightID))
        let segsBeforeQAudio = try db.transcriptSegments(forFlight: qDirectFlightID)
        let scoresBeforeQAudio = try db.radioScores(forFlight: qDirectFlightID)
        let revBeforeQAudio = try db.transcriptRevision(forFlight: qDirectFlightID)
        let qAudioGate = Gate()
        let qAudioTask = Task<[TranscriptSegmentRecord], any Error> {
            do {
                let res = try await transcriptionService.transcribeAudioFile(
                    flightID: qDirectFlightID,
                    audioURL: qDirectBundle.chunks[0].fileURL,
                    trustedAudioRoot: dir,
                    startedAt: t0,
                    chunkTranscriber: PausingTranscriber(gate: qAudioGate, text: "Blocked quarantined direct audio"),
                    persist: true,
                    commitCriticalSection: appState.makeQuarantineCriticalSection()
                )
                await qAudioGate.markWorkerFinished()
                return res
            } catch {
                await qAudioGate.markWorkerFinished()
                throw error
            }
        }
        let enteredQAudioGate = await qAudioGate.waitUntilEntered()
        if !enteredQAudioGate {
            qAudioTask.cancel()
            await qAudioGate.release()
            if let early = await awaitThrowingTaskBounded(qAudioTask), case .failure(let err) = early {
                Issue.record("Case 12b exited before qAudioGate: \(err)")
            } else {
                if await awaitThrowingTaskBounded(qAudioTask, timeout: .seconds(1)) == nil {
                    shouldRemoveFixture.withLock { $0 = false }
                }
                Issue.record("Timed out or exited early waiting for Case 12b qAudioGate")
            }
            return
        }
        appState.quarantineFlight(qDirectFlightID, reason: "Quarantined mid direct transcribeAudioFile")
        await qAudioGate.release()
        guard let qAudioTaskResult = await awaitThrowingTaskBounded(qAudioTask, timeout: .seconds(5)) else {
            qAudioTask.cancel()
            await qAudioGate.release()
            if await awaitThrowingTaskBounded(qAudioTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 12b qAudioTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try qAudioTaskResult.get()
            Issue.record("Expected FlightImportError.flightQuarantined on mid-run quarantined transcribeAudioFile")
        } catch let error as FlightImportError {
            guard case .flightQuarantined(let qID) = error, qID == qDirectFlightID else {
                Issue.record("Unexpected FlightImportError: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: qDirectFlightID) == segsBeforeQAudio)
        #expect(try db.radioScores(forFlight: qDirectFlightID) == scoresBeforeQAudio)
        #expect(try db.transcriptRevision(forFlight: qDirectFlightID) == revBeforeQAudio)

        // 13) Standalone audio reached via PostFlightPipeline.runForFlight blocks mid-run quarantine-only transition and preserves transcript, score, and revision
        let standaloneQFlightID = UUID()
        let standaloneSeedSeg = TranscriptSegmentRecord(flightID: standaloneQFlightID, timestamp: t0, text: "Standalone quarantine preserved speech", confidence: 0.9, audioStartTime: 0, audioEndTime: 1, flightPhase: "cruise", speaker: "pilot")
        let standaloneSeedScore = RadioScoreRecord(flightID: standaloneQFlightID, pipelineID: "on_device", overallScore: 92.0, brevityScore: nil, phraseologyScore: nil, readbackScore: nil, responseLatencyScore: nil, segmentCount: 1, pilotSegmentCount: 1, atcSegmentCount: 0, diarizationProvider: "StandaloneSeed")
        try db.savePostFlightAnalysis(flightID: standaloneQFlightID, segments: [standaloneSeedSeg], radioScore: standaloneSeedScore)
        let segsBeforeStandaloneQ = try db.transcriptSegments(forFlight: standaloneQFlightID)
        let scoresBeforeStandaloneQ = try db.radioScores(forFlight: standaloneQFlightID)
        let revBeforeStandaloneQ = try db.transcriptRevision(forFlight: standaloneQFlightID)

        #expect(!appState.isFlightQuarantined(standaloneQFlightID))
        let standaloneQGate = Gate()
        let standaloneQTask = Task<PostFlightPipelineResult, any Error> {
            do {
                let res = try await PostFlightPipeline.runForFlight(
                    flightID: standaloneQFlightID,
                    startedAt: t0,
                    fallbackAudioURL: fallbackAudioURL,
                    trustedAudioRoot: dir,
                    recordingDB: db,
                    bundlesDirectory: emptyBundles,
                    chunkTranscriber: CallCounterTranscriber(text: "Blocked standalone quarantined write N81234"),
                    diarizer: PausingDiarizer(gate: standaloneQGate),
                    commitCriticalSection: appState.makeQuarantineCriticalSection()
                )
                await standaloneQGate.markWorkerFinished()
                return res
            } catch {
                await standaloneQGate.markWorkerFinished()
                throw error
            }
        }
        let enteredStandaloneQGate = await standaloneQGate.waitUntilEntered()
        if !enteredStandaloneQGate {
            standaloneQTask.cancel()
            await standaloneQGate.release()
            if let early = await awaitThrowingTaskBounded(standaloneQTask), case .failure(let err) = early {
                Issue.record("Case 13 exited before standaloneQGate: \(err)")
            } else {
                if await awaitThrowingTaskBounded(standaloneQTask, timeout: .seconds(1)) == nil {
                    shouldRemoveFixture.withLock { $0 = false }
                }
                Issue.record("Timed out or exited early waiting for Case 13 standaloneQGate")
            }
            return
        }
        appState.quarantineFlight(standaloneQFlightID, reason: "Quarantined mid standalone runForFlight")
        await standaloneQGate.release()

        guard let standaloneQTaskResult = await awaitThrowingTaskBounded(standaloneQTask, timeout: .seconds(5)) else {
            standaloneQTask.cancel()
            await standaloneQGate.release()
            if await awaitThrowingTaskBounded(standaloneQTask, timeout: .seconds(1)) == nil {
                shouldRemoveFixture.withLock { $0 = false }
            }
            Issue.record("Case 13 standaloneQTask failed to finish within 5s after gate release")
            return
        }
        do {
            _ = try standaloneQTaskResult.get()
            Issue.record("Expected FlightImportError.flightQuarantined on mid-run quarantined standalone runForFlight")
        } catch let error as FlightImportError {
            guard case .flightQuarantined(let qID) = error, qID == standaloneQFlightID else {
                Issue.record("Unexpected FlightImportError: \(error)")
                return
            }
        }
        #expect(try db.transcriptSegments(forFlight: standaloneQFlightID) == segsBeforeStandaloneQ)
        #expect(try db.radioScores(forFlight: standaloneQFlightID) == scoresBeforeStandaloneQ)
        #expect(try db.transcriptRevision(forFlight: standaloneQFlightID) == revBeforeStandaloneQ)

        // Case 14 (R36): ReplayEngine.loadFlight reads trackPoints, transcripts, and phaseMarkers in one atomic snapshot
        let snapFlightID = UUID()
        try db.insertTrackPoint(
            TrackPointRecord(flightID: snapFlightID, timestamp: t0, latitude: 37.5, longitude: -122.3, altitudeFeet: 1500, groundSpeedKnots: 110, verticalSpeedFPM: 0, courseDegrees: 270)
        )
        try db.insertTrackPoint(
            TrackPointRecord(flightID: snapFlightID, timestamp: t0.addingTimeInterval(5), latitude: 37.501, longitude: -122.302, altitudeFeet: 1550, groundSpeedKnots: 112, verticalSpeedFPM: 500, courseDegrees: 270)
        )
        try db.insertTranscript(
            TranscriptSegmentRecord(flightID: snapFlightID, timestamp: t0.addingTimeInterval(1), text: "N1, climb and maintain 5000", confidence: 0.95, audioStartTime: 1.0, audioEndTime: 3.0, flightPhase: "climb", speaker: "atc")
        )
        try db.insertPhaseMarker(
            PhaseMarkerRecord(flightID: snapFlightID, phase: "climb", startTimestamp: t0, endTimestamp: t0.addingTimeInterval(5), latitude: 37.5, longitude: -122.3)
        )
        let replayDeleteError = MutexBox<String?>(nil)
        let replayDeleteGroup = DispatchGroup()
        defer {
            if replayDeleteGroup.wait(timeout: .now() + 5) == .timedOut {
                shouldRemoveFixture.withLock { $0 = false }
                Issue.record("replayDeleteGroup worker failed to drain within 5s before fixture cleanup")
            }
        }
        let replayEngine = ReplayEngine()
        try replayEngine.loadFlight(
            flightID: snapFlightID,
            recordingDB: db,
            stagedAudio: nil,
            flightStartDate: t0,
            afterTranscriptRead: {
                let done = DispatchSemaphore(value: 0)
                replayDeleteGroup.enter()
                DispatchQueue.global().async {
                    defer { replayDeleteGroup.leave() }
                    do {
                        try db.deleteFlightData(flightID: snapFlightID)
                    } catch {
                        replayDeleteError.withLock { $0 = "\(error)" }
                    }
                    done.signal()
                }
                if done.wait(timeout: .now() + 5) == .timedOut {
                    replayDeleteError.withLock { $0 = "Timed out deleting flight mid-replay-snapshot" }
                }
            }
        )
        if replayDeleteGroup.wait(timeout: .now() + 5) == .timedOut {
            shouldRemoveFixture.withLock { $0 = false }
            Issue.record("Timed out draining replayDeleteGroup")
            return
        }
        try #require(replayDeleteError.withLock { $0 } == nil)
        #expect(replayEngine.trackPointCount == 2)
        #expect(replayEngine.transcriptSegmentCount == 1)
        #expect(replayEngine.phaseMarkerCount == 1)
        #expect(try db.phaseMarkers(forFlight: snapFlightID).isEmpty)
    }
}
