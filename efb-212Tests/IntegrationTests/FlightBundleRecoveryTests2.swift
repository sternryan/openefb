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
struct FlightBundleRecoveryTests2 {
    @Test @MainActor func misnamedOrTamperedJournalRejectsBeforeMutationAndQuarantinesAmbiguousOwnership() async throws {
        let dir = try makeTempDir("journal-ownership")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let bundleRoot = dir.appendingPathComponent("bundles", isDirectory: true)
        let outsideFile = dir.appendingPathComponent("outside-secret.wav")
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
        try Data("outside-target".utf8).write(to: outsideFile)

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightA = UUID()
        let flightB = UUID()
        let flightC = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_930_000)
        let (_, bundleB) = try await createSealedBundle(at: bundleRoot, flightID: flightB, tail: "N403B", startedAt: t0, amplitude: 320)
        let importedB = try await FlightBundleImporter.importBundle(
            from: bundleB,
            modelContext: container.mainContext,
            recordingDatabase: db,
            recordingsDirectory: audioDir
        )
        let bWAV = try #require(importedB.stitchedAudioURL)
        let bWAVBytes = try Data(contentsOf: bWAV)
        #expect(try db.trackPoints(forFlight: flightB).count == 2)

        // Misnamed journal: filename says flightA, body claims flightB with empty priorTracks
        let misnamedJournal = FlightImportRecoveryJournal(
            transactionID: UUID(),
            flightID: flightB,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: bWAV.path,
            backupAudioPath: audioDir.appendingPathComponent(".backup-\(flightB.uuidString)-1.wav").path,
            hadExistingAudio: false,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        try enc.encode(misnamedJournal).write(to: FlightBundleImporter.journalURL(forFlightID: flightA, in: audioDir))

        // Scan 1: Misnamed ambiguous ownership journal ALONE triggers global quarantine and retains journal
        let appState1 = AppState()
        let report1 = await appState1.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            recordingDatabase: db
        )
        #expect(report1.recoveredCount == 0)
        #expect(report1.requiresGlobalQuarantine == true)
        #expect(report1.quarantinedFlightIDs.contains(flightA))
        #expect(report1.quarantinedFlightIDs.contains(flightB))
        #expect(appState1.requiresGlobalFlightQuarantine == true)
        #expect(appState1.isFlightQuarantined(flightA))
        #expect(appState1.isFlightQuarantined(flightB))
        #expect(FileManager.default.fileExists(atPath: FlightBundleImporter.journalURL(forFlightID: flightA, in: audioDir).path))
        #expect(try db.trackPoints(forFlight: flightB).count == 2)
        #expect(try Data(contentsOf: bWAV) == bWAVBytes)

        // Scan 2: Isolated directory for escaped finalAudioPath journal independently triggers global quarantine & retains journal
        let dirEsc = dir.appendingPathComponent("EscapedScan", isDirectory: true)
        let audioEsc = dirEsc.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: audioEsc, withIntermediateDirectories: true)
        let dbEsc = try makeTestDatabase(in: dirEsc)
        let containerEsc = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: dirEsc.appendingPathComponent("flights-esc.store")))
        let escapedJournal = FlightImportRecoveryJournal(
            transactionID: UUID(),
            flightID: flightC,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: outsideFile.path,
            backupAudioPath: audioEsc.appendingPathComponent(".backup-\(flightC.uuidString)-1.wav").path,
            hadExistingAudio: false,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let escJournalURL = FlightBundleImporter.journalURL(forFlightID: flightC, in: audioEsc)
        try enc.encode(escapedJournal).write(to: escJournalURL)

        let appState2 = AppState()
        let report2 = await appState2.runStartupRecoveryIfNeeded(
            modelContainer: containerEsc,
            recordingsDirectory: audioEsc,
            recordingDatabase: dbEsc
        )
        #expect(report2.recoveredCount == 0)
        #expect(report2.requiresGlobalQuarantine == true)
        #expect(report2.quarantinedFlightIDs.contains(flightC))
        #expect(appState2.requiresGlobalFlightQuarantine == true)
        #expect(appState2.isFlightQuarantined(flightC))
        #expect(FileManager.default.fileExists(atPath: escJournalURL.path))
        #expect(try Data(contentsOf: outsideFile) == Data("outside-target".utf8))
    }

    @Test @MainActor func staleJournalFromEarlierTransactionDoesNotRollBackNewerCommittedTransaction() async throws {
        let dir = try makeTempDir("stale-journal-tx-mismatch")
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
        let t0 = Date(timeIntervalSince1970: 1_760_950_000)
        let (_, revB) = try await createSealedBundle(at: bundleRoot, flightID: flightID, tail: "N600B", startedAt: t0, amplitude: 750)

        // Commit newer Transaction B cleanly
        let resultB = try await FlightBundleImporter.importBundle(
            from: revB,
            modelContext: container.mainContext,
            recordingDatabase: db,
            recordingsDirectory: audioDir
        )
        let bWAV = try #require(resultB.stitchedAudioURL)
        let bWAVBytes = try Data(contentsOf: bWAV)
        #expect(try db.trackPoints(forFlight: flightID).count == 2)

        // Plant an older retained journal for Transaction A with same flightID & valid paths,
        // claiming prior state was "no record, no audio".
        let staleTxA = UUID()
        let staleJournal = FlightImportRecoveryJournal(
            transactionID: staleTxA,
            flightID: flightID,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: bWAV.path,
            backupAudioPath: audioDir.appendingPathComponent(".backup-\(flightID.uuidString)-\(staleTxA.uuidString).wav").path,
            hadExistingAudio: false,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        try enc.encode(staleJournal).write(to: FlightBundleImporter.journalURL(forFlightID: flightID, in: audioDir))

        let appState = AppState()
        let report = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            recordingDatabase: db
        )

        // Stale journal MUST be quarantined without touching Transaction B's GRDB rows or WAV file
        #expect(report.recoveredCount == 0)
        #expect(report.quarantinedFlightIDs.contains(flightID))
        #expect(report.requiresGlobalQuarantine == true)
        #expect(appState.isFlightQuarantined(flightID) == true)
        #expect(try db.trackPoints(forFlight: flightID).count == 2)
        #expect(try Data(contentsOf: bWAV) == bWAVBytes)
    }

    @Test func startupScanDoesNotReQuarantineFlightClearedMidScan() async throws {
        let dir = try makeTempDir("clear-mid-scan")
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

        // Deterministic lexical ordering: flightA (.recovery-0000...) runs before flightB (.recovery-FFFF...)
        let flightA = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let flightB = UUID(uuidString: "FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFF")!
        let t0 = Date(timeIntervalSince1970: 1_760_960_000)
        let (_, bundleB) = try await createSealedBundle(at: bundleRoot, flightID: flightB, tail: "N601B", startedAt: t0, amplitude: 450)

        let corruptJournalA = FlightBundleImporter.journalURL(forFlightID: flightA, in: audioDir)
        try Data("{corrupt json".utf8).write(to: corruptJournalA)

        let appState = await MainActor.run { AppState() }
        let enteredSaveB = SyncTestLatch()
        let releaseSaveB = SyncTestLatch()

        let importTaskB = Task { @MainActor in
            try await FlightBundleImporter.importBundle(
                from: bundleB,
                modelContext: container.mainContext,
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                onAwaitSwiftDataSave: {
                    enteredSaveB.signal()
                    await releaseSaveB.wait()
                }
            )
        }

        #expect(await enteredSaveB.wait(timeoutSeconds: 3.0) == true)

        let processedA = SyncTestLatch()
        // Launch scan: it records failure for flightA, releases flightA's lock, signals processedA, then waits on flightB's exclusion
        let scanTask = Task { @MainActor in
            await appState.runStartupRecoveryIfNeeded(
                modelContainer: container,
                recordingsDirectory: audioDir,
                recordingDatabase: db,
                onJournalProcessed: { id in
                    if id == flightA {
                        processedA.signal()
                    }
                }
            )
        }

        do {
            defer { releaseSaveB.signal() }
            guard await processedA.wait(timeoutSeconds: 3.0) else {
                importTaskB.cancel()
                scanTask.cancel()
                Issue.record("Timed out waiting for processedA")
                return
            }

            // While scan is blocked on flightB after failing flightA, clear flightA after removing its corrupt journal
            try FileManager.default.removeItem(at: corruptJournalA)
            await MainActor.run {
                appState.clearQuarantine(for: flightA)
            }
        }
        let bDoneLatch = SyncTestLatch()
        let scanDoneLatch = SyncTestLatch()
        Task { _ = try? await importTaskB.value; bDoneLatch.signal() }
        Task { _ = await scanTask.value; scanDoneLatch.signal() }
        guard await bDoneLatch.wait(timeoutSeconds: 3.0), await scanDoneLatch.wait(timeoutSeconds: 3.0) else {
            importTaskB.cancel()
            scanTask.cancel()
            Issue.record("Timed out waiting for importTaskB or scanTask completion")
            return
        }
        _ = try await importTaskB.value
        let scanReport = await scanTask.value

        // Reconciled report, banner, and shareability validator all agree on mid-scan clear of flightA
        #expect(scanReport.quarantinedFlightIDs.isEmpty)
        #expect(scanReport.errors.isEmpty)
        #expect(await MainActor.run { appState.importRecoveryError } == nil)
        let shareable = await MainActor.run { appState.makeShareabilityValidator() }
        #expect(await shareable(flightA) == true)
        let (doneScan, quarantinedA, quarantinedB) = await MainActor.run {
            (
                appState.hasCompletedInitialImportRecoveryScan,
                appState.isFlightQuarantined(flightA),
                appState.isFlightQuarantined(flightB)
            )
        }
        #expect(doneScan == true)
        #expect(quarantinedA == false)
        #expect(quarantinedB == false)
    }

    @Test @MainActor func backupCleanupFailureAfterJournalRemovalStillRecoversFlight() async throws {
        let dir = try makeTempDir("backup-cleanup-warning")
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

        let flightCommitted = UUID()
        let flightRolledBack = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_990_000)

        let (_, rev1Committed) = try await createSealedBundle(at: bundleRoot, flightID: flightCommitted, tail: "N901C", startedAt: t0, amplitude: 200)
        let (_, rev2Committed) = try await createSealedBundle(at: bundleRoot, flightID: flightCommitted, tail: "N901C", startedAt: t0.addingTimeInterval(20), amplitude: 900)
        _ = try await FlightBundleImporter.importBundle(from: rev1Committed, modelContext: container.mainContext, recordingDatabase: db, recordingsDirectory: audioDir)
        let committedRev2Res = try await FlightBundleImporter.importBundle(from: rev2Committed, modelContext: container.mainContext, recordingDatabase: db, recordingsDirectory: audioDir, simulateExitAfterSwiftDataSave: true)
        let committedRev2WAV = try #require(committedRev2Res.stitchedAudioURL)
        let committedRev2WAVBytes = try Data(contentsOf: committedRev2WAV)
        let committedRev2Tracks = try db.trackPoints(forFlight: flightCommitted)

        let (_, rev1Rollback) = try await createSealedBundle(at: bundleRoot, flightID: flightRolledBack, tail: "N902R", startedAt: t0, amplitude: 250)
        let (_, rev2Rollback) = try await createSealedBundle(at: bundleRoot, flightID: flightRolledBack, tail: "N902R", startedAt: t0.addingTimeInterval(40), amplitude: 1100)
        let rolledBackRev1Res = try await FlightBundleImporter.importBundle(from: rev1Rollback, modelContext: container.mainContext, recordingDatabase: db, recordingsDirectory: audioDir)
        let rolledBackRev1WAV = try #require(rolledBackRev1Res.stitchedAudioURL)
        let rolledBackRev1WAVBytes = try Data(contentsOf: rolledBackRev1WAV)
        let rolledBackRev1Tracks = try db.trackPoints(forFlight: flightRolledBack)
        struct SimulatedErr: Error {}
        await #expect(throws: FlightImportError.self) {
            _ = try await FlightBundleImporter.importBundle(
                from: rev2Rollback,
                modelContext: container.mainContext,
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                beforeSwiftDataSave: { throw SimulatedErr() },
                beforeRollbackRestore: { throw SimulatedErr() }
            )
        }

        struct SimulatedBackupDeleteFailure: LocalizedError {
            var errorDescription: String? { "Simulated backup permission error" }
        }
        let appState = AppState()
        let report = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            recordingDatabase: db,
            removeBackupFile: { _ in throw SimulatedBackupDeleteFailure() }
        )

        #expect(report.recoveredFlightIDs == [flightCommitted, flightRolledBack])
        #expect(report.quarantinedFlightIDs.isEmpty)
        #expect(report.requiresGlobalQuarantine == false)
        #expect(report.errors.isEmpty)
        #expect(report.cleanupWarnings.count == 2)
        #expect(appState.hasCompletedInitialImportRecoveryScan == true)
        #expect(appState.isFlightQuarantined(flightCommitted) == false)
        #expect(appState.isFlightQuarantined(flightRolledBack) == false)
        #expect(appState.importRecoveryError == nil)
        #expect(!FileManager.default.fileExists(atPath: FlightBundleImporter.journalURL(forFlightID: flightCommitted, in: audioDir).path))
        #expect(!FileManager.default.fileExists(atPath: FlightBundleImporter.journalURL(forFlightID: flightRolledBack, in: audioDir).path))
        #expect(try Data(contentsOf: committedRev2WAV) == committedRev2WAVBytes)
        #expect(trackSnapshots(try db.trackPoints(forFlight: flightCommitted)) == trackSnapshots(committedRev2Tracks))
        #expect(try Data(contentsOf: rolledBackRev1WAV) == rolledBackRev1WAVBytes)
        #expect(trackSnapshots(try db.trackPoints(forFlight: flightRolledBack)) == trackSnapshots(rolledBackRev1Tracks))
    }

    @Test @MainActor func recoveryRejectsBundlePathOutsideTrustedBundlesRootWithoutMutatingCopy() async throws {
        let dir = try makeTempDir("untrusted-bundle-root")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let trustedBundles = dir.appendingPathComponent("TrustedBundles", isDirectory: true)
        let externalCopyDir = dir.appendingPathComponent("ExternalCopies", isDirectory: true)
        let srcDir = dir.appendingPathComponent("Src", isDirectory: true)
        for d in [audioDir, trustedBundles, externalCopyDir, srcDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let sessionID = "20261206T235951Z_EXT"
        let t0 = Date(timeIntervalSince1970: 1_760_999_100)
        let (_, bundleURL) = try await createSealedBundle(at: srcDir, flightID: flightID, sessionID: sessionID, tail: "N333E", startedAt: t0, amplitude: 300)
        let bundleDigest = try FlightBundleImporter.bundleRevisionDigest(at: bundleURL)

        // Control: identical journal pointing inside trustedBundles/<sessionID> demonstrably recovers cleanly!
        let trustedBundleURL = trustedBundles.appendingPathComponent(sessionID, isDirectory: true)
        try FileManager.default.copyItem(at: bundleURL, to: trustedBundleURL)
        let txID = UUID()
        let finalWAV = audioDir.appendingPathComponent("\(flightID.uuidString).wav")
        let backupWAV = audioDir.appendingPathComponent(".backup-\(flightID.uuidString)-1.wav")
        let backupBundle = audioDir.appendingPathComponent(".backup-bundle-\(flightID.uuidString)-1")
        let trustedJournal = FlightImportRecoveryJournal(
            transactionID: txID,
            flightID: flightID,
            sessionID: sessionID,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: finalWAV.path,
            backupAudioPath: backupWAV.path,
            hadExistingAudio: false,
            promoteBundlePath: trustedBundleURL.path,
            backupBundlePath: backupBundle.path,
            hadExistingBundle: false,
            promotedBundleDigestSHA256: bundleDigest,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        let journalURL = FlightBundleImporter.journalURL(forFlightID: flightID, in: audioDir)
        try enc.encode(trustedJournal).write(to: journalURL)

        let controlState = AppState()
        let controlReport = await controlState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            bundlesDirectory: trustedBundles,
            recordingDatabase: db
        )
        #expect(controlReport.recoveredFlightIDs == [flightID])
        #expect(controlReport.errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: trustedBundleURL.path))

        // Variant changing ONLY promoteBundlePath to externalCopyDir/<sessionID>: MUST fail root validation without touching copy!
        let externalBundleURL = externalCopyDir.appendingPathComponent(sessionID, isDirectory: true)
        try FileManager.default.copyItem(at: bundleURL, to: externalBundleURL)
        let externalMapBefore = try directoryFileMap(at: externalBundleURL)
        let tamperedJournal = FlightImportRecoveryJournal(
            transactionID: txID,
            flightID: flightID,
            sessionID: sessionID,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: finalWAV.path,
            backupAudioPath: backupWAV.path,
            hadExistingAudio: false,
            promoteBundlePath: externalBundleURL.path,
            backupBundlePath: backupBundle.path,
            hadExistingBundle: false,
            promotedBundleDigestSHA256: bundleDigest,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        try enc.encode(tamperedJournal).write(to: journalURL)

        let appState = AppState()
        let report = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            bundlesDirectory: trustedBundles,
            recordingDatabase: db
        )

        #expect(report.recoveredCount == 0)
        #expect(report.requiresGlobalQuarantine == true)
        #expect(report.errors.contains { $0.contains("does not match trusted bundle root") })
        #expect(appState.isFlightQuarantined(flightID) == true)
        #expect(try directoryFileMap(at: externalBundleURL) == externalMapBefore)
    }

    @Test func appStateMidScanQuarantineUpdatesReportAndShareability() async throws {
        let dir = try makeTempDir("midscan-report-reconcile")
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

        // Deterministic lexical order: flightA (.recovery-0000...) runs before flightB (.recovery-FFFF...)
        let flightA = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
        let flightB = UUID(uuidString: "FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFE")!
        let t0 = Date(timeIntervalSince1970: 1_761_100_000)
        let (_, bundleA) = try await createSealedBundle(at: bundleRoot, flightID: flightA, tail: "N901M", startedAt: t0, amplitude: 310)
        let (_, bundleB) = try await createSealedBundle(at: bundleRoot, flightID: flightB, tail: "N902M", startedAt: t0.addingTimeInterval(20), amplitude: 420)

        _ = try await FlightBundleImporter.importBundle(
            from: bundleA,
            modelContext: ModelContext(container),
            recordingDatabase: db,
            recordingsDirectory: audioDir,
            simulateExitAfterSwiftDataSave: true
        )

        let appState = await MainActor.run { AppState() }
        let enteredSaveB = SyncTestLatch()
        let releaseSaveB = SyncTestLatch()
        let importTaskB = Task { @MainActor in
            try await FlightBundleImporter.importBundle(
                from: bundleB,
                modelContext: ModelContext(container),
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                onAwaitSwiftDataSave: {
                    enteredSaveB.signal()
                    await releaseSaveB.wait()
                }
            )
        }
        #expect(await enteredSaveB.wait(timeoutSeconds: 3.0) == true)

        let processedA = SyncTestLatch()
        let scanTask = Task { @MainActor in
            await appState.runStartupRecoveryIfNeeded(
                modelContainer: container,
                recordingsDirectory: audioDir,
                recordingDatabase: db,
                onJournalProcessed: { processedID in
                    if processedID == flightA {
                        processedA.signal()
                    }
                }
            )
        }

        do {
            defer { releaseSaveB.signal() }
            guard await processedA.wait(timeoutSeconds: 3.0) else {
                importTaskB.cancel()
                scanTask.cancel()
                Issue.record("Timed out waiting for processedA in rollback failure test")
                return
            }
            await MainActor.run {
                appState.quarantineFlight(flightA, reason: "Mid-scan rollback failure")
            }
        }

        let bRollbackDoneLatch = SyncTestLatch()
        let scanRollbackDoneLatch = SyncTestLatch()
        Task { _ = try? await importTaskB.value; bRollbackDoneLatch.signal() }
        Task { _ = await scanTask.value; scanRollbackDoneLatch.signal() }
        guard await bRollbackDoneLatch.wait(timeoutSeconds: 3.0), await scanRollbackDoneLatch.wait(timeoutSeconds: 3.0) else {
            importTaskB.cancel()
            scanTask.cancel()
            Issue.record("Timed out waiting for importTaskB or scanTask in rollback failure test")
            return
        }
        _ = try await importTaskB.value
        let report = await scanTask.value

        #expect(!report.recoveredFlightIDs.contains(flightA))
        #expect(report.quarantinedFlightIDs.contains(flightA))
        #expect(report.quarantinedReasons[flightA] == "Mid-scan rollback failure")
        #expect(report.errors.contains("Mid-scan rollback failure"))
        let (isQuarA, isQuarB, recoveryBanner) = await MainActor.run {
            (appState.isFlightQuarantined(flightA), appState.isFlightQuarantined(flightB), appState.importRecoveryError)
        }
        #expect(isQuarA == true)
        #expect(isQuarB == false)
        #expect(recoveryBanner?.contains("Mid-scan rollback failure") == true)
        let shareable = await MainActor.run { appState.makeShareabilityValidator() }
        #expect(await shareable(flightA) == false)
        #expect(await shareable(flightB) == true)
    }

}
