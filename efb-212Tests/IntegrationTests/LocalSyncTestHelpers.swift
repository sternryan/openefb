//
//  LocalSyncIntegrationTests.swift
//  efb-212Tests
//
//  End-to-end integration tests for TLS-PSK encrypted LocalSyncServer (128-bit
//  ephemeral pairing secrets), LocalSyncClient (scoped NWEndpoint & bounded
//  URLSession transports, idle deadlines, fast task cancellation, lockout, sealed
//  membership, path-traversal defense, HTTP 206 Range resume, collision &
//  unreadable-destination guards), OpenEFBPackageExporter concurrency/collision,
//  and FlightBundleImporter isolated-context exclusion & crash-recovery journal.
//

import AVFoundation
import CryptoKit
import Foundation
import GRDB
import Network
import os
import SwiftData
import Testing
@testable import efb_212

final class StubSyncURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerLock = OSAllocatedUnfairLock<((URLRequest) throws -> (HTTPURLResponse, Data))?>(initialState: nil)
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))? {
        get { handlerLock.withLock { $0 } }
        set { handlerLock.withLock { $0 = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class SyncTestLatch: Sendable {
    private let state = OSAllocatedUnfairLock<(signaled: Bool, waiters: [(id: UUID, cont: CheckedContinuation<Void, Never>)])>(
        initialState: (false, [])
    )

    var isSignaled: Bool {
        state.withLock { $0.signaled }
    }

    func signal() {
        let waiters = state.withLock { s -> [(id: UUID, cont: CheckedContinuation<Void, Never>)] in
            s.signaled = true
            let w = s.waiters
            s.waiters.removeAll()
            return w
        }
        for waiter in waiters { waiter.cont.resume() }
    }

    func wait() async {
        if isSignaled || Task.isCancelled { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let ready = state.withLock { s -> Bool in
                    if s.signaled || Task.isCancelled { return true }
                    s.waiters.append((waiterID, cont))
                    return false
                }
                if ready { cont.resume() }
            }
        } onCancel: {
            let cancelledCont = state.withLock { s -> CheckedContinuation<Void, Never>? in
                guard let idx = s.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return s.waiters.remove(at: idx).cont
            }
            cancelledCont?.resume()
        }
    }

    func wait(timeoutSeconds: TimeInterval) async -> Bool {
        if isSignaled { return true }
        let deadline = ContinuousClock.now + .milliseconds(Int64(max(0.01, timeoutSeconds) * 1000))
        while !isSignaled {
            if Task.isCancelled || ContinuousClock.now >= deadline {
                return isSignaled
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

@Suite(.serialized)

struct TrackValueSnapshot: Equatable {
    let timestampEpoch: TimeInterval
    let latitude: Double
    let longitude: Double
    let altitudeFeet: Double
    let groundSpeedKnots: Double
    let verticalSpeedFPM: Double
    let courseDegrees: Double
}

struct PhaseValueSnapshot: Equatable {
    let phase: String
    let startEpoch: TimeInterval
    let endEpoch: TimeInterval?
    let latitude: Double
    let longitude: Double
}

struct EventValueSnapshot: Equatable {
    let timestampEpoch: TimeInterval
    let eventType: String
    let detail: String?
}

func trackSnapshots(_ rows: [TrackPointRecord]) -> [TrackValueSnapshot] {
    rows.map {
        TrackValueSnapshot(
            timestampEpoch: ($0.timestamp.timeIntervalSince1970 * 1000).rounded() / 1000,
            latitude: $0.latitude,
            longitude: $0.longitude,
            altitudeFeet: $0.altitudeFeet,
            groundSpeedKnots: $0.groundSpeedKnots,
            verticalSpeedFPM: $0.verticalSpeedFPM,
            courseDegrees: $0.courseDegrees
        )
    }
}

func phaseSnapshots(_ rows: [PhaseMarkerRecord]) -> [PhaseValueSnapshot] {
    rows.map {
        PhaseValueSnapshot(
            phase: $0.phase,
            startEpoch: ($0.startTimestamp.timeIntervalSince1970 * 1000).rounded() / 1000,
            endEpoch: $0.endTimestamp.map { ($0.timeIntervalSince1970 * 1000).rounded() / 1000 },
            latitude: $0.latitude,
            longitude: $0.longitude
        )
    }
}

func eventSnapshots(_ rows: [BundleEventDBRecord]) -> [EventValueSnapshot] {
    rows.map {
        EventValueSnapshot(
            timestampEpoch: ($0.timestamp.timeIntervalSince1970 * 1000).rounded() / 1000,
            eventType: $0.eventType,
            detail: $0.detail
        )
    }
}

func directoryFileMap(at root: URL) throws -> [String: Data] {
    let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
    let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
    let enumerationErrorLock = OSAllocatedUnfairLock<Error?>(initialState: nil)
    guard let enumerator = FileManager.default.enumerator(
        at: canonicalRoot,
        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
        options: [],
        errorHandler: { _, error in
            enumerationErrorLock.withLock { if $0 == nil { $0 = error } }
            return false
        }
    ) else {
        throw CocoaError(.fileReadUnknown)
    }
    var map: [String: Data] = [:]
    while let item = enumerator.nextObject() as? URL {
        let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        if values.isSymbolicLink == true {
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: item.path)
            let itemPath = item.standardizedFileURL.path
            let relPath = itemPath.hasPrefix(rootPrefix)
                ? String(itemPath.dropFirst(rootPrefix.count))
                : item.lastPathComponent
            map[relPath] = Data("SYMLINK:\(target)".utf8)
            continue
        }
        guard values.isRegularFile == true else { continue }
        let canonicalItem = item.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalItem.path.hasPrefix(rootPrefix) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let relPath = String(canonicalItem.path.dropFirst(rootPrefix.count))
        map[relPath] = try Data(contentsOf: canonicalItem)
    }
    if let enumerationError = enumerationErrorLock.withLock({ $0 }) {
        throw enumerationError
    }
    return map
}

func makeTempDir(_ label: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("openefb-sync-test-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func makeTestDatabase(in dir: URL) throws -> RecordingDatabase {
    let dbURL = dir.appendingPathComponent("test-recording.sqlite")
    let pool = try DatabasePool(path: dbURL.path)
    return try RecordingDatabase(dbPool: pool)
}

func makePCMBuffer(sampleCount: Int = 8000, amplitude: Int16 = 400) -> AVAudioPCMBuffer {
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

func createSealedBundle(
    at root: URL,
    flightID: UUID = UUID(),
    sessionID: String? = nil,
    includeGPS: Bool = true,
    tail: String? = "N12345",
    startedAt: Date = Date(timeIntervalSince1970: 1_760_400_000),
    amplitude: Int16 = 400,
    sealBundle: Bool = true
) async throws -> (sessionID: String, bundleURL: URL) {
    let writer = try FlightBundleWriter(
        rootDirectory: root,
        flightID: flightID,
        sessionID: sessionID,
        source: .iphone,
        startedAt: startedAt,
        timeTrusted: true,
        hasGPS: includeGPS,
        aircraftTail: tail
    )

    let chunker = try ChunkedWAVRecorder(directoryURL: writer.bundleURL, chunkDurationSeconds: 1)
    try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: amplitude))
    try await chunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: amplitude))
    _ = try await chunker.finish(at: startedAt.addingTimeInterval(2))

    if includeGPS {
        try await writer.appendTrackPoint(
            TrackPointRecord(
                flightID: flightID,
                timestamp: startedAt,
                latitude: 37.7210,
                longitude: -122.2200,
                altitudeFeet: 100,
                groundSpeedKnots: 12,
                verticalSpeedFPM: 0,
                courseDegrees: 280
            )
        )
        try await writer.appendTrackPoint(
            TrackPointRecord(
                flightID: flightID,
                timestamp: startedAt.addingTimeInterval(1),
                latitude: 37.7220,
                longitude: -122.2210,
                altitudeFeet: 150,
                groundSpeedKnots: 45,
                verticalSpeedFPM: 500,
                courseDegrees: 280
            )
        )
        try await writer.appendPhaseMarker(
            PhaseMarkerRecord(
                flightID: flightID,
                phase: FlightPhaseType.takeoff.rawValue,
                startTimestamp: startedAt.addingTimeInterval(1),
                latitude: 37.7220,
                longitude: -122.2210
            )
        )
    }
    try await writer.appendEvent(type: "recording_started", detail: "route=USB", at: startedAt)
    if sealBundle {
        try await writer.seal(endedAt: startedAt.addingTimeInterval(2))
    }
    return (writer.sessionID, writer.bundleURL)
}

private func isHTTPStatus200(_ statusLine: String) -> Bool {
    let parts = statusLine.split(separator: " ", omittingEmptySubsequences: true)
    guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let code = Int(parts[1]) else {
        return false
    }
    return code == 200
}

func probeCleartextHTTP200(port: UInt16, rawRequest: String) async -> Bool {
    let conn = NWConnection(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), using: .tcp)
    let q = DispatchQueue(label: "openefb.test.cleartext-probe")
    defer { conn.cancel() }

    return await withCheckedContinuation { cont in
        let lock = OSAllocatedUnfairLock<(settled: Bool, buffer: Data, timer: DispatchSourceTimer?)>(
            initialState: (false, Data(), nil)
        )
        @Sendable func settle(_ value: Bool) {
            let timer = lock.withLock { s -> DispatchSourceTimer? in
                guard !s.settled else { return nil }
                s.settled = true
                let t = s.timer
                s.timer = nil
                return t
            }
            if timer != nil {
                timer?.cancel()
                cont.resume(returning: value)
            } else {
                // May have been called before timer assigned or after settled
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + 1.5)
        timer.setEventHandler {
            let won = lock.withLock { s -> Bool in
                guard !s.settled else { return false }
                s.settled = true
                s.timer = nil
                return true
            }
            if won {
                conn.cancel()
                cont.resume(returning: false)
            }
        }
        lock.withLock { $0.timer = timer }
        timer.resume()

        @Sendable func readLoop() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, isComplete, err in
                if let data, !data.isEmpty {
                    let statusReady: Bool? = lock.withLock { s -> Bool? in
                        guard !s.settled else { return nil }
                        s.buffer.append(data)
                        if s.buffer.count > 4096 {
                            s.settled = true
                            s.timer?.cancel()
                            s.timer = nil
                            let firstLine = (String(data: s.buffer, encoding: .utf8) ?? "").components(separatedBy: "\r\n").first ?? ""
                            return isHTTPStatus200(firstLine)
                        }
                        if let lineEnd = s.buffer.range(of: Data([0x0D, 0x0A])) {
                            let statusLine = String(data: s.buffer.subdata(in: 0..<lineEnd.lowerBound), encoding: .utf8) ?? ""
                            s.settled = true
                            s.timer?.cancel()
                            s.timer = nil
                            return isHTTPStatus200(statusLine)
                        }
                        return nil
                    }
                    if let result = statusReady {
                        cont.resume(returning: result)
                        return
                    }
                }
                if err != nil || isComplete {
                    let finalResult: Bool? = lock.withLock { s -> Bool? in
                        guard !s.settled else { return nil }
                        s.settled = true
                        s.timer?.cancel()
                        s.timer = nil
                        let firstLine = (String(data: s.buffer, encoding: .utf8) ?? "").components(separatedBy: "\r\n").first ?? ""
                        return isHTTPStatus200(firstLine)
                    }
                    if let finalResult {
                        cont.resume(returning: finalResult)
                    }
                    return
                }
                readLoop()
            }
        }

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                conn.send(content: Data(rawRequest.utf8), completion: .contentProcessed { _ in
                    readLoop()
                })
            case .failed, .cancelled:
                let won = lock.withLock { s -> Bool in
                    guard !s.settled else { return false }
                    s.settled = true
                    s.timer?.cancel()
                    s.timer = nil
                    return true
                }
                if won { cont.resume(returning: false) }
            default:
                break
            }
        }
        conn.start(queue: q)
    }
}

func rawTLSRequest(
    port: UInt16,
    tlsPin: String,
    headerPin: String? = nil,
    method: String = "GET",
    rawPath: String,
    extraHeaders: [String: String] = [:]
) async throws -> (status: Int, headers: [String: String], body: Data) {
    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
    let params = LocalSyncSecurity.makeTLSParameters(pin: tlsPin)
    let conn = NWConnection(to: endpoint, using: params)
    let q = DispatchQueue(label: "openefb.test.raw-tls")

    let deadlineState = OSAllocatedUnfairLock<(timedOut: Bool, cancelled: Bool, onExpire: (@Sendable (Error) -> Void)?)>(
        initialState: (false, false, nil)
    )
    let deadline = DispatchSource.makeTimerSource(queue: q)
    deadline.schedule(deadline: .now() + 5.0)
    deadline.setEventHandler {
        let expireHook = deadlineState.withLock { s -> (@Sendable (Error) -> Void)? in
            s.timedOut = true
            let cb = s.onExpire
            s.onExpire = nil
            return cb
        }
        conn.cancel()
        expireHook?(LocalSyncError.networkTimeout)
    }
    deadline.resume()
    defer {
        deadline.cancel()
        conn.cancel()
    }

    try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = OSAllocatedUnfairLock<Bool>(initialState: false)
            let settleOnce: @Sendable (Result<Void, Error>) -> Void = { result in
                guard settled.withLock({ s -> Bool in guard !s else { return false }; s = true; return true }) else { return }
                deadlineState.withLock { $0.onExpire = nil }
                switch result {
                case .success: cont.resume()
                case .failure(let err): cont.resume(throwing: err)
                }
            }
            let alreadyExpired: Error? = deadlineState.withLock { s in
                if s.timedOut { return LocalSyncError.networkTimeout }
                if s.cancelled || Task.isCancelled { return CancellationError() }
                s.onExpire = { err in settleOnce(.failure(err)) }
                return nil
            }
            if let alreadyExpired {
                settleOnce(.failure(alreadyExpired))
                return
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    settleOnce(.success(()))
                case .failed(let err):
                    settleOnce(.failure(err))
                case .waiting(let err):
                    settleOnce(.failure(err))
                case .cancelled:
                    let err: Error = deadlineState.withLock {
                        if $0.timedOut { return LocalSyncError.networkTimeout }
                        if $0.cancelled || Task.isCancelled { return CancellationError() }
                        return LocalSyncError.networkTimeout
                    }
                    settleOnce(.failure(err))
                default:
                    break
                }
            }
            conn.start(queue: q)
        }
    } onCancel: {
        let hook = deadlineState.withLock { s -> (@Sendable (Error) -> Void)? in
            s.cancelled = true
            let cb = s.onExpire
            s.onExpire = nil
            return cb
        }
        conn.cancel()
        hook?(CancellationError())
    }

    let resolvedHeaderPin = LocalSyncSecurity.normalizePairingSecret(headerPin ?? tlsPin)
    var lines = [
        "\(method) \(rawPath) HTTP/1.1",
        "Host: openefb.local",
        "\(LocalSyncConstants.pinHeader): \(resolvedHeaderPin)",
        "Connection: close"
    ]
    for (k, v) in extraHeaders {
        lines.append("\(k): \(v)")
    }
    lines.append("")
    lines.append("")
    let reqData = Data(lines.joined(separator: "\r\n").utf8)

    try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = OSAllocatedUnfairLock<Bool>(initialState: false)
            let settleOnce: @Sendable (Result<Void, Error>) -> Void = { result in
                guard settled.withLock({ s -> Bool in guard !s else { return false }; s = true; return true }) else { return }
                deadlineState.withLock { $0.onExpire = nil }
                switch result {
                case .success: cont.resume()
                case .failure(let err): cont.resume(throwing: err)
                }
            }
            let alreadyExpired: Error? = deadlineState.withLock { s in
                if s.timedOut { return LocalSyncError.networkTimeout }
                if s.cancelled || Task.isCancelled { return CancellationError() }
                s.onExpire = { err in settleOnce(.failure(err)) }
                return nil
            }
            if let alreadyExpired {
                settleOnce(.failure(alreadyExpired))
                return
            }
            conn.send(content: reqData, completion: .contentProcessed { err in
                if let err { settleOnce(.failure(err)) } else { settleOnce(.success(())) }
            })
        }
    } onCancel: {
        let hook = deadlineState.withLock { s -> (@Sendable (Error) -> Void)? in
            s.cancelled = true
            let cb = s.onExpire
            s.onExpire = nil
            return cb
        }
        conn.cancel()
        hook?(CancellationError())
    }

    let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
    var responseData = Data()
    var headerEndOffset: Int?
    var expectedBodyLength: Int?

    while true {
        let (chunk, done): (Data?, Bool) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let settled = OSAllocatedUnfairLock<Bool>(initialState: false)
                let settleOnce: @Sendable (Result<(Data?, Bool), Error>) -> Void = { result in
                    guard settled.withLock({ s -> Bool in guard !s else { return false }; s = true; return true }) else { return }
                    deadlineState.withLock { $0.onExpire = nil }
                    switch result {
                    case .success(let val): cont.resume(returning: val)
                    case .failure(let err): cont.resume(throwing: err)
                    }
                }
                let alreadyExpired: Error? = deadlineState.withLock { s in
                    if s.timedOut { return LocalSyncError.networkTimeout }
                    if s.cancelled || Task.isCancelled { return CancellationError() }
                    s.onExpire = { err in settleOnce(.failure(err)) }
                    return nil
                }
                if let alreadyExpired {
                    settleOnce(.failure(alreadyExpired))
                    return
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, err in
                    if let err {
                        let terminalErr: Error = deadlineState.withLock {
                            if $0.timedOut { return LocalSyncError.networkTimeout }
                            if $0.cancelled || Task.isCancelled { return CancellationError() }
                            return err
                        }
                        settleOnce(.failure(terminalErr))
                        return
                    }
                    let expiredErr: Error? = deadlineState.withLock {
                        if $0.timedOut { return LocalSyncError.networkTimeout }
                        if $0.cancelled || Task.isCancelled { return CancellationError() }
                        return nil
                    }
                    if let expiredErr {
                        settleOnce(.failure(expiredErr))
                        return
                    }
                    settleOnce(.success((data, isComplete)))
                }
            }
        } onCancel: {
            let hook = deadlineState.withLock { s -> (@Sendable (Error) -> Void)? in
                s.cancelled = true
                let cb = s.onExpire
                s.onExpire = nil
                return cb
            }
            conn.cancel()
            hook?(CancellationError())
        }
        if let chunk, !chunk.isEmpty {
            responseData.append(chunk)
            if headerEndOffset == nil, let sepRange = responseData.range(of: sep) {
                headerEndOffset = sepRange.upperBound
                let hdrStr = String(data: responseData.subdata(in: 0..<sepRange.lowerBound), encoding: .utf8) ?? ""
                for line in hdrStr.components(separatedBy: "\r\n").dropFirst() {
                    if let colon = line.firstIndex(of: ":"),
                       line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                       let len = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) {
                        expectedBodyLength = len
                    }
                }
            }
            if let hEnd = headerEndOffset, let expLen = expectedBodyLength,
               responseData.count - hEnd >= expLen {
                break
            }
        }
        if done || chunk == nil { break }
    }

    let range = try #require(responseData.range(of: sep))
    let headerStr = String(data: responseData.subdata(in: 0..<range.lowerBound), encoding: .utf8) ?? ""
    let headerLines = headerStr.components(separatedBy: "\r\n")
    let statusParts = headerLines.first?.split(separator: " ") ?? []
    guard statusParts.count >= 2, let status = Int(statusParts[1]) else {
        throw LocalSyncError.badRequest("Malformed HTTP status line: \(headerLines.first ?? "<empty>")")
    }
    var hdrs: [String: String] = [:]
    for line in headerLines.dropFirst() {
        if let colon = line.firstIndex(of: ":") {
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            hdrs[k] = v
        }
    }
    return (status, hdrs, responseData.subdata(in: range.upperBound..<responseData.count))
}

