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
struct LocalSyncImporterTests {
    @Test @MainActor func isolatedImporterExclusionPreservesPendingEditsAndRecoversFromCrashJournal() async throws {
        let dir = try makeTempDir("importer-isolation-recovery")
        defer { try? FileManager.default.removeItem(at: dir) }

        let v1Root = dir.appendingPathComponent("V1", isDirectory: true)
        let v2Root = dir.appendingPathComponent("V2", isDirectory: true)
        let v3Root = dir.appendingPathComponent("V3", isDirectory: true)
        let audioDir = dir.appendingPathComponent("Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: v1Root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v2Root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v3Root, withIntermediateDirectories: true)

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_400_000)
        let (_, v1Bundle) = try await createSealedBundle(at: v1Root, flightID: flightID, tail: "N111V1", startedAt: t0, amplitude: 250)
        let (_, v2Bundle) = try await createSealedBundle(at: v2Root, flightID: flightID, tail: "N222V2", startedAt: t0.addingTimeInterval(60), amplitude: 950)
        let (_, v3Bundle) = try await createSealedBundle(at: v3Root, flightID: flightID, tail: "N333V3", startedAt: t0.addingTimeInterval(120), amplitude: 1500)

        let db = try makeTestDatabase(in: dir)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: config)
        let sharedUIContext = container.mainContext

        // Seed v1 baseline
        let v1Res = try await FlightBundleImporter.importBundle(
            from: v1Bundle,
            modelContext: sharedUIContext,
            recordingDatabase: db,
            recordingsDirectory: audioDir
        )
        let v1WAVURL = try #require(v1Res.stitchedAudioURL)
        let v1WAVBytes = try Data(contentsOf: v1WAVURL)
        let v1Tracks = try db.trackPoints(forFlight: flightID)

        // Add an UNSAVED unrelated pilot edit on sharedUIContext before failing import
        let unrelatedUnsaved = SchemaV1.FlightRecord()
        unrelatedUnsaved.id = UUID()
        unrelatedUnsaved.notes = "UNSAVED_USER_EDIT"
        sharedUIContext.insert(unrelatedUnsaved)

        struct SimulatedStoreError: Error {}

        // Overlapping imports for same flightID: v2 acquires exclusion first and stalls in save, v3 waits,
        // then v2 fails SwiftData save (rolling back v2 cleanly without touching unrelatedUnsaved!) and v3 commits cleanly!
        let v2EnteredSave = SyncTestLatch()
        let releaseV2Save = SyncTestLatch()
        let v3Queued = SyncTestLatch()

        let taskV2 = Task {
            try await FlightBundleImporter.importBundle(
                from: v2Bundle,
                modelContext: sharedUIContext,
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                onAwaitSwiftDataSave: {
                    v2EnteredSave.signal()
                    await releaseV2Save.wait()
                    throw SimulatedStoreError()
                }
            )
        }

        #expect(await v2EnteredSave.wait(timeoutSeconds: 3.0) == true)
        let taskV3 = Task {
            try await FlightBundleImporter.importBundle(
                from: v3Bundle,
                modelContext: sharedUIContext,
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                onWaitingForExclusion: {
                    v3Queued.signal()
                }
            )
        }
        do {
            defer { releaseV2Save.signal() }
            #expect(await v3Queued.wait(timeoutSeconds: 3.0) == true)
        }

        await #expect(throws: SimulatedStoreError.self) {
            _ = try await taskV2.value
        }
        let res3 = try await taskV3.value
        #expect(res3.flightID == flightID)

        // Unrelated unsaved UI edit on sharedUIContext MUST still exist cleanly in sharedUIContext!
        let pendingNotes = sharedUIContext.insertedModelsArray.compactMap { ($0 as? SchemaV1.FlightRecord)?.notes }
        #expect(pendingNotes.contains("UNSAVED_USER_EDIT"))

        // Committed v3 MUST remain intact across SwiftData, GRDB, and stitched WAV!
        let v3AudioData = try Data(contentsOf: try #require(res3.stitchedAudioURL))
        let freshContext = ModelContext(container)
        let persisted = try freshContext.fetch(FetchDescriptor<SchemaV1.FlightRecord>(predicate: #Predicate { $0.id == flightID }))
        try #require(persisted.count == 1)
        #expect(persisted[0].aircraftProfileID == "N333V3")
        #expect(try db.trackPoints(forFlight: flightID).count == 2)
        #expect(try Data(contentsOf: v1WAVURL) == v3AudioData)
        #expect(v3AudioData != v1WAVBytes)

        // Failed rollback restoration MUST preserve backup WAV + recovery journal and surface rollbackFailed!
        await #expect(throws: FlightImportError.self) {
            _ = try await FlightBundleImporter.importBundle(
                from: v1Bundle,
                modelContext: sharedUIContext,
                recordingDatabase: db,
                recordingsDirectory: audioDir,
                beforeSwiftDataSave: { throw SimulatedStoreError() },
                beforeRollbackRestore: { throw SimulatedStoreError() }
            )
        }
        let journalPath = FlightBundleImporter.journalURL(forFlightID: flightID, in: audioDir)
        #expect(FileManager.default.fileExists(atPath: journalPath.path))

        // Simulated restart calling recoverPendingImports restores v3 WAV + v3 tracks and clears journal!
        let recovered = try await FlightBundleImporter.recoverPendingImports(modelContainer: container, recordingsDirectory: audioDir, recordingDatabase: db)
        #expect(recovered.recoveredCount == 1)
        #expect(recovered.errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: journalPath.path))
        #expect(try Data(contentsOf: v1WAVURL) == v3AudioData)
        let finalTracks = try db.trackPoints(forFlight: flightID)
        #expect(finalTracks.count == 2)
        #expect(finalTracks.allSatisfy { $0.timestamp >= t0.addingTimeInterval(119) })
        _ = v1Tracks
    }

    @Test @MainActor func idempotentBundleImportAndOpenEFBPackageRoundTrip() async throws {
        let dir = try makeTempDir("import-roundtrip")
        defer { try? FileManager.default.removeItem(at: dir) }

        let bundlesRoot = dir.appendingPathComponent("Bundles", isDirectory: true)
        let exportRoot = dir.appendingPathComponent("Exports", isDirectory: true)
        let stageRoot = dir.appendingPathComponent("Staged", isDirectory: true)
        let audioDir = dir.appendingPathComponent("Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: bundlesRoot, withIntermediateDirectories: true)

        let flightID = UUID()
        let (_, bundleURL) = try await createSealedBundle(at: bundlesRoot, flightID: flightID, includeGPS: true, tail: "N9876X")

        let packageURL = try OpenEFBPackageExporter.exportPackage(bundleURL: bundleURL, toDirectory: exportRoot, validateFlightAllowed: { _ in })
        #expect(packageURL.pathExtension == "openefb")
        let stagedURL = try await OpenEFBPackageExporter.stageIncomingPackage(from: packageURL, into: stageRoot, validateFlightAllowed: { _ in })

        let db = try makeTestDatabase(in: dir)
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: config)
        let context = container.mainContext

        let res1 = try await FlightBundleImporter.importBundle(
            from: stagedURL,
            modelContext: context,
            recordingDatabase: db,
            recordingsDirectory: audioDir
        )
        #expect(res1.insertedNewRecord == true)
        #expect(res1.trackPointCount == 2)
        #expect(res1.phaseMarkerCount == 1)
        #expect(res1.eventCount == 1)
        let wavURL = try #require(res1.stitchedAudioURL)
        #expect(FileManager.default.fileExists(atPath: wavURL.path))

        let res2 = try await FlightBundleImporter.importBundle(
            from: stagedURL,
            modelContext: context,
            recordingDatabase: db,
            recordingsDirectory: audioDir
        )
        #expect(res2.insertedNewRecord == false)

        let readContext = ModelContext(container)
        let records = try readContext.fetch(FetchDescriptor<SchemaV1.FlightRecord>())
        try #require(records.count == 1)
        #expect(records[0].id == flightID)
        #expect(records[0].aircraftProfileID == "N9876X")

        #expect(try db.trackPoints(forFlight: flightID).count == 2)
        #expect(try db.phaseMarkers(forFlight: flightID).count == 1)
        #expect(try db.bundleEvents(forFlight: flightID).count == 1)

        // Minimal standalone audio-only bundle also imports cleanly
        let minimalDir = bundlesRoot.appendingPathComponent("20261206T210000Z_AUDIO", isDirectory: true)
        let minimalChunker = try ChunkedWAVRecorder(directoryURL: minimalDir, chunkDurationSeconds: 1)
        try await minimalChunker.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 250))
        _ = try await minimalChunker.finish()

        let audioOnlyResult = try await FlightBundleImporter.importBundle(
            from: minimalDir,
            modelContext: context,
            recordingDatabase: db,
            recordingsDirectory: audioDir
        )
        #expect(audioOnlyResult.trackPointCount == 0)
        #expect(audioOnlyResult.stitchedAudioURL != nil)
        #expect(try ModelContext(container).fetch(FetchDescriptor<SchemaV1.FlightRecord>()).count == 2)
    }

    @Test func airDropStageRejectsSourceSwapTOCTOUAndPreservesOriginal() async throws {
        let dir = try makeTempDir("airdrop-toctou")
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcA = dir.appendingPathComponent("SrcA", isDirectory: true)
        let srcB = dir.appendingPathComponent("SrcB", isDirectory: true)
        let exportRoot = dir.appendingPathComponent("Export", isDirectory: true)
        let stageRoot = dir.appendingPathComponent("Stage", isDirectory: true)
        try FileManager.default.createDirectory(at: srcA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcB, withIntermediateDirectories: true)

        let flightA = UUID()
        let flightB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_700_000)
        let (_, bundleA) = try await createSealedBundle(at: srcA, flightID: flightA, tail: "N701A", startedAt: t0, amplitude: 250)
        let (_, bundleB) = try await createSealedBundle(at: srcB, flightID: flightB, tail: "N702B", startedAt: t0.addingTimeInterval(20), amplitude: 900)

        let pkgA = try OpenEFBPackageExporter.exportPackage(bundleURL: bundleA, toDirectory: exportRoot, validateFlightAllowed: { _ in })
        let pkgB = try OpenEFBPackageExporter.exportPackage(bundleURL: bundleB, toDirectory: exportRoot, validateFlightAllowed: { _ in })

        // Stage legitimate pkgA first
        let stagedA = try await OpenEFBPackageExporter.stageIncomingPackage(from: pkgA, into: stageRoot, validateFlightAllowed: { _ in })
        let baselineManifest = try FlightBundleReader.read(bundleURL: stagedA, verifyChecksums: true).manifest
        #expect(baselineManifest.flightID == flightA)

        // Prepare mutable incoming copy of pkgA that swaps every file with pkgB mid-stage
        let mutableIncoming = dir.appendingPathComponent("IncomingSwap.openefb", isDirectory: true)
        try FileManager.default.copyItem(at: pkgA, to: mutableIncoming)

        do {
            _ = try await OpenEFBPackageExporter.stageIncomingPackage(
                from: mutableIncoming,
                into: stageRoot,
                validateFlightAllowed: { _ in },
                beforeCopyHook: {
                    let fm = FileManager.default
                    let entries = try fm.contentsOfDirectory(atPath: pkgB.path)
                    for name in entries {
                        let dst = mutableIncoming.appendingPathComponent(name)
                        if fm.fileExists(atPath: dst.path) {
                            try fm.removeItem(at: dst)
                        }
                        try fm.copyItem(at: pkgB.appendingPathComponent(name), to: dst)
                    }
                }
            )
            Issue.record("Expected LocalSyncError.flightIDCollision on mid-stage bundle swap")
        } catch let error as LocalSyncError {
            guard case .flightIDCollision(_, _, let incomingID) = error else {
                Issue.record("Expected flightIDCollision, got \(error)")
                return
            }
            #expect(incomingID == flightB)
        }

        // Original staged Flight A remains intact
        let intact = try FlightBundleReader.read(bundleURL: stagedA, verifyChecksums: true)
        #expect(intact.manifest.flightID == flightA)
        #expect(intact.manifest.sessionID == baselineManifest.sessionID)
    }

    @Test @MainActor func importBundleSnapshotsSourceImmunityAgainstConcurrentSameIDReplacement() async throws {
        let dir = try makeTempDir("snapshot-immunity")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rev1Root = dir.appendingPathComponent("Rev1", isDirectory: true)
        let rev2Root = dir.appendingPathComponent("Rev2", isDirectory: true)
        let sharedRoot = dir.appendingPathComponent("Shared", isDirectory: true)
        let audioDir = dir.appendingPathComponent("Recordings", isDirectory: true)
        let storeURL = dir.appendingPathComponent("flights.store")
        let dbURL = dir.appendingPathComponent("recording.sqlite")
        try FileManager.default.createDirectory(at: rev1Root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rev2Root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedRoot, withIntermediateDirectories: true)

        let flightID = UUID()
        let sharedSession = "20261206T200000Z_AABB"
        let t0 = Date(timeIntervalSince1970: 1_760_850_000)

        let (_, rev1Bundle) = try await createSealedBundle(at: rev1Root, flightID: flightID, sessionID: sharedSession, tail: "N200R", startedAt: t0, amplitude: 200)
        let writer2 = try FlightBundleWriter(
            rootDirectory: rev2Root,
            flightID: flightID,
            sessionID: sharedSession,
            source: .iphone,
            startedAt: t0.addingTimeInterval(60),
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N200R"
        )
        let chunker2 = try ChunkedWAVRecorder(directoryURL: writer2.bundleURL, chunkDurationSeconds: 1)
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1400))
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1400))
        _ = try await chunker2.finish(at: t0.addingTimeInterval(62))
        try await writer2.appendTrackPoint(TrackPointRecord(flightID: flightID, timestamp: t0.addingTimeInterval(60), latitude: 38.5000, longitude: -121.5000, altitudeFeet: 3500, groundSpeedKnots: 120, verticalSpeedFPM: 0, courseDegrees: 90))
        try await writer2.seal(endedAt: t0.addingTimeInterval(62))
        let rev2Bundle = writer2.bundleURL

        let sharedDest = sharedRoot.appendingPathComponent(sharedSession, isDirectory: true)
        try FileManager.default.copyItem(at: rev1Bundle, to: sharedDest)

        let expectedRev1WAV = dir.appendingPathComponent("expected-rev1.wav")
        _ = try FlightBundleReader.stitchChunksToWAV(bundleURL: rev1Bundle, destinationURL: expectedRev1WAV)
        let expectedRev1Bytes = try Data(contentsOf: expectedRev1WAV)

        let dbPool = try DatabasePool(path: dbURL.path)
        let db = try RecordingDatabase(dbPool: dbPool)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(url: storeURL))

        let rev2Replacement = dir.appendingPathComponent("rev2-replacement", isDirectory: true)
        try FileManager.default.copyItem(at: rev2Bundle, to: rev2Replacement)

        let result = try await FlightBundleImporter.importBundle(
            from: sharedDest,
            modelContext: container.mainContext,
            recordingDatabase: db,
            recordingsDirectory: audioDir,
            afterSnapshotReadBeforeStitch: {
                // Concurrently replace sharedDest with Rev 2 (same sessionID + flightID!) mid-import
                try BundleDestinationCoordinator.shared.withLock(for: sharedDest) {
                    _ = try FileManager.default.replaceItemAt(
                        sharedDest,
                        withItemAt: rev2Replacement,
                        backupItemName: nil,
                        options: [.usingNewMetadataOnly]
                    )
                }
            }
        )

        let importedWAVBytes = try Data(contentsOf: try #require(result.stitchedAudioURL))
        #expect(importedWAVBytes == expectedRev1Bytes)

        let importedTracks = try db.trackPoints(forFlight: flightID)
        try #require(importedTracks.count == 2)
        #expect(abs(importedTracks[0].latitude - 37.7210) < 0.01)
    }

    @Test @MainActor func recorderSyncControllerReconnectClearsStaleRowsAndEnforcesExpectedFlightID() async throws {
        let dir = try makeTempDir("recorder-reconnect")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rootA = dir.appendingPathComponent("ServerA", isDirectory: true)
        let rootB = dir.appendingPathComponent("ServerB", isDirectory: true)
        let destRoot = dir.appendingPathComponent("Dest", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let flightA = UUID()
        let flightB = UUID()
        let sharedSession = "20261206T210000Z_DUAL"
        let t0 = Date(timeIntervalSince1970: 1_760_900_000)
        _ = try await createSealedBundle(at: rootA, flightID: flightA, sessionID: sharedSession, tail: "N301A", startedAt: t0, amplitude: 300)
        _ = try await createSealedBundle(at: rootB, flightID: flightB, sessionID: sharedSession, tail: "N302B", startedAt: t0.addingTimeInterval(15), amplitude: 800)

        let destDir = destRoot.appendingPathComponent(sharedSession, isDirectory: true)
        let serverA = LocalSyncServer(bundlesRootURL: rootA, advertiseBonjour: false, isFlightShareable: { _ in true })
        let serverB = LocalSyncServer(bundlesRootURL: rootB, advertiseBonjour: false, isFlightShareable: { _ in true })
        do {
        let portA = try await serverA.start(port: 0)
        let portB = try await serverB.start(port: 0)
        let pinA = await serverA.currentPIN
        let pinB = await serverB.currentPIN

        let client = LocalSyncClient(ioTimeoutSeconds: 5.0)
        let controller = RecorderSyncController(client: client)
        controller.manualAddress = "127.0.0.1:\(portA)"
        controller.pin = pinA
        await controller.connectAndListBundles()

        #expect(controller.activeTarget != nil)
        try #require(controller.remoteBundles.count == 1)
        #expect(controller.remoteBundles[0].flightID == flightA)
        #expect(controller.errorMessage == nil)

        // Attempt reconnect to Server B with wrong pairing key: stale rows and activeTarget MUST be cleared on start & stay cleared on failure
        controller.manualAddress = "127.0.0.1:\(portB)"
        controller.pin = LocalSyncSecurity.generatePairingSecret()
        await controller.connectAndListBundles()

        #expect(controller.activeTarget == nil)
        #expect(controller.remoteBundles.isEmpty)
        #expect(controller.errorMessage != nil)

        // Direct downloadBundle against Server B with expectedFlightID == flightA MUST fail with flightIDCollision
        let targetB = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: portB)!))
        do {
            _ = try await client.downloadBundle(
                sessionID: sharedSession,
                target: targetB,
                pin: pinB,
                into: destDir,
                expectedFlightID: flightA,
                validateFlightAllowed: { _ in }
            )
            Issue.record("Expected LocalSyncError.flightIDCollision when peer swapped flightID")
        } catch let error as LocalSyncError {
            guard case .flightIDCollision(let sid, let existingID, let incomingID) = error else {
                await serverA.stop()
                await serverB.stop()
                Issue.record("Expected flightIDCollision, got \(error)")
                return
            }
            #expect(sid == sharedSession)
            #expect(existingID == flightA)
            #expect(incomingID == flightB)
        }
        await serverA.stop()
        await serverB.stop()
        } catch {
            await serverA.stop()
            await serverB.stop()
            throw error
        }
        #expect(!FileManager.default.fileExists(atPath: destDir.path))
    }

    @Test func airDropStageRejectsSameIDSameFilenameRevisionSwapBetweenVerifyAndCopy() async throws {
        let dir = try makeTempDir("airdrop-same-id-swap")
        defer { try? FileManager.default.removeItem(at: dir) }

        let src1 = dir.appendingPathComponent("Src1", isDirectory: true)
        let src2 = dir.appendingPathComponent("Src2", isDirectory: true)
        let exportDir = dir.appendingPathComponent("Export", isDirectory: true)
        let stageDir = dir.appendingPathComponent("Stage", isDirectory: true)
        try FileManager.default.createDirectory(at: src1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: src2, withIntermediateDirectories: true)

        let flightID = UUID()
        let sharedSession = "20261206T230000Z_EEFF"
        let t0 = Date(timeIntervalSince1970: 1_760_970_000)

        let (_, rev1) = try await createSealedBundle(at: src1, flightID: flightID, sessionID: sharedSession, tail: "N700S", startedAt: t0, amplitude: 200)
        let writer2 = try FlightBundleWriter(
            rootDirectory: src2,
            flightID: flightID,
            sessionID: sharedSession,
            source: .iphone,
            startedAt: t0,
            timeTrusted: true,
            hasGPS: true,
            aircraftTail: "N700S"
        )
        let chunker2 = try ChunkedWAVRecorder(directoryURL: writer2.bundleURL, chunkDurationSeconds: 1)
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1400))
        try await chunker2.appendPCMBuffer(makePCMBuffer(sampleCount: 16_000, amplitude: 1400))
        _ = try await chunker2.finish(at: t0.addingTimeInterval(2))
        try await writer2.appendTrackPoint(TrackPointRecord(flightID: flightID, timestamp: t0, latitude: 38.5000, longitude: -121.5000, altitudeFeet: 3000, groundSpeedKnots: 120, verticalSpeedFPM: 0, courseDegrees: 90))
        try await writer2.appendPhaseMarker(PhaseMarkerRecord(flightID: flightID, phase: FlightPhaseType.cruise.rawValue, startTimestamp: t0.addingTimeInterval(1), latitude: 38.5000, longitude: -121.5000))
        try await writer2.appendEvent(type: "recording_started", detail: "route=USB", at: t0)
        try await writer2.seal(endedAt: t0.addingTimeInterval(2))
        let rev2 = writer2.bundleURL

        let pkg1 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev1, toDirectory: exportDir.appendingPathComponent("R1", isDirectory: true), validateFlightAllowed: { _ in })
        let pkg2 = try OpenEFBPackageExporter.exportPackage(bundleURL: rev2, toDirectory: exportDir.appendingPathComponent("R2", isDirectory: true), validateFlightAllowed: { _ in })

        // Stage legitimate rev1 first
        let baselinePromotedURL = try await OpenEFBPackageExporter.stageIncomingPackage(from: pkg1, into: stageDir, validateFlightAllowed: { _ in })

        // Swap mutable incoming copy of pkg1 to complete valid rev2 (same flightID, same sessionID, same filenames!) between initial read and copy
        let mutableIncoming = dir.appendingPathComponent("MutableSameID.openefb", isDirectory: true)
        try FileManager.default.copyItem(at: pkg1, to: mutableIncoming)

        do {
            _ = try OpenEFBPackageExporter.stageIncomingPackageForImport(
                from: mutableIncoming,
                into: stageDir,
                validateFlightAllowed: { _ in },
                beforeCopyHook: {
                    let fm = FileManager.default
                    let entries = try fm.contentsOfDirectory(atPath: pkg2.path)
                    for name in entries {
                        let dst = mutableIncoming.appendingPathComponent(name)
                        if fm.fileExists(atPath: dst.path) {
                            try fm.removeItem(at: dst)
                        }
                        try fm.copyItem(at: pkg2.appendingPathComponent(name), to: dst)
                    }
                }
            )
            Issue.record("Expected LocalSyncError.checksumMismatch on same-ID revision swap")
        } catch let error as LocalSyncError {
            guard case .checksumMismatch = error else {
                Issue.record("Expected checksumMismatch, got \(error)")
                return
            }
        }

        // Staged rev1 remains untouched at lat 37.7210
        let intact = try FlightBundleReader.read(bundleURL: baselinePromotedURL, verifyChecksums: true)
        try #require(intact.trackPoints.count == 2)
        #expect(abs(intact.trackPoints[0].latitude - 37.7210) < 0.01)
    }

    @Test func airDropUniquePreparationIsolatesFirstExportAndUsesManifestIdentity() async throws {
        let dir = try makeTempDir("airdrop-unique-prep")
        defer { try? FileManager.default.removeItem(at: dir) }

        let src1 = dir.appendingPathComponent("Src1", isDirectory: true)
        let src2 = dir.appendingPathComponent("Src2", isDirectory: true)
        let destBundle = dir.appendingPathComponent("LocalBundles/20261206T235959Z_UNIQ", isDirectory: true)
        let exportRoot = dir.appendingPathComponent("Exports", isDirectory: true)
        for d in [src1, src2, destBundle.deletingLastPathComponent(), exportRoot] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let manifestFlightID = UUID()
        let sid = "20261206T235959Z_UNIQ"
        let t0 = Date(timeIntervalSince1970: 1_761_000_400)
        let (_, rev1) = try await createSealedBundle(at: src1, flightID: manifestFlightID, sessionID: sid, tail: "N19A", startedAt: t0, amplitude: 300)
        let (_, rev2) = try await createSealedBundle(at: src2, flightID: manifestFlightID, sessionID: sid, tail: "N19A", startedAt: t0.addingTimeInterval(20), amplitude: 1900)

        try FileManager.default.copyItem(at: rev1, to: destBundle)
        let export1 = try await OpenEFBPackageExporter.exportVerifiedPackage(bundleURL: destBundle, toDirectory: exportRoot, validateFlightAllowed: { _ in })
        let export1Map = try directoryFileMap(at: export1.url)
        #expect(export1.flightID == manifestFlightID)

        // Overwrite shared bundle with rev2 and prepare again -> export1's unique package bytes MUST remain unchanged!
        _ = try FileManager.default.replaceItemAt(destBundle, withItemAt: rev2, backupItemName: nil, options: [.usingNewMetadataOnly])
        let export2 = try await OpenEFBPackageExporter.exportVerifiedPackage(bundleURL: destBundle, toDirectory: exportRoot, validateFlightAllowed: { _ in })
        #expect(export1.url != export2.url)
        #expect(try directoryFileMap(at: export1.url) == export1Map)
        #expect(try directoryFileMap(at: export2.url) != export1Map)
    }

    @Test func exporterRejectsPathTraversalSessionIDAndUsesExplicitCleanupRoot() async throws {
        let dir = try makeTempDir("exporter-r20")
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcRoot = dir.appendingPathComponent("Src", isDirectory: true)
        let exportRoot = dir.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: srcRoot, withIntermediateDirectories: true)

        let flightID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_761_400_000)
        let (_, safeBundle) = try await createSealedBundle(at: srcRoot, flightID: flightID, sessionID: "20261206T235100Z_SAFE", tail: "N808X", startedAt: t0, amplitude: 300)
        let exported = try await OpenEFBPackageExporter.exportVerifiedPackage(bundleURL: safeBundle, toDirectory: exportRoot, validateFlightAllowed: { _ in })
        #expect(exported.flightID == flightID)
        #expect(exported.sessionID == "20261206T235100Z_SAFE")
        #expect(FileManager.default.fileExists(atPath: exported.cleanupRootURL.path))
        #expect(exported.cleanupRootURL.deletingLastPathComponent().standardizedFileURL.path == exportRoot.standardizedFileURL.path)
        #expect(exported.url.deletingLastPathComponent().standardizedFileURL.path == exported.cleanupRootURL.standardizedFileURL.path)
        #expect(FileManager.default.fileExists(atPath: exported.url.path))
        try FileManager.default.removeItem(at: exported.cleanupRootURL)
        #expect(!FileManager.default.fileExists(atPath: exported.cleanupRootURL.path))
        #expect(!FileManager.default.fileExists(atPath: exported.url.path))

        // Tamper manifest sessionID to "../escape" while recomputing files.json entry for manifest.json so reader succeeds up to sessionID validation
        let badBundle = dir.appendingPathComponent("BadSessionBundle", isDirectory: true)
        try FileManager.default.copyItem(at: safeBundle, to: badBundle)
        let dec = JSONDecoder()
        let origManifest = try dec.decode(BundleManifestV1.self, from: Data(contentsOf: badBundle.appendingPathComponent("manifest.json")))
        let badManifest = BundleManifestV1(
            schemaVersion: origManifest.schemaVersion,
            flightID: origManifest.flightID,
            sessionID: "../escape",
            source: origManifest.source,
            startedAtUTC: origManifest.startedAtUTC,
            endedAtUTC: origManifest.endedAtUTC,
            timeTrusted: origManifest.timeTrusted,
            hasGPS: origManifest.hasGPS,
            aircraftTail: origManifest.aircraftTail,
            sealed: origManifest.sealed
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let badManifestURL = badBundle.appendingPathComponent("manifest.json")
        try enc.encode(badManifest).write(to: badManifestURL)

        await #expect(throws: LocalSyncError.invalidFileName("../escape")) {
            _ = try await OpenEFBPackageExporter.exportVerifiedPackage(bundleURL: badBundle, toDirectory: exportRoot, validateFlightAllowed: { _ in })
        }
    }

    @Test func replaceFlightBundleDataRejectsMismatchedFlightIDWithoutMutation() async throws {
        let dir = try makeTempDir("db-mismatch-flightid")
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try makeTestDatabase(in: dir)
        let flightA = UUID()
        let flightB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_761_200_000)

        let origA = [TrackPointRecord(flightID: flightA, timestamp: t0, latitude: 37.1, longitude: -122.1, altitudeFeet: 1500, groundSpeedKnots: 100, verticalSpeedFPM: 0, courseDegrees: 90)]
        let origB = [TrackPointRecord(flightID: flightB, timestamp: t0, latitude: 38.2, longitude: -121.2, altitudeFeet: 2500, groundSpeedKnots: 110, verticalSpeedFPM: 0, courseDegrees: 180)]
        try db.replaceFlightBundleData(flightID: flightA, trackPoints: origA, phaseMarkers: [], events: [])
        try db.replaceFlightBundleData(flightID: flightB, trackPoints: origB, phaseMarkers: [], events: [])

        let badEvent = BundleEventDBRecord(id: UUID(), flightID: flightB, timestamp: t0, eventType: "hijack", detail: "wrong flight")
        #expect(throws: RecordingDatabase.RecordingDatabaseError.flightIDMismatch(expected: flightA, actual: flightB, table: "bundle_events")) {
            try db.replaceFlightBundleData(
                flightID: flightA,
                trackPoints: [TrackPointRecord(flightID: flightA, timestamp: t0.addingTimeInterval(5), latitude: 39.0, longitude: -120.0, altitudeFeet: 3000, groundSpeedKnots: 120, verticalSpeedFPM: 0, courseDegrees: 0)],
                phaseMarkers: [],
                events: [badEvent]
            )
        }

        #expect(trackSnapshots(try db.trackPoints(forFlight: flightA)) == trackSnapshots(origA))
        #expect(trackSnapshots(try db.trackPoints(forFlight: flightB)) == trackSnapshots(origB))
        #expect(try db.bundleEvents(forFlight: flightA).isEmpty)
        #expect(try db.bundleEvents(forFlight: flightB).isEmpty)
    }


    @Test func replayViewModelConfinesAudioPathsToRecordingsRootAndExporterEnforcesQuarantine() async throws {
        let dir = try makeTempDir("replay-confinement-and-export-gate")
        defer { try? FileManager.default.removeItem(at: dir) }

        let appSupport = dir.appendingPathComponent("AppSupport", isDirectory: true)
        let recordingsRoot = appSupport.appendingPathComponent("efb-212/recordings", isDirectory: true)
        let outsideFile = dir.appendingPathComponent("outside.wav")
        try FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)
        try Data("RIFFtest".utf8).write(to: outsideFile)

        let validAudio = recordingsRoot.appendingPathComponent("legacy-flight.wav")
        try Data("RIFFvalid".utf8).write(to: validAudio)
        let resolvedLegacy = ReplayViewModel.resolveTrustedAudioURL(
            storedPath: validAudio.path,
            recordingsRoot: recordingsRoot,
            appSupportRoot: appSupport
        )
        #expect(resolvedLegacy == validAudio.standardizedFileURL.resolvingSymlinksInPath())

        let escapingSymlink = recordingsRoot.appendingPathComponent("escape.wav")
        try FileManager.default.createSymbolicLink(at: escapingSymlink, withDestinationURL: outsideFile)
        #expect(ReplayViewModel.resolveTrustedAudioURL(storedPath: escapingSymlink.path, recordingsRoot: recordingsRoot, appSupportRoot: appSupport) == nil)
        #expect(ReplayViewModel.resolveTrustedAudioURL(storedPath: outsideFile.path, recordingsRoot: recordingsRoot, appSupportRoot: appSupport) == nil)

        // Exporter enforces validateFlightAllowed across exportPackage & stageIncomingPackage
        let src = dir.appendingPathComponent("Src", isDirectory: true)
        let exportRoot = dir.appendingPathComponent("Exports", isDirectory: true)
        let stageRoot = dir.appendingPathComponent("Stage", isDirectory: true)
        let fid = UUID()
        let (sid, bURL) = try await createSealedBundle(at: src, flightID: fid, sessionID: "20261206T235600Z_EXPG", tail: "N666G", startedAt: Date(timeIntervalSince1970: 1_761_750_000), amplitude: 300)
        #expect(throws: FlightImportError.flightQuarantined(fid)) {
            _ = try OpenEFBPackageExporter.exportPackage(bundleURL: bURL, toDirectory: exportRoot) { id in
                throw FlightImportError.flightQuarantined(id)
            }
        }
        let pkg = try OpenEFBPackageExporter.exportPackage(bundleURL: bURL, toDirectory: exportRoot) { _ in }
        _ = try await OpenEFBPackageExporter.stageIncomingPackage(from: pkg, into: stageRoot, validateFlightAllowed: { _ in })
        let priorMap = try directoryFileMap(at: stageRoot.appendingPathComponent(sid, isDirectory: true))
        await #expect(throws: FlightImportError.flightQuarantined(fid)) {
            _ = try await OpenEFBPackageExporter.stageIncomingPackage(from: pkg, into: stageRoot) { id in
                throw FlightImportError.flightQuarantined(id)
            }
        }
        #expect(try directoryFileMap(at: stageRoot.appendingPathComponent(sid, isDirectory: true)) == priorMap)

        // Failed final import-copy read in downloadBundleForImport leaves zero `.import-copy-*` directories!
        let srvRoot = dir.appendingPathComponent("Server", isDirectory: true)
        try FileManager.default.createDirectory(at: srvRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bURL, to: srvRoot.appendingPathComponent(sid, isDirectory: true))
        let server = LocalSyncServer(bundlesRootURL: srvRoot, advertiseBonjour: false, isFlightShareable: { _ in true })
        let port = try await server.start(port: 0)
        let pin = await server.currentPIN
        struct InjectReadFail: Error {}
        let dlParent = dir.appendingPathComponent("DLParent", isDirectory: true)
        let dlDest = dlParent.appendingPathComponent(sid, isDirectory: true)
        do {
            let client = LocalSyncClient(ioTimeoutSeconds: 5.0)
            let target = LocalSyncTarget.endpoint(.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
            await #expect(throws: InjectReadFail.self) {
                _ = try await client.downloadBundleForImport(
                    sessionID: sid, target: target, pin: pin, into: dlDest,
                    validateFlightAllowed: { _ in },
                    beforeFinalImportCopyRead: { _ in throw InjectReadFail() }
                )
            }
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: dlParent.path)
            #expect(!leftovers.contains { $0.hasPrefix(".import-copy-") })
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @Test @MainActor func r22ReplayQuarantineGateAndExporterIdentitySelection() async throws {
        let dir = try makeTempDir("r22-replay-export")
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcA = dir.appendingPathComponent("SrcA", isDirectory: true)
        let srcB = dir.appendingPathComponent("SrcB", isDirectory: true)
        let recDir = dir.appendingPathComponent("Recordings", isDirectory: true)
        let exportRoot = dir.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: srcA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcB, withIntermediateDirectories: true)

        let flightA = UUID()
        let flightB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_761_850_000)
        let (sessionA, bundleA) = try await createSealedBundle(at: srcA, flightID: flightA, sessionID: "20261206T235900Z_RPLA", tail: "N923A", startedAt: t0, amplitude: 300)
        let (sessionB, bundleB) = try await createSealedBundle(at: srcB, flightID: flightB, sessionID: "20261206T235900Z_RPLB", tail: "N923B", startedAt: t0, amplitude: 450)

        let db = try makeTestDatabase(in: dir)
        let container = try ModelContainer(for: SchemaV1.FlightRecord.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let appState = AppState()

        _ = try await FlightBundleImporter.importBundle(
            from: bundleA,
            modelContext: container.mainContext,
            recordingDatabase: db,
            recordingsDirectory: recDir
        )

        let ctx = ModelContext(container)
        let recordA = try #require(try ctx.fetch(FetchDescriptor<SchemaV1.FlightRecord>()).first(where: { $0.id == flightA }))

        // Quarantine flightA after view opened, then verify ReplayViewModel.loadFlight blocks engine load
        appState.quarantineFlight(flightA, reason: "Quarantined before replay")
        let vm = ReplayViewModel()
        vm.loadFlight(flightRecord: recordA, appState: appState)
        #expect(vm.isLoading == false)
        #expect(vm.loadError != nil)
        #expect(vm.replayEngine.trackPointCount == 0)

        // Clear quarantine and verify exporter rejects mismatched expectedFlightID / expectedSessionID
        appState.clearQuarantine(for: flightA)
        await #expect(throws: LocalSyncError.flightIDCollision(sessionID: sessionB, existingFlightID: flightA, incomingFlightID: flightB)) {
            _ = try await OpenEFBPackageExporter.exportVerifiedPackage(
                bundleURL: bundleB,
                toDirectory: exportRoot,
                expectedFlightID: flightA,
                expectedSessionID: sessionB,
                validateFlightAllowed: appState.makePrePromotionQuarantineValidator()
            )
        }
        await #expect(throws: LocalSyncError.self) {
            _ = try await OpenEFBPackageExporter.exportVerifiedPackage(
                bundleURL: bundleB,
                toDirectory: exportRoot,
                expectedFlightID: flightB,
                expectedSessionID: sessionA,
                validateFlightAllowed: appState.makePrePromotionQuarantineValidator()
            )
        }
        #expect(!FileManager.default.fileExists(atPath: exportRoot.appendingPathComponent("\(sessionB).openefb").path))
    }
}
