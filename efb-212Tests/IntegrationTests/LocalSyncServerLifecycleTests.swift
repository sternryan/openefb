import AVFoundation
import CryptoKit
import Foundation
import GRDB
import Network
import os
import SwiftData
import Testing
@testable import efb_212

@Suite(.serialized)
struct LocalSyncServerLifecycleTests {
    @Test func unreadableDestinationAndFlightIDCollisionAndConcurrencySerializeSafely() async throws {
        let dir = try makeTempDir("dest-protection")
        defer { try? FileManager.default.removeItem(at: dir) }

        let clientRoot = dir.appendingPathComponent("Client", isDirectory: true)
        let serverRoot = dir.appendingPathComponent("Server", isDirectory: true)
        let exportRoot = dir.appendingPathComponent("Export", isDirectory: true)
        let stageRoot = dir.appendingPathComponent("Stage", isDirectory: true)
        try FileManager.default.createDirectory(at: clientRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)

        let originalFlightID = UUID()
        let collidingFlightID = UUID()
        let fixedStart = Date(timeIntervalSince1970: 1_760_400_000)
        let pairingSecret = LocalSyncSecurity.generatePairingSecret()

        let (sessionID, existingBundleURL) = try await createSealedBundle(
            at: clientRoot,
            flightID: originalFlightID,
            tail: "N100A",
            startedAt: fixedStart,
            amplitude: 200
        )
        let origChunkURL = try #require(try FlightBundleReader.read(bundleURL: existingBundleURL, verifyChecksums: true).chunks.first?.fileURL)
        let origChunkBytes = try Data(contentsOf: origChunkURL)
        let origManifestBytes = try Data(contentsOf: existingBundleURL.appendingPathComponent("manifest.json"))

        let (_, collidingServerURL) = try await createSealedBundle(
            at: serverRoot,
            flightID: collidingFlightID,
            sessionID: sessionID,
            tail: "N999Z",
            startedAt: fixedStart,
            amplitude: 900
        )

        // 1. FlightID collision rejected on P2P download & AirDrop stage
        let server = LocalSyncServer(bundlesRootURL: serverRoot, pin: pairingSecret, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        let client = LocalSyncClient()

        await #expect(throws: LocalSyncError.flightIDCollision(sessionID: sessionID, existingFlightID: originalFlightID, incomingFlightID: collidingFlightID)) {
            _ = try await client.downloadBundle(sessionID: sessionID, target: target, pin: pairingSecret, into: existingBundleURL, validateFlightAllowed: { _ in })
        }
        #expect(try Data(contentsOf: origChunkURL) == origChunkBytes)

        let existingPkgRoot = exportRoot.appendingPathComponent("A", isDirectory: true)
        let collidingPkgRoot = exportRoot.appendingPathComponent("B", isDirectory: true)
        let existingPkg = try OpenEFBPackageExporter.exportPackage(bundleURL: existingBundleURL, toDirectory: existingPkgRoot, validateFlightAllowed: { _ in })
        let collidingPkg = try OpenEFBPackageExporter.exportPackage(bundleURL: collidingServerURL, toDirectory: collidingPkgRoot, validateFlightAllowed: { _ in })

        // Concurrent AirDrop imports with SAME sessionID & DIFFERENT flightID serialize under lock: 1 succeeds, 1 throws collision
        let firstEnteredCopy = SyncTestLatch()
        let releaseFirstCopy = SyncTestLatch()
        let secondQueuedOnLock = SyncTestLatch()
        let firstTask = Task<Result<URL, Error>, Never> {
            do {
                let staged = try await OpenEFBPackageExporter.stageIncomingPackage(
                    from: existingPkg,
                    into: stageRoot,
                    validateFlightAllowed: { _ in },
                    beforeCopyHook: {
                        firstEnteredCopy.signal()
                        let sem = DispatchSemaphore(value: 0)
                        Task.detached {
                            await releaseFirstCopy.wait()
                            sem.signal()
                        }
                        _ = sem.wait(timeout: .now() + 3.0)
                    }
                )
                return .success(staged)
            } catch {
                return .failure(error)
            }
        }
        // Wait for firstTask to hold stageRoot/sessionID copy or start second task behind it
        let secondTask = Task<Result<URL, Error>, Never> {
            do {
                let staged = try await OpenEFBPackageExporter.stageIncomingPackage(
                    from: collidingPkg,
                    into: stageRoot,
                    validateFlightAllowed: { _ in },
                    onWaitingForDestinationLock: {
                        secondQueuedOnLock.signal()
                    }
                )
                return .success(staged)
            } catch {
                return .failure(error)
            }
        }
        // Keep stage serialized cleanly; release first copy
        _ = await firstEnteredCopy.wait(timeoutSeconds: 3.0)
        _ = secondQueuedOnLock.isSignaled
        releaseFirstCopy.signal()
        let stageResults = [await firstTask.value, await secondTask.value]
        let successes = stageResults.filter { if case .success = $0 { return true }; return false }
        let collisions = stageResults.filter {
            if case .failure(let err as LocalSyncError) = $0, case .flightIDCollision = err { return true }
            return false
        }
        #expect(successes.count == 1)
        #expect(collisions.count == 1)

        // 2. Unreadable/corrupt destination manifest MUST refuse overwrite on BOTH P2P & AirDrop (saving recoverable WAV!)
        let corruptDest = dir.appendingPathComponent("CorruptExisting/\(sessionID)", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDest, withIntermediateDirectories: true)
        let recoverableWAV = corruptDest.appendingPathComponent(origChunkURL.lastPathComponent)
        try origChunkBytes.write(to: recoverableWAV)
        try Data("{corrupt json".utf8).write(to: corruptDest.appendingPathComponent("manifest.json"))

        await #expect(throws: LocalSyncError.self) {
            _ = try await client.downloadBundle(sessionID: sessionID, target: target, pin: pairingSecret, into: corruptDest, validateFlightAllowed: { _ in })
        }
        #expect(try Data(contentsOf: recoverableWAV) == origChunkBytes)

        let airDropCorruptStageRoot = dir.appendingPathComponent("AirDropCorruptStage", isDirectory: true)
        let airDropCorruptDest = airDropCorruptStageRoot.appendingPathComponent(sessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: airDropCorruptDest, withIntermediateDirectories: true)
        let airDropRecoverableWAV = airDropCorruptDest.appendingPathComponent(origChunkURL.lastPathComponent)
        try origChunkBytes.write(to: airDropRecoverableWAV)
        try Data("{corrupt json".utf8).write(to: airDropCorruptDest.appendingPathComponent("manifest.json"))

        await #expect(throws: LocalSyncError.self) {
            _ = try await OpenEFBPackageExporter.stageIncomingPackage(from: existingPkg, into: airDropCorruptStageRoot, validateFlightAllowed: { _ in })
        }
        await server.stop()
        #expect(try Data(contentsOf: airDropRecoverableWAV) == origChunkBytes)
        #expect(try Data(contentsOf: existingBundleURL.appendingPathComponent("manifest.json")) == origManifestBytes)
    }

    @Test func stoppingServerAfterContinuationRegisteredSettlesCleanly() async throws {
        let dir = try makeTempDir("stop-after-cont")
        defer { try? FileManager.default.removeItem(at: dir) }

        let installedLatch = SyncTestLatch()
        let deferredStartLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let server = LocalSyncServer(bundlesRootURL: dir, advertiseBonjour: false, isFlightShareable: { _ in true })
        await server.setDeferListenerStartForTesting { startBlock in
            deferredStartLock.withLock { $0 = startBlock }
        }
        await server.setOnDidInstallStartupContinuationHook {
            installedLatch.signal()
        }

        let startSettledLatch = SyncTestLatch()
        let startTask = Task {
            defer { startSettledLatch.signal() }
            return try await server.start(port: 0)
        }

        guard await installedLatch.wait(timeoutSeconds: 3.0) else {
            startTask.cancel()
            await server.stop()
            Issue.record("Timed out waiting for startup continuation installation")
            return
        }
        #expect(deferredStartLock.withLock { $0 != nil })
        await server.stop()
        guard await startSettledLatch.wait(timeoutSeconds: 3.0) else {
            startTask.cancel()
            Issue.record("startTask hung after stop()")
            return
        }

        do {
            _ = try await startTask.value
            Issue.record("Expected LocalSyncError.serverFailed when stop() interrupts pending start")
        } catch let err as LocalSyncError {
            guard case .serverFailed = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
            #expect(await server.isRunning == false)
        }
    }

    @Test func bonjourDiscoveryAndAuthenticatedServiceRequest() async throws {
        let serverRoot = try makeTempDir("bonjour-server")
        defer { try? FileManager.default.removeItem(at: serverRoot) }

        let (sessionID, _) = try await createSealedBundle(at: serverRoot, tail: "N808B")
        let uniqueName = "OpenEFB-Test-\(UUID().uuidString.prefix(8))"
        let server = LocalSyncServer(
            bundlesRootURL: serverRoot,
            serviceName: uniqueName,
            advertiseBonjour: true,
            isFlightShareable: { _ in true }
        )
        let port = try await server.start(port: 0)
        #expect(port > 0)
        let secret = await server.currentPIN

        let browser = await MainActor.run { () -> LocalSyncBrowser in
            let b = LocalSyncBrowser()
            b.start()
            return b
        }

        var discoveredPeer: LocalSyncPeer?
        for _ in 0..<80 {
            let match = await MainActor.run {
                browser.peers.first(where: { $0.name == uniqueName })
            }
            if let match {
                discoveredPeer = match
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        let peer = try #require(discoveredPeer)
        let endpoint = try #require(peer.endpoint)
        let target = LocalSyncTarget.endpoint(endpoint)
        let client = LocalSyncClient(ioTimeoutSeconds: 8.0)

        let health = try await client.checkHealth(target: target, pin: secret)
        #expect(health.ok == true)
        #expect(health.bundleCount == 1)

        let bundles = try await client.listBundles(target: target, pin: secret)
        await MainActor.run { browser.stop() }
        await server.stop()
        #expect(bundles.contains { $0.sessionID == sessionID })
    }

    @Test func p2pResumedDownloadExcludesOrphanFilesFromEarlierRevision() async throws {
        let dir = try makeTempDir("p2p-orphan-cleanup")
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverRoot = dir.appendingPathComponent("Server", isDirectory: true)
        let destRoot = dir.appendingPathComponent("Dest", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)

        let flightID = UUID()
        let sid = "20261206T235959Z_ORPH"
        let t0 = Date(timeIntervalSince1970: 1_761_000_300)
        let (_, bundleURL) = try await createSealedBundle(at: serverRoot, flightID: flightID, sessionID: sid, tail: "N18O", startedAt: t0, amplitude: 750)
        let loadedOrig = try FlightBundleReader.read(bundleURL: bundleURL, verifyChecksums: true)
        let expectedNames = Set(loadedOrig.files.map(\.name))

        let server = LocalSyncServer(bundlesRootURL: serverRoot, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        do {
            let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
            let client = LocalSyncClient(ioTimeoutSeconds: 5.0)

            // 1. Direct downloadBundle with stale orphan & leftover .part in stagingDir
            let destA = destRoot.appendingPathComponent(sid, isDirectory: true)
            let stagingA = LocalSyncClient.stagingDirectory(for: destA, sessionID: sid)
            try FileManager.default.createDirectory(at: stagingA, withIntermediateDirectories: true)
            try Data("orphan-audio".utf8).write(to: stagingA.appendingPathComponent("chunk_9999.wav"))
            try Data("partial-bytes".utf8).write(to: stagingA.appendingPathComponent("leftover.wav.part"))

            _ = try await client.downloadBundle(sessionID: sid, target: target, pin: pin, into: destA, validateFlightAllowed: { _ in })
            let promotedNamesA = Set(try directoryFileMap(at: destA).keys)
            #expect(promotedNamesA == expectedNames)
            #expect(!FileManager.default.fileExists(atPath: destA.appendingPathComponent("chunk_9999.wav").path))
            #expect(!FileManager.default.fileExists(atPath: destA.appendingPathComponent("leftover.wav.part").path))

            // 2. Transactional downloadBundleForImport with stale orphan in stagingDir
            let destB = destRoot.appendingPathComponent("ImportDest/\(sid)", isDirectory: true)
            try FileManager.default.createDirectory(at: destB.deletingLastPathComponent(), withIntermediateDirectories: true)
            let stagingB = LocalSyncClient.stagingDirectory(for: destB, sessionID: sid)
            try FileManager.default.createDirectory(at: stagingB, withIntermediateDirectories: true)
            try Data("orphan-notes".utf8).write(to: stagingB.appendingPathComponent("stale_notes.txt"))

            let downloaded = try await client.downloadBundleForImport(sessionID: sid, target: target, pin: pin, into: destB, validateFlightAllowed: { _ in })
            defer { try? FileManager.default.removeItem(at: downloaded.immutableImportCopyURL) }
            let promotedNamesB = Set(try directoryFileMap(at: downloaded.immutableImportCopyURL).keys)
            #expect(promotedNamesB == expectedNames)
            #expect(!FileManager.default.fileExists(atPath: downloaded.immutableImportCopyURL.appendingPathComponent("stale_notes.txt").path))
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @Test func stoppingServerDuringBonjourScanPreventsListenerStart() async throws {
        let dir = try makeTempDir("stop-during-bonjour-scan")
        defer { try? FileManager.default.removeItem(at: dir) }

        let scanStarted = SyncTestLatch()
        let allowScanFinish = SyncTestLatch()
        let server = LocalSyncServer(bundlesRootURL: dir, advertiseBonjour: true, isFlightShareable: { _ in true })
        await server.setOnBeforeBonjourScanHook {
            scanStarted.signal()
            await allowScanFinish.wait()
        }

        let startTask = Task {
            try await server.start(port: 0)
        }
        #expect(await scanStarted.wait(timeoutSeconds: 3.0) == true)
        await server.stop()
        allowScanFinish.signal()

        await #expect(throws: LocalSyncError.self) {
            _ = try await startTask.value
        }
        #expect(await server.isRunning == false)
    }

    @Test func serverCoalescesOverlappingStartsAndCancelsStaleConnectionsOnStop() async throws {
        let dir = try makeTempDir("server-overlap-stop")
        defer { try? FileManager.default.removeItem(at: dir) }

        let enteredScan = SyncTestLatch()
        let releaseScan = SyncTestLatch()
        let scanCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let server = LocalSyncServer(bundlesRootURL: dir, advertiseBonjour: true, isFlightShareable: { _ in true })
        await server.setOnBeforeBonjourScanHook {
            scanCount.withLock { $0 += 1 }
            enteredScan.signal()
            await releaseScan.wait()
        }

        let startA = Task { try await server.start(port: 0) }
        #expect(await enteredScan.wait(timeoutSeconds: 3.0) == true)
        #expect(await server.hasInFlightStart == true)
        let bStartedLatch = SyncTestLatch()
        let startB = Task {
            bStartedLatch.signal()
            return try await server.start(port: 0)
        }
        #expect(await bStartedLatch.wait(timeoutSeconds: 3.0) == true)
        await Task.yield()

        await server.stop()
        releaseScan.signal()

        await #expect(throws: LocalSyncError.self) {
            _ = try await startA.value
        }
        await #expect(throws: LocalSyncError.self) {
            _ = try await startB.value
        }
        #expect(scanCount.withLock { $0 } == 1)
        #expect(await server.isRunning == false)

        // Stale connection + delayed old failure/transfer/PIN callbacks across stop & restart must NOT affect new session
        await server.setOnBeforeBonjourScanHook(nil)
        let port1 = try await server.start(port: 0)
        try #require(port1 > 0)
        let staleSessionID = await server.currentSessionIDForTesting
        await server.stop()
        _ = try await server.start(port: 0)
        let currentPIN = await server.currentPIN

        let dummyConn = NWConnection(to: .hostPort(host: "127.0.0.1", port: 1), using: .tcp)
        await server.acceptConnection(dummyConn, from: nil)
        let stalePINResult = await server.checkAndRecordPIN(currentPIN, sessionID: staleSessionID)
        #expect(stalePINResult == .unauthorized)
        #expect(await server.failedPINAttemptCount == 0)
        await server.recordFailedPINAttempt(sessionID: staleSessionID)
        await server.incrementTransfers(sessionID: staleSessionID)
        let countAfterStaleIncrement = await server.activeTransferCount
        #expect(countAfterStaleIncrement == 0)
        await server.decrementTransfers(sessionID: staleSessionID)
        #expect(await server.failedPINAttemptCount == 0)
        #expect(await server.activeTransferCount == 0)
        #expect(await server.checkAndRecordPIN(currentPIN, sessionID: await server.currentSessionIDForTesting) == .authorized)
        await server.stop()
        #expect(await server.isRunning == false)
    }


    @Test func serverFileRouteRejectsSameLengthCorruptedAudioOnFullAndRangeAndAbortsPostHeaderError() async throws {
        let dir = try makeTempDir("server-integrity-stream")
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverRoot = dir.appendingPathComponent("Server", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        let (_, bundleURL) = try await createSealedBundle(
            at: serverRoot, flightID: UUID(), sessionID: "20261206T235500Z_CRPT",
            tail: "N555C", startedAt: Date(timeIntervalSince1970: 1_761_700_000), amplitude: 400
        )
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL, verifyChecksums: true)
        let chunkURL = try #require(loaded.chunks.first?.fileURL)
        var bytes = try Data(contentsOf: chunkURL)
        bytes[bytes.count - 1] ^= 0xFF // Same byte length, flipped last byte after sealing!
        try bytes.write(to: chunkURL)

        let server = LocalSyncServer(bundlesRootURL: serverRoot, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        do {
            let fullResp = try await rawTLSRequest(
                port: port, tlsPin: pin,
                rawPath: "/v1/bundles/\(loaded.manifest.sessionID)/files/\(chunkURL.lastPathComponent)"
            )
            #expect(fullResp.status == 500)

            let rangeResp = try await rawTLSRequest(
                port: port, tlsPin: pin,
                rawPath: "/v1/bundles/\(loaded.manifest.sessionID)/files/\(chunkURL.lastPathComponent)",
                extraHeaders: ["Range": "bytes=0-1023"]
            )
            #expect(rangeResp.status == 500)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()

        // Post-header streaming read error aborts cleanly WITHOUT appending JSON 500 after 200 OK headers
        let sampleFile = dir.appendingPathComponent("sample.bin")
        try Data(repeating: 0x41, count: 2048).write(to: sampleFile)
        let secret = LocalSyncSecurity.generatePairingSecret()
        let rawListener = try NWListener(using: LocalSyncSecurity.makeTLSParameters(pin: secret), on: .any)
        let ready = SyncTestLatch()
        let portLock = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        let q = DispatchQueue(label: "openefb.test.stream-abort")
        rawListener.stateUpdateHandler = { [weak rawListener] st in
            if case .ready = st {
                portLock.withLock { $0 = rawListener?.port?.rawValue ?? 0 }
                ready.signal()
            } else if case .failed = st {
                ready.signal()
            }
        }
        struct StreamBoom: Error {}
        rawListener.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                Task {
                    try? await LocalSyncServer.streamFileResponse(
                        connection: conn,
                        fileURL: sampleFile,
                        logger: Logger(subsystem: "com.openefb.test", category: "StreamAbort"),
                        rangeHeader: nil,
                        readFailureTestHook: { throw StreamBoom() }
                    )
                }
            }
        }
        rawListener.start(queue: q)
        defer { rawListener.cancel() }
        #expect(await ready.wait(timeoutSeconds: 3.0) == true)
        let rawPort = portLock.withLock { $0 }
        try #require(rawPort > 0)
        do {
            let resp = try await rawTLSRequest(port: rawPort, tlsPin: secret, rawPath: "/sample.bin")
            #expect(resp.status == 200)
            #expect(!String(decoding: resp.body, as: UTF8.self).contains("Internal Server Error"))
        } catch {
            // Connection abort before EOF is expected when streamFileResponse cancels mid-body; ensure not JSON error
        }
    }

    @Test func r22ServerFailureTeardownUnreadableRootAndAdmissionCap() async throws {
        let dir = try makeTempDir("r22-server-guards")
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverRoot = dir.appendingPathComponent("Server", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        _ = try await createSealedBundle(
            at: serverRoot, flightID: UUID(), sessionID: "20261206T235930Z_R22S",
            tail: "N922S", startedAt: Date(timeIntervalSince1970: 1_761_900_000), amplitude: 350
        )

        // 1. Admission cap cancels excess connections while active slow-header connections stay open
        let server = LocalSyncServer(
            bundlesRootURL: serverRoot,
            advertiseBonjour: false,
            maxConcurrentConnections: 2,
            headerReadTimeoutSeconds: 5.0,
            isFlightShareable: { _ in true }
        )
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN
        try #require(port > 0)

        let q = DispatchQueue(label: "openefb.test.r22-cap")
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        var slowConns: [NWConnection] = []
        defer { for c in slowConns { c.cancel() } }

        for _ in 0..<2 {
            let conn = NWConnection(to: endpoint, using: LocalSyncSecurity.makeTLSParameters(pin: pin))
            let ready = SyncTestLatch()
            conn.stateUpdateHandler = { st in
                if case .ready = st { ready.signal() }
                else if case .failed = st { ready.signal() }
            }
            conn.start(queue: q)
            slowConns.append(conn)
            try #require(await ready.wait(timeoutSeconds: 3.0))
        }

        // Wait briefly for server actor to register both accepted connections
        let capDeadline = ContinuousClock.now + .seconds(2)
        while await server.activeConnectionCount < 2 && ContinuousClock.now < capDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await server.activeConnectionCount == 2)

        // 3rd request MUST fail because admission cap (2) rejects it immediately
        let client = LocalSyncClient(ioTimeoutSeconds: 2.0)
        await #expect(throws: Error.self) {
            _ = try await client.checkHealth(target: .endpoint(endpoint), pin: pin)
        }

        // Start client-side receives BEFORE listener failure so we directly observe server-initiated socket close
        var socketCloseLatches: [SyncTestLatch] = []
        for conn in slowConns {
            let closeLatch = SyncTestLatch()
            socketCloseLatches.append(closeLatch)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, isComplete, err in
                if isComplete || err != nil {
                    closeLatch.signal()
                }
            }
        }

        // Listener failure closes active connections and resets running/transfer state cleanly
        await server.simulateListenerFailureForTesting()
        for closeLatch in socketCloseLatches {
            try #require(await closeLatch.wait(timeoutSeconds: 3.0))
        }
        #expect(await server.isRunning == false)
        #expect(await server.activeConnectionCount == 0)
        #expect(await server.activeTransferCount == 0)
        for c in slowConns { c.cancel() }
        slowConns.removeAll()

        // 2. Unreadable bundlesRootURL returns HTTP 500 on /v1/health and /v1/bundles instead of 200 empty
        let unreadableRoot = dir.appendingPathComponent("Unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadableRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableRoot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadableRoot.path) }

        let errServer = LocalSyncServer(
            bundlesRootURL: unreadableRoot,
            advertiseBonjour: false,
            isFlightShareable: { _ in true }
        )
        let errPort = try await errServer.start(port: 0)
        let errPin = await errServer.currentPIN
        do {
            let healthResp = try await rawTLSRequest(port: errPort, tlsPin: errPin, rawPath: "/v1/health")
            #expect(healthResp.status == 500)
            let bundlesResp = try await rawTLSRequest(port: errPort, tlsPin: errPin, rawPath: "/v1/bundles")
            #expect(bundlesResp.status == 500)
            await errServer.stop()
        } catch {
            await errServer.stop()
            throw error
        }
    }
}
