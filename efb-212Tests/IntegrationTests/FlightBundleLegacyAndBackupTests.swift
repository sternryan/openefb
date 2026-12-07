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
struct FlightBundleLegacyAndBackupTests {
    @Test @MainActor func legacyR12JournalDecodesAndRecoversCleanly() async throws {
        let dir = try makeTempDir("legacy-r12-journal")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let trustedBundles = dir.appendingPathComponent("TrustedBundles", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trustedBundles, withIntermediateDirectories: true)

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let txID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_760_999_200.25)
        let finalWAV = audioDir.appendingPathComponent("\(flightID.uuidString).wav")
        let backupWAV = audioDir.appendingPathComponent(".backup-\(flightID.uuidString)-legacy.wav")
        try Data("r12-prior-wav".utf8).write(to: backupWAV)
        try Data("r12-partial-new-wav".utf8).write(to: finalWAV)

        // Seed dirty new GRDB rows to verify R12 rollback overwrites them cleanly
        try db.replaceFlightBundleData(
            flightID: flightID,
            trackPoints: [TrackPointRecord(flightID: flightID, timestamp: baseDate.addingTimeInterval(60), latitude: 40.0, longitude: -120.0, altitudeFeet: 5000, groundSpeedKnots: 120, verticalSpeedFPM: 0, courseDegrees: 90)],
            phaseMarkers: [],
            events: []
        )

        let priorTrack = TrackPointRecord(
            flightID: flightID,
            timestamp: baseDate,
            latitude: 37.7210,
            longitude: -122.2200,
            altitudeFeet: 1200,
            groundSpeedKnots: 95,
            verticalSpeedFPM: 0,
            courseDegrees: 280
        )

        struct LegacyR12JournalPayload: Encodable {
            let transactionID: UUID
            let flightID: UUID
            let hadPriorFlightRecord: Bool
            let priorImportTransactionID: String?
            let finalAudioPath: String
            let backupAudioPath: String
            let hadExistingAudio: Bool
            let priorTracks: [TrackPointRecord]
            let priorPhases: [PhaseMarkerRecord]
            let priorEvents: [BundleEventDBRecord]
        }

        let legacyPayload = LegacyR12JournalPayload(
            transactionID: txID,
            flightID: flightID,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: finalWAV.path,
            backupAudioPath: backupWAV.path,
            hadExistingAudio: true,
            priorTracks: [priorTrack],
            priorPhases: [],
            priorEvents: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        let journalURL = FlightBundleImporter.journalURL(forFlightID: flightID, in: audioDir)
        try enc.encode(legacyPayload).write(to: journalURL)

        let appState = AppState()
        let report = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            bundlesDirectory: trustedBundles,
            recordingDatabase: db
        )

        #expect(report.recoveredFlightIDs == [flightID])
        #expect(report.errors.isEmpty)
        #expect(appState.isFlightQuarantined(flightID) == false)
        #expect(!FileManager.default.fileExists(atPath: journalURL.path))
        #expect(try Data(contentsOf: finalWAV) == Data("r12-prior-wav".utf8))
        let restored = try db.trackPoints(forFlight: flightID)
        try #require(restored.count == 1)
        #expect(abs(restored[0].latitude - 37.7210) < 0.001)
    }

    @Test @MainActor func legacyR13JournalsCommitCleanupAndAmbiguityPreserveBundlesCleanly() async throws {
        let dir = try makeTempDir("legacy-r13-journals")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let trustedBundles = dir.appendingPathComponent("TrustedBundles", isDirectory: true)
        let committedSrcRoot = dir.appendingPathComponent("CommittedSrc", isDirectory: true)
        let committedPriorSrcRoot = dir.appendingPathComponent("CommittedPriorSrc", isDirectory: true)
        let missingRollbackSrcRoot = dir.appendingPathComponent("MissingRollbackSrc", isDirectory: true)
        let ambiguousNewSrcRoot = dir.appendingPathComponent("AmbiguousNewSrc", isDirectory: true)
        let ambiguousOrigSrcRoot = dir.appendingPathComponent("AmbiguousOrigSrc", isDirectory: true)
        let ambiguousInstalledSrcRoot = dir.appendingPathComponent("AmbiguousInstalledSrc", isDirectory: true)
        for d in [audioDir, trustedBundles, committedSrcRoot, committedPriorSrcRoot, missingRollbackSrcRoot, ambiguousNewSrcRoot, ambiguousOrigSrcRoot, ambiguousInstalledSrcRoot] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        struct LegacyR13JournalPayload: Encodable {
            let transactionID: UUID
            let flightID: UUID
            let hadPriorFlightRecord: Bool
            let priorImportTransactionID: String?
            let finalAudioPath: String
            let backupAudioPath: String
            let hadExistingAudio: Bool
            let promoteBundlePath: String?
            let backupBundlePath: String?
            let hadExistingBundle: Bool
            let priorTracks: [TrackPointRecord]
            let priorPhases: [PhaseMarkerRecord]
            let priorEvents: [BundleEventDBRecord]
        }

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        let t0 = Date(timeIntervalSince1970: 1_760_999_300)

        // (a) R13 Committed Cleanup branch: distinguishable prior backup vs committed bundle -> keep committed chunks, delete journal & BOTH backups
        let flightCommitted = UUID()
        let txCommitted = UUID()
        let sidCommitted = "20261206T235940Z_R13C"
        let (_, committedPriorSrc) = try await createSealedBundle(at: committedPriorSrcRoot, flightID: flightCommitted, sessionID: sidCommitted, tail: "N13C", startedAt: t0, amplitude: 250)
        let (_, committedSrc) = try await createSealedBundle(at: committedSrcRoot, flightID: flightCommitted, sessionID: sidCommitted, tail: "N13C", startedAt: t0.addingTimeInterval(15), amplitude: 900)
        let committedChunkName = try #require(try FlightBundleReader.read(bundleURL: committedSrc, verifyChecksums: false).chunks.first?.fileURL.lastPathComponent)
        let priorChunkName = try #require(try FlightBundleReader.read(bundleURL: committedPriorSrc, verifyChecksums: false).chunks.first?.fileURL.lastPathComponent)
        let committedChunkBytes = try Data(contentsOf: committedSrc.appendingPathComponent(committedChunkName))
        let priorChunkBytes = try Data(contentsOf: committedPriorSrc.appendingPathComponent(priorChunkName))
        #expect(committedChunkBytes != priorChunkBytes)

        let committedPromote = trustedBundles.appendingPathComponent(sidCommitted, isDirectory: true)
        try FileManager.default.copyItem(at: committedSrc, to: committedPromote)
        let committedWAV = audioDir.appendingPathComponent("\(flightCommitted.uuidString).wav")
        try Data("committed-wav".utf8).write(to: committedWAV)
        let committedAudioBackup = audioDir.appendingPathComponent(".backup-\(flightCommitted.uuidString)-c.wav")
        let committedBundleBackup = audioDir.appendingPathComponent(".backup-bundle-\(flightCommitted.uuidString)-c")
        try Data("old-wav".utf8).write(to: committedAudioBackup)
        try FileManager.default.copyItem(at: committedPriorSrc, to: committedBundleBackup)

        let rec = SchemaV1.FlightRecord()
        rec.id = flightCommitted
        rec.startDate = t0
        rec.importTransactionID = txCommitted.uuidString
        container.mainContext.insert(rec)
        try container.mainContext.save()

        let r13Committed = LegacyR13JournalPayload(
            transactionID: txCommitted,
            flightID: flightCommitted,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: committedWAV.path,
            backupAudioPath: committedAudioBackup.path,
            hadExistingAudio: true,
            promoteBundlePath: committedPromote.path,
            backupBundlePath: committedBundleBackup.path,
            hadExistingBundle: true,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let committedJournalURL = FlightBundleImporter.journalURL(forFlightID: flightCommitted, in: audioDir)
        try enc.encode(r13Committed).write(to: committedJournalURL)

        // (b) R13 Rollback when destination is absent on disk (`promoteURL` missing, backup present): safely restores prior WAV + bundle from backup
        let flightRollbackMissing = UUID()
        let txRollbackMissing = UUID()
        let sidRollbackMissing = "20261206T235941Z_R13M"
        let (_, rollbackOrig) = try await createSealedBundle(at: missingRollbackSrcRoot, flightID: flightRollbackMissing, sessionID: sidRollbackMissing, tail: "N13M", startedAt: t0, amplitude: 300)
        let origChunkName = try #require(try FlightBundleReader.read(bundleURL: rollbackOrig, verifyChecksums: false).chunks.first?.fileURL.lastPathComponent)
        let origChunkBytes = try Data(contentsOf: rollbackOrig.appendingPathComponent(origChunkName))
        let rollbackPromote = trustedBundles.appendingPathComponent(sidRollbackMissing, isDirectory: true) // absent on disk
        let rollbackWAV = audioDir.appendingPathComponent("\(flightRollbackMissing.uuidString).wav")
        try Data("new-failed-wav".utf8).write(to: rollbackWAV)
        let rollbackAudioBackup = audioDir.appendingPathComponent(".backup-\(flightRollbackMissing.uuidString)-m.wav")
        let rollbackBundleBackup = audioDir.appendingPathComponent(".backup-bundle-\(flightRollbackMissing.uuidString)-m")
        try Data("orig-prior-wav".utf8).write(to: rollbackAudioBackup)
        try FileManager.default.copyItem(at: rollbackOrig, to: rollbackBundleBackup)

        let r13RollbackMissing = LegacyR13JournalPayload(
            transactionID: txRollbackMissing,
            flightID: flightRollbackMissing,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: rollbackWAV.path,
            backupAudioPath: rollbackAudioBackup.path,
            hadExistingAudio: true,
            promoteBundlePath: rollbackPromote.path,
            backupBundlePath: rollbackBundleBackup.path,
            hadExistingBundle: true,
            priorTracks: [TrackPointRecord(flightID: flightRollbackMissing, timestamp: t0, latitude: 37.7210, longitude: -122.22, altitudeFeet: 1000, groundSpeedKnots: 90, verticalSpeedFPM: 0, courseDegrees: 280)],
            priorPhases: [],
            priorEvents: []
        )
        let rollbackJournalURL = FlightBundleImporter.journalURL(forFlightID: flightRollbackMissing, in: audioDir)
        try enc.encode(r13RollbackMissing).write(to: rollbackJournalURL)

        // (c) R13 Rollback ambiguity (`hadExistingBundle == false`, yet an unattributed newer revision sits at `promoteURL`):
        // MUST preserve installed bundle AND journal untouched across launches and quarantine ONLY that flight
        let flightAmbNew = UUID()
        let sidAmbNew = "20261206T235942Z_R13N"
        let (_, ambNewSrc) = try await createSealedBundle(at: ambiguousNewSrcRoot, flightID: flightAmbNew, sessionID: sidAmbNew, tail: "N13N", startedAt: t0.addingTimeInterval(30), amplitude: 1100)
        let ambNewChunkName = try #require(try FlightBundleReader.read(bundleURL: ambNewSrc, verifyChecksums: false).chunks.first?.fileURL.lastPathComponent)
        let ambNewChunkBytes = try Data(contentsOf: ambNewSrc.appendingPathComponent(ambNewChunkName))
        let ambNewPromote = trustedBundles.appendingPathComponent(sidAmbNew, isDirectory: true)
        try FileManager.default.copyItem(at: ambNewSrc, to: ambNewPromote)
        let r13AmbNew = LegacyR13JournalPayload(
            transactionID: UUID(),
            flightID: flightAmbNew,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: audioDir.appendingPathComponent("\(flightAmbNew.uuidString).wav").path,
            backupAudioPath: audioDir.appendingPathComponent(".backup-\(flightAmbNew.uuidString)-n.wav").path,
            hadExistingAudio: false,
            promoteBundlePath: ambNewPromote.path,
            backupBundlePath: audioDir.appendingPathComponent(".backup-bundle-\(flightAmbNew.uuidString)-n").path,
            hadExistingBundle: false,
            priorTracks: [],
            priorPhases: [],
            priorEvents: []
        )
        let ambNewJournalURL = FlightBundleImporter.journalURL(forFlightID: flightAmbNew, in: audioDir)
        try enc.encode(r13AmbNew).write(to: ambNewJournalURL)

        // (d) R13 Rollback ambiguity (`hadExistingBundle == true`, separate src roots, seeded live GRDB rows != priorTracks):
        // MUST preserve installed bundle, live GRDB rows, WAV, journal, and backups across launches!
        let flightAmbOver = UUID()
        let sidAmbOver = "20261206T235943Z_R13O"
        let (_, ambOrigSrc) = try await createSealedBundle(at: ambiguousOrigSrcRoot, flightID: flightAmbOver, sessionID: sidAmbOver, tail: "N13O", startedAt: t0, amplitude: 320)
        let (_, ambInstalledSrc) = try await createSealedBundle(at: ambiguousInstalledSrcRoot, flightID: flightAmbOver, sessionID: sidAmbOver, tail: "N13O", startedAt: t0.addingTimeInterval(25), amplitude: 1700)
        let ambOrigChunkName = try #require(try FlightBundleReader.read(bundleURL: ambOrigSrc, verifyChecksums: false).chunks.first?.fileURL.lastPathComponent)
        let ambInstalledChunkName = try #require(try FlightBundleReader.read(bundleURL: ambInstalledSrc, verifyChecksums: false).chunks.first?.fileURL.lastPathComponent)
        let ambOrigChunkBytes = try Data(contentsOf: ambOrigSrc.appendingPathComponent(ambOrigChunkName))
        let ambInstalledChunkBytes = try Data(contentsOf: ambInstalledSrc.appendingPathComponent(ambInstalledChunkName))
        #expect(ambOrigChunkBytes != ambInstalledChunkBytes)

        try db.replaceFlightBundleData(
            flightID: flightAmbOver,
            trackPoints: [TrackPointRecord(flightID: flightAmbOver, timestamp: t0, latitude: 38.5000, longitude: -121.50, altitudeFeet: 2500, groundSpeedKnots: 115, verticalSpeedFPM: 0, courseDegrees: 90)],
            phaseMarkers: [],
            events: []
        )

        let ambOverPromote = trustedBundles.appendingPathComponent(sidAmbOver, isDirectory: true)
        try FileManager.default.copyItem(at: ambInstalledSrc, to: ambOverPromote)
        let ambOverWAV = audioDir.appendingPathComponent("\(flightAmbOver.uuidString).wav")
        try Data("installed-over-wav".utf8).write(to: ambOverWAV)
        let ambOverAudioBackup = audioDir.appendingPathComponent(".backup-\(flightAmbOver.uuidString)-o.wav")
        let ambOverBundleBackup = audioDir.appendingPathComponent(".backup-bundle-\(flightAmbOver.uuidString)-o")
        try Data("orig-over-wav".utf8).write(to: ambOverAudioBackup)
        try FileManager.default.copyItem(at: ambOrigSrc, to: ambOverBundleBackup)

        let r13AmbOver = LegacyR13JournalPayload(
            transactionID: UUID(),
            flightID: flightAmbOver,
            hadPriorFlightRecord: false,
            priorImportTransactionID: nil,
            finalAudioPath: ambOverWAV.path,
            backupAudioPath: ambOverAudioBackup.path,
            hadExistingAudio: true,
            promoteBundlePath: ambOverPromote.path,
            backupBundlePath: ambOverBundleBackup.path,
            hadExistingBundle: true,
            priorTracks: [TrackPointRecord(flightID: flightAmbOver, timestamp: t0, latitude: 37.1000, longitude: -122.10, altitudeFeet: 900, groundSpeedKnots: 85, verticalSpeedFPM: 0, courseDegrees: 180)],
            priorPhases: [],
            priorEvents: []
        )
        let ambOverJournalURL = FlightBundleImporter.journalURL(forFlightID: flightAmbOver, in: audioDir)
        try enc.encode(r13AmbOver).write(to: ambOverJournalURL)

        let ambNewJournalBytes = try Data(contentsOf: ambNewJournalURL)
        let ambOverJournalBytes = try Data(contentsOf: ambOverJournalURL)
        let ambOverBackupWAVBytes = try Data(contentsOf: ambOverAudioBackup)
        let ambOverBackupFileMap = try directoryFileMap(at: ambOverBundleBackup)
        let ambNewInstalledMap = try directoryFileMap(at: ambNewPromote)
        let ambOverInstalledMap = try directoryFileMap(at: ambOverPromote)
        let ambOverInstalledWAVBytes = try Data(contentsOf: ambOverWAV)
        _ = (ambNewChunkName, ambNewChunkBytes, ambOrigChunkName, ambInstalledChunkName)

        let appState = AppState()
        let report = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            bundlesDirectory: trustedBundles,
            recordingDatabase: db
        )

        #expect(report.recoveredFlightIDs == [flightCommitted, flightRollbackMissing])
        #expect(report.quarantinedFlightIDs == [flightAmbNew, flightAmbOver])
        #expect(report.requiresGlobalQuarantine == false)
        #expect(appState.isFlightQuarantined(flightCommitted) == false)
        #expect(appState.isFlightQuarantined(flightRollbackMissing) == false)
        #expect(appState.isFlightQuarantined(flightAmbNew))
        #expect(appState.isFlightQuarantined(flightAmbOver))

        // Committed flight keeps committed artifacts & deletes journal + BOTH backup artifacts
        #expect(try Data(contentsOf: committedWAV) == Data("committed-wav".utf8))
        #expect(FileManager.default.fileExists(atPath: committedPromote.path))
        #expect(!FileManager.default.fileExists(atPath: committedJournalURL.path))
        #expect(!FileManager.default.fileExists(atPath: committedAudioBackup.path))
        #expect(!FileManager.default.fileExists(atPath: committedBundleBackup.path))

        // Missing-destination R13 rollback restores prior WAV, exact backup chunk bytes, and GRDB tracks cleanly
        #expect(try Data(contentsOf: rollbackWAV) == Data("orig-prior-wav".utf8))
        #expect(try Data(contentsOf: rollbackPromote.appendingPathComponent(origChunkName)) == origChunkBytes)
        #expect(try db.trackPoints(forFlight: flightRollbackMissing).count == 1)
        #expect(!FileManager.default.fileExists(atPath: rollbackJournalURL.path))

        // Ambiguous journals, backups, installed bundles, installed WAV, and live GRDB rows match EXACT pre-scan bytes after Launch 1
        #expect(try Data(contentsOf: ambNewJournalURL) == ambNewJournalBytes)
        #expect(try Data(contentsOf: ambOverJournalURL) == ambOverJournalBytes)
        #expect(try Data(contentsOf: ambOverAudioBackup) == ambOverBackupWAVBytes)
        #expect(try directoryFileMap(at: ambOverBundleBackup) == ambOverBackupFileMap)
        #expect(try directoryFileMap(at: ambNewPromote) == ambNewInstalledMap)
        #expect(try directoryFileMap(at: ambOverPromote) == ambOverInstalledMap)
        #expect(try Data(contentsOf: ambOverWAV) == ambOverInstalledWAVBytes)
        #expect(abs((try db.trackPoints(forFlight: flightAmbOver))[0].latitude - 38.5000) < 0.01)

        // Launch 2: fresh AppState & reopened stores MUST STILL quarantine the same two flights & preserve exact bytes
        let dbPool2 = try DatabasePool(path: dbURL.path)
        let db2 = try RecordingDatabase(dbPool: dbPool2)
        let container2 = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))
        let appState2 = AppState()
        let report2 = await appState2.runStartupRecoveryIfNeeded(
            modelContainer: container2,
            recordingsDirectory: audioDir,
            bundlesDirectory: trustedBundles,
            recordingDatabase: db2
        )
        #expect(report2.recoveredFlightIDs.isEmpty)
        #expect(report2.quarantinedFlightIDs == [flightAmbNew, flightAmbOver])
        #expect(report2.requiresGlobalQuarantine == false)
        #expect(appState2.isFlightQuarantined(flightAmbNew))
        #expect(appState2.isFlightQuarantined(flightAmbOver))
        #expect(try Data(contentsOf: ambNewJournalURL) == ambNewJournalBytes)
        #expect(try Data(contentsOf: ambOverJournalURL) == ambOverJournalBytes)
        #expect(try Data(contentsOf: ambOverAudioBackup) == ambOverBackupWAVBytes)
        #expect(try directoryFileMap(at: ambOverBundleBackup) == ambOverBackupFileMap)
        #expect(try directoryFileMap(at: ambNewPromote) == ambNewInstalledMap)
        #expect(try directoryFileMap(at: ambOverPromote) == ambOverInstalledMap)
        #expect(try Data(contentsOf: ambOverWAV) == ambOverInstalledWAVBytes)
        #expect(abs((try db2.trackPoints(forFlight: flightAmbOver))[0].latitude - 38.5000) < 0.01)
    }

    @Test func damagedBackupRefusesRollbackAndQuarantinesWithoutMutatingLiveStores() async throws {
        let dir = try makeTempDir("damaged-backup-refuses")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let src1 = dir.appendingPathComponent("Src1", isDirectory: true)
        let src2 = dir.appendingPathComponent("Src2", isDirectory: true)
        let srcAltValid = dir.appendingPathComponent("SrcAltValid", isDirectory: true)
        for d in [audioDir, localBundles, src1, src2, srcAltValid] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightA = UUID()
        let sessionA = "20261206T235955Z_BADB"
        let flightB = UUID()
        let sessionB = "20261206T235955Z_MISB"
        let flightC = UUID()
        let sessionC = "20261206T235955Z_BADW"
        let t0 = Date(timeIntervalSince1970: 1_761_000_000)

        // Subcase (a): 1-byte same-length corrupted backup bundle chunk (fails checksum + digest)
        let (_, rev1A) = try await createSealedBundle(at: src1.appendingPathComponent("A", isDirectory: true), flightID: flightA, sessionID: sessionA, tail: "N17A", startedAt: t0, amplitude: 250)
        let (_, rev2A) = try await createSealedBundle(at: src2.appendingPathComponent("A", isDirectory: true), flightID: flightA, sessionID: sessionA, tail: "N17A", startedAt: t0.addingTimeInterval(20), amplitude: 1600)
        let destA = localBundles.appendingPathComponent(sessionA, isDirectory: true)
        try FileManager.default.copyItem(at: rev2A, to: destA)
        let wavA = audioDir.appendingPathComponent("\(flightA.uuidString).wav")
        try Data("live-rev2-wav-a".utf8).write(to: wavA)
        let backupWAVA = audioDir.appendingPathComponent(".backup-\(flightA.uuidString)-bad.wav")
        let backupBundleA = audioDir.appendingPathComponent(".backup-bundle-\(flightA.uuidString)-bad")
        try Data("prior-rev1-wav-a".utf8).write(to: backupWAVA)
        try FileManager.default.copyItem(at: rev1A, to: backupBundleA)
        let bakAChunkURL = try #require(try FlightBundleReader.read(bundleURL: backupBundleA, verifyChecksums: false).chunks.first?.fileURL)
        var corruptedAChunk = try Data(contentsOf: bakAChunkURL)
        corruptedAChunk[corruptedAChunk.count - 1] ^= 0xFF
        try corruptedAChunk.write(to: bakAChunkURL, options: .atomic)
        try db.replaceFlightBundleData(flightID: flightA, trackPoints: [TrackPointRecord(flightID: flightA, timestamp: t0, latitude: 39.10, longitude: -120.10, altitudeFeet: 4200, groundSpeedKnots: 120, verticalSpeedFPM: 0, courseDegrees: 45)], phaseMarkers: [], events: [])
        let journalA = FlightImportRecoveryJournal(
            transactionID: UUID(), flightID: flightA, sessionID: sessionA, hadPriorFlightRecord: false, priorImportTransactionID: nil,
            finalAudioPath: wavA.path, backupAudioPath: backupWAVA.path, hadExistingAudio: true,
            promoteBundlePath: destA.path, backupBundlePath: backupBundleA.path, hadExistingBundle: true,
            priorAudioSHA256: try BundleFormatting.sha256Hex(fileURL: backupWAVA).lowercased(),
            priorBundleDigestSHA256: try FlightBundleImporter.bundleRevisionDigest(at: rev1A),
            promotedBundleDigestSHA256: try FlightBundleImporter.bundleRevisionDigest(at: rev2A),
            priorTracks: [], priorPhases: [], priorEvents: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        let journalURLA = FlightBundleImporter.journalURL(forFlightID: flightA, in: audioDir)
        try enc.encode(journalA).write(to: journalURLA)

        // Subcase (b): Internally VALID checksum-verified backup bundle for SAME flight/session whose digest differs from priorBundleDigestSHA256!
        let (_, rev1B) = try await createSealedBundle(at: src1.appendingPathComponent("B", isDirectory: true), flightID: flightB, sessionID: sessionB, tail: "N17B", startedAt: t0, amplitude: 300)
        let (_, rev2B) = try await createSealedBundle(at: src2.appendingPathComponent("B", isDirectory: true), flightID: flightB, sessionID: sessionB, tail: "N17B", startedAt: t0.addingTimeInterval(20), amplitude: 1700)
        let (_, validWrongRevB) = try await createSealedBundle(at: srcAltValid, flightID: flightB, sessionID: sessionB, tail: "N17B", startedAt: t0.addingTimeInterval(40), amplitude: 950)
        let destB = localBundles.appendingPathComponent(sessionB, isDirectory: true)
        try FileManager.default.copyItem(at: rev2B, to: destB)
        let wavB = audioDir.appendingPathComponent("\(flightB.uuidString).wav")
        try Data("live-rev2-wav-b".utf8).write(to: wavB)
        let backupWAVB = audioDir.appendingPathComponent(".backup-\(flightB.uuidString)-mis.wav")
        let backupBundleB = audioDir.appendingPathComponent(".backup-bundle-\(flightB.uuidString)-mis")
        try Data("prior-rev1-wav-b".utf8).write(to: backupWAVB)
        try FileManager.default.copyItem(at: validWrongRevB, to: backupBundleB)
        _ = try FlightBundleReader.read(bundleURL: backupBundleB, verifyChecksums: true) // internally checksum-valid!
        try db.replaceFlightBundleData(flightID: flightB, trackPoints: [TrackPointRecord(flightID: flightB, timestamp: t0, latitude: 39.20, longitude: -120.20, altitudeFeet: 4300, groundSpeedKnots: 122, verticalSpeedFPM: 0, courseDegrees: 45)], phaseMarkers: [], events: [])
        let journalB = FlightImportRecoveryJournal(
            transactionID: UUID(), flightID: flightB, sessionID: sessionB, hadPriorFlightRecord: false, priorImportTransactionID: nil,
            finalAudioPath: wavB.path, backupAudioPath: backupWAVB.path, hadExistingAudio: true,
            promoteBundlePath: destB.path, backupBundlePath: backupBundleB.path, hadExistingBundle: true,
            priorAudioSHA256: try BundleFormatting.sha256Hex(fileURL: backupWAVB).lowercased(),
            priorBundleDigestSHA256: try FlightBundleImporter.bundleRevisionDigest(at: rev1B),
            promotedBundleDigestSHA256: try FlightBundleImporter.bundleRevisionDigest(at: rev2B),
            priorTracks: [], priorPhases: [], priorEvents: []
        )
        let journalURLB = FlightBundleImporter.journalURL(forFlightID: flightB, in: audioDir)
        try enc.encode(journalB).write(to: journalURLB)

        // Subcase (c): Same-length 1-byte corrupted standalone backupAudioURL with VALID bundle backup -> must fail BEFORE touching GRDB/WAV/bundle!
        let (_, rev1C) = try await createSealedBundle(at: src1.appendingPathComponent("C", isDirectory: true), flightID: flightC, sessionID: sessionC, tail: "N17C", startedAt: t0, amplitude: 350)
        let (_, rev2C) = try await createSealedBundle(at: src2.appendingPathComponent("C", isDirectory: true), flightID: flightC, sessionID: sessionC, tail: "N17C", startedAt: t0.addingTimeInterval(20), amplitude: 1800)
        let destC = localBundles.appendingPathComponent(sessionC, isDirectory: true)
        try FileManager.default.copyItem(at: rev2C, to: destC)
        let wavC = audioDir.appendingPathComponent("\(flightC.uuidString).wav")
        try Data("live-rev2-wav-c".utf8).write(to: wavC)
        let backupWAVC = audioDir.appendingPathComponent(".backup-\(flightC.uuidString)-badw.wav")
        let backupBundleC = audioDir.appendingPathComponent(".backup-bundle-\(flightC.uuidString)-badw")
        let origWAVCBytes = Data("prior-rev1-wav-c".utf8)
        try origWAVCBytes.write(to: backupWAVC)
        let recordedWAVCSha = try BundleFormatting.sha256Hex(fileURL: backupWAVC).lowercased()
        var corruptedWAVC = origWAVCBytes
        corruptedWAVC[0] ^= 0xFF // same length, 1-byte flipped!
        try corruptedWAVC.write(to: backupWAVC, options: .atomic)
        try FileManager.default.copyItem(at: rev1C, to: backupBundleC)
        try db.replaceFlightBundleData(flightID: flightC, trackPoints: [TrackPointRecord(flightID: flightC, timestamp: t0, latitude: 39.30, longitude: -120.30, altitudeFeet: 4400, groundSpeedKnots: 124, verticalSpeedFPM: 0, courseDegrees: 45)], phaseMarkers: [], events: [])
        let journalC = FlightImportRecoveryJournal(
            transactionID: UUID(), flightID: flightC, sessionID: sessionC, hadPriorFlightRecord: false, priorImportTransactionID: nil,
            finalAudioPath: wavC.path, backupAudioPath: backupWAVC.path, hadExistingAudio: true,
            promoteBundlePath: destC.path, backupBundlePath: backupBundleC.path, hadExistingBundle: true,
            priorAudioSHA256: recordedWAVCSha,
            priorBundleDigestSHA256: try FlightBundleImporter.bundleRevisionDigest(at: rev1C),
            promotedBundleDigestSHA256: try FlightBundleImporter.bundleRevisionDigest(at: rev2C),
            priorTracks: [], priorPhases: [], priorEvents: []
        )
        let journalURLC = FlightBundleImporter.journalURL(forFlightID: flightC, in: audioDir)
        try enc.encode(journalC).write(to: journalURLC)

        let destAMap = try directoryFileMap(at: destA)
        let destBMap = try directoryFileMap(at: destB)
        let destCMap = try directoryFileMap(at: destC)

        let appState = await MainActor.run { AppState() }
        let report = await appState.runStartupRecoveryIfNeeded(
            modelContainer: container,
            recordingsDirectory: audioDir,
            bundlesDirectory: localBundles,
            recordingDatabase: db
        )

        #expect(report.recoveredCount == 0)
        #expect(report.requiresGlobalQuarantine == false)
        #expect(report.quarantinedFlightIDs == [flightA, flightB, flightC])
        for (fid, jurl, bakW, bakB, wav, durl, dmap, lat) in [
            (flightA, journalURLA, backupWAVA, backupBundleA, wavA, destA, destAMap, 39.10),
            (flightB, journalURLB, backupWAVB, backupBundleB, wavB, destB, destBMap, 39.20),
            (flightC, journalURLC, backupWAVC, backupBundleC, wavC, destC, destCMap, 39.30),
        ] {
            #expect(await MainActor.run { appState.isFlightQuarantined(fid) } == true)
            #expect(FileManager.default.fileExists(atPath: jurl.path))
            #expect(FileManager.default.fileExists(atPath: bakW.path))
            #expect(FileManager.default.fileExists(atPath: bakB.path))
            #expect(try directoryFileMap(at: durl) == dmap)
            #expect(FileManager.default.fileExists(atPath: wav.path))
            #expect(abs((try db.trackPoints(forFlight: fid))[0].latitude - lat) < 0.01)
        }
    }

    @Test @MainActor func audioFreeReimportRemovesPriorWAVAndRollsBackOnSaveFailure() async throws {
        let dir = try makeTempDir("audio-free-reimport")
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        let audioDir = dir.appendingPathComponent("recordings", isDirectory: true)
        let localBundles = dir.appendingPathComponent("LocalBundles", isDirectory: true)
        let srcWithAudio = dir.appendingPathComponent("SrcAudio", isDirectory: true)
        let srcNoAudio = dir.appendingPathComponent("SrcNoAudio", isDirectory: true)
        for d in [audioDir, localBundles, srcWithAudio, srcNoAudio] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let flightID = UUID()
        let sessionID = "20261206T235958Z_NOAUD"
        let t0 = Date(timeIntervalSince1970: 1_761_000_200)
        let (_, audioBundle) = try await createSealedBundle(at: srcWithAudio, flightID: flightID, sessionID: sessionID, tail: "N17Z", startedAt: t0, amplitude: 450)

        let noAudioWriter = try FlightBundleWriter(
            rootDirectory: srcNoAudio,
            flightID: flightID,
            sessionID: sessionID,
            source: .iphone,
            startedAt: t0.addingTimeInterval(30),
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N17Z"
        )
        try await noAudioWriter.appendTrackPoint(
            TrackPointRecord(flightID: flightID, timestamp: t0.addingTimeInterval(30), latitude: 38.0, longitude: -122.0, altitudeFeet: 2000, groundSpeedKnots: 110, verticalSpeedFPM: 0, courseDegrees: 90)
        )
        try await noAudioWriter.seal(endedAt: t0.addingTimeInterval(40))
        let noAudioBundle = noAudioWriter.bundleURL

        let destBundle = localBundles.appendingPathComponent(sessionID, isDirectory: true)
        let res1 = try await FlightBundleImporter.importBundle(
            from: audioBundle,
            modelContext: ModelContext(container),
            recordingDatabase: db,
            recordingsDirectory: audioDir,
            promoteBundleTo: destBundle
        )
        let wavURL = try #require(res1.stitchedAudioURL)
        let origWAVBytes = try Data(contentsOf: wavURL)
        let recsBefore = try ModelContext(container).fetch(FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID }))
        let priorAudioURLString = try #require(recsBefore.first?.audioFileURL)

        // Failed zero-chunk re-import MUST remove prior WAV BEFORE SwiftData save, then roll back & restore exact WAV + audioFileURL!
        struct ForcedSaveFail: Error {}
        var wavAbsentAtSave = false
        do {
            _ = try await FlightBundleImporter.importBundle(
                from: noAudioBundle,
                modelContext: ModelContext(container),
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                promoteBundleTo: destBundle,
                onAwaitSwiftDataSave: {
                    wavAbsentAtSave = !FileManager.default.fileExists(atPath: wavURL.path)
                    #expect(wavAbsentAtSave == true)
                    throw ForcedSaveFail()
                }
            )
            Issue.record("Expected ForcedSaveFail")
        } catch is ForcedSaveFail {}
        #expect(wavAbsentAtSave == true)

        #expect(FileManager.default.fileExists(atPath: wavURL.path))
        #expect(try Data(contentsOf: wavURL) == origWAVBytes)
        let recsAfterFail = try ModelContext(container).fetch(FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID }))
        #expect(recsAfterFail.first?.audioFileURL == priorAudioURLString)

        // Successful zero-chunk re-import MUST delete prior WAV on disk and clear FlightRecord.audioFileURL
        let res2 = try await FlightBundleImporter.importBundle(
            from: noAudioBundle,
            modelContext: ModelContext(container),
            recordingDatabase: db,
            recordingsDirectory: audioDir,
            promoteBundleTo: destBundle
        )
        #expect(res2.stitchedAudioURL == nil)
        #expect(!FileManager.default.fileExists(atPath: wavURL.path))
        let recsAfterCommit = try ModelContext(container).fetch(FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID }))
        try #require(recsAfterCommit.count == 1)
        #expect(recsAfterCommit[0].audioFileURL == nil)
    }

}
