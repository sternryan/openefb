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
struct FlightBundleRecoveryTests1 {
    @Test @MainActor func diskBackedCrashAfterSavePreservesCommitAndInterruptedRollbackStaysRecoverable() async throws {
        let dir = try makeTempDir("disk-crash-recovery")
        defer { try? FileManager.default.removeItem(at: dir) }

        let v1Root = dir.appendingPathComponent("V1", isDirectory: true)
        let v2Root = dir.appendingPathComponent("V2", isDirectory: true)
        let audioDir = dir.appendingPathComponent("Audio", isDirectory: true)
        let storeURL = dir.appendingPathComponent("swiftdata.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        try FileManager.default.createDirectory(at: v1Root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v2Root, withIntermediateDirectories: true)

        let flightA = UUID()
        let flightB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_500_000)
        let (_, bundleA1) = try await createSealedBundle(at: v1Root, flightID: flightA, tail: "N501A", startedAt: t0, amplitude: 300)
        let (_, bundleA2) = try await createSealedBundle(at: v2Root, flightID: flightA, tail: "N501A", startedAt: t0.addingTimeInterval(30), amplitude: 850)
        let (_, bundleB) = try await createSealedBundle(at: v2Root, flightID: flightB, tail: "N602B", startedAt: t0.addingTimeInterval(90), amplitude: 700)

        let dbPool1 = try DatabasePool(path: dbURL.path)
        let db1 = try RecordingDatabase(dbPool: dbPool1)
        let config1 = ModelConfiguration(url: storeURL)
        let container1 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: config1)

        // Seed flightA baseline cleanly
        let baselineRes = try await FlightBundleImporter.importBundle(
            from: bundleA1,
            modelContext: container1.mainContext,
            recordingDatabase: db1,
            recordingsDirectory: audioDir
        )
        let baselineWAV = try #require(baselineRes.stitchedAudioURL)
        let baselineWAVBytes = try Data(contentsOf: baselineWAV)
        let aBaselineRecords = try ModelContext(container1).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightA })
        )
        try #require(aBaselineRecords.count == 1)
        let aTxID = try #require(aBaselineRecords[0].importTransactionID)
        let aAudioPath = try #require(aBaselineRecords[0].audioFileURL)
        let aBaselineTracks = try db1.trackPoints(forFlight: flightA)

        // 1. First-time import of flightB with simulated crash IMMEDIATELY AFTER SwiftData commit
        //    (journal still present on disk!)
        let bRes = try await FlightBundleImporter.importBundle(
            from: bundleB,
            modelContext: container1.mainContext,
            recordingDatabase: db1,
            recordingsDirectory: audioDir,
            simulateExitAfterSwiftDataSave: true
        )
        let bWAV = try #require(bRes.stitchedAudioURL)
        let bWAVBytes = try Data(contentsOf: bWAV)
        let bPersistedBeforeCrash = try ModelContext(container1).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightB })
        )
        try #require(bPersistedBeforeCrash.count == 1)
        let bTxID = try #require(bPersistedBeforeCrash[0].importTransactionID)
        let bAudioPathBeforeCrash = try #require(bPersistedBeforeCrash[0].audioFileURL)
        let bJournal = FlightBundleImporter.journalURL(forFlightID: flightB, in: audioDir)
        #expect(FileManager.default.fileExists(atPath: bJournal.path))

        // 2. Re-import of flightA fails save AND interrupts right BEFORE deleting journal after restoring WAV!
        struct SimulatedCrash: Error {}
        await #expect(throws: FlightImportError.self) {
            _ = try await FlightBundleImporter.importBundle(
                from: bundleA2,
                modelContext: container1.mainContext,
                recordingDatabase: db1,
                recordingsDirectory: audioDir,
                beforeSwiftDataSave: { throw SimulatedCrash() },
                beforeJournalDelete: { throw SimulatedCrash() }
            )
        }
        let aJournal = FlightBundleImporter.journalURL(forFlightID: flightA, in: audioDir)
        #expect(FileManager.default.fileExists(atPath: aJournal.path))

        // 3. Reopen fresh disk-backed ModelContainer & Database and invoke AppState startup recovery path!
        let dbPool2 = try DatabasePool(path: dbURL.path)
        let db2 = try RecordingDatabase(dbPool: dbPool2)
        let config2 = ModelConfiguration(url: storeURL)
        let container2 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: config2)
        let appState = AppState()

        let reconciled = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container2,
            recordingsDirectory: audioDir,
            recordingDatabase: db2
        )
        #expect(reconciled.recoveredCount == 2)
        #expect(reconciled.errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: bJournal.path))
        #expect(!FileManager.default.fileExists(atPath: aJournal.path))

        // Committed flightB must NOT be undone by recovery (fresh SwiftData context + GRDB + WAV all intact!)
        let verifyContextB = ModelContext(container2)
        let recsB = try verifyContextB.fetch(FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightB }))
        try #require(recsB.count == 1)
        #expect(recsB[0].importTransactionID == bTxID)
        #expect(recsB[0].audioFileURL == bAudioPathBeforeCrash)
        let recoveredBWAVURL = URL(fileURLWithPath: try #require(recsB[0].audioFileURL))
        #expect(try Data(contentsOf: recoveredBWAVURL) == bWAVBytes)
        #expect(try db2.trackPoints(forFlight: flightB).count == 2)

        // FlightA's interrupted rollback restored baseline SwiftData record, txID, audio URL, WAV, and GRDB telemetry BEFORE retry!
        let recsABeforeRetry = try ModelContext(container2).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightA })
        )
        try #require(recsABeforeRetry.count == 1)
        #expect(recsABeforeRetry[0].importTransactionID == aTxID)
        #expect(recsABeforeRetry[0].audioFileURL == aAudioPath)
        #expect(trackSnapshots(try db2.trackPoints(forFlight: flightA)) == trackSnapshots(aBaselineTracks))
        #expect(try Data(contentsOf: baselineWAV) == baselineWAVBytes)
        let retryA2 = try await FlightBundleImporter.importBundle(
            from: bundleA2,
            modelContext: container2.mainContext,
            recordingDatabase: db2,
            recordingsDirectory: audioDir
        )
        #expect(retryA2.flightID == flightA)
        #expect(try Data(contentsOf: baselineWAV) != baselineWAVBytes)
        let recsAAfterRetry = try ModelContext(container2).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightA })
        )
        try #require(recsAAfterRetry.count == 1)
        #expect(recsAAfterRetry[0].importTransactionID != nil)
        #expect(recsAAfterRetry[0].importTransactionID != aTxID)
    }

    @Test @MainActor func startupRecoveryIsolatesCorruptJournalPreservesSubsecondDatesAndQuarantines() async throws {
        let dir = try makeTempDir("recovery-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let dbPool1 = try DatabasePool(path: dbURL.path)
        let db1 = try RecordingDatabase(dbPool: dbPool1)
        let container1 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightGood = UUID()
        let flightCorrupt = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_760_600_000.125)
        let subsecondOffsets: [TimeInterval] = [0.0, 0.250, 0.500, 0.750]
        let priorTracks = subsecondOffsets.map { offset in
            TrackPointRecord(
                flightID: flightGood,
                timestamp: baseDate.addingTimeInterval(offset),
                latitude: 37.72 + offset * 0.001,
                longitude: -122.22,
                altitudeFeet: 1500,
                groundSpeedKnots: 110,
                verticalSpeedFPM: 0,
                courseDegrees: 280
            )
        }
        let priorPhase = PhaseMarkerRecord(
            flightID: flightGood,
            phase: FlightPhaseType.cruise.rawValue,
            startTimestamp: baseDate.addingTimeInterval(0.250),
            endTimestamp: baseDate.addingTimeInterval(0.750),
            latitude: 37.72,
            longitude: -122.22
        )
        let priorEvent = BundleEventDBRecord(
            id: UUID(),
            flightID: flightGood,
            timestamp: baseDate.addingTimeInterval(0.500),
            eventType: "subsecond_marker",
            detail: "t+500ms"
        )

        // Seed saved bundle + stores for flightCorrupt BEFORE its corrupt journal exists
        let localBundlesDir = dir.appendingPathComponent("localBundles", isDirectory: true)
        let serverBundlesDir = dir.appendingPathComponent("serverBundles", isDirectory: true)
        let exportDir = dir.appendingPathComponent("exportDir", isDirectory: true)
        let corruptSrcDir = dir.appendingPathComponent("corruptSrc", isDirectory: true)
        for d in [localBundlesDir, serverBundlesDir, exportDir, corruptSrcDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let corruptSession = "20261206T235900Z_CORR"
        let (_, corruptRev1) = try await createSealedBundle(at: corruptSrcDir, flightID: flightCorrupt, sessionID: corruptSession, tail: "N920C", startedAt: baseDate, amplitude: 310)
        let corruptDestBundle = localBundlesDir.appendingPathComponent(corruptSession, isDirectory: true)
        try FileManager.default.copyItem(at: corruptRev1, to: corruptDestBundle)
        let corruptBaselineRes = try await FlightBundleImporter.importBundle(
            from: corruptDestBundle,
            modelContext: container1.mainContext,
            recordingDatabase: db1,
            recordingsDirectory: audioDir
        )
        let corruptBaselineWAVURL = try #require(corruptBaselineRes.stitchedAudioURL)
        let corruptBaselineWAVBytes = try Data(contentsOf: corruptBaselineWAVURL)

        // Seed baseline FlightRecord, baseline WAV, and exact subsecond GRDB rows for flightGood before crash import
        let (_, rev1Bundle) = try await createSealedBundle(at: bundleRoot, flightID: flightGood, tail: "N910G", startedAt: baseDate, amplitude: 220)
        _ = try await FlightBundleImporter.importBundle(
            from: rev1Bundle,
            modelContext: container1.mainContext,
            recordingDatabase: db1,
            recordingsDirectory: audioDir
        )
        try db1.replaceFlightBundleData(
            flightID: flightGood,
            trackPoints: priorTracks,
            phaseMarkers: [priorPhase],
            events: [priorEvent]
        )
        let preImportTracks = try db1.trackPoints(forFlight: flightGood)
        let preImportPhases = try db1.phaseMarkers(forFlight: flightGood)
        let preImportEvents = try db1.bundleEvents(forFlight: flightGood)
        let baselineWAVURL = audioDir.appendingPathComponent("\(flightGood.uuidString).wav")
        let baselineWAVBytes = try Data(contentsOf: baselineWAVURL)

        // Exercise the REAL production FlightBundleImporter journal writer with simulated crash in SwiftData save + rollback
        let (_, rev2Bundle) = try await createSealedBundle(at: bundleRoot, flightID: flightGood, tail: "N910G", startedAt: baseDate.addingTimeInterval(30), amplitude: 950)
        struct SimulatedCrash: Error {}
        do {
            _ = try await FlightBundleImporter.importBundle(
                from: rev2Bundle,
                modelContext: container1.mainContext,
                recordingDatabase: db1,
                recordingsDirectory: audioDir,
                beforeSwiftDataSave: { throw SimulatedCrash() },
                beforeRollbackRestore: { throw SimulatedCrash() }
            )
            Issue.record("Expected rollbackFailed from interrupted import")
        } catch let error as FlightImportError {
            guard case .rollbackFailed(let failedID, _, _) = error else {
                Issue.record("Unexpected FlightImportError: \(error)")
                return
            }
            #expect(failedID == flightGood)
        }

        let goodJournalURL = FlightBundleImporter.journalURL(forFlightID: flightGood, in: audioDir)
        #expect(FileManager.default.fileExists(atPath: goodJournalURL.path))

        let corruptJournalURL = FlightBundleImporter.journalURL(forFlightID: flightCorrupt, in: audioDir)
        try Data("{corrupt json".utf8).write(to: corruptJournalURL)

        // Reopen fresh disk-backed stores on simulated relaunch
        let dbPool2 = try DatabasePool(path: dbURL.path)
        let db2 = try RecordingDatabase(dbPool: dbPool2)
        let container2 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))
        let appState = AppState()

        let report = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container2,
            recordingsDirectory: audioDir,
            recordingDatabase: db2
        )

        #expect(report.recoveredCount == 1)
        #expect(report.quarantinedFlightIDs == [flightCorrupt])
        #expect(report.requiresGlobalQuarantine == false)
        #expect(report.errors.count == 1)
        #expect(appState.isFlightQuarantined(flightCorrupt) == true)
        #expect(appState.isFlightQuarantined(flightGood) == false)
        #expect(appState.importRecoveryError != nil)
        #expect(appState.didRunImportRecovery == false)
        #expect(!FileManager.default.fileExists(atPath: goodJournalURL.path))
        #expect(FileManager.default.fileExists(atPath: corruptJournalURL.path))
        #expect(try Data(contentsOf: baselineWAVURL) == baselineWAVBytes)

        let restoredTracks = try db2.trackPoints(forFlight: flightGood)
        #expect(restoredTracks.count == preImportTracks.count)
        for (restored, expected) in zip(restoredTracks, preImportTracks) {
            #expect(abs(restored.timestamp.timeIntervalSince(expected.timestamp)) < 0.0005)
        }
        let restoredPhases = try db2.phaseMarkers(forFlight: flightGood)
        try #require(restoredPhases.count == 1)
        #expect(abs(restoredPhases[0].startTimestamp.timeIntervalSince(preImportPhases[0].startTimestamp)) < 0.0005)
        let restoredEnd = try #require(restoredPhases[0].endTimestamp)
        let expectedEnd = try #require(preImportPhases[0].endTimestamp)
        #expect(abs(restoredEnd.timeIntervalSince(expectedEnd)) < 0.0005)

        let restoredEvents = try db2.bundleEvents(forFlight: flightGood)
        try #require(restoredEvents.count == 1)
        #expect(abs(restoredEvents[0].timestamp.timeIntervalSince(preImportEvents[0].timestamp)) < 0.0005)

        // Individual quarantine (requiresGlobalQuarantine == false) MUST block BOTH AirDrop AND P2P
        // from overwriting flightCorrupt's saved bundle, SwiftData record, GRDB telemetry, or WAV!
        let writerCorruptRev2 = try FlightBundleWriter(
            rootDirectory: corruptSrcDir,
            flightID: flightCorrupt,
            sessionID: corruptSession,
            source: .iphone,
            startedAt: baseDate.addingTimeInterval(60),
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N920C"
        )
        let corruptChunker2 = try ChunkedWAVRecorder(directoryURL: writerCorruptRev2.bundleURL, chunkDurationSeconds: 1)
        try await corruptChunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1650))
        try await corruptChunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1650))
        _ = try await corruptChunker2.finish(at: baseDate.addingTimeInterval(62))
        try await writerCorruptRev2.appendTrackPoint(TrackPointRecord(flightID: flightCorrupt, timestamp: baseDate.addingTimeInterval(60), latitude: 39.7500, longitude: -120.2500, altitudeFeet: 5500, groundSpeedKnots: 135, verticalSpeedFPM: 0, courseDegrees: 270))
        try await writerCorruptRev2.seal(endedAt: baseDate.addingTimeInterval(62))
        let corruptRev2 = writerCorruptRev2.bundleURL
        let corruptPkg2 = try OpenEFBPackageExporter.exportPackage(bundleURL: corruptRev2, toDirectory: exportDir, validateFlightAllowed: { _ in })

        try FileManager.default.copyItem(at: corruptRev2, to: serverBundlesDir.appendingPathComponent(corruptSession, isDirectory: true))
        let p2pReqPathsLock = OSAllocatedUnfairLock<[String]>(initialState: [])
        let server = LocalSyncServer(
            bundlesRootURL: serverBundlesDir,
            advertiseBonjour: false,
            isFlightShareable: { _ in true },
            onHTTPRequestPath: { path in
                p2pReqPathsLock.withLock { $0.append(path) }
            }
        )
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN

        // 1. AirDrop attempt rejects quarantined flightCorrupt BEFORE promotion
        do {
            _ = try await FlightBundleImporter.importIncomingPackage(
                from: corruptPkg2,
                modelContext: container2.mainContext,
                appState: appState,
                bundlesRoot: localBundlesDir,
                recordingsDirectory: audioDir,
                recordingDatabase: db2
            )
            Issue.record("Expected FlightImportError.flightQuarantined on AirDrop import")
        } catch let error as FlightImportError {
            guard case .flightQuarantined(let blockedID) = error else {
                await server.stop()
                Issue.record("Expected flightQuarantined, got \(error)")
                return
            }
            #expect(blockedID == flightCorrupt)
        }

        // 2. P2P attempt rejects quarantined flightCorrupt BEFORE downloading/promoting (0 manifest/file requests)
        let controller = RecorderSyncController()
        controller.manualAddress = "127.0.0.1:\(port)"
        controller.pin = pin
        await controller.connectAndListBundles()
        let corruptSummary2 = try #require(controller.remoteBundles.first { $0.sessionID == corruptSession })
        p2pReqPathsLock.withLock { $0.removeAll() }
        await controller.importRemoteBundle(
            corruptSummary2,
            modelContext: container2.mainContext,
            appState: appState,
            bundlesRoot: localBundlesDir,
            recordingsDirectory: audioDir,
            recordingDatabase: db2
        )
        #expect(p2pReqPathsLock.withLock { $0 }.isEmpty)
        #expect(controller.errorMessage == FlightImportError.flightQuarantined(flightCorrupt).localizedDescription)

        // Verify original bundle, SwiftData record, GRDB telemetry, and WAV survive BOTH attempts intact
        let survivingBundle = try FlightBundleReader.read(bundleURL: corruptDestBundle, verifyChecksums: true)
        try #require(survivingBundle.trackPoints.count == 2)
        #expect(abs(survivingBundle.trackPoints[0].latitude - 37.7210) < 0.01)
        let corruptRecords = try ModelContext(container2).fetch(
            FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightCorrupt })
        )
        try #require(corruptRecords.count == 1)
        #expect(abs(corruptRecords[0].startDate.timeIntervalSince(baseDate)) < 1.0)
        await server.stop()
        let survivingDBTracks = try db2.trackPoints(forFlight: flightCorrupt)
        try #require(survivingDBTracks.count == 2)
        #expect(abs(survivingDBTracks[0].latitude - 37.7210) < 0.01)
        #expect(try Data(contentsOf: corruptBaselineWAVURL) == corruptBaselineWAVBytes)
    }

    @Test func startupRecoveryWaitsForInFlightImportExclusionAndDoesNotRollBackActiveImport() async throws {
        let dir = try makeTempDir("recovery-exclusion-race")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_800_000)
        let (_, rev1) = try await createSealedBundle(at: bundleRoot, flightID: flightID, tail: "N111X", startedAt: t0, amplitude: 200)
        let (_, rev2) = try await createSealedBundle(at: bundleRoot, flightID: flightID, tail: "N111X", startedAt: t0.addingTimeInterval(20), amplitude: 1200)

        let res1 = try await FlightBundleImporter.importBundle(
            from: rev1,
            modelContext: ModelContext(container),
            recordingDatabase: db,
            recordingsDirectory: audioDir
        )
        let rev1WAVBytes = try Data(contentsOf: try #require(res1.stitchedAudioURL))

        let enteredSave = SyncTestLatch()
        let releaseSave = SyncTestLatch()

        let importTask = Task { @MainActor in
            try await FlightBundleImporter.importBundle(
                from: rev2,
                modelContext: container.mainContext,
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                onAwaitSwiftDataSave: {
                    enteredSave.signal()
                    await releaseSave.wait()
                }
            )
        }

        #expect(await enteredSave.wait(timeoutSeconds: 3.0) == true)

        // Launch concurrent startup recovery while rev2 holds FlightImportExclusion, awaiting deterministic contention!
        let recoveryQueued = SyncTestLatch()
        let recoveryTask = Task {
            try await FlightBundleImporter.recoverPendingImports(
                modelContainer: container,
                recordingsDirectory: audioDir,
                recordingDatabase: db,
                onWaitingForExclusion: { waitingID in
                    if waitingID == flightID {
                        recoveryQueued.signal()
                    }
                }
            )
        }
        do {
            defer { releaseSave.signal() }
            #expect(await recoveryQueued.wait(timeoutSeconds: 3.0) == true)
        }

        let importDone = SyncTestLatch()
        let recoveryDone = SyncTestLatch()
        Task { _ = try? await importTask.value; importDone.signal() }
        Task { _ = try? await recoveryTask.value; recoveryDone.signal() }
        guard await importDone.wait(timeoutSeconds: 3.0) else {
            importTask.cancel()
            recoveryTask.cancel()
            Issue.record("Timed out waiting for importTask after releasing exclusion")
            return
        }
        guard await recoveryDone.wait(timeoutSeconds: 3.0) else {
            recoveryTask.cancel()
            Issue.record("Timed out waiting for queued recoveryTask after import released exclusion")
            return
        }
        let importResult = try await importTask.value
        let recoveryReport = try await recoveryTask.value

        #expect(recoveryReport.recoveredCount == 0)
        #expect(recoveryReport.errors.isEmpty)
        let finalWAVBytes = try Data(contentsOf: try #require(importResult.stitchedAudioURL))
        #expect(finalWAVBytes != rev1WAVBytes)

        let records = try ModelContext(container).fetch(FetchDescriptor<SchemaV1.FlightRecord>())
        try #require(records.count == 1)
        #expect(abs(records[0].startDate.timeIntervalSince(t0.addingTimeInterval(20))) < 1.0)
        let dbTracks = try db.trackPoints(forFlight: flightID)
        try #require(dbTracks.count == 2)
        #expect(abs(dbTracks[0].timestamp.timeIntervalSince(t0.addingTimeInterval(20))) < 1.0)
    }

    @Test @MainActor func globalRecoveryFailureAndRollbackFailureQuarantineFlights() async throws {
        let dir = try makeTempDir("global-quarantine")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let blockedDirFile = dir.appendingPathComponent("not-a-directory")
        try Data("regular file".utf8).write(to: blockedDirFile)

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let appState = AppState()
        let randomFlight = UUID()
        let report = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: blockedDirFile,
            recordingDatabase: db
        )

        #expect(report.requiresGlobalQuarantine == true)
        #expect(!report.errors.isEmpty)
        #expect(appState.requiresGlobalFlightQuarantine == true)
        #expect(appState.isFlightQuarantined(randomFlight) == true)
        #expect(appState.importRecoveryError != nil)

        // Fresh AppState gates all flights until initial scan completes, then clears on empty scan
        let emptyDir = try makeTempDir("empty-recordings")
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let cleanState = AppState()
        let brokenID = UUID()
        let otherID = UUID()
        #expect(cleanState.hasCompletedInitialImportRecoveryScan == false)
        #expect(cleanState.isFlightQuarantined(brokenID) == true)
        let cleanReport = await cleanState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: emptyDir,
            recordingDatabase: db
        )
        #expect(cleanReport.errors.isEmpty)
        #expect(cleanState.hasCompletedInitialImportRecoveryScan == true)
        #expect(cleanState.isFlightQuarantined(brokenID) == false)

        // Per-flight rollback quarantine + clear
        cleanState.quarantineFlight(brokenID, reason: "Rollback failed")
        #expect(cleanState.isFlightQuarantined(brokenID) == true)
        #expect(cleanState.isFlightQuarantined(otherID) == false)
        cleanState.clearQuarantine(for: brokenID)
        #expect(cleanState.isFlightQuarantined(brokenID) == false)
        #expect(cleanState.importRecoveryError == nil)
    }

    @Test func flightHistoryGatedUntilInitialRecoveryScanCompletes() async throws {
        let dir = try makeTempDir("gate-until-scan")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_910_000)
        let (_, bundleURL) = try await createSealedBundle(at: bundleRoot, flightID: flightID, tail: "N401G", startedAt: t0, amplitude: 250)

        let appState = await MainActor.run { AppState() }
        // Before startup recovery scan completes, every flight is gated
        let preScanGated = await MainActor.run {
            !appState.hasCompletedInitialImportRecoveryScan && appState.isFlightQuarantined(flightID)
        }
        #expect(preScanGated == true)

        // Start an import paused while holding FlightImportExclusion + journal on flightID
        let enteredSave = SyncTestLatch()
        let releaseSave = SyncTestLatch()
        let importTask = Task { @MainActor in
            try await FlightBundleImporter.importBundle(
                from: bundleURL,
                modelContext: container.mainContext,
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                onAwaitSwiftDataSave: {
                    enteredSave.signal()
                    await releaseSave.wait()
                }
            )
        }

        do {
            defer { releaseSave.signal() }
            #expect(await enteredSave.wait(timeoutSeconds: 3.0) == true)

            // Launch async startup scan and deterministically wait for it to queue on flightID's exclusion
            let scanQueued = SyncTestLatch()
            let scanTask = Task { @MainActor in
                await appState.runStartupRecoveryIfNeeded(
                    modelContainer: container,
                    recordingsDirectory: audioDir,
                    recordingDatabase: db,
                    onWaitingForExclusion: { waitingID in
                        if waitingID == flightID {
                            scanQueued.signal()
                        }
                    }
                )
            }
            #expect(await scanQueued.wait(timeoutSeconds: 3.0) == true)
            let midScanGated = await MainActor.run {
                !appState.hasCompletedInitialImportRecoveryScan && appState.isFlightQuarantined(flightID)
            }
            #expect(midScanGated == true)

            releaseSave.signal()
            _ = try await importTask.value
            let report = await scanTask.value

            #expect(report.errors.isEmpty)
            let postScanUnlocked = await MainActor.run {
                appState.hasCompletedInitialImportRecoveryScan && !appState.isFlightQuarantined(flightID)
            }
            #expect(postScanUnlocked == true)
        }
    }

    @Test func startupScanPreservesConcurrentRollbackQuarantineAndRetryState() async throws {
        let dir = try makeTempDir("preserve-concurrent-quarantine")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightA = UUID()
        let flightB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_920_000)
        let (_, bundleA) = try await createSealedBundle(at: bundleRoot, flightID: flightA, tail: "N402A", startedAt: t0, amplitude: 300)

        let appState = await MainActor.run { AppState() }
        let enteredSave = SyncTestLatch()
        let releaseSave = SyncTestLatch()

        let importTaskA = Task { @MainActor in
            try await FlightBundleImporter.importBundle(
                from: bundleA,
                modelContext: container.mainContext,
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                onAwaitSwiftDataSave: {
                    enteredSave.signal()
                    await releaseSave.wait()
                }
            )
        }

        do {
            defer { releaseSave.signal() }
            #expect(await enteredSave.wait(timeoutSeconds: 3.0) == true)

            // Begin startup scan and deterministically wait until scan blocks on flightA's exclusion
            let scanQueuedOnA = SyncTestLatch()
            let scanTask = Task { @MainActor in
                await appState.runStartupRecoveryIfNeeded(
                    modelContainer: container,
                    recordingsDirectory: audioDir,
                    recordingDatabase: db,
                    onWaitingForExclusion: { waitingID in
                        if waitingID == flightA {
                            scanQueuedOnA.signal()
                        }
                    }
                )
            }
            #expect(await scanQueuedOnA.wait(timeoutSeconds: 3.0) == true)

            // While scan is blocked waiting on flightA, flightB fails rollback and records quarantine
            await MainActor.run {
                appState.quarantineFlight(flightB, reason: "Flight B rollback failed")
            }

            releaseSave.signal()
            _ = try await importTaskA.value
            let report = await scanTask.value

            #expect(report.quarantinedFlightIDs == [flightB])
            #expect(report.errors == ["Flight B rollback failed"])
            let (doneScan, didRun, quarantinedA, quarantinedB, errText) = await MainActor.run {
                (
                    appState.hasCompletedInitialImportRecoveryScan,
                    appState.didRunImportRecovery,
                    appState.isFlightQuarantined(flightA),
                    appState.isFlightQuarantined(flightB),
                    appState.importRecoveryError
                )
            }
            #expect(doneScan == true)
            #expect(didRun == false)
            #expect(quarantinedA == false)
            #expect(quarantinedB == true)
            #expect(errText?.contains("Flight B rollback failed") == true)
        }
    }

}
