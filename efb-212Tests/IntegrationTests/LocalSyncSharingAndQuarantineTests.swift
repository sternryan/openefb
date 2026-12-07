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
struct LocalSyncSharingAndQuarantineTests {
    @Test @MainActor func transferPromotedImmutableCopyIsolatesRevisionAWhenRevisionBReplacesSharedDestinationBeforeImport() async throws {
        let dir = try makeTempDir("promoted-copy-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rev1Src = dir.appendingPathComponent("Rev1Src", isDirectory: true)
        let rev2Src = dir.appendingPathComponent("Rev2Src", isDirectory: true)
        let exportDir = dir.appendingPathComponent("Export", isDirectory: true)
        let airDropStage = dir.appendingPathComponent("AirDropStage", isDirectory: true)
        let airDropAudio = dir.appendingPathComponent("AirDropAudio", isDirectory: true)
        let p2pDestRoot = dir.appendingPathComponent("P2PDest", isDirectory: true)
        let p2pAudio = dir.appendingPathComponent("P2PAudio", isDirectory: true)
        try FileManager.default.createDirectory(at: rev1Src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rev2Src, withIntermediateDirectories: true)

        let flightID = UUID()
        let sharedSession = "20261206T220000Z_CCDD"
        let t0 = Date(timeIntervalSince1970: 1_760_940_000)

        let (_, rev1Bundle) = try await createSealedBundle(at: rev1Src, flightID: flightID, sessionID: sharedSession, tail: "N500A", startedAt: t0, amplitude: 220)
        let rev2Writer = try FlightBundleWriter(
            rootDirectory: rev2Src,
            flightID: flightID,
            sessionID: sharedSession,
            source: .iphone,
            startedAt: t0.addingTimeInterval(45),
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N500A"
        )
        let chunker2 = try ChunkedWAVRecorder(directoryURL: rev2Writer.bundleURL, chunkDurationSeconds: 1)
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1500))
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1500))
        _ = try await chunker2.finish(at: t0.addingTimeInterval(47))
        try await rev2Writer.appendTrackPoint(TrackPointRecord(flightID: flightID, timestamp: t0.addingTimeInterval(45), latitude: 39.2500, longitude: -120.7500, altitudeFeet: 4500, groundSpeedKnots: 125, verticalSpeedFPM: 0, courseDegrees: 45))
        try await rev2Writer.seal(endedAt: t0.addingTimeInterval(47))
        let rev2Bundle = rev2Writer.bundleURL

        let expectedRev1WAV = dir.appendingPathComponent("expected-rev1.wav")
        _ = try FlightBundleReader.stitchChunksToWAV(bundleURL: rev1Bundle, destinationURL: expectedRev1WAV)
        let expectedRev1Bytes = try Data(contentsOf: expectedRev1WAV)

        // 1. AirDrop: promote Rev 1 package, replace shared promotedBundleURL with Rev 2 BEFORE importBundle runs
        let pkg1 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev1Bundle, toDirectory: exportDir, validateFlightAllowed: { _ in })
        let staged = try OpenEFBPackageExporter.stageIncomingPackageForImport(from: pkg1, into: airDropStage, validateFlightAllowed: { _ in })
        let rev2AirDropCopy = dir.appendingPathComponent("rev2-airdrop", isDirectory: true)
        try FileManager.default.copyItem(at: rev2Bundle, to: rev2AirDropCopy)
        try BundleDestinationCoordinator.shared.withLock(for: staged.promotedBundleURL) {
            if FileManager.default.fileExists(atPath: staged.promotedBundleURL.path) {
                _ = try FileManager.default.replaceItemAt(staged.promotedBundleURL, withItemAt: rev2AirDropCopy, backupItemName: nil, options: [.usingNewMetadataOnly])
            } else {
                try FileManager.default.moveItem(at: rev2AirDropCopy, to: staged.promotedBundleURL)
            }
        }

        let dbPool1 = try DatabasePool(path: dir.appendingPathComponent("db1.sqlite").path)
        let db1 = try RecordingDatabase(dbPool: dbPool1)
        let container1 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: dir.appendingPathComponent("s1.store")))

        let airDropResult = try await FlightBundleImporter.importBundle(
            from: staged.immutableImportCopyURL,
            modelContext: container1.mainContext,
            recordingDatabase: db1,
            recordingsDirectory: airDropAudio
        )
        try? FileManager.default.removeItem(at: staged.immutableImportCopyURL)
        #expect(try Data(contentsOf: try #require(airDropResult.stitchedAudioURL)) == expectedRev1Bytes)
        #expect(abs((try db1.trackPoints(forFlight: flightID))[0].latitude - 37.7210) < 0.01)

        // 2. P2P TLS-PSK: download Rev 1 for import, replace shared promotedBundleURL with Rev 2 BEFORE importBundle runs
        let serverRoot = dir.appendingPathComponent("P2PServer", isDirectory: true)
        try FileManager.default.createDirectory(at: serverRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: rev1Bundle, to: serverRoot.appendingPathComponent(sharedSession, isDirectory: true))
        let server = LocalSyncServer(bundlesRootURL: serverRoot, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        let client = LocalSyncClient(ioTimeoutSeconds: 5.0)
        let p2pDest = p2pDestRoot.appendingPathComponent(sharedSession, isDirectory: true)
        let downloaded = try await client.downloadBundleForImport(
            sessionID: sharedSession,
            target: target,
            pin: pin,
            into: p2pDest,
            expectedFlightID: flightID,
            validateFlightAllowed: { _ in }
        )

        let rev2P2PCopy = dir.appendingPathComponent("rev2-p2p", isDirectory: true)
        try FileManager.default.copyItem(at: rev2Bundle, to: rev2P2PCopy)
        for chunk in downloaded.bundle.chunks {
            #expect(FileManager.default.fileExists(atPath: chunk.fileURL.path))
        }
        try BundleDestinationCoordinator.shared.withLock(for: downloaded.promotedBundleURL) {
            if FileManager.default.fileExists(atPath: downloaded.promotedBundleURL.path) {
                _ = try FileManager.default.replaceItemAt(downloaded.promotedBundleURL, withItemAt: rev2P2PCopy, backupItemName: nil, options: [.usingNewMetadataOnly])
            } else {
                try FileManager.default.moveItem(at: rev2P2PCopy, to: downloaded.promotedBundleURL)
            }
        }

        let dbPool2 = try DatabasePool(path: dir.appendingPathComponent("db2.sqlite").path)
        let db2 = try RecordingDatabase(dbPool: dbPool2)
        let container2 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: dir.appendingPathComponent("s2.store")))

        let p2pResult = try await FlightBundleImporter.importBundle(
            from: downloaded.immutableImportCopyURL,
            modelContext: container2.mainContext,
            recordingDatabase: db2,
            recordingsDirectory: p2pAudio
        )
        await server.stop()
        try? FileManager.default.removeItem(at: downloaded.immutableImportCopyURL)
        #expect(try Data(contentsOf: try #require(p2pResult.stitchedAudioURL)) == expectedRev1Bytes)
        #expect(abs((try db2.trackPoints(forFlight: flightID))[0].latitude - 37.7210) < 0.01)
    }

    @Test @MainActor func globalQuarantineBlocksBothAirDropAndP2PImportsBeforePromotion() async throws {
        let dir = try makeTempDir("global-quarantine-import-block")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let serverBundles = dir.appendingPathComponent("ServerBundles", isDirectory: true)
        let exportDir = dir.appendingPathComponent("Export", isDirectory: true)
        let rev1Src = dir.appendingPathComponent("Rev1Src", isDirectory: true)
        let rev2Src = dir.appendingPathComponent("Rev2Src", isDirectory: true)
        for d in [audioDir, localBundles, serverBundles, exportDir, rev1Src, rev2Src] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightA = UUID()
        let flightB = UUID()
        let sessionB = "20261206T235000Z_BBBB"
        let t0 = Date(timeIntervalSince1970: 1_760_980_000)

        let (_, rev1B) = try await createSealedBundle(at: rev1Src, flightID: flightB, sessionID: sessionB, tail: "N800B", startedAt: t0, amplitude: 200)
        let destBundleB = localBundles.appendingPathComponent(sessionB, isDirectory: true)
        try FileManager.default.copyItem(at: rev1B, to: destBundleB)
        let importedRev1 = try await FlightBundleImporter.importBundle(
            from: destBundleB,
            modelContext: container.mainContext,
            recordingDatabase: db,
            recordingsDirectory: audioDir
        )
        let rev1WAV = try #require(importedRev1.stitchedAudioURL)
        let rev1WAVBytes = try Data(contentsOf: rev1WAV)

        // Misnamed journal under flightA pointing to flightB triggers requiresGlobalQuarantine
        let misnamed = FlightImportRecoveryJournal(
            transactionID: UUID(),
            flightID: flightB,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: rev1WAV.path,
            backupAudioPath: audioDir.appendingPathComponent(".backup-\(flightB.uuidString)-1.wav").path,
            hadExistingAudio: false,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        try enc.encode(misnamed).write(to: FlightBundleImporter.journalURL(forFlightID: flightA, in: audioDir))

        // Build rev2 of flightB with different track latitude & audio amplitude
        let writer2 = try FlightBundleWriter(
            rootDirectory: rev2Src,
            flightID: flightB,
            sessionID: sessionB,
            source: .iphone,
            startedAt: t0.addingTimeInterval(30),
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N800B"
        )
        let chunker2 = try ChunkedWAVRecorder(directoryURL: writer2.bundleURL, chunkDurationSeconds: 1)
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1600))
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1600))
        _ = try await chunker2.finish(at: t0.addingTimeInterval(32))
        try await writer2.appendTrackPoint(TrackPointRecord(flightID: flightB, timestamp: t0.addingTimeInterval(30), latitude: 39.5000, longitude: -120.5000, altitudeFeet: 5000, groundSpeedKnots: 130, verticalSpeedFPM: 0, courseDegrees: 180))
        try await writer2.seal(endedAt: t0.addingTimeInterval(32))
        let rev2B = writer2.bundleURL
        let pkg2 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev2B, toDirectory: exportDir, validateFlightAllowed: { _ in })

        try FileManager.default.copyItem(at: rev2B, to: serverBundles.appendingPathComponent(sessionB, isDirectory: true))
        let requestPathsLock = OSAllocatedUnfairLock<[String]>(initialState: [])
        let server = LocalSyncServer(
            bundlesRootURL: serverBundles,
            advertiseBonjour: false,
            isFlightShareable: { _ in true },
            onHTTPRequestPath: { path in
                requestPathsLock.withLock { $0.append(path) }
            }
        )
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        let appState = AppState()

        // 1. AirDrop entry point MUST run recovery, enter global quarantine, and block before promoting rev2
        do {
            _ = try await FlightBundleImporter.importIncomingPackage(
                from: pkg2,
                modelContext: container.mainContext,
                appState: appState,
                bundlesRoot: localBundles,
                recordingsDirectory: audioDir,
                recordingDatabase: db
            )
            Issue.record("Expected importsBlockedByGlobalQuarantine on AirDrop import")
        } catch let error as FlightImportError {
            guard case .importsBlockedByGlobalQuarantine = error else {
                await server.stop()
                Issue.record("Expected importsBlockedByGlobalQuarantine, got \(error)")
                return
            }
        }

        // 2. P2P entry point MUST also block before downloading/promoting rev2
        let controller = RecorderSyncController()
        controller.manualAddress = "127.0.0.1:\(port)"
        controller.pin = pin
        await controller.connectAndListBundles()
        let summaryB2 = try #require(controller.remoteBundles.first { $0.sessionID == sessionB })
        requestPathsLock.withLock { $0.removeAll() }

        await controller.importRemoteBundle(
            summaryB2,
            modelContext: container.mainContext,
            appState: appState,
            bundlesRoot: localBundles,
            recordingsDirectory: audioDir,
            recordingDatabase: db
        )
        // Assert ZERO HTTP manifest/file requests reached server AND exact global quarantine error description surfaced!
        #expect(requestPathsLock.withLock { $0 }.isEmpty)
        let expectedGlobalMsg = FlightImportError.importsBlockedByGlobalQuarantine(
            await MainActor.run { appState.importRecoveryError } ?? "Startup recovery quarantine is active."
        ).localizedDescription
        #expect(controller.errorMessage == expectedGlobalMsg)
        #expect(await MainActor.run { appState.requiresGlobalFlightQuarantine } == true)

        // Flight B's bundle, GRDB tracks, and WAV bytes MUST remain untouched at rev1
        let storedBundle = try FlightBundleReader.read(bundleURL: destBundleB, verifyChecksums: true)
        try #require(storedBundle.trackPoints.count == 2)
        #expect(abs(storedBundle.trackPoints[0].latitude - 37.7210) < 0.01)
        await server.stop()
        let dbTracks = try db.trackPoints(forFlight: flightB)
        try #require(dbTracks.count == 2)
        #expect(abs(dbTracks[0].latitude - 37.7210) < 0.01)
        #expect(try Data(contentsOf: rev1WAV) == rev1WAVBytes)
    }

    @Test func failedSaveThroughAirDropAndP2PRollsBackSavedBundleManifestRecordTelemetryAndWAV() async throws {
        let dir = try makeTempDir("transactional-bundle-rollback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let serverBundles = dir.appendingPathComponent("ServerBundles", isDirectory: true)
        let exportDir = dir.appendingPathComponent("Export", isDirectory: true)
        let src1 = dir.appendingPathComponent("Src1", isDirectory: true)
        let src2 = dir.appendingPathComponent("Src2", isDirectory: true)
        for d in [audioDir, localBundles, serverBundles, exportDir, src1, src2] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool1 = try DatabasePool(path: dbURL.path)
        let db1 = try RecordingDatabase(dbPool: dbPool1)
        let container1 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let sharedSession = "20261206T235959Z_TXRB"
        let t0 = Date(timeIntervalSince1970: 1_760_995_000)

        let (_, rev1) = try await createSealedBundle(at: src1, flightID: flightID, sessionID: sharedSession, tail: "N111T", startedAt: t0, amplitude: 250)
        let pkg1 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev1, toDirectory: exportDir.appendingPathComponent("R1", isDirectory: true), validateFlightAllowed: { _ in })

        let appState1 = await MainActor.run { AppState() }
        let baselineRes = try await FlightBundleImporter.importIncomingPackage(
            from: pkg1,
            modelContext: ModelContext(container1),
            appState: appState1,
            bundlesRoot: localBundles,
            recordingsDirectory: audioDir,
            recordingDatabase: db1
        )
        let savedBundleURL = localBundles.appendingPathComponent(sharedSession, isDirectory: true)
        let rev1DirMap = try directoryFileMap(at: savedBundleURL)
        let rev1ManifestBytes = try Data(contentsOf: savedBundleURL.appendingPathComponent("manifest.json"))
        let rev1WAVURL = try #require(baselineRes.stitchedAudioURL)
        let rev1WAVBytes = try Data(contentsOf: rev1WAVURL)
        let rev1Records = try ModelContext(container1).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID })
        )
        try #require(rev1Records.count == 1)
        let rev1StartDate = rev1Records[0].startDate
        let rev1TxID = try #require(rev1Records[0].importTransactionID)
        let rev1AudioPath = try #require(rev1Records[0].audioFileURL)
        let rev1DBTracks = try db1.trackPoints(forFlight: flightID)
        try #require(rev1DBTracks.count == 2)
        let rev1Phases = try db1.phaseMarkers(forFlight: flightID)
        let rev1Events = try db1.bundleEvents(forFlight: flightID)

        // Construct distinguishable Rev 2 with SAME flightID and sessionID
        let writer2 = try FlightBundleWriter(
            rootDirectory: src2,
            flightID: flightID,
            sessionID: sharedSession,
            source: .iphone,
            startedAt: t0.addingTimeInterval(40),
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N111T"
        )
        let chunker2 = try ChunkedWAVRecorder(directoryURL: writer2.bundleURL, chunkDurationSeconds: 1)
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1600))
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1600))
        _ = try await chunker2.finish(at: t0.addingTimeInterval(42))
        try await writer2.appendTrackPoint(TrackPointRecord(flightID: flightID, timestamp: t0.addingTimeInterval(40), latitude: 39.8000, longitude: -120.1000, altitudeFeet: 5200, groundSpeedKnots: 130, verticalSpeedFPM: 0, courseDegrees: 180))
        try await writer2.seal(endedAt: t0.addingTimeInterval(42))
        let rev2 = writer2.bundleURL
        let pkg2 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev2, toDirectory: exportDir.appendingPathComponent("R2", isDirectory: true), validateFlightAllowed: { _ in })

        struct SimulatedSaveFailure: LocalizedError {
            var errorDescription: String? { "Simulated SwiftData save failure" }
        }

        // 1. AirDrop entry point fails SwiftData save -> saved bundle manifest, SwiftData record, GRDB telemetry, and WAV MUST roll back to Rev 1!
        await #expect(throws: SimulatedSaveFailure.self) {
            _ = try await FlightBundleImporter.importIncomingPackage(
                from: pkg2,
                modelContext: ModelContext(container1),
                appState: appState1,
                bundlesRoot: localBundles,
                recordingsDirectory: audioDir,
                recordingDatabase: db1,
                beforeSwiftDataSave: { throw SimulatedSaveFailure() }
            )
        }
        #expect(try directoryFileMap(at: savedBundleURL) == rev1DirMap)
        #expect(try Data(contentsOf: savedBundleURL.appendingPathComponent("manifest.json")) == rev1ManifestBytes)
        #expect(try Data(contentsOf: rev1WAVURL) == rev1WAVBytes)
        let afterAirDropTracks = try db1.trackPoints(forFlight: flightID)
        #expect(trackSnapshots(afterAirDropTracks) == trackSnapshots(rev1DBTracks))
        #expect(phaseSnapshots(try db1.phaseMarkers(forFlight: flightID)) == phaseSnapshots(rev1Phases))
        #expect(eventSnapshots(try db1.bundleEvents(forFlight: flightID)) == eventSnapshots(rev1Events))
        let afterAirDropRecords = try ModelContext(container1).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID })
        )
        try #require(afterAirDropRecords.count == 1)
        #expect(abs(afterAirDropRecords[0].startDate.timeIntervalSince(rev1StartDate)) < 0.001)
        #expect(afterAirDropRecords[0].importTransactionID == rev1TxID)
        #expect(afterAirDropRecords[0].audioFileURL == rev1AudioPath)

        // 2. P2P entry point fails SwiftData save -> saved bundle manifest, SwiftData record, GRDB telemetry, and WAV MUST ALSO stay rolled back to Rev 1!
        try FileManager.default.copyItem(at: rev2, to: serverBundles.appendingPathComponent(sharedSession, isDirectory: true))
        let server = LocalSyncServer(bundlesRootURL: serverBundles, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        let controller = await MainActor.run { () -> RecorderSyncController in
            let c = RecorderSyncController()
            c.manualAddress = "127.0.0.1:\(port)"
            c.pin = pin
            return c
        }
        await controller.connectAndListBundles()
        let summary2 = try #require(await MainActor.run { controller.remoteBundles.first { $0.sessionID == sharedSession } })
        await controller.importRemoteBundle(
            summary2,
            modelContext: ModelContext(container1),
            appState: appState1,
            bundlesRoot: localBundles,
            recordingsDirectory: audioDir,
            recordingDatabase: db1,
            beforeSwiftDataSave: { throw SimulatedSaveFailure() }
        )
        let p2pError = await MainActor.run { controller.errorMessage }
        #expect(p2pError == SimulatedSaveFailure().localizedDescription)
        #expect(!FileManager.default.fileExists(atPath: FlightBundleImporter.journalURL(forFlightID: flightID, in: audioDir).path))
        #expect(await MainActor.run { appState1.isFlightQuarantined(flightID) } == false)
        #expect(try directoryFileMap(at: savedBundleURL) == rev1DirMap)
        #expect(try Data(contentsOf: savedBundleURL.appendingPathComponent("manifest.json")) == rev1ManifestBytes)
        #expect(try Data(contentsOf: rev1WAVURL) == rev1WAVBytes)
        let afterP2PTracks = try db1.trackPoints(forFlight: flightID)
        #expect(trackSnapshots(afterP2PTracks) == trackSnapshots(rev1DBTracks))
        #expect(phaseSnapshots(try db1.phaseMarkers(forFlight: flightID)) == phaseSnapshots(rev1Phases))
        #expect(eventSnapshots(try db1.bundleEvents(forFlight: flightID)) == eventSnapshots(rev1Events))
        let afterP2PRecords = try ModelContext(container1).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID })
        )
        try #require(afterP2PRecords.count == 1)
        #expect(abs(afterP2PRecords[0].startDate.timeIntervalSince(rev1StartDate)) < 0.001)
        #expect(afterP2PRecords[0].importTransactionID == rev1TxID)
        #expect(afterP2PRecords[0].audioFileURL == rev1AudioPath)

        // 3. Interrupted rollback through AirDrop -> crash recovery on reopened disk stores restores saved bundle + GRDB + WAV + SwiftData to Rev 1!
        await #expect(throws: FlightImportError.self) {
            _ = try await FlightBundleImporter.importIncomingPackage(
                from: pkg2,
                modelContext: ModelContext(container1),
                appState: appState1,
                bundlesRoot: localBundles,
                recordingsDirectory: audioDir,
                recordingDatabase: db1,
                beforeSwiftDataSave: { throw SimulatedSaveFailure() },
                beforeRollbackRestore: { throw SimulatedSaveFailure() }
            )
        }
        let dbPool2 = try DatabasePool(path: dbURL.path)
        let db2 = try RecordingDatabase(dbPool: dbPool2)
        let container2 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))
        let appState2 = await MainActor.run { AppState() }
        let report = await appState2.runStartupRecoveryIfNeeded(
            modelContainer: container2,
            recordingsDirectory: audioDir,
            bundlesDirectory: localBundles,
            recordingDatabase: db2
        )
        #expect(report.recoveredFlightIDs == [flightID])
        #expect(report.errors.isEmpty)
        let afterRecoveryRecords = try ModelContext(container2).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID })
        )
        try #require(afterRecoveryRecords.count == 1)
        #expect(abs(afterRecoveryRecords[0].startDate.timeIntervalSince(rev1StartDate)) < 0.001)
        #expect(afterRecoveryRecords[0].importTransactionID == rev1TxID)
        #expect(afterRecoveryRecords[0].audioFileURL == rev1AudioPath)
        #expect(try directoryFileMap(at: savedBundleURL) == rev1DirMap)
        #expect(try Data(contentsOf: savedBundleURL.appendingPathComponent("manifest.json")) == rev1ManifestBytes)
        #expect(try Data(contentsOf: rev1WAVURL) == rev1WAVBytes)
        await server.stop()
        let recoveredTracks = try db2.trackPoints(forFlight: flightID)
        #expect(trackSnapshots(recoveredTracks) == trackSnapshots(rev1DBTracks))
        #expect(phaseSnapshots(try db2.phaseMarkers(forFlight: flightID)) == phaseSnapshots(rev1Phases))
        #expect(eventSnapshots(try db2.bundleEvents(forFlight: flightID)) == eventSnapshots(rev1Events))
    }

    @Test func quarantineEnteredImmediatelyBeforeBundleReplacementBlocksPromotionAtomically() async throws {
        let dir = try makeTempDir("quarantine-critical-section")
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

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let sharedSession = "20261206T235958Z_ATOM"
        let t0 = Date(timeIntervalSince1970: 1_760_998_000)

        let (_, rev1) = try await createSealedBundle(at: src1, flightID: flightID, sessionID: sharedSession, tail: "N222Q", startedAt: t0, amplitude: 240)
        let pkg1 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev1, toDirectory: exportDir.appendingPathComponent("R1", isDirectory: true), validateFlightAllowed: { _ in })

        let appState = await MainActor.run { AppState() }
        let baseline = try await FlightBundleImporter.importIncomingPackage(
            from: pkg1,
            modelContext: ModelContext(container),
            appState: appState,
            bundlesRoot: localBundles,
            recordingsDirectory: audioDir,
            recordingDatabase: db
        )
        let savedBundleURL = localBundles.appendingPathComponent(sharedSession, isDirectory: true)
        let rev1ManifestBytes = try Data(contentsOf: savedBundleURL.appendingPathComponent("manifest.json"))
        let rev1WAVBytes = try Data(contentsOf: try #require(baseline.stitchedAudioURL))
        let preRaceRecords = try ModelContext(container).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID })
        )
        try #require(preRaceRecords.count == 1)
        let rev1StartDate = preRaceRecords[0].startDate
        let rev1TxID = try #require(preRaceRecords[0].importTransactionID)
        let rev1AudioPath = try #require(preRaceRecords[0].audioFileURL)

        // Build Rev 2
        let writer2 = try FlightBundleWriter(
            rootDirectory: src2,
            flightID: flightID,
            sessionID: sharedSession,
            source: .iphone,
            startedAt: t0.addingTimeInterval(50),
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N222Q"
        )
        let chunker2 = try ChunkedWAVRecorder(directoryURL: writer2.bundleURL, chunkDurationSeconds: 1)
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1550))
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1550))
        _ = try await chunker2.finish(at: t0.addingTimeInterval(52))
        try await writer2.appendTrackPoint(TrackPointRecord(flightID: flightID, timestamp: t0.addingTimeInterval(50), latitude: 39.9000, longitude: -120.2000, altitudeFeet: 5800, groundSpeedKnots: 140, verticalSpeedFPM: 0, courseDegrees: 210))
        try await writer2.seal(endedAt: t0.addingTimeInterval(52))
        let pkg2 = try OpenEFBPackageExporter.exportPackage(bundleURL: writer2.bundleURL, toDirectory: exportDir.appendingPathComponent("R2", isDirectory: true), validateFlightAllowed: { _ in })

        // Race: trigger quarantineFlight AFTER initial validator + manifest check passed, right before critical section.
        // Gate rejection MUST clean up without entering restoreFromJournal at all.
        do {
            _ = try await FlightBundleImporter.importIncomingPackage(
                from: pkg2,
                modelContext: ModelContext(container),
                appState: appState,
                bundlesRoot: localBundles,
                recordingsDirectory: audioDir,
                recordingDatabase: db,
                beforeRollbackRestore: {
                    Issue.record("restoreFromJournal must not be entered when quarantine gate rejects before live writes")
                },
                beforeBundleReplace: {
                    await MainActor.run {
                        appState.quarantineFlight(flightID, reason: "Quarantined right before replacement")
                    }
                }
            )
            Issue.record("Expected FlightImportError.flightQuarantined when quarantine fired before replacement critical section")
        } catch let error as FlightImportError {
            guard case .flightQuarantined(let blockedID) = error else {
                Issue.record("Expected flightQuarantined, got \(error)")
                return
            }
            #expect(blockedID == flightID)
        }

        // Rev 1 saved bundle manifest, SwiftData record, GRDB tracks, and WAV are 100% preserved
        #expect(try Data(contentsOf: savedBundleURL.appendingPathComponent("manifest.json")) == rev1ManifestBytes)
        #expect(try Data(contentsOf: try #require(baseline.stitchedAudioURL)) == rev1WAVBytes)
        let postRaceRecords = try ModelContext(container).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID })
        )
        try #require(postRaceRecords.count == 1)
        #expect(abs(postRaceRecords[0].startDate.timeIntervalSince(rev1StartDate)) < 0.001)
        #expect(postRaceRecords[0].importTransactionID == rev1TxID)
        #expect(postRaceRecords[0].audioFileURL == rev1AudioPath)
        let dbTracks = try db.trackPoints(forFlight: flightID)
        try #require(dbTracks.count == 2)
        #expect(abs(dbTracks[0].latitude - 37.7210) < 0.01)
    }

    @Test func concurrentDifferentFlightIDsSameSessionCollisionDoesNotDeleteCommittedBundle() async throws {
        let dir = try makeTempDir("concurrent-diff-flight-same-session")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let exportDir = dir.appendingPathComponent("Export", isDirectory: true)
        let srcA = dir.appendingPathComponent("SrcA", isDirectory: true)
        let srcB = dir.appendingPathComponent("SrcB", isDirectory: true)
        for d in [audioDir, localBundles, exportDir, srcA, srcB] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))
        let appState = await MainActor.run { AppState() }
        _ = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            bundlesDirectory: localBundles,
            recordingDatabase: db
        )

        let flightA = UUID()
        let flightB = UUID()
        let sharedSession = "20261206T235950Z_COLL"
        let t0 = Date(timeIntervalSince1970: 1_760_999_000)

        let (_, bundleA) = try await createSealedBundle(at: srcA, flightID: flightA, sessionID: sharedSession, tail: "N111A", startedAt: t0, amplitude: 250)
        let (_, bundleB) = try await createSealedBundle(at: srcB, flightID: flightB, sessionID: sharedSession, tail: "N222B", startedAt: t0.addingTimeInterval(30), amplitude: 950)
        let pkgA = try OpenEFBPackageExporter.exportPackage(bundleURL: bundleA, toDirectory: exportDir.appendingPathComponent("A", isDirectory: true), validateFlightAllowed: { _ in })
        let pkgB = try OpenEFBPackageExporter.exportPackage(bundleURL: bundleB, toDirectory: exportDir.appendingPathComponent("B", isDirectory: true), validateFlightAllowed: { _ in })

        // Race Flight A and Flight B (different flightIDs, identical sessionID) against an empty destination
        let outcomes: [Result<ImportedFlightResult, Error>] = await withTaskGroup(of: Result<ImportedFlightResult, Error>.self) { group in
            group.addTask {
                do {
                    return .success(try await FlightBundleImporter.importIncomingPackage(
                        from: pkgA,
                        modelContext: ModelContext(container),
                        appState: appState,
                        bundlesRoot: localBundles,
                        recordingsDirectory: audioDir,
                        recordingDatabase: db
                    ))
                } catch {
                    return .failure(error)
                }
            }
            group.addTask {
                do {
                    return .success(try await FlightBundleImporter.importIncomingPackage(
                        from: pkgB,
                        modelContext: ModelContext(container),
                        appState: appState,
                        bundlesRoot: localBundles,
                        recordingsDirectory: audioDir,
                        recordingDatabase: db
                    ))
                } catch {
                    return .failure(error)
                }
            }
            var collected: [Result<ImportedFlightResult, Error>] = []
            for await r in group { collected.append(r) }
            return collected
        }

        let winners = outcomes.compactMap { if case .success(let res) = $0 { return res }; return nil }
        let losers = outcomes.compactMap { if case .failure(let err) = $0 { return err }; return nil }
        #expect(winners.count == 1)
        #expect(losers.count == 1)
        let winner = try #require(winners.first)
        guard let collisionErr = losers.first as? LocalSyncError, case .flightIDCollision = collisionErr else {
            Issue.record("Expected LocalSyncError.flightIDCollision, got \(String(describing: losers.first))")
            return
        }

        // Loser's cleanup MUST NOT delete the winner's committed saved bundle
        let committedBundleURL = localBundles.appendingPathComponent(sharedSession, isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: committedBundleURL.path))
        let loadedWinner = try FlightBundleReader.read(bundleURL: committedBundleURL, verifyChecksums: true)
        #expect(loadedWinner.manifest.flightID == winner.flightID)
        #expect(try db.trackPoints(forFlight: winner.flightID).count == 2)
    }

    @Test func identicalManifestDifferentChunkBytesRollsBackSavedBundleAudio() async throws {
        let dir = try makeTempDir("identical-manifest-diff-chunks")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let src1 = dir.appendingPathComponent("Src1", isDirectory: true)
        let src2 = dir.appendingPathComponent("Src2", isDirectory: true)
        for d in [audioDir, localBundles, src1, src2] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let sharedSession = "20261206T235949Z_SAME"
        let t0 = Date(timeIntervalSince1970: 1_760_999_900)
        // Same flightID, sessionID, tail, startedAt, and endedAt -> identical manifest.json bytes, DIFFERENT WAV chunk amplitudes!
        let (_, rev1) = try await createSealedBundle(at: src1, flightID: flightID, sessionID: sharedSession, tail: "N500M", startedAt: t0, amplitude: 200)
        let (_, rev2) = try await createSealedBundle(at: src2, flightID: flightID, sessionID: sharedSession, tail: "N500M", startedAt: t0, amplitude: 2400)
        let rev1Loaded = try FlightBundleReader.read(bundleURL: rev1, verifyChecksums: true)
        let rev2Loaded = try FlightBundleReader.read(bundleURL: rev2, verifyChecksums: true)
        let rev1ChunkName = try #require(rev1Loaded.chunks.first?.fileURL.lastPathComponent)
        let rev2ChunkName = try #require(rev2Loaded.chunks.first?.fileURL.lastPathComponent)
        let rev1ManifestBytes = try Data(contentsOf: rev1.appendingPathComponent("manifest.json"))
        let rev2ManifestBytes = try Data(contentsOf: rev2.appendingPathComponent("manifest.json"))
        let rev1ChunkBytes = try Data(contentsOf: rev1.appendingPathComponent(rev1ChunkName))
        let rev2ChunkBytes = try Data(contentsOf: rev2.appendingPathComponent(rev2ChunkName))
        #expect(rev1ManifestBytes == rev2ManifestBytes)
        #expect(rev1ChunkBytes != rev2ChunkBytes)

        let expectedRev1Stitched = dir.appendingPathComponent("expected-rev1.wav")
        _ = try FlightBundleReader.stitchChunksToWAV(bundleURL: rev1, destinationURL: expectedRev1Stitched)
        let expectedRev1StitchedBytes = try Data(contentsOf: expectedRev1Stitched)

        let savedDest = localBundles.appendingPathComponent(sharedSession, isDirectory: true)
        let rev1Result = try await FlightBundleImporter.importBundle(
            from: rev1,
            modelContext: ModelContext(container),
            recordingDatabase: db,
            recordingsDirectory: audioDir,
            promoteBundleTo: savedDest
        )
        #expect(try Data(contentsOf: try #require(rev1Result.stitchedAudioURL)) == expectedRev1StitchedBytes)
        #expect(try Data(contentsOf: savedDest.appendingPathComponent(rev1ChunkName)) == rev1ChunkBytes)

        struct SimulatedSaveError: Error, LocalizedError {
            var errorDescription: String? { "simulated identical-manifest failure" }
        }
        var sawRev2PromotedAtSave = false
        do {
            _ = try await FlightBundleImporter.importBundle(
                from: rev2,
                modelContext: ModelContext(container),
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                promoteBundleTo: savedDest,
                onAwaitSwiftDataSave: {
                    let installedAtSave = try Data(contentsOf: savedDest.appendingPathComponent(rev2ChunkName))
                    #expect(installedAtSave == rev2ChunkBytes)
                    sawRev2PromotedAtSave = (installedAtSave == rev2ChunkBytes)
                    throw SimulatedSaveError()
                }
            )
            Issue.record("Expected SimulatedSaveError")
        } catch let err as SimulatedSaveError {
            #expect(err.localizedDescription == "simulated identical-manifest failure")
        }
        #expect(sawRev2PromotedAtSave == true)

        // Journal must be gone and EVERY filename + byte inside savedDest MUST match rev1 (NOT rev2 or mixed bundle)!
        let journalURL = FlightBundleImporter.journalURL(forFlightID: flightID, in: audioDir)
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
        let restoredVerified = try FlightBundleReader.read(bundleURL: savedDest, verifyChecksums: true)
        #expect(restoredVerified.chunks.count == rev1Loaded.chunks.count)
        #expect(try directoryFileMap(at: savedDest) == directoryFileMap(at: rev1))
        #expect(try Data(contentsOf: audioDir.appendingPathComponent("\(flightID.uuidString).wav")) == expectedRev1StitchedBytes)

        // Equal-manifest revision guard check: stale journal pointing at identical-manifest rev2 digest
        // while savedDest holds rev1 MUST refuse to clobber rev1 and quarantine ONLY flightID!
        let committedRec = try #require(try ModelContext(container).fetch(FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID })).first)
        let rev2Digest = try FlightBundleImporter.bundleRevisionDigest(at: rev2)
        let staleIdenticalManifestJournal = FlightImportRecoveryJournal(
            transactionID: UUID(),
            flightID: flightID,
            sessionID: sharedSession,
            hadPriorFlightRecord: true,
            priorImportTransactionID: committedRec.importTransactionID,
            finalAudioPath: audioDir.appendingPathComponent("\(flightID.uuidString).wav").path,
            backupAudioPath: audioDir.appendingPathComponent(".backup-\(flightID.uuidString)-same.wav").path,
            hadExistingAudio: false,
            promoteBundlePath: savedDest.path,
            backupBundlePath: audioDir.appendingPathComponent(".backup-bundle-\(flightID.uuidString)-same").path,
            hadExistingBundle: false,
            priorBundleDigestSHA256: nil,
            promotedBundleDigestSHA256: rev2Digest,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        try enc.encode(staleIdenticalManifestJournal).write(to: journalURL)

        let guardState = await MainActor.run { AppState() }
        let guardReport = await guardState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            bundlesDirectory: localBundles,
            recordingDatabase: db
        )
        #expect(guardReport.recoveredCount == 0)
        #expect(guardReport.requiresGlobalQuarantine == false)
        #expect(guardReport.quarantinedFlightIDs == [flightID])
        #expect(try Data(contentsOf: savedDest.appendingPathComponent(rev1ChunkName)) == rev1ChunkBytes)
    }

    @Test func concurrentStageIncomingPackageWaitsBehindImportAndRevisionGuardProtectsNewerRevision() async throws {
        let dir = try makeTempDir("stage-wait-revision-guard")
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

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let sharedSession = "20261206T235942Z_WAIT"
        let t0 = Date(timeIntervalSince1970: 1_760_999_400)
        let (_, rev1) = try await createSealedBundle(at: src1, flightID: flightID, sessionID: sharedSession, tail: "N14A", startedAt: t0, amplitude: 250)
        let (_, rev2) = try await createSealedBundle(at: src2, flightID: flightID, sessionID: sharedSession, tail: "N14A", startedAt: t0.addingTimeInterval(35), amplitude: 1500)
        let pkg1 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev1, toDirectory: exportDir.appendingPathComponent("R1", isDirectory: true), validateFlightAllowed: { _ in })
        let pkg2 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev2, toDirectory: exportDir.appendingPathComponent("R2", isDirectory: true), validateFlightAllowed: { _ in })
        let rev1ManifestBytes = try Data(contentsOf: rev1.appendingPathComponent("manifest.json"))
        let rev2ManifestBytes = try Data(contentsOf: rev2.appendingPathComponent("manifest.json"))
        let savedDest = localBundles.appendingPathComponent(sharedSession, isDirectory: true)

        let appState = await MainActor.run { AppState() }
        _ = await appState.runStartupRecoveryIfNeeded(modelContainer: container, recordingsDirectory: audioDir, bundlesDirectory: localBundles, recordingDatabase: db)

        let enteredSave = SyncTestLatch()
        let releaseSave = SyncTestLatch()
        struct SimulatedFailure: Error {}

        // Pause rev1 inside transaction right before SwiftData fails -> holds AsyncDestinationLock on savedDest
        let staged1 = try OpenEFBPackageExporter.stageIncomingPackageForImport(from: pkg1, into: localBundles, validateFlightAllowed: { _ in })
        let importTask1 = Task { @MainActor in
            do {
                _ = try await FlightBundleImporter.importBundle(
                    from: staged1.immutableImportCopyURL,
                    modelContext: ModelContext(container),
                    recordingDatabase: db,
                    recordingsDirectory: audioDir,
                    promoteBundleTo: staged1.promotedBundleURL,
                    onAwaitSwiftDataSave: {
                        enteredSave.signal()
                        await releaseSave.wait()
                        throw SimulatedFailure()
                    }
                )
                Issue.record("Expected SimulatedFailure from rev1")
            } catch is SimulatedFailure {
                // Expected rollback
            }
        }

        let entered = await enteredSave.wait(timeoutSeconds: 3.0)
        #expect(entered == true)

        // Start stageIncomingPackage for rev2 concurrently: await bounded deterministic lock-waiter signal before releasing rev1!
        let rev2Queued = SyncTestLatch()
        let stageRev2Task = Task {
            try await OpenEFBPackageExporter.stageIncomingPackage(
                from: pkg2,
                into: localBundles,
                validateFlightAllowed: { _ in },
                onWaitingForDestinationLock: {
                    rev2Queued.signal()
                }
            )
        }
        do {
            defer { releaseSave.signal() }
            let observedContention = await rev2Queued.wait(timeoutSeconds: 3.0)
            #expect(observedContention == true)
            #expect(try Data(contentsOf: savedDest.appendingPathComponent("manifest.json")) == rev1ManifestBytes)
        }
        try await importTask1.value
        let stagedURL2 = try await stageRev2Task.value
        #expect(try Data(contentsOf: stagedURL2.appendingPathComponent("manifest.json")) == rev2ManifestBytes)

        // Also verify revision guard: if a stale journal claims promotedBundleDigestSHA256 == rev1Digest while savedDest holds rev2, recovery refuses to clobber rev2
        let rev1Digest = try FlightBundleImporter.bundleRevisionDigest(at: rev1)
        let staleJournal = FlightImportRecoveryJournal(
            transactionID: UUID(),
            flightID: flightID,
            sessionID: sharedSession,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: audioDir.appendingPathComponent("\(flightID.uuidString).wav").path,
            backupAudioPath: audioDir.appendingPathComponent(".backup-\(flightID.uuidString)-guard.wav").path,
            hadExistingAudio: false,
            promoteBundlePath: savedDest.path,
            backupBundlePath: audioDir.appendingPathComponent(".backup-bundle-\(flightID.uuidString)-guard").path,
            hadExistingBundle: false,
            priorBundleDigestSHA256: nil,
            promotedBundleDigestSHA256: rev1Digest,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        try enc.encode(staleJournal).write(to: FlightBundleImporter.journalURL(forFlightID: flightID, in: audioDir))

        let checkState = await MainActor.run { AppState() }
        let report = await checkState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            bundlesDirectory: localBundles,
            recordingDatabase: db
        )
        #expect(report.recoveredCount == 0)
        #expect(report.requiresGlobalQuarantine == false)
        #expect(report.quarantinedFlightIDs == [flightID])
        #expect(await MainActor.run { checkState.isFlightQuarantined(flightID) })
        #expect(FileManager.default.fileExists(atPath: savedDest.path))
        #expect(try Data(contentsOf: savedDest.appendingPathComponent("manifest.json")) == rev2ManifestBytes)
    }

}
