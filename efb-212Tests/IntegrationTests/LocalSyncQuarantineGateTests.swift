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
struct LocalSyncQuarantineGateTests {
    @Test func preMutationRejectionWithFailedJournalDeletePreservesBackupsAndRecoversOnRestart() async throws {
        let dir = try makeTempDir("premutation-journal-fail")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let exportDir = dir.appendingPathComponent("Export", isDirectory: true)
        let src1 = dir.appendingPathComponent("Src1", isDirectory: true)
        let src2 = dir.appendingPathComponent("Src2", isDirectory: true)
        for d in [audioDir, localBundles, exportDir, src1, src2] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool1 = try DatabasePool(path: dbURL.path)
        let db1 = try RecordingDatabase(dbPool: dbPool1)
        let container1 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let sharedSession = "20261206T235943Z_PJDF"
        let t0 = Date(timeIntervalSince1970: 1_760_999_500)
        let (_, rev1) = try await createSealedBundle(at: src1, flightID: flightID, sessionID: sharedSession, tail: "N15P", startedAt: t0, amplitude: 240)
        let (_, rev2) = try await createSealedBundle(at: src2, flightID: flightID, sessionID: sharedSession, tail: "N15P", startedAt: t0.addingTimeInterval(20), amplitude: 1450)
        let pkg1 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev1, toDirectory: exportDir.appendingPathComponent("R1", isDirectory: true), validateFlightAllowed: { _ in })
        let pkg2 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev2, toDirectory: exportDir.appendingPathComponent("R2", isDirectory: true), validateFlightAllowed: { _ in })

        let appState1 = await MainActor.run { AppState() }
        let res1 = try await FlightBundleImporter.importIncomingPackage(
            from: pkg1,
            modelContext: ModelContext(container1),
            appState: appState1,
            bundlesRoot: localBundles,
            recordingsDirectory: audioDir,
            recordingDatabase: db1
        )
        let rev1WAV = try #require(res1.stitchedAudioURL)
        let rev1WAVBytes = try Data(contentsOf: rev1WAV)
        let savedDest = localBundles.appendingPathComponent(sharedSession, isDirectory: true)
        let rev1ManifestBytes = try Data(contentsOf: savedDest.appendingPathComponent("manifest.json"))

        struct SimulatedJournalDeleteError: Error {}
        do {
            _ = try await FlightBundleImporter.importIncomingPackage(
                from: pkg2,
                modelContext: ModelContext(container1),
                appState: appState1,
                bundlesRoot: localBundles,
                recordingsDirectory: audioDir,
                recordingDatabase: db1,
                beforeJournalDelete: { throw SimulatedJournalDeleteError() },
                beforeBundleReplace: {
                    await MainActor.run {
                        appState1.quarantineFlight(flightID, reason: "Quarantined before replace")
                    }
                }
            )
            Issue.record("Expected rollbackFailed when journal deletion failed after pre-mutation rejection")
        } catch let error as FlightImportError {
            guard case .rollbackFailed(let failedID, _, _) = error else {
                Issue.record("Expected rollbackFailed, got \(error)")
                return
            }
            #expect(failedID == flightID)
        }

        // Journal AND backups MUST remain intact on disk; flight is quarantined
        let journalURL = FlightBundleImporter.journalURL(forFlightID: flightID, in: audioDir)
        #expect(FileManager.default.fileExists(atPath: journalURL.path))
        let recItems = try FileManager.default.contentsOfDirectory(atPath: audioDir.path)
        #expect(recItems.contains { $0.hasPrefix(".backup-\(flightID.uuidString)-") })
        #expect(recItems.contains { $0.hasPrefix(".backup-bundle-\(flightID.uuidString)-") })
        #expect(await MainActor.run { appState1.isFlightQuarantined(flightID) } == true)

        // Relaunch recovery cleanly reconciles using the preserved backups and unlocks the flight
        let dbPool2 = try DatabasePool(path: dbURL.path)
        let db2 = try RecordingDatabase(dbPool: dbPool2)
        let container2 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))
        let appState2 = await MainActor.run { AppState() }
        let report2 = await appState2.runStartupRecoveryIfNeeded(
            modelContainer: container2,
            recordingsDirectory: audioDir,
            bundlesDirectory: localBundles,
            recordingDatabase: db2
        )

        #expect(report2.recoveredFlightIDs == [flightID])
        #expect(report2.errors.isEmpty)
        #expect(await MainActor.run { appState2.isFlightQuarantined(flightID) } == false)
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
        #expect(try Data(contentsOf: rev1WAV) == rev1WAVBytes)
        #expect(try Data(contentsOf: savedDest.appendingPathComponent("manifest.json")) == rev1ManifestBytes)
        #expect(try db2.trackPoints(forFlight: flightID).count == 2)
    }

    @Test func sharingBlocksQuarantinedAndInFlightBundlesAcrossP2PAndAirDrop() async throws {
        let dir = try makeTempDir("sharing-quarantine-and-lock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let exportDir = dir.appendingPathComponent("Exports", isDirectory: true)
        let pullDest = dir.appendingPathComponent("Pulled", isDirectory: true)
        let srcOk1 = dir.appendingPathComponent("SrcOk1", isDirectory: true)
        let srcOk2 = dir.appendingPathComponent("SrcOk2", isDirectory: true)
        let srcOk3 = dir.appendingPathComponent("SrcOk3", isDirectory: true)
        let srcQuar = dir.appendingPathComponent("SrcQuar", isDirectory: true)
        for d in [audioDir, localBundles, exportDir, pullDest, srcOk1, srcOk2, srcOk3, srcQuar] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightOK = UUID()
        let sessionOK = "20261206T235956Z_SHOK"
        let flightQuar = UUID()
        let sessionQuar = "20261206T235957Z_SHQR"
        let t0 = Date(timeIntervalSince1970: 1_761_000_100)

        let (_, rev1OK) = try await createSealedBundle(at: srcOk1, flightID: flightOK, sessionID: sessionOK, tail: "N17S", startedAt: t0, amplitude: 250)
        let (_, rev2OK) = try await createSealedBundle(at: srcOk2, flightID: flightOK, sessionID: sessionOK, tail: "N17S", startedAt: t0.addingTimeInterval(20), amplitude: 1700)
        let (_, rev3OK) = try await createSealedBundle(at: srcOk3, flightID: flightOK, sessionID: sessionOK, tail: "N17S", startedAt: t0.addingTimeInterval(40), amplitude: 2500)
        let (_, bundleQuar) = try await createSealedBundle(at: srcQuar, flightID: flightQuar, sessionID: sessionQuar, tail: "N17Q", startedAt: t0, amplitude: 500)
        let rev1OKChunkName = try #require(try FlightBundleReader.read(bundleURL: rev1OK, verifyChecksums: false).chunks.first?.fileURL.lastPathComponent)
        let rev1OKChunkBytes = try Data(contentsOf: rev1OK.appendingPathComponent(rev1OKChunkName))
        let rev2OKChunkBytes = try Data(contentsOf: rev2OK.appendingPathComponent(rev1OKChunkName))
        let quarChunkName = try #require(try FlightBundleReader.read(bundleURL: bundleQuar, verifyChecksums: false).chunks.first?.fileURL.lastPathComponent)

        let destOK = localBundles.appendingPathComponent(sessionOK, isDirectory: true)
        let destQuar = localBundles.appendingPathComponent(sessionQuar, isDirectory: true)
        try FileManager.default.copyItem(at: rev1OK, to: destOK)
        try FileManager.default.copyItem(at: bundleQuar, to: destQuar)

        let appState = await MainActor.run { AppState() }
        _ = await appState.runStartupRecoveryIfNeeded(modelContainer: container, recordingsDirectory: audioDir, bundlesDirectory: localBundles, recordingDatabase: db)
        await MainActor.run {
            appState.quarantineFlight(flightQuar, reason: "Simulated quarantine")
        }

        let serverWaitLock = OSAllocatedUnfairLock<SyncTestLatch?>(initialState: nil)
        let server = LocalSyncServer(
            bundlesRootURL: localBundles,
            advertiseBonjour: false,
            isFlightShareable: appState.makeShareabilityValidator(),
            onWaitingForDestinationLock: {
                let latch = serverWaitLock.withLock { $0 }
                latch?.signal()
            }
        )
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        do {
            let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
            let client = LocalSyncClient(ioTimeoutSeconds: 5.0)

            // 1. Quarantined flight MUST be excluded from /v1/health + /v1/bundles AND rejected HTTP 403 on BOTH /manifest AND direct /files/<chunk>!
            let health = try await client.checkHealth(target: target, pin: pin)
            #expect(health.bundleCount == 1)
            let listed = try await client.listBundles(target: target, pin: pin)
            #expect(listed.map(\.sessionID) == [sessionOK])

            let rawQuarChunk = try await rawTLSRequest(port: port, tlsPin: pin, rawPath: "/v1/bundles/\(sessionQuar)/files/\(quarChunkName)")
            #expect(rawQuarChunk.status == 403)
            let rawOKChunk = try await rawTLSRequest(port: port, tlsPin: pin, rawPath: "/v1/bundles/\(sessionOK)/files/\(rev1OKChunkName)")
            #expect(rawOKChunk.status == 200)
            #expect(rawOKChunk.body == rev1OKChunkBytes)

            do {
                _ = try await client.fetchManifest(sessionID: sessionQuar, from: target, pin: pin)
                Issue.record("Expected HTTP 403 for quarantined manifest")
            } catch let syncErr as LocalSyncError {
                guard case .httpError(let code, _) = syncErr else {
                    Issue.record("Expected httpError 403, got \(syncErr)")
                    await server.stop()
                    return
                }
                #expect(code == 403)
            }

            // AirDrop export MUST reject quarantined bundle AND dynamic ShareableOpenEFBPackage handoff validator must enforce quarantine after prepare
            await #expect(throws: FlightImportError.flightQuarantined(flightQuar)) {
                _ = try await OpenEFBPackageExporter.exportVerifiedPackage(
                    bundleURL: destQuar,
                    toDirectory: exportDir,
                    validateFlightAllowed: appState.makePrePromotionQuarantineValidator()
                )
            }
            let okExportBeforeQuar = try await OpenEFBPackageExporter.exportVerifiedPackage(
                bundleURL: destOK,
                toDirectory: exportDir,
                validateFlightAllowed: appState.makePrePromotionQuarantineValidator()
            )
            let shareItemBefore = ShareableOpenEFBPackage(
                flightID: okExportBeforeQuar.flightID,
                url: okExportBeforeQuar.url,
                validateShareable: appState.makePrePromotionQuarantineValidator()
            )
            try shareItemBefore.validateShareable(okExportBeforeQuar.flightID)
            let shareItemQuar = ShareableOpenEFBPackage(
                flightID: flightQuar,
                url: okExportBeforeQuar.url,
                validateShareable: appState.makePrePromotionQuarantineValidator()
            )
            #expect(throws: FlightImportError.flightQuarantined(flightQuar)) {
                try shareItemQuar.validateShareable(flightQuar)
            }

            // 2. Concurrent P2P + AirDrop reads during an in-flight failing import MUST wait on AsyncDestinationLock while rev2OK is installed, then observe rolled-back rev1OK!
            let p2pWaitLatch = SyncTestLatch()
            serverWaitLock.withLock { $0 = p2pWaitLatch }
            let enteredSave = SyncTestLatch()
            let releaseSave = SyncTestLatch()
            struct SaveFail: Error {}
            let failingImport = Task { @MainActor in
                do {
                    _ = try await FlightBundleImporter.importBundle(
                        from: rev2OK,
                        modelContext: ModelContext(container),
                        recordingDatabase: db,
                        recordingsDirectory: audioDir,
                        promoteBundleTo: destOK,
                        onAwaitSwiftDataSave: {
                            enteredSave.signal()
                            await releaseSave.wait()
                            throw SaveFail()
                        },
                        onRollbackFailed: { id, reason in
                            await MainActor.run { appState.quarantineFlight(id, reason: reason) }
                        }
                    )
                    Issue.record("Expected SaveFail")
                } catch is SaveFail {}
            }
            #expect(await enteredSave.wait(timeoutSeconds: 3.0) == true)

            let airDropWaitLatch = SyncTestLatch()
            let p2pTask = Task {
                try await client.downloadBundle(sessionID: sessionOK, target: target, pin: pin, into: pullDest.appendingPathComponent(sessionOK), validateFlightAllowed: { _ in })
            }
            let airDropTask = Task {
                try await OpenEFBPackageExporter.exportVerifiedPackage(
                    bundleURL: destOK,
                    toDirectory: exportDir,
                    onWaitingForDestinationLock: {
                        airDropWaitLatch.signal()
                    },
                    validateFlightAllowed: appState.makePrePromotionQuarantineValidator()
                )
            }
            do {
                defer { releaseSave.signal() }
                #expect(await p2pWaitLatch.wait(timeoutSeconds: 3.0) == true)
                #expect(await airDropWaitLatch.wait(timeoutSeconds: 3.0) == true)
                #expect(try Data(contentsOf: destOK.appendingPathComponent(rev1OKChunkName)) == rev2OKChunkBytes)
            }
            try await failingImport.value

            let pulledOK = try await p2pTask.value
            let exportedVerified = try await airDropTask.value
            #expect(exportedVerified.flightID == flightOK)
            let exportedLoaded = try FlightBundleReader.read(bundleURL: exportedVerified.url, verifyChecksums: true)
            #expect(try Data(contentsOf: pulledOK.chunks[0].fileURL) == rev1OKChunkBytes)
            #expect(try Data(contentsOf: exportedLoaded.chunks[0].fileURL) == rev1OKChunkBytes)

            // 3. Rollback FAILURE MUST publish quarantine BEFORE releasing AsyncDestinationLock so queued readers IMMEDIATELY get 403 / flightQuarantined!
            let p2pRollbackFailWait = SyncTestLatch()
            serverWaitLock.withLock { $0 = p2pRollbackFailWait }
            let enteredFailSave = SyncTestLatch()
            let releaseFailSave = SyncTestLatch()
            struct RollbackBreakError: Error {}
            let rollbackFailTask = Task { @MainActor in
                do {
                    _ = try await FlightBundleImporter.importBundle(
                        from: rev3OK,
                        modelContext: ModelContext(container),
                        recordingDatabase: db,
                        recordingsDirectory: audioDir,
                        promoteBundleTo: destOK,
                        beforeRollbackRestore: { throw RollbackBreakError() },
                        onAwaitSwiftDataSave: {
                            enteredFailSave.signal()
                            await releaseFailSave.wait()
                            throw SaveFail()
                        },
                        onRollbackFailed: { id, reason in
                            await MainActor.run { appState.quarantineFlight(id, reason: reason) }
                        }
                    )
                    Issue.record("Expected rollbackFailed")
                } catch is FlightImportError {}
            }
            #expect(await enteredFailSave.wait(timeoutSeconds: 3.0) == true)

            let airDropAfterRollbackWait = SyncTestLatch()
            let queuedP2PTask = Task {
                try await rawTLSRequest(port: port, tlsPin: pin, rawPath: "/v1/bundles/\(sessionOK)/files/\(rev1OKChunkName)")
            }
            let queuedAirDropTask = Task {
                try await OpenEFBPackageExporter.exportVerifiedPackage(
                    bundleURL: destOK,
                    toDirectory: exportDir,
                    onWaitingForDestinationLock: {
                        airDropAfterRollbackWait.signal()
                    },
                    validateFlightAllowed: appState.makePrePromotionQuarantineValidator()
                )
            }
            do {
                defer { releaseFailSave.signal() }
                #expect(await p2pRollbackFailWait.wait(timeoutSeconds: 3.0) == true)
                #expect(await airDropAfterRollbackWait.wait(timeoutSeconds: 3.0) == true)
            }
            try await rollbackFailTask.value

            let queuedP2PResp = try await queuedP2PTask.value
            #expect(queuedP2PResp.status == 403)
            await #expect(throws: FlightImportError.flightQuarantined(flightOK)) {
                _ = try await queuedAirDropTask.value
            }
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @Test @MainActor func recorderSyncControllerRejectsOverlappingImports() async throws {
        let dir = try makeTempDir("controller-overlap-import")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let serverBundles = dir.appendingPathComponent("ServerBundles", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localBundles, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: serverBundles, withIntermediateDirectories: true)

        let db = try RecordingDatabase(dbPool: try DatabasePool(path: dbURL.path))
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let sessionID = "20261206T235200Z_OVLP"
        let t0 = Date(timeIntervalSince1970: 1_761_500_000)
        _ = try await createSealedBundle(at: serverBundles, flightID: flightID, sessionID: sessionID, tail: "N909V", startedAt: t0, amplitude: 320)

        let reqPathsLock = OSAllocatedUnfairLock<[String]>(initialState: [])
        let server = LocalSyncServer(
            bundlesRootURL: serverBundles,
            advertiseBonjour: false,
            isFlightShareable: { _ in true },
            onHTTPRequestPath: { path in
                reqPathsLock.withLock { $0.append(path) }
            }
        )
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        let controller = RecorderSyncController()
        controller.manualAddress = "127.0.0.1:\(port)"
        controller.pin = pin
        await controller.connectAndListBundles()
        let summary = try #require(controller.remoteBundles.first { $0.sessionID == sessionID })

        let appState = AppState()
        let enteredSave = SyncTestLatch()
        let releaseSave = SyncTestLatch()
        reqPathsLock.withLock { $0.removeAll() }

        let firstImport = Task { @MainActor in
            await controller.importRemoteBundle(
                summary,
                modelContext: ModelContext(container),
                appState: appState,
                bundlesRoot: localBundles,
                recordingsDirectory: audioDir,
                recordingDatabase: db,
                beforeBundleReplace: {
                    enteredSave.signal()
                    await releaseSave.wait()
                }
            )
        }
        #expect(await enteredSave.wait(timeoutSeconds: 3.0) == true)
        #expect(controller.importingSessionID == sessionID)
        let reqCountAfterFirstDownload = reqPathsLock.withLock { $0.count }

        // Second overlapping import MUST return immediately while first is held (bounded completion latch!)
        let secondDoneLatch = SyncTestLatch()
        let secondImport = Task { @MainActor in
            defer { secondDoneLatch.signal() }
            await controller.importRemoteBundle(
                summary,
                modelContext: ModelContext(container),
                appState: appState,
                bundlesRoot: localBundles,
                recordingsDirectory: audioDir,
                recordingDatabase: db
            )
        }
        let finishedWhileFirstHeld = await secondDoneLatch.wait(timeoutSeconds: 3.0)
        releaseSave.signal()
        await firstImport.value
        await secondImport.value
        #expect(finishedWhileFirstHeld == true)
        #expect(reqPathsLock.withLock { $0.count } == reqCountAfterFirstDownload)
        #expect(controller.importingSessionID == nil)
        #expect(controller.errorMessage == nil)
        await server.stop()
    }

    @Test func directDownloadBundleEnforcesMidTransferQuarantineBeforePromotion() async throws {
        let dir = try makeTempDir("direct-download-quarantine")
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverRoot = dir.appendingPathComponent("Server", isDirectory: true)
        let localRoot = dir.appendingPathComponent("Local", isDirectory: true)
        let seedRoot = dir.appendingPathComponent("Seed", isDirectory: true)
        for d in [serverRoot, localRoot, seedRoot] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let flightID = UUID()
        let sid = "20261206T235700Z_DDIR"
        let t0 = Date(timeIntervalSince1970: 1_761_800_000)
        let (_, rev1) = try await createSealedBundle(at: seedRoot, flightID: flightID, sessionID: sid, tail: "N777D", startedAt: t0, amplitude: 200)
        let (_, rev2) = try await createSealedBundle(at: serverRoot, flightID: flightID, sessionID: sid, tail: "N777D", startedAt: t0.addingTimeInterval(20), amplitude: 1200)
        let dest = localRoot.appendingPathComponent(sid, isDirectory: true)
        try FileManager.default.copyItem(at: rev1, to: dest)
        let rev1Map = try directoryFileMap(at: dest)

        let server = LocalSyncServer(bundlesRootURL: serverRoot, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        let quarantined = OSAllocatedUnfairLock<Bool>(initialState: false)
        do {
            let client = LocalSyncClient(ioTimeoutSeconds: 5.0)
            let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
            await #expect(throws: FlightImportError.flightQuarantined(flightID)) {
                _ = try await client.downloadBundle(
                    sessionID: sid,
                    target: target,
                    pin: pin,
                    into: dest,
                    validateFlightAllowed: { id in
                        if quarantined.withLock({ $0 }) {
                            throw FlightImportError.flightQuarantined(id)
                        }
                    },
                    onFileTransfer: { _ in
                        quarantined.withLock { $0 = true }
                    }
                )
            }
            #expect(try directoryFileMap(at: dest) == rev1Map)
            let loadedRev2Check = try FlightBundleReader.read(bundleURL: rev2, verifyChecksums: true)
            #expect(loadedRev2Check.manifest.flightID == flightID)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }
}
