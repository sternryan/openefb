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
struct LocalSyncTransportTests {
    @Test func ephemeralSecretTLSServerPathDefenseRangeCodesAndResumeFlow() async throws {
        let serverRoot = try makeTempDir("server-root")
        let clientRoot = try makeTempDir("client-root")
        let secretOutside = serverRoot.deletingLastPathComponent().appendingPathComponent("secret-outside-\(UUID().uuidString).txt")
        try "TOP_SECRET".data(using: .utf8)!.write(to: secretOutside)
        defer {
            try? FileManager.default.removeItem(at: serverRoot)
            try? FileManager.default.removeItem(at: clientRoot)
            try? FileManager.default.removeItem(at: secretOutside)
        }

        // Ephemeral 128-bit secret is generated automatically and rotates on restart
        let server = LocalSyncServer(bundlesRootURL: serverRoot, advertiseBonjour: false, maxFailedPINAttempts: 5, isFlightShareable: { _ in true })
        let firstPort = try await server.start(port: 0)
        let secret1 = await server.currentPIN
        #expect(LocalSyncSecurity.normalizePairingSecret(secret1).count == 26)
        await server.stop()
        let port = try await server.start(port: 0)
        let pairingSecret = await server.currentPIN
        #expect(pairingSecret != secret1)
        #expect(port > 0 && firstPort > 0)

        let (sessionID, bundleURL) = try await createSealedBundle(at: serverRoot)
        let (unsealedID, unsealedURL) = try await createSealedBundle(
            at: serverRoot,
            startedAt: Date(timeIntervalSince1970: 1_760_400_500),
            sealBundle: false
        )
        let unsealedLoaded = try FlightBundleReader.read(bundleURL: unsealedURL, verifyChecksums: false)
        let unsealedChunkName = try #require(unsealedLoaded.chunks.first?.fileName)
        try Data("orphan-part".utf8).write(to: bundleURL.appendingPathComponent("extra.wav.part"))

        let symlinkURL = bundleURL.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: secretOutside)

        let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        let client = LocalSyncClient(ioTimeoutSeconds: 5.0)

        #expect(LocalSyncSecurity.parseHostPortEndpoint("192.168.1.50:8444") != nil)
        await #expect(throws: LocalSyncError.self) {
            _ = try await client.checkHealth(baseURL: URL(string: "http://127.0.0.1:\(port)")!, pin: pairingSecret)
        }

        // Wrong high-entropy secret fails TLS handshake
        await #expect(throws: LocalSyncError.self) {
            _ = try await client.checkHealth(target: target, pin: LocalSyncSecurity.generatePairingSecret())
        }

        // Self-verify our cleartext probe detects fragmented "HTTP/1.1 " + "200 OK" responses cleanly
        let fragListener = try NWListener(using: .tcp, on: .any)
        let fragReady = SyncTestLatch()
        let fragPortLock = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        let fragQueue = DispatchQueue(label: "openefb.test.frag-200")
        fragListener.stateUpdateHandler = { [weak fragListener] state in
            switch state {
            case .ready:
                fragPortLock.withLock { $0 = fragListener?.port?.rawValue ?? 0 }
                fragReady.signal()
            case .failed, .cancelled:
                fragReady.signal()
            default:
                break
            }
        }
        fragListener.newConnectionHandler = { conn in
            conn.start(queue: fragQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, _, _ in
                conn.send(content: Data("HTTP/1.1 ".utf8), completion: .contentProcessed { _ in
                    fragQueue.asyncAfter(deadline: .now() + 0.02) {
                        conn.send(content: Data("200 OK\r\nContent-Length: 2\r\n\r\nOK".utf8), contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in
                            conn.cancel()
                        })
                    }
                })
            }
        }
        fragListener.start(queue: fragQueue)
        await fragReady.wait()
        let fragRawReq = "GET /v1/health HTTP/1.1\r\nHost: openefb.local\r\n\r\n"
        #expect(await probeCleartextHTTP200(port: fragPortLock.withLock { $0 }, rawRequest: fragRawReq) == true)
        fragListener.cancel()

        // Real started cleartext TCP connection to TLS-PSK LocalSyncServer MUST NEVER return HTTP 200
        let authRawReq = "GET /v1/health HTTP/1.1\r\nHost: openefb.local\r\n\(LocalSyncConstants.pinHeader): \(LocalSyncSecurity.normalizePairingSecret(pairingSecret))\r\n\r\n"
        #expect(await probeCleartextHTTP200(port: port, rawRequest: authRawReq) == false)

        // Valid TLS + mismatched HTTP header returns 401
        let wrongHdr = try await rawTLSRequest(port: port, tlsPin: pairingSecret, headerPin: LocalSyncSecurity.generatePairingSecret(), rawPath: "/v1/bundles")
        #expect(wrongHdr.status == 401)

        // Normalized case/hyphen secret succeeds
        let compactSecret = pairingSecret.lowercased().replacingOccurrences(of: "-", with: "")
        #expect((try await client.checkHealth(target: target, pin: compactSecret)).ok == true)

        // Non-GET -> 405
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, method: "POST", rawPath: "/v1/health")).status == 405)

        // Unsealed recording & unlisted .part file -> 404
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, rawPath: "/v1/bundles/\(unsealedID)/manifest")).status == 404)
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, rawPath: "/v1/bundles/\(unsealedID)/files/\(unsealedChunkName)")).status == 404)
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, rawPath: "/v1/bundles/\(sessionID)/files/extra.wav.part")).status == 404)

        // Path traversal & symlink escape -> 400
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, rawPath: "/v1/bundles/\(sessionID)/files/%2e%2e%2fsecret.txt")).status == 400)
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, rawPath: "/v1/bundles/\(sessionID)/files/sub/../manifest.json")).status == 400)
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, rawPath: "/v1/bundles/\(sessionID)/files/escape.txt")).status == 400)

        // Missing file -> 404, bad Range -> 416
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, rawPath: "/v1/bundles/\(sessionID)/files/does_not_exist.wav")).status == 404)

        let manifest = try await client.fetchManifest(sessionID: sessionID, from: target, pin: pairingSecret)
        let chunkEntry = try #require(manifest.files.first { $0.name.hasSuffix(".wav") })
        #expect((try await rawTLSRequest(port: port, tlsPin: pairingSecret, rawPath: "/v1/bundles/\(sessionID)/files/\(chunkEntry.name)", extraHeaders: ["Range": "bytes=\(chunkEntry.bytes + 500)-"])).status == 416)

        // Partial .part resume via TLS-PSK asserts outgoing Range, 206, Content-Range, suffix bytes
        let fullData = try Data(contentsOf: bundleURL.appendingPathComponent(chunkEntry.name))
        let partialBytes = max(128, fullData.count / 3)
        let destBundleDir = clientRoot.appendingPathComponent(sessionID, isDirectory: true)
        let stagingDir = LocalSyncClient.stagingDirectory(for: destBundleDir, sessionID: sessionID)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try fullData.prefix(partialBytes).write(to: stagingDir.appendingPathComponent("\(chunkEntry.name).part"))
        try FileManager.default.removeItem(at: symlinkURL)

        let recordedTransfers = OSAllocatedUnfairLock<[LocalSyncFileTransferRecord]>(initialState: [])
        let downloaded = try await client.downloadBundle(
            sessionID: sessionID,
            target: target,
            pin: pairingSecret,
            into: destBundleDir,
            validateFlightAllowed: { _ in },
                onFileTransfer: { record in recordedTransfers.withLock { $0.append(record) } }
        )

        let chunkTransfer = try #require(recordedTransfers.withLock { $0.first { $0.fileName == chunkEntry.name } })
        #expect(chunkTransfer.requestedRangeHeader == "bytes=\(partialBytes)-")
        #expect(chunkTransfer.statusCode == 206)
        #expect(chunkTransfer.responseContentRange == "bytes \(partialBytes)-\(fullData.count - 1)/\(fullData.count)")
        #expect(chunkTransfer.bytesReceivedFromNetwork == Int64(fullData.count - partialBytes))
        #expect(downloaded.manifest.sessionID == sessionID)
        #expect(!downloaded.chunks.isEmpty)
        for chunk in downloaded.chunks {
            #expect(chunk.fileURL.deletingLastPathComponent().standardizedFileURL.path == destBundleDir.standardizedFileURL.path)
            #expect(FileManager.default.fileExists(atPath: chunk.fileURL.path))
            #expect((try Data(contentsOf: chunk.fileURL)).count == Int(chunk.bytes))
        }
        #expect(try Data(contentsOf: destBundleDir.appendingPathComponent(chunkEntry.name)) == fullData)

        // Concurrent overlapping P2P downloads into a shared destination serialize safely without stray .part files
        let sharedConcurrentDest = clientRoot.appendingPathComponent("concurrent-\(sessionID)", isDirectory: true)
        let concurrentResults = try await withThrowingTaskGroup(of: LoadedFlightBundle.self) { group in
            group.addTask {
                try await client.downloadBundle(sessionID: sessionID, target: target, pin: pairingSecret, into: sharedConcurrentDest, validateFlightAllowed: { _ in })
            }
            group.addTask {
                try await client.downloadBundle(sessionID: sessionID, target: target, pin: pairingSecret, into: sharedConcurrentDest, validateFlightAllowed: { _ in })
            }
            var outs: [LoadedFlightBundle] = []
            for try await b in group { outs.append(b) }
            return outs
        }
        #expect(concurrentResults.count == 2)
        let promotedFiles = try FileManager.default.contentsOfDirectory(atPath: sharedConcurrentDest.path)
        #expect(promotedFiles.allSatisfy { !$0.hasSuffix(".part") })
        _ = try FlightBundleReader.read(bundleURL: sharedConcurrentDest, verifyChecksums: true)

        // Concurrent overlapping P2P downloads of the SAME sessionID into TWO sibling destinations must stay isolated
        let siblingA = clientRoot.appendingPathComponent("siblingA", isDirectory: true).appendingPathComponent(sessionID, isDirectory: true)
        let siblingB = clientRoot.appendingPathComponent("siblingB", isDirectory: true).appendingPathComponent(sessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: siblingA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingB.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Use sibling directories sharing the exact same parent directory as well
        let flatSiblingA = clientRoot.appendingPathComponent("flat-A-\(sessionID)", isDirectory: true)
        let flatSiblingB = clientRoot.appendingPathComponent("flat-B-\(sessionID)", isDirectory: true)
        let siblingResults = try await withThrowingTaskGroup(of: (dest: URL, bundle: LoadedFlightBundle).self) { group in
            group.addTask {
                (flatSiblingA, try await client.downloadBundle(sessionID: sessionID, target: target, pin: pairingSecret, into: flatSiblingA, validateFlightAllowed: { _ in }))
            }
            group.addTask {
                (flatSiblingB, try await client.downloadBundle(sessionID: sessionID, target: target, pin: pairingSecret, into: flatSiblingB, validateFlightAllowed: { _ in }))
            }
            var outs: [(dest: URL, bundle: LoadedFlightBundle)] = []
            for try await pair in group { outs.append(pair) }
            return outs
        }
        #expect(siblingResults.count == 2)
        for pair in siblingResults {
            #expect(pair.bundle.directoryURL.standardizedFileURL.path == pair.dest.standardizedFileURL.path)
            for chunk in pair.bundle.chunks {
                #expect(chunk.fileURL.deletingLastPathComponent().standardizedFileURL.path == pair.dest.standardizedFileURL.path)
                #expect(FileManager.default.fileExists(atPath: chunk.fileURL.path))
                #expect((try Data(contentsOf: chunk.fileURL)).count == Int(chunk.bytes))
            }
        }
        await server.stop()
        _ = try FlightBundleReader.read(bundleURL: flatSiblingA, verifyChecksums: true)
        _ = try FlightBundleReader.read(bundleURL: flatSiblingB, verifyChecksums: true)
    }

    @Test func connectedStallsTimeoutAndFastCancellationVerifyBeforeIdleTimer() async throws {
        let secret = LocalSyncSecurity.generatePairingSecret()
        let stallListener = try NWListener(using: LocalSyncSecurity.makeTLSParameters(pin: secret), on: .any)
        let readyLatch = SyncTestLatch()
        let portLock = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        let q = DispatchQueue(label: "openefb.test.tls-stall")
        let heldConnections = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])

        stallListener.stateUpdateHandler = { [weak stallListener] state in
            switch state {
            case .ready:
                portLock.withLock { $0 = stallListener?.port?.rawValue ?? 0 }
                readyLatch.signal()
            case .failed, .cancelled:
                readyLatch.signal()
            default:
                break
            }
        }
        let requestReceivedLatchLock = OSAllocatedUnfairLock<SyncTestLatch?>(initialState: nil)
        stallListener.newConnectionHandler = { conn in
            heldConnections.withLock { $0.append(conn) }
            conn.start(queue: q)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                if let data, !data.isEmpty {
                    requestReceivedLatchLock.withLock { $0 }?.signal()
                }
            }
        }
        stallListener.start(queue: q)
        defer {
            heldConnections.withLock { for c in $0 { c.cancel() }; $0.removeAll() }
            stallListener.cancel()
        }
        #expect(await readyLatch.wait(timeoutSeconds: 3.0) == true)

        let port = portLock.withLock { $0 }
        try #require(port > 0)
        let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        let shortTimeoutClient = LocalSyncClient(ioTimeoutSeconds: 0.35)

        await #expect(throws: LocalSyncError.networkTimeout) {
            _ = try await shortTimeoutClient.checkHealth(target: target, pin: secret)
        }

        // Assert task cancellation completes WELL BEFORE the 10-second idle timer after request reaches peer
        let reqLatch = SyncTestLatch()
        requestReceivedLatchLock.withLock { $0 = reqLatch }
        let longTimeoutClient = LocalSyncClient(ioTimeoutSeconds: 10.0)
        let cancellableTask = Task {
            try await longTimeoutClient.checkHealth(target: target, pin: secret)
        }
        #expect(await reqLatch.wait(timeoutSeconds: 3.0) == true)
        let cancelStart = ContinuousClock.now
        cancellableTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancellableTask.value
        }
        let elapsed = ContinuousClock.now - cancelStart
        #expect(elapsed < .seconds(2))

        // Mid-body stall also times out cleanly
        let midStallListener = try NWListener(using: LocalSyncSecurity.makeTLSParameters(pin: secret), on: .any)
        let midReady = SyncTestLatch()
        let midPortLock = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        midStallListener.stateUpdateHandler = { [weak midStallListener] state in
            switch state {
            case .ready:
                midPortLock.withLock { $0 = midStallListener?.port?.rawValue ?? 0 }
                midReady.signal()
            case .failed, .cancelled:
                midReady.signal()
            default:
                break
            }
        }
        midStallListener.newConnectionHandler = { conn in
            heldConnections.withLock { $0.append(conn) }
            conn.start(queue: q)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let partial = Data("HTTP/1.1 200 OK\r\nContent-Length: 512\r\nConnection: close\r\n\r\n{\"ok\":true".utf8)
                conn.send(content: partial, completion: .contentProcessed { _ in })
            }
        }
        midStallListener.start(queue: q)
        defer { midStallListener.cancel() }
        #expect(await midReady.wait(timeoutSeconds: 3.0) == true)
        let midPort = midPortLock.withLock { $0 }
        try #require(midPort > 0)

        let midTarget = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: midPortLock.withLock { $0 })!))
        await #expect(throws: LocalSyncError.networkTimeout) {
            _ = try await shortTimeoutClient.checkHealth(target: midTarget, pin: secret)
        }
    }

    @Test func negativeContentLengthBoundedResponsesAndSecretLockoutWork() async throws {
        let dir = try makeTempDir("bounds-lockout")
        defer { try? FileManager.default.removeItem(at: dir) }

        let secret = LocalSyncSecurity.generatePairingSecret()
        let badLenListener = try NWListener(using: LocalSyncSecurity.makeTLSParameters(pin: secret), on: .any)
        let readyLatch = SyncTestLatch()
        let portLock = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        let q = DispatchQueue(label: "openefb.test.neg-len")

        badLenListener.stateUpdateHandler = { [weak badLenListener] state in
            switch state {
            case .ready:
                portLock.withLock { $0 = badLenListener?.port?.rawValue ?? 0 }
                readyLatch.signal()
            case .failed, .cancelled:
                readyLatch.signal()
            default:
                break
            }
        }
        badLenListener.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let badResp = Data("HTTP/1.1 200 OK\r\nContent-Length: -5\r\nConnection: close\r\n\r\n{\"ok\":true,\"schema_version\":1,\"bundle_count\":0}".utf8)
                conn.send(content: badResp, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        badLenListener.start(queue: q)
        defer { badLenListener.cancel() }
        await readyLatch.wait()

        let client = LocalSyncClient(ioTimeoutSeconds: 5.0)
        let badTarget = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: portLock.withLock { $0 })!))
        // Negative Content-Length on an otherwise valid 200 health JSON body MUST fail specifically with httpError(200, ...)
        do {
            _ = try await client.checkHealth(target: badTarget, pin: secret)
            Issue.record("Expected LocalSyncError.httpError for negative Content-Length")
        } catch let syncErr as LocalSyncError {
            guard case .httpError(let code, let detail) = syncErr else {
                Issue.record("Expected .httpError for negative Content-Length, got \(syncErr)")
                return
            }
            #expect(code == 200)
            #expect(detail.contains("Content-Length"))
        }

        // Bounded URLSession metadata & file streaming with valid JSON and valid SHA-256 digests
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubSyncURLProtocol.self]
        let stubBase = URL(string: "http://127.0.0.1:9999")!
        let metaBoundedClient = LocalSyncClient(session: URLSession(configuration: cfg), maxMetadataBytes: 128, allowInsecureURLForTesting: true)
        let bigValidHealth = LocalSyncHealthResponse(ok: true, schemaVersion: 1, bundleCount: 42)
        let paddedHealthData = try JSONEncoder().encode(bigValidHealth) + Data(repeating: 0x20, count: 256)
        StubSyncURLProtocol.handler = { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, paddedHealthData)
        }
        do {
            _ = try await metaBoundedClient.checkHealth(baseURL: stubBase, pin: secret)
            Issue.record("Expected responseTooLarge on oversized metadata")
        } catch let syncErr as LocalSyncError {
            guard case .responseTooLarge = syncErr else {
                Issue.record("Expected .responseTooLarge, got \(syncErr)")
                return
            }
        }

        let declaredManifest = BundleManifestV1(
            schemaVersion: 1, flightID: UUID(), sessionID: "bound-sess", source: .iphone,
            startedAtUTC: "2026-12-06T20:00:00Z", endedAtUTC: "2026-12-06T20:01:00Z",
            timeTrusted: true, hasGPS: false, aircraftTail: nil, sealed: true
        )
        let oversizedFileData = try JSONEncoder().encode(declaredManifest)
        let actualDigest = SHA256.hash(data: oversizedFileData).map { String(format: "%02x", $0) }.joined()
        let manifestPayload = LocalSyncManifestPayload(
            manifest: declaredManifest,
            files: [BundleFileEntry(name: "manifest.json", bytes: 4, sha256: actualDigest)]
        )
        let manifestPayloadData = try JSONEncoder().encode(manifestPayload)
        let fileBoundedClient = LocalSyncClient(session: URLSession(configuration: cfg), maxMetadataBytes: 4096, allowInsecureURLForTesting: true)
        StubSyncURLProtocol.handler = { req in
            if req.url?.path.hasSuffix("/manifest") == true {
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, manifestPayloadData)
            }
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, oversizedFileData)
        }
        let targetDir = dir.appendingPathComponent("bounded-target", isDirectory: true)
        do {
            _ = try await fileBoundedClient.downloadBundle(sessionID: "bound-sess", from: stubBase, pin: secret, into: targetDir, validateFlightAllowed: { _ in })
            Issue.record("Expected responseTooLarge on oversized file stream")
        } catch let syncErr as LocalSyncError {
            guard case .responseTooLarge = syncErr else {
                Issue.record("Expected .responseTooLarge on file, got \(syncErr)")
                return
            }
        }
        StubSyncURLProtocol.handler = nil

        // Host-wide failed handshake lockout across connections: prove valid PIN succeeds BEFORE and AFTER 4 bad attempts (threshold - 1)!
        let server = LocalSyncServer(bundlesRootURL: dir, pin: secret, advertiseBonjour: false, maxFailedPINAttempts: 5, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        #expect((try await client.checkHealth(target: target, pin: secret)).ok == true)

        // 4 failed PIN attempts (< threshold 5) MUST still allow a subsequent valid PIN AND reset the counter to 0
        for _ in 0..<4 {
            await #expect(throws: (any Error).self) {
                _ = try await client.checkHealth(target: target, pin: LocalSyncSecurity.generatePairingSecret())
            }
        }
        #expect(await server.failedPINAttemptCount == 4)
        #expect(await server.isRunning == true)
        #expect((try await client.checkHealth(target: target, pin: secret)).ok == true)
        #expect(await server.failedPINAttemptCount == 0)

        // Verify counter actually reset: 4 more failed attempts leave count == 4 and server NOT locked out yet!
        for _ in 0..<4 {
            await #expect(throws: (any Error).self) {
                _ = try await client.checkHealth(target: target, pin: LocalSyncSecurity.generatePairingSecret())
            }
        }
        #expect(await server.failedPINAttemptCount == 4)
        #expect(await server.isRunning == true)

        // 5th fresh failed attempt triggers lockout while listener remains running
        await #expect(throws: (any Error).self) {
            _ = try await client.checkHealth(target: target, pin: LocalSyncSecurity.generatePairingSecret())
        }
        #expect(await server.failedPINAttemptCount >= 5)
        let lockedOutCheck = await server.checkAndRecordPIN(secret)
        #expect(lockedOutCheck == .lockedOut)
        #expect(await server.isRunning == true)
        await #expect(throws: (any Error).self) {
            _ = try await client.checkHealth(target: target, pin: secret)
        }
        await server.stop()
    }

    @Test func downloadCancellationInFinalProgressPreservesDestinationAndValidatesSizesAndRanges() async throws {
        let dir = try makeTempDir("cancel-final-progress-and-sizes")
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverRoot = dir.appendingPathComponent("Server", isDirectory: true)
        let dest = dir.appendingPathComponent("Dest/20261206T235959Z_CANC", isDirectory: true)
        let existingSrc = dir.appendingPathComponent("ExistingSrc", isDirectory: true)
        for d in [serverRoot, dest.deletingLastPathComponent(), existingSrc] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let flightID = UUID()
        let sid = "20261206T235959Z_CANC"
        let t0 = Date(timeIntervalSince1970: 1_761_000_500)
        let (_, incoming) = try await createSealedBundle(at: serverRoot, flightID: flightID, sessionID: sid, tail: "N19C", startedAt: t0, amplitude: 1400)
        let (_, existing) = try await createSealedBundle(at: existingSrc, flightID: flightID, sessionID: sid, tail: "N19C", startedAt: t0.addingTimeInterval(10), amplitude: 200)
        try FileManager.default.copyItem(at: existing, to: dest)
        let existingMap = try directoryFileMap(at: dest)

        let server = LocalSyncServer(bundlesRootURL: serverRoot, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        do {
            let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
            let client = LocalSyncClient(ioTimeoutSeconds: 5.0)

            // 1. Cancel inside final onProgress callback (gated until task handle stored) -> throws CancellationError & keeps dest intact!
            let totalFiles = try FlightBundleReader.read(bundleURL: incoming, verifyChecksums: false).files.count
            let taskLock = OSAllocatedUnfairLock<(task: Task<LoadedFlightBundle, Error>?, didCancel: Bool)>(initialState: (nil, false))
            let taskStoredLatch = SyncTestLatch()
            let dlTask = Task<LoadedFlightBundle, Error> {
                _ = await taskStoredLatch.wait(timeoutSeconds: 3.0)
                return try await client.downloadBundle(
                    sessionID: sid,
                    target: target,
                    pin: pin,
                    into: dest,
                    validateFlightAllowed: { _ in },
                    onProgress: { progress in
                        if progress.completedFiles == totalFiles {
                            let targetTask = taskLock.withLock { s -> Task<LoadedFlightBundle, Error>? in
                                s.didCancel = true
                                return s.task
                            }
                            targetTask?.cancel()
                        }
                    }
                )
            }
            taskLock.withLock { $0.task = dlTask }
            taskStoredLatch.signal()
            await #expect(throws: CancellationError.self) {
                _ = try await dlTask.value
            }
            #expect(taskLock.withLock { $0.didCancel } == true)
            #expect(try directoryFileMap(at: dest) == existingMap)

            // 2. Client rejects file shorter than declared entry.bytes using real verified bundle payload with inflated manifest entry.bytes
            let loadedIncoming = try FlightBundleReader.read(bundleURL: incoming, verifyChecksums: true)
            let inflatedFiles = loadedIncoming.files.map { entry in
                entry.name == "manifest.json"
                    ? BundleFileEntry(name: entry.name, bytes: entry.bytes + 25, sha256: entry.sha256)
                    : entry
            }
            let inflatedPayloadData = try JSONEncoder().encode(LocalSyncManifestPayload(manifest: loadedIncoming.manifest, files: inflatedFiles))

            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [StubSyncURLProtocol.self]
            let stubClient = LocalSyncClient(session: URLSession(configuration: cfg), maxMetadataBytes: 4096, allowInsecureURLForTesting: true)
            let stubBase = URL(string: "http://127.0.0.1:9999")!
            StubSyncURLProtocol.handler = { req in
                guard let url = req.url else { throw URLError(.badURL) }
                if url.path.hasSuffix("/manifest") {
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, inflatedPayloadData)
                }
                let data = try Data(contentsOf: incoming.appendingPathComponent(url.lastPathComponent))
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            defer { StubSyncURLProtocol.handler = nil }
            do {
                _ = try await stubClient.downloadBundle(sessionID: sid, from: stubBase, pin: pin, into: dest, validateFlightAllowed: { _ in })
                Issue.record("Expected LocalSyncError.httpError for size mismatch")
            } catch let syncErr as LocalSyncError {
                guard case .httpError(_, let detail) = syncErr else {
                    Issue.record("Expected .httpError size mismatch, got \(syncErr)")
                    return
                }
                #expect(detail.contains("size mismatch"))
            }
            StubSyncURLProtocol.handler = nil
            #expect(try directoryFileMap(at: dest) == existingMap)

            // Truncated metadata EOF on NWConnection
            let eofSecret = LocalSyncSecurity.generatePairingSecret()
            let eofListener = try NWListener(using: LocalSyncSecurity.makeTLSParameters(pin: eofSecret), on: .any)
            let eofReady = SyncTestLatch()
            let eofPortLock = OSAllocatedUnfairLock<UInt16>(initialState: 0)
            let q = DispatchQueue(label: "openefb.test.trunc-eof")
            eofListener.stateUpdateHandler = { [weak eofListener] state in
                switch state {
                case .ready:
                    eofPortLock.withLock { $0 = eofListener?.port?.rawValue ?? 0 }
                    eofReady.signal()
                case .failed, .cancelled:
                    eofReady.signal()
                default: break
                }
            }
            eofListener.newConnectionHandler = { conn in
                conn.start(queue: q)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                    let truncated = Data("HTTP/1.1 200 OK\r\nContent-Length: 200\r\nConnection: close\r\n\r\n{\"ok\":true,\"schema_version\":1,\"bundle_count\":0}".utf8)
                    conn.send(content: truncated, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
            eofListener.start(queue: q)
            defer { eofListener.cancel() }
            #expect(await eofReady.wait(timeoutSeconds: 3.0) == true)
            let eofPort = eofPortLock.withLock { $0 }
            try #require(eofPort > 0)
            let eofTarget = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: eofPort)!))
            do {
                _ = try await client.checkHealth(target: eofTarget, pin: eofSecret)
                Issue.record("Expected LocalSyncError.httpError for truncated metadata")
            } catch let syncErr as LocalSyncError {
                guard case .httpError(_, let detail) = syncErr else {
                    Issue.record("Expected .httpError truncated response, got \(syncErr)")
                    return
                }
                #expect(detail.contains("Truncated HTTP metadata"))
            }
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }


    @Test func transportRejectsShortRangeEndTrailingBytesHeaderOverflowAndCancelsQueuedLock() async throws {
        let dir = try makeTempDir("client-r20-edges")
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcRoot = dir.appendingPathComponent("Src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcRoot, withIntermediateDirectories: true)
        let flightID = UUID()
        let sessionID = "20261206T235000Z_EDGE"
        let t0 = Date(timeIntervalSince1970: 1_761_300_000)
        let (_, bundleURL) = try await createSealedBundle(at: srcRoot, flightID: flightID, sessionID: sessionID, tail: "N717E", startedAt: t0, amplitude: 450)
        let loaded = try FlightBundleReader.read(bundleURL: bundleURL, verifyChecksums: true)
        let chunkEntry = try #require(loaded.chunks.first)
        let payload = LocalSyncManifestPayload(manifest: loaded.manifest, files: loaded.files)
        let payloadData = try JSONEncoder().encode(payload)
        let secret = LocalSyncSecurity.generatePairingSecret()

        // 1. AsyncDestinationLock cancellation exits cleanly while owner STILL holds lock (bounded completion wait)
        let lockTarget = dir.appendingPathComponent("LockTarget", isDirectory: true)
        let lockLease = try await AsyncDestinationLock.shared.acquire(for: lockTarget)
        var ownerReleased = false
        defer {
            if !ownerReleased {
                Task { await AsyncDestinationLock.shared.release(lockLease) }
            }
        }
        let queuedLatch = SyncTestLatch()
        let cancelCompletedLatch = SyncTestLatch()
        let queuedTask = Task<Error?, Never> {
            defer { cancelCompletedLatch.signal() }
            do {
                let l = try await AsyncDestinationLock.shared.acquire(for: lockTarget) {
                    queuedLatch.signal()
                }
                await AsyncDestinationLock.shared.release(l)
                return nil
            } catch {
                return error
            }
        }
        try #require(await queuedLatch.wait(timeoutSeconds: 3.0))
        queuedTask.cancel()
        let cancelledBeforeRelease = await cancelCompletedLatch.wait(timeoutSeconds: 3.0)
        await AsyncDestinationLock.shared.release(lockLease)
        ownerReleased = true
        try #require(cancelledBeforeRelease)
        let queuedErr = await queuedTask.value
        #expect(queuedErr is CancellationError)

        // 2. HTTP 206 with parsedRange.end < expectedTotalBytes - 1 (no Content-Length) fails cleanly
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubSyncURLProtocol.self]
        let stubClient = LocalSyncClient(session: URLSession(configuration: cfg), allowInsecureURLForTesting: true)
        let stubBase = URL(string: "http://127.0.0.1:9998")!
        let shortRangeDest = dir.appendingPathComponent("ShortRangeDest", isDirectory: true)
        let cacheDir = LocalSyncClient.stagingDirectory(for: shortRangeDest, sessionID: sessionID)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let fullChunkBytes = try Data(contentsOf: chunkEntry.fileURL)
        try fullChunkBytes.prefix(1024).write(to: cacheDir.appendingPathComponent(chunkEntry.fileURL.lastPathComponent + ".part"))

        StubSyncURLProtocol.handler = { req in
            guard let url = req.url else { throw URLError(.badURL) }
            if url.path.hasSuffix("/manifest") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, payloadData)
            }
            let fileName = url.lastPathComponent
            let fullData = try Data(contentsOf: bundleURL.appendingPathComponent(fileName))
            if fileName == chunkEntry.fileURL.lastPathComponent {
                // Declare shorter range end (1024..2047) while sending full suffix without Content-Length
                let hdrs = ["Content-Range": "bytes 1024-2047/\(fullChunkBytes.count)"]
                return (HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: hdrs)!, fullData.subdata(in: 1024..<fullData.count))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "\(fullData.count)"])!, fullData)
        }
        await #expect(throws: LocalSyncError.rangeNotSatisfiable) {
            _ = try await stubClient.downloadBundle(sessionID: sessionID, from: stubBase, pin: secret, into: shortRangeDest, validateFlightAllowed: { _ in })
        }
        StubSyncURLProtocol.handler = nil

        // 3. Raw NWConnection without Content-Length rejects trailing byte past exact maxBytesAllowed chunk
        // 4. Header near maxResponseHeaderBytes accompanied by body prefix succeeds
        let listener = try NWListener(using: LocalSyncSecurity.makeTLSParameters(pin: secret), on: .any)
        let readyLatch = SyncTestLatch()
        let portLock = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        let modeLock = OSAllocatedUnfairLock<String>(initialState: "trailing")
        let q = DispatchQueue(label: "openefb.test.raw-client-edges")
        listener.stateUpdateHandler = { [weak listener] state in
            if case .ready = state {
                portLock.withLock { $0 = listener?.port?.rawValue ?? 0 }
                readyLatch.signal()
            } else if case .failed = state {
                readyLatch.signal()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let req = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                if path.contains("/v1/health") {
                    let padding = String(repeating: "a", count: LocalSyncConstants.maxResponseHeaderBytes - 95)
                    let body = Data("{\"ok\":true,\"schema_version\":1,\"bundle_count\":0}".utf8)
                    let hdr = Data("HTTP/1.1 200 OK\r\nX-Pad: \(padding)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                    precondition(hdr.count - 4 <= LocalSyncConstants.maxResponseHeaderBytes)
                    precondition(hdr.count - 4 + body.count > LocalSyncConstants.maxResponseHeaderBytes)
                    var resp = hdr
                    resp.append(body)
                    conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                if path.contains("/manifest") {
                    var resp = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payloadData.count)\r\nConnection: close\r\n\r\n".utf8)
                    resp.append(payloadData)
                    conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                let fileName = URL(fileURLWithPath: path).lastPathComponent
                let fileData = (try? Data(contentsOf: bundleURL.appendingPathComponent(fileName))) ?? Data()
                if fileName == chunkEntry.fileURL.lastPathComponent && modeLock.withLock({ $0 }) == "trailing" {
                    // Send headers + exact fileData first, then trailing extra byte in a second TCP send (no Content-Length)
                    let hdr = Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8)
                    conn.send(content: hdr + fileData, completion: .contentProcessed { _ in
                        conn.send(content: Data([0x7F]), isComplete: true, completion: .contentProcessed { _ in
                            conn.cancel()
                        })
                    })
                    return
                }
                var resp = Data("HTTP/1.1 200 OK\r\nContent-Length: \(fileData.count)\r\nConnection: close\r\n\r\n".utf8)
                resp.append(fileData)
                conn.send(content: resp, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: q)
        defer { listener.cancel() }
        #expect(await readyLatch.wait(timeoutSeconds: 3.0) == true)

        let rawTarget = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: portLock.withLock { $0 })!))
        let rawClient = LocalSyncClient(ioTimeoutSeconds: 5.0)
        // Near-limit header + body prefix in same packet succeeds
        let health = try await rawClient.checkHealth(target: rawTarget, pin: secret)
        #expect(health.ok == true)

        // Trailing extra byte past maxBytesAllowed without Content-Length fails with responseTooLarge
        let trailingDest = dir.appendingPathComponent("TrailingDest", isDirectory: true)
        do {
            _ = try await rawClient.downloadBundle(sessionID: sessionID, target: rawTarget, pin: secret, into: trailingDest, validateFlightAllowed: { _ in })
            Issue.record("Expected LocalSyncError.responseTooLarge on trailing byte")
        } catch let err as LocalSyncError {
            guard case .responseTooLarge = err else {
                Issue.record("Expected responseTooLarge, got \(err)")
                return
            }
        }
    }


    @Test func crossOriginHTTPRedirectsRejectedOnMetadataAndFileRequests() async throws {
        let dir = try makeTempDir("redirect-reject")
        defer { try? FileManager.default.removeItem(at: dir) }

        let secondOriginHits = OSAllocatedUnfairLock<Int>(initialState: 0)
        let bundleDir = dir.appendingPathComponent("Bundle", isDirectory: true)
        let (_, sealedBundle) = try await createSealedBundle(
            at: bundleDir, flightID: UUID(), sessionID: "20261206T235300Z_REDR",
            tail: "N123R", startedAt: Date(timeIntervalSince1970: 1_761_600_000), amplitude: 300
        )
        let loaded = try FlightBundleReader.read(bundleURL: sealedBundle, verifyChecksums: true)
        let payloadData = try JSONEncoder().encode(LocalSyncManifestPayload(manifest: loaded.manifest, files: loaded.files))

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubSyncURLProtocol.self]
        let stubClient = LocalSyncClient(session: URLSession(configuration: cfg), allowInsecureURLForTesting: true)
        let origin1 = URL(string: "https://recorder-a.example.com:8443")!
        let origin2 = URL(string: "https://evil-b.example.com:9443")!

        // Redirect on metadata (/v1/health) MUST stop at 302 and NEVER hit origin2
        StubSyncURLProtocol.handler = { req in
            guard let url = req.url else { throw URLError(.badURL) }
            if url.host == origin2.host {
                secondOriginHits.withLock { $0 += 1 }
            }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "\(origin2.absoluteString)/v1/health"]
            )!
            return (resp, Data())
        }
        defer { StubSyncURLProtocol.handler = nil }
        await #expect(throws: LocalSyncError.self) {
            _ = try await stubClient.checkHealth(baseURL: origin1, pin: "ABCD-EFGH")
        }
        #expect(secondOriginHits.withLock { $0 } == 0)

        // Redirect on file (/files/<name>) MUST stop at 302 and NEVER hit origin2
        StubSyncURLProtocol.handler = { req in
            guard let url = req.url else { throw URLError(.badURL) }
            if url.host == origin2.host {
                secondOriginHits.withLock { $0 += 1 }
            }
            if url.path.hasSuffix("/manifest") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, payloadData)
            }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "\(origin2.absoluteString)\(url.path)"]
            )!
            return (resp, Data())
        }
        await #expect(throws: LocalSyncError.self) {
            _ = try await stubClient.downloadBundle(
                sessionID: loaded.manifest.sessionID,
                from: origin1,
                pin: "ABCD-EFGH",
                into: dir.appendingPathComponent("Dest"),
                validateFlightAllowed: { _ in }
            )
        }
        StubSyncURLProtocol.handler = nil
        #expect(secondOriginHits.withLock { $0 } == 0)
    }

    @Test func resumeStagingUnlinksSymlinkedPartWithoutMutatingSentinelAndLeaseCapturesKey() async throws {
        let dir = try makeTempDir("symlink-part-and-lease")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Symlink `.part` pointing at external sentinel file -> downloadBundle unlinks symlink without touching sentinel!
        let serverRoot = dir.appendingPathComponent("Server", isDirectory: true)
        let dest = dir.appendingPathComponent("Dest/20261206T235400Z_SYML", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)

        let sentinelURL = dir.appendingPathComponent("sentinel-outside.dat")
        let sentinelBytes = Data("UNTOUCHED_SENTINEL_BYTES_123456".utf8)
        try sentinelBytes.write(to: sentinelURL)

        let (_, serverBundle) = try await createSealedBundle(
            at: serverRoot, flightID: UUID(), sessionID: "20261206T235400Z_SYML",
            tail: "N444S", startedAt: Date(timeIntervalSince1970: 1_761_650_000), amplitude: 500
        )
        let loaded = try FlightBundleReader.read(bundleURL: serverBundle, verifyChecksums: true)
        let chunkName = try #require(loaded.chunks.first?.fileURL.lastPathComponent)
        let stagingDir = LocalSyncClient.stagingDirectory(for: dest, sessionID: loaded.manifest.sessionID)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let partSymlink = stagingDir.appendingPathComponent("\(chunkName).part")
        try FileManager.default.createSymbolicLink(at: partSymlink, withDestinationURL: sentinelURL)

        let server = LocalSyncServer(bundlesRootURL: serverRoot, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN
        do {
            let client = LocalSyncClient(ioTimeoutSeconds: 5.0)
            let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
            _ = try await client.downloadBundle(sessionID: loaded.manifest.sessionID, target: target, pin: pin, into: dest, validateFlightAllowed: { _ in })
            #expect(try Data(contentsOf: sentinelURL) == sentinelBytes)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()

        // 2. AsyncDestinationLock releases captured lease key even after symlink alias is retargeted!
        let realA = dir.appendingPathComponent("RealA", isDirectory: true)
        let realB = dir.appendingPathComponent("RealB", isDirectory: true)
        let alias = dir.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createDirectory(at: realA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realB, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: realA)

        let leaseA = try await AsyncDestinationLock.shared.acquire(for: alias)
        let queuedRealA = SyncTestLatch()
        let acquiredRealA = SyncTestLatch()
        let waiterTask = Task {
            let l2 = try await AsyncDestinationLock.shared.acquire(for: realA) {
                queuedRealA.signal()
            }
            acquiredRealA.signal()
            await AsyncDestinationLock.shared.release(l2)
        }
        guard await queuedRealA.wait(timeoutSeconds: 3.0) else {
            waiterTask.cancel()
            await AsyncDestinationLock.shared.release(leaseA)
            Issue.record("Timed out waiting for waiterTask to queue on realA")
            return
        }

        // Retarget symlink alias -> realB while realA lease is still held
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: realB)
        await AsyncDestinationLock.shared.release(leaseA)
        guard await acquiredRealA.wait(timeoutSeconds: 3.0) else {
            waiterTask.cancel()
            Issue.record("Timed out waiting for waiterTask to acquire realA after releasing retargeted leaseA")
            return
        }
        try await waiterTask.value
    }

    @Test @MainActor func bundleDestinationCoordinatorBoundedAndLocalSyncBrowserSessionGated() async throws {
        let dir = try makeTempDir("coord-and-browser")
        defer { try? FileManager.default.removeItem(at: dir) }

        struct Boom: Error {}
        let p1 = dir.appendingPathComponent("One", isDirectory: true)
        let p2 = dir.appendingPathComponent("Two", isDirectory: true)
        let baselineActive = BundleDestinationCoordinator.shared.activeEntryCount
        _ = BundleDestinationCoordinator.shared.withLock(for: p1) { 42 }
        do {
            try BundleDestinationCoordinator.shared.withLock(for: p2) { throw Boom() }
        } catch is Boom {}
        #expect(BundleDestinationCoordinator.shared.activeEntryCount == baselineActive)

        let browser = LocalSyncBrowser()
        browser.start()
        let sid1 = try #require(browser.currentSessionID)
        let peerOld = LocalSyncPeer(id: "old", name: "OldPeer")
        let peerNew = LocalSyncPeer(id: "new", name: "NewPeer")
        browser.applyBrowseResults([peerOld], forSession: sid1)
        #expect(browser.peers == [peerOld])
        browser.stop()
        browser.applyBrowseResults([peerOld], forSession: sid1)
        #expect(browser.peers.isEmpty)

        // Restart under sid2; stale sid1 callback ignored; terminal state on sid2 clears isBrowsing
        browser.start()
        let sid2 = try #require(browser.currentSessionID)
        #expect(sid2 != sid1)
        browser.applyBrowseResults([peerNew], forSession: sid2)
        browser.applyBrowseResults([peerOld], forSession: sid1)
        #expect(browser.peers == [peerNew])
        browser.handleTerminalState(forSession: sid2)
        #expect(browser.isBrowsing == false)
        #expect(browser.peers.isEmpty)
        browser.start()
        #expect(browser.isBrowsing == true)
        browser.stop()
    }

    @Test func r22TransportAndClientHardeningGuards() async throws {
        let dir = try makeTempDir("r22-client-guards")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Duplicate and case-alias destination filenames rejected
        let dupEntries = [
            BundleFileEntry(name: "chunk-00000000.wav", bytes: 100, sha256: String(repeating: "a", count: 64)),
            BundleFileEntry(name: "CHUNK-00000000.WAV", bytes: 100, sha256: String(repeating: "b", count: 64))
        ]
        #expect(throws: LocalSyncError.self) {
            _ = try LocalSyncSecurity.validatedTotalBytes(for: dupEntries)
        }

        let serverRoot = dir.appendingPathComponent("Server", isDirectory: true)
        let oldRevRoot = dir.appendingPathComponent("OldRev", isDirectory: true)
        let srcSwap = dir.appendingPathComponent("SrcSwap", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: oldRevRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcSwap, withIntermediateDirectories: true)

        let flightA = UUID()
        let flightB = UUID()
        let sessionID = "20261206T235800Z_R22C"
        let otherSessionID = "20261206T235800Z_OTHR"
        let t0 = Date(timeIntervalSince1970: 1_761_800_000)
        let (_, bundleA) = try await createSealedBundle(at: serverRoot, flightID: flightA, sessionID: sessionID, tail: "N922A", startedAt: t0, amplitude: 320)
        let (_, bundleAOld) = try await createSealedBundle(at: oldRevRoot, flightID: flightA, sessionID: sessionID, tail: "N922A", startedAt: t0, amplitude: 111)
        let (_, bundleB) = try await createSealedBundle(at: srcSwap, flightID: flightB, sessionID: otherSessionID, tail: "N922B", startedAt: t0, amplitude: 640)

        let server = LocalSyncServer(bundlesRootURL: serverRoot, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN
        let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        let client = LocalSyncClient(ioTimeoutSeconds: 5.0)

        do {
            // 2. validateFlightAllowed rejection propagates cleanly and preserves a distinct prior revision on disk
            struct PolicyDenied: Error, Equatable {}
            let existingDest = dir.appendingPathComponent("ExistingDest", isDirectory: true)
            let baselineDest = existingDest.appendingPathComponent(sessionID, isDirectory: true)
            try FileManager.default.createDirectory(at: existingDest, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: bundleAOld, to: baselineDest)
            let servedMap = try directoryFileMap(at: bundleA)
            let beforeMap = try directoryFileMap(at: baselineDest)
            #expect(beforeMap != servedMap)
            var checkedFlightID: UUID?
            await #expect(throws: PolicyDenied()) {
                _ = try await client.downloadBundle(
                    sessionID: sessionID,
                    target: target,
                    pin: pin,
                    into: baselineDest,
                    validateFlightAllowed: { fid in
                        checkedFlightID = fid
                        throw PolicyDenied()
                    }
                )
            }
            #expect(checkedFlightID == flightA)
            #expect(try directoryFileMap(at: baselineDest) == beforeMap)

            // 3. Final import copy guards across all 3 failure modes at beforeFinalImportCopyRead:
            //    (a) Checksum mismatch inside copy fails verification and removes orphaned copy
            let importParent = dir.appendingPathComponent("ImportCopyDest", isDirectory: true)
            let importDest = importParent.appendingPathComponent(sessionID, isDirectory: true)
            try FileManager.default.createDirectory(at: importParent, withIntermediateDirectories: true)
            await #expect(throws: FlightBundleError.self) {
                _ = try await client.downloadBundleForImport(
                    sessionID: sessionID,
                    target: target,
                    pin: pin,
                    into: importDest,
                    expectedFlightID: flightA,
                    validateFlightAllowed: { _ in },
                    beforeFinalImportCopyRead: { copyURL in
                        let wavURL = copyURL.appendingPathComponent("chunk-00000000.wav")
                        var wavData = try Data(contentsOf: wavURL)
                        wavData[wavData.count - 1] ^= 0xFF
                        try wavData.write(to: wavURL, options: .atomic)
                    }
                )
            }
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: importParent.path)).contains { $0.hasPrefix(".import-copy-") })

            //    (b) Checksum-valid sealed copy with wrong flight & session ID fails identity checks and removes copy
            await #expect(throws: LocalSyncError.flightIDCollision(sessionID: sessionID, existingFlightID: flightA, incomingFlightID: flightB)) {
                _ = try await client.downloadBundleForImport(
                    sessionID: sessionID,
                    target: target,
                    pin: pin,
                    into: importDest,
                    expectedFlightID: flightA,
                    validateFlightAllowed: { _ in },
                    beforeFinalImportCopyRead: { copyURL in
                        try FileManager.default.removeItem(at: copyURL)
                        try FileManager.default.copyItem(at: bundleB, to: copyURL)
                    }
                )
            }
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: importParent.path)).contains { $0.hasPrefix(".import-copy-") })

            // Single-change cases with expectedFlightID == nil (verify sessionID, flightID, sealed independently)
            let rewriteCopyManifest: @Sendable (URL, UUID?, String?, Bool?) throws -> Void = { copyURL, newFlightID, newSessionID, newSealed in
                let manifestURL = copyURL.appendingPathComponent("manifest.json")
                let orig = try JSONDecoder().decode(BundleManifestV1.self, from: Data(contentsOf: manifestURL))
                let updated = BundleManifestV1(
                    schemaVersion: orig.schemaVersion,
                    flightID: newFlightID ?? orig.flightID,
                    sessionID: newSessionID ?? orig.sessionID,
                    source: orig.source,
                    startedAtUTC: orig.startedAtUTC,
                    endedAtUTC: orig.endedAtUTC,
                    timeTrusted: orig.timeTrusted,
                    hasGPS: orig.hasGPS,
                    aircraftTail: orig.aircraftTail,
                    sealed: newSealed ?? orig.sealed
                )
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                try enc.encode(updated).write(to: manifestURL, options: .atomic)
                _ = try FlightBundleReader.read(bundleURL: copyURL, verifyChecksums: true)
            }

            let expectedGuardError = LocalSyncError.badRequest("Immutable import copy manifest identity or sealed state mismatch")
            // 1) Vary sessionID only
            await #expect(throws: expectedGuardError) {
                _ = try await client.downloadBundleForImport(
                    sessionID: sessionID,
                    target: target,
                    pin: pin,
                    into: importDest,
                    expectedFlightID: nil,
                    validateFlightAllowed: { _ in },
                    beforeFinalImportCopyRead: { copyURL in
                        try rewriteCopyManifest(copyURL, nil, otherSessionID, nil)
                    }
                )
            }
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: importParent.path)).contains { $0.hasPrefix(".import-copy-") })

            // 2) Vary flightID only
            await #expect(throws: expectedGuardError) {
                _ = try await client.downloadBundleForImport(
                    sessionID: sessionID,
                    target: target,
                    pin: pin,
                    into: importDest,
                    expectedFlightID: nil,
                    validateFlightAllowed: { _ in },
                    beforeFinalImportCopyRead: { copyURL in
                        try rewriteCopyManifest(copyURL, flightB, nil, nil)
                    }
                )
            }
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: importParent.path)).contains { $0.hasPrefix(".import-copy-") })

            // 3) Vary sealed flag only
            await #expect(throws: expectedGuardError) {
                _ = try await client.downloadBundleForImport(
                    sessionID: sessionID,
                    target: target,
                    pin: pin,
                    into: importDest,
                    expectedFlightID: nil,
                    validateFlightAllowed: { _ in },
                    beforeFinalImportCopyRead: { copyURL in
                        try rewriteCopyManifest(copyURL, nil, nil, false)
                    }
                )
            }
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: importParent.path)).contains { $0.hasPrefix(".import-copy-") })

            //    (c) Flight quarantined after staging fails final validateFlightAllowed check and removes copy
            let quarantinedAfterStage = OSAllocatedUnfairLock<Bool>(initialState: false)
            await #expect(throws: FlightImportError.flightQuarantined(flightA)) {
                _ = try await client.downloadBundleForImport(
                    sessionID: sessionID,
                    target: target,
                    pin: pin,
                    into: importDest,
                    expectedFlightID: flightA,
                    validateFlightAllowed: { fid in
                        if quarantinedAfterStage.withLock({ $0 }) {
                            throw FlightImportError.flightQuarantined(fid)
                        }
                    },
                    beforeFinalImportCopyRead: { _ in
                        quarantinedAfterStage.withLock { $0 = true }
                    }
                )
            }
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: importParent.path)
            #expect(!leftovers.contains { $0.hasPrefix(".import-copy-") })
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }

        // 4. Hard-linked .part file on 206 resume writes into a fresh private inode leaving sibling untouched
        let loaded = try FlightBundleReader.read(bundleURL: bundleA, verifyChecksums: true)
        let chunkEntry = try #require(loaded.chunks.first)
        let fullChunkData = try Data(contentsOf: chunkEntry.fileURL)
        let prefixLen = 1024
        let suffixData = fullChunkData.subdata(in: prefixLen..<fullChunkData.count)
        let originalPrefix = fullChunkData.subdata(in: 0..<prefixLen)

        let hardlinkDestRoot = dir.appendingPathComponent("HardlinkResumeDest", isDirectory: true)
        let hardlinkDest = hardlinkDestRoot.appendingPathComponent(sessionID, isDirectory: true)
        let stagingDir = LocalSyncClient.stagingDirectory(for: hardlinkDest, sessionID: sessionID)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let siblingURL = dir.appendingPathComponent("external-sibling.dat")
        try originalPrefix.write(to: siblingURL)
        let partURL = stagingDir.appendingPathComponent("\(chunkEntry.fileURL.lastPathComponent).part")
        #expect(Darwin.link(siblingURL.path, partURL.path) == 0)

        let payloadData = try JSONEncoder().encode(LocalSyncManifestPayload(manifest: loaded.manifest, files: loaded.files))
        let framingMode = OSAllocatedUnfairLock<String>(initialState: "dupCL")
        let rawSecret = LocalSyncSecurity.generatePairingSecret()
        let rawListener = try NWListener(using: LocalSyncSecurity.makeTLSParameters(pin: rawSecret), on: .any)
        let rawReady = SyncTestLatch()
        let rawPortLock = OSAllocatedUnfairLock<UInt16>(initialState: 0)
        let rawQueue = DispatchQueue(label: "openefb.test.r22-framing")
        rawListener.stateUpdateHandler = { [weak rawListener] st in
            if case .ready = st {
                rawPortLock.withLock { $0 = rawListener?.port?.rawValue ?? 0 }
                rawReady.signal()
            } else if case .failed = st {
                rawReady.signal()
            }
        }
        rawListener.newConnectionHandler = { conn in
            conn.start(queue: rawQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let req = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let firstLine = req.components(separatedBy: "\r\n").first ?? ""
                let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                if path.hasSuffix("/v1/health") {
                    let mode = framingMode.withLock { $0 }
                    if mode == "dupCL" {
                        let body = Data("{\"ok\":true,\"schema_version\":1,\"bundle_count\":0}".utf8)
                        let resp = Data("HTTP/1.1 200 OK\r\nContent-Length: 10\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
                        conn.send(content: resp, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    let resp = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\n{}\r\n0\r\n\r\n".utf8)
                    conn.send(content: resp, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                if path.hasSuffix("/manifest") {
                    let resp = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payloadData.count)\r\nConnection: close\r\n\r\n".utf8) + payloadData
                    conn.send(content: resp, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                let fileName = URL(fileURLWithPath: path).lastPathComponent
                if fileName == chunkEntry.fileURL.lastPathComponent {
                    let resp = Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(prefixLen)-\(fullChunkData.count - 1)/\(fullChunkData.count)\r\nContent-Length: \(suffixData.count)\r\nConnection: close\r\n\r\n".utf8) + suffixData
                    conn.send(content: resp, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                let fdata = (try? Data(contentsOf: bundleA.appendingPathComponent(fileName))) ?? Data()
                let resp = Data("HTTP/1.1 200 OK\r\nContent-Length: \(fdata.count)\r\nConnection: close\r\n\r\n".utf8) + fdata
                conn.send(content: resp, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        rawListener.start(queue: rawQueue)
        defer { rawListener.cancel() }
        try #require(await rawReady.wait(timeoutSeconds: 3.0))
        let rawTarget = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: rawPortLock.withLock { $0 })!))

        // Duplicate Content-Length and Transfer-Encoding rejected cleanly
        await #expect(throws: LocalSyncError.self) {
            _ = try await client.checkHealth(target: rawTarget, pin: rawSecret)
        }
        framingMode.withLock { $0 = "te" }
        await #expect(throws: LocalSyncError.self) {
            _ = try await client.checkHealth(target: rawTarget, pin: rawSecret)
        }

        // Complete 206 resume into hardlinkDest; external sibling file MUST retain original prefix bytes
        let downloaded = try await client.downloadBundle(
            sessionID: sessionID,
            target: rawTarget,
            pin: rawSecret,
            into: hardlinkDest,
            validateFlightAllowed: { _ in }
        )
        #expect(downloaded.manifest.flightID == flightA)
        #expect(try Data(contentsOf: siblingURL) == originalPrefix)
    }
}
