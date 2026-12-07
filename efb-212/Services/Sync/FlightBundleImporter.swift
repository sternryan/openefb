//
//  FlightBundleImporter.swift
//  efb-212
//
//  Idempotent importer converting a verified Capture Bundle v1 (or minimal standalone audio)
//  directory into OpenEFB SwiftData SchemaV1.FlightRecord, GRDB track_points /
//  phase_markers / bundle_events, and a stitched playable WAV file.
//  Enforces per-flight serialization, isolated SwiftData ModelContext (preserving
//  unrelated UI edits on failure), non-destructive copy-based WAV rollback, and
//  transaction-ID-verified crash recovery across launches.
//

import CryptoKit
import Foundation
import SwiftData
import os

nonisolated struct ImportedFlightResult: Sendable {
    let flightID: UUID
    let sessionID: String
    let trackPointCount: Int
    let phaseMarkerCount: Int
    let eventCount: Int
    let stitchedAudioURL: URL?
    let insertedNewRecord: Bool
}

actor FlightImportExclusion {
    static let shared = FlightImportExclusion()

    private var lockedFlights: Set<UUID> = []
    private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    func acquire(flightID: UUID, onWaiting: (@Sendable () -> Void)? = nil) async {
        while lockedFlights.contains(flightID) {
            await withCheckedContinuation { cont in
                waiters[flightID, default: []].append(cont)
                onWaiting?()
            }
        }
        lockedFlights.insert(flightID)
    }

    func release(flightID: UUID) {
        lockedFlights.remove(flightID)
        if var queue = waiters[flightID], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                waiters.removeValue(forKey: flightID)
            } else {
                waiters[flightID] = queue
            }
            next.resume()
        }
    }
}

@MainActor
struct FlightBundleImporter {

    static let logger = Logger(subsystem: "com.openefb.efb-212", category: "FlightBundleImporter")

    nonisolated static func defaultRecordingsDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("efb-212/recordings", isDirectory: true)
    }

    nonisolated static func journalURL(forFlightID flightID: UUID, in recordingsDirectory: URL) -> URL {
        recordingsDirectory.appendingPathComponent(".recovery-\(flightID.uuidString).json")
    }

    /// Stage and import an incoming `.openefb` package while awaiting startup recovery
    /// and enforcing global quarantine BEFORE promoting anything into Documents/FlightBundles.
    @discardableResult
    static func importIncomingPackage(
        from incomingURL: URL,
        modelContext: ModelContext,
        appState: AppState,
        bundlesRoot: URL = FlightBundleReader.defaultBundlesDirectory(),
        recordingsDirectory: URL = defaultRecordingsDirectory(),
        recordingDatabase: RecordingDatabase? = nil,
        beforeSwiftDataSave: (@MainActor () throws -> Void)? = nil,
        beforeRollbackRestore: (@Sendable () throws -> Void)? = nil,
        beforeJournalDelete: (@Sendable () throws -> Void)? = nil,
        beforeBundleReplace: (@Sendable () async throws -> Void)? = nil
    ) async throws -> ImportedFlightResult {
        guard let db = recordingDatabase ?? appState.getOrCreateRecordingDatabase() else {
            throw CocoaError(.fileNoSuchFile)
        }
        await appState.runStartupRecoveryIfNeeded(
            modelContainer: modelContext.container,
            recordingsDirectory: recordingsDirectory,
            bundlesDirectory: bundlesRoot,
            recordingDatabase: db
        )
        guard appState.hasCompletedInitialImportRecoveryScan && !appState.requiresGlobalFlightQuarantine else {
            throw FlightImportError.importsBlockedByGlobalQuarantine(
                appState.importRecoveryError ?? "Startup recovery quarantine is active."
            )
        }

        let validator = appState.makePrePromotionQuarantineValidator()
        let criticalSection = appState.makeQuarantineCriticalSection()
        let staged = try await Task.detached(priority: .userInitiated) {
            try OpenEFBPackageExporter.stageIncomingPackageForImport(
                from: incomingURL,
                into: bundlesRoot,
                validateFlightAllowed: validator
            )
        }.value
        defer {
            try? FileManager.default.removeItem(at: staged.immutableImportCopyURL)
        }
        return try await importBundle(
            from: staged.immutableImportCopyURL,
            modelContext: modelContext,
            recordingDatabase: db,
            recordingsDirectory: recordingsDirectory,
            promoteBundleTo: staged.promotedBundleURL,
            quarantineCriticalSection: criticalSection,
            beforeSwiftDataSave: beforeSwiftDataSave,
            beforeRollbackRestore: beforeRollbackRestore,
            beforeJournalDelete: beforeJournalDelete,
            beforeBundleReplace: beforeBundleReplace,
            onCommitted: { committedID in
                await MainActor.run {
                    appState.clearQuarantine(for: committedID)
                }
            },
            onRollbackFailed: { failedID, reason in
                await MainActor.run {
                    appState.quarantineFlight(failedID, reason: reason)
                }
            }
        )
    }

    /// Idempotently import a verified flight bundle into SwiftData + GRDB + recordings audio folder.
    /// Holds per-flight exclusion across all stores, uses an isolated ModelContext so unrelated UI edits
    /// survive failures, commits an `importTransactionID` in SwiftData, and retains a persistent
    /// copy-safe recovery journal until full commit or verified restore.
    @discardableResult
    static func importBundle(
        from bundleURL: URL,
        modelContext: ModelContext,
        recordingDatabase: RecordingDatabase,
        recordingsDirectory: URL = defaultRecordingsDirectory(),
        promoteBundleTo: URL? = nil,
        bundlesDirectory: URL? = nil,
        quarantineCriticalSection: (@Sendable (UUID, () throws -> Void) throws -> Void)? = nil,
        beforeGRDBWrite: (@Sendable () throws -> Void)? = nil,
        beforeSwiftDataSave: (@MainActor () throws -> Void)? = nil,
        beforeRollbackRestore: (@Sendable () throws -> Void)? = nil,
        beforeJournalDelete: (@Sendable () throws -> Void)? = nil,
        beforeBundleReplace: (@Sendable () async throws -> Void)? = nil,
        afterSnapshotReadBeforeStitch: (@Sendable () throws -> Void)? = nil,
        onAwaitSwiftDataSave: (@Sendable () async throws -> Void)? = nil,
        onWaitingForExclusion: (@Sendable () -> Void)? = nil,
        onCommitted: (@Sendable (UUID) async -> Void)? = nil,
        onRollbackFailed: (@Sendable (UUID, String) async -> Void)? = nil,
        simulateExitAfterSwiftDataSave: Bool = false
    ) async throws -> ImportedFlightResult {
        // Snapshot the source bundle under BundleDestinationCoordinator so concurrent same-ID
        // AirDrop/P2P replacements cannot mix telemetry and audio chunks across revisions.
        let privateSnapshotURL: URL = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
            let snap = recordingsDirectory.appendingPathComponent(".import-snapshot-\(UUID().uuidString)", isDirectory: true)
            try BundleDestinationCoordinator.shared.withLock(for: bundleURL) {
                try fm.copyItem(at: bundleURL, to: snap)
            }
            return snap
        }.value
        defer {
            try? FileManager.default.removeItem(at: privateSnapshotURL)
        }

        let quickCheck = try await Task.detached(priority: .userInitiated) {
            try FlightBundleReader.read(bundleURL: privateSnapshotURL, verifyChecksums: false)
        }.value
        let targetFlightID = quickCheck.manifest.flightID

        let destLockLease: DestinationLockLease? = try await {
            if let promoteBundleTo {
                return try await AsyncDestinationLock.shared.acquire(for: promoteBundleTo)
            }
            return nil
        }()
        var destLockReleased = (destLockLease == nil)

        await FlightImportExclusion.shared.acquire(flightID: targetFlightID, onWaiting: onWaitingForExclusion)
        var lockReleased = false
        defer {
            let needExcl = !lockReleased
            let needDest = !destLockReleased
            let leaseToRelease = destLockLease
            if needExcl || needDest {
                Task {
                    if needExcl {
                        await FlightImportExclusion.shared.release(flightID: targetFlightID)
                    }
                    if needDest, let leaseToRelease {
                        await AsyncDestinationLock.shared.release(leaseToRelease)
                    }
                }
            }
        }

        let resolvedBundlesDir = bundlesDirectory
            ?? promoteBundleTo?.deletingLastPathComponent()
            ?? FlightBundleReader.defaultBundlesDirectory()

        let container = modelContext.container
        let importContext = ModelContext(container)
        importContext.autosaveEnabled = false
        let transactionID = UUID()

        let prepared: (
            loaded: LoadedFlightBundle,
            resultingWAVURL: URL?,
            journal: FlightImportRecoveryJournal,
            journalFileURL: URL,
            stitchedDuration: TimeInterval,
            trackCount: Int,
            phaseCount: Int,
            eventCount: Int
        )
        do {
            prepared = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let loaded = try FlightBundleReader.read(bundleURL: privateSnapshotURL, verifyChecksums: true)
            let flightID = loaded.manifest.flightID

            try afterSnapshotReadBeforeStitch?()
            let finalAudioURL = recordingsDirectory.appendingPathComponent("\(flightID.uuidString).wav")
            let stagedAudioURL = recordingsDirectory.appendingPathComponent(".staging-\(flightID.uuidString)-\(UUID().uuidString).wav")
            let backupAudioURL = recordingsDirectory.appendingPathComponent(".backup-\(flightID.uuidString)-\(UUID().uuidString).wav")
            let journalFileURL = Self.journalURL(forFlightID: flightID, in: recordingsDirectory)

            // Reconcile any lingering prior crash journal against SwiftData commit state first
            if fm.fileExists(atPath: journalFileURL.path) {
                try Self.reconcileJournal(
                    at: journalFileURL,
                    expectedFlightID: flightID,
                    recordingsDirectory: recordingsDirectory,
                    bundlesDirectory: resolvedBundlesDir,
                    lockedDestinationURL: promoteBundleTo,
                    modelContainer: container,
                    recordingDatabase: recordingDatabase
                )
            }

            let hadExistingAudio = fm.fileExists(atPath: finalAudioURL.path)
            var priorAudioSHA256: String? = nil
            if hadExistingAudio {
                try fm.copyItem(at: finalAudioURL, to: backupAudioURL)
                priorAudioSHA256 = try BundleFormatting.sha256Hex(fileURL: backupAudioURL).lowercased()
            }

            var promoteBundlePath: String? = nil
            var backupBundlePath: String? = nil
            var hadExistingBundle = false
            var priorBundleDigestSHA256: String? = nil
            var promotedBundleDigestSHA256: String? = nil
            var stagedBundleCopyURL: URL? = nil

            func cleanupPreJournalArtifacts() {
                try? fm.removeItem(at: stagedAudioURL)
                if fm.fileExists(atPath: backupAudioURL.path) {
                    try? fm.removeItem(at: backupAudioURL)
                }
                if let stagedBundleCopyURL, fm.fileExists(atPath: stagedBundleCopyURL.path) {
                    try? fm.removeItem(at: stagedBundleCopyURL)
                }
                if let backupBundlePath, fm.fileExists(atPath: backupBundlePath) {
                    try? fm.removeItem(atPath: backupBundlePath)
                }
            }

            if let targetBundleURL = promoteBundleTo {
                do {
                    try fm.createDirectory(at: targetBundleURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let bBackupURL = recordingsDirectory.appendingPathComponent(".backup-bundle-\(flightID.uuidString)-\(UUID().uuidString)", isDirectory: true)
                    let bStageURL = targetBundleURL.deletingLastPathComponent().appendingPathComponent(".promote-\(flightID.uuidString)-\(UUID().uuidString)", isDirectory: true)
                    try fm.copyItem(at: privateSnapshotURL, to: bStageURL)
                    stagedBundleCopyURL = bStageURL
                    promotedBundleDigestSHA256 = try Self.bundleRevisionDigest(at: bStageURL)

                    try BundleDestinationCoordinator.shared.withLock(for: targetBundleURL) {
                        try BundleDestinationCoordinator.verifyDestinationCanBeReplaced(
                            at: targetBundleURL,
                            incomingFlightID: flightID,
                            sessionID: loaded.manifest.sessionID
                        )
                        if fm.fileExists(atPath: targetBundleURL.path) {
                            hadExistingBundle = true
                            try fm.copyItem(at: targetBundleURL, to: bBackupURL)
                            priorBundleDigestSHA256 = try Self.bundleRevisionDigest(at: bBackupURL)
                        }
                    }
                    promoteBundlePath = targetBundleURL.path
                    backupBundlePath = bBackupURL.path
                } catch {
                    cleanupPreJournalArtifacts()
                    throw error
                }
            }

            var stitchedDuration = loaded.totalAudioDurationSeconds
            let hasStitchedAudio = !loaded.chunks.isEmpty
            if hasStitchedAudio {
                do {
                    stitchedDuration = try FlightBundleReader.stitchChunksToWAV(
                        bundleURL: privateSnapshotURL,
                        destinationURL: stagedAudioURL
                    )
                } catch {
                    cleanupPreJournalArtifacts()
                    throw error
                }
            }

            let preCheckContext = ModelContext(container)
            let preDescriptor = FetchDescriptor<SchemaV1.FlightRecord>(
                predicate: #Predicate<SchemaV1.FlightRecord> { $0.id == flightID }
            )
            let priorRecords = try preCheckContext.fetch(preDescriptor)
            guard priorRecords.count <= 1 else {
                cleanupPreJournalArtifacts()
                throw FlightImportError.invalidRecoveryJournal("Multiple prior FlightRecord rows exist for \(flightID.uuidString)")
            }
            let priorRecord = priorRecords.first
            let hadPriorFlightRecord = (priorRecord != nil)
            let priorImportTransactionID = priorRecord?.importTransactionID

            let priorTracks = try recordingDatabase.trackPoints(forFlight: flightID)
            let priorPhases = try recordingDatabase.phaseMarkers(forFlight: flightID)
            let priorEvents = try recordingDatabase.bundleEvents(forFlight: flightID)

            let journal = FlightImportRecoveryJournal(
                transactionID: transactionID,
                flightID: flightID,
                sessionID: (promoteBundleTo != nil) ? loaded.manifest.sessionID : nil,
                hadPriorFlightRecord: hadPriorFlightRecord,
                priorImportTransactionID: priorImportTransactionID,
                finalAudioPath: finalAudioURL.path,
                backupAudioPath: backupAudioURL.path,
                hadExistingAudio: hadExistingAudio,
                promoteBundlePath: promoteBundlePath,
                backupBundlePath: backupBundlePath,
                hadExistingBundle: hadExistingBundle,
                priorAudioSHA256: priorAudioSHA256,
                priorBundleDigestSHA256: priorBundleDigestSHA256,
                promotedBundleDigestSHA256: promotedBundleDigestSHA256,
                priorTracks: priorTracks,
                priorPhases: priorPhases,
                priorEvents: priorEvents
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            let journalData = try encoder.encode(journal)
            do {
                try BundleFormatting.atomicWrite(journalData, to: journalFileURL)
            } catch {
                cleanupPreJournalArtifacts()
                throw error
            }

            let normalizedTracks: [TrackPointRecord] = loaded.trackPoints.map { pt in
                TrackPointRecord(
                    id: pt.id,
                    flightID: flightID,
                    timestamp: pt.timestamp,
                    latitude: pt.latitude,
                    longitude: pt.longitude,
                    altitudeFeet: pt.altitudeFeet,
                    groundSpeedKnots: pt.groundSpeedKnots,
                    verticalSpeedFPM: pt.verticalSpeedFPM,
                    courseDegrees: pt.courseDegrees
                )
            }

            let normalizedPhases: [PhaseMarkerRecord] = loaded.phaseMarkers.map { pm in
                PhaseMarkerRecord(
                    id: pm.id,
                    flightID: flightID,
                    phase: pm.phase,
                    startTimestamp: pm.startTimestamp,
                    endTimestamp: pm.endTimestamp,
                    latitude: pm.latitude,
                    longitude: pm.longitude
                )
            }

            let dbEvents: [BundleEventDBRecord] = loaded.events.map { evt in
                BundleEventDBRecord(
                    id: UUID(),
                    flightID: flightID,
                    timestamp: BundleFormatting.parseUTC(evt.timestampUTC) ?? Date(),
                    eventType: evt.eventType,
                    detail: evt.detail
                )
            }

            var didMutateLiveStore = false
            do {
                if let targetBundleURL = promoteBundleTo, let stagedBundleCopyURL {
                    try await beforeBundleReplace?()
                    try BundleDestinationCoordinator.shared.withLock(for: targetBundleURL) {
                        let replaceOperation: () throws -> Void = {
                            try BundleDestinationCoordinator.verifyDestinationCanBeReplaced(
                                at: targetBundleURL,
                                incomingFlightID: flightID,
                                sessionID: loaded.manifest.sessionID
                            )
                            didMutateLiveStore = true
                            if fm.fileExists(atPath: targetBundleURL.path) {
                                _ = try fm.replaceItemAt(
                                    targetBundleURL,
                                    withItemAt: stagedBundleCopyURL,
                                    backupItemName: nil,
                                    options: [.usingNewMetadataOnly]
                                )
                            } else {
                                try fm.moveItem(at: stagedBundleCopyURL, to: targetBundleURL)
                            }
                        }
                        if let gate = quarantineCriticalSection {
                            try gate(flightID, replaceOperation)
                        } else {
                            try replaceOperation()
                        }
                    }
                }

                try beforeGRDBWrite?()
                didMutateLiveStore = true
                try recordingDatabase.replaceFlightBundleData(
                    flightID: flightID,
                    trackPoints: normalizedTracks,
                    phaseMarkers: normalizedPhases,
                    events: dbEvents
                )

                let resultingWAVURL: URL?
                if hasStitchedAudio {
                    if fm.fileExists(atPath: finalAudioURL.path) {
                        _ = try fm.replaceItemAt(
                            finalAudioURL,
                            withItemAt: stagedAudioURL,
                            backupItemName: nil,
                            options: [.usingNewMetadataOnly]
                        )
                    } else {
                        try fm.moveItem(at: stagedAudioURL, to: finalAudioURL)
                    }
                    resultingWAVURL = finalAudioURL
                } else {
                    if fm.fileExists(atPath: finalAudioURL.path) {
                        try fm.removeItem(at: finalAudioURL)
                    }
                    resultingWAVURL = nil
                }

                return (
                    loaded,
                    resultingWAVURL,
                    journal,
                    journalFileURL,
                    stitchedDuration,
                    normalizedTracks.count,
                    normalizedPhases.count,
                    dbEvents.count
                )
            } catch {
                try? fm.removeItem(at: stagedAudioURL)
                if let stagedBundleCopyURL, fm.fileExists(atPath: stagedBundleCopyURL.path) {
                    try? fm.removeItem(at: stagedBundleCopyURL)
                }
                if !didMutateLiveStore {
                    // Rejected before any live store was touched (e.g. quarantine gate or collision):
                    // delete journal FIRST and surface any cleanup failure while preserving backups intact!
                    do {
                        try beforeJournalDelete?()
                        if fm.fileExists(atPath: journalFileURL.path) {
                            try fm.removeItem(at: journalFileURL)
                        }
                    } catch let cleanupError {
                        throw FlightImportError.rollbackFailed(
                            flightID: flightID,
                            originalDescription: error.localizedDescription,
                            recoveryDescription: cleanupError.localizedDescription
                        )
                    }
                    cleanupPreJournalArtifacts()
                    throw error
                }
                do {
                    try Self.restoreFromJournal(
                        journal,
                        journalFileURL: journalFileURL,
                        trustedBundleURL: promoteBundleTo,
                        recordingDatabase: recordingDatabase,
                        beforeRollbackRestore: beforeRollbackRestore,
                        beforeJournalDelete: beforeJournalDelete
                    )
                } catch let recoveryError {
                    throw FlightImportError.rollbackFailed(
                        flightID: flightID,
                        originalDescription: error.localizedDescription,
                        recoveryDescription: recoveryError.localizedDescription
                    )
                }
                throw error
            }
        }.value
        } catch {
            if case let FlightImportError.rollbackFailed(failedID, _, _) = error {
                await onRollbackFailed?(failedID, error.localizedDescription)
            }
            await FlightImportExclusion.shared.release(flightID: targetFlightID)
            lockReleased = true
            if let destLockLease {
                await AsyncDestinationLock.shared.release(destLockLease)
                destLockReleased = true
            }
            throw error
        }

        let (
            loaded,
            resultingWAVURL,
            journal,
            journalFileURL,
            stitchedDuration,
            trackCount,
            phaseCount,
            eventCount
        ) = prepared

        let flightID = loaded.manifest.flightID
        let startDate = BundleFormatting.parseUTC(loaded.manifest.startedAtUTC) ?? Date()
        let endDate = loaded.manifest.endedAtUTC.flatMap { BundleFormatting.parseUTC($0) }
            ?? (stitchedDuration > 0 ? startDate.addingTimeInterval(stitchedDuration) : nil)

        let wallDuration = endDate.map { max(0, $0.timeIntervalSince(startDate)) } ?? stitchedDuration
        let resolvedDuration = max(stitchedDuration, wallDuration)

        let storedAudioPath: String? = resultingWAVURL.map { url in
            if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let prefix = appSupport.path.hasSuffix("/") ? appSupport.path : appSupport.path + "/"
                if url.path.hasPrefix(prefix) {
                    return String(url.path.dropFirst(prefix.count))
                }
            }
            return url.path
        }

        do {
            let descriptor = FetchDescriptor<SchemaV1.FlightRecord>(
                predicate: #Predicate<SchemaV1.FlightRecord> { $0.id == flightID }
            )
            let existing = try importContext.fetch(descriptor).first
            let insertedNew: Bool
            if let record = existing {
                record.startDate = startDate
                record.endDate = endDate
                record.durationSeconds = resolvedDuration
                record.audioFileURL = storedAudioPath
                record.trackPointCount = trackCount
                record.importTransactionID = journal.transactionID.uuidString
                if let tail = loaded.manifest.aircraftTail, !tail.isEmpty {
                    record.aircraftProfileID = tail
                }
                insertedNew = false
            } else {
                let record = SchemaV1.FlightRecord()
                record.id = flightID
                record.startDate = startDate
                record.endDate = endDate
                record.durationSeconds = resolvedDuration
                record.audioFileURL = storedAudioPath
                record.audioQuality = AudioQualityProfile.standard.rawValue
                record.trackPointCount = trackCount
                record.transcriptSegmentCount = 0
                record.aircraftProfileID = loaded.manifest.aircraftTail
                record.hasDebrief = false
                record.notes = "Imported from \(loaded.manifest.source.rawValue) session \(loaded.manifest.sessionID)"
                record.importTransactionID = journal.transactionID.uuidString
                importContext.insert(record)
                insertedNew = true
            }

            try beforeSwiftDataSave?()
            try await onAwaitSwiftDataSave?()
            try importContext.save()

            if !simulateExitAfterSwiftDataSave {
                // Remove journal FIRST, backup WAV LAST only after SwiftData save commits
                let fm = FileManager.default
                if fm.fileExists(atPath: journalFileURL.path) {
                    try? fm.removeItem(at: journalFileURL)
                }
                if fm.fileExists(atPath: journal.backupAudioPath) {
                    try? fm.removeItem(atPath: journal.backupAudioPath)
                }
                if let backupBundlePath = journal.backupBundlePath, fm.fileExists(atPath: backupBundlePath) {
                    try? fm.removeItem(atPath: backupBundlePath)
                }
            }

            // Publish quarantine clearance BEFORE releasing exclusion & destination locks so state
            // transitions are serialized strictly inside the transaction lock.
            if !simulateExitAfterSwiftDataSave {
                await onCommitted?(flightID)
            }

            await FlightImportExclusion.shared.release(flightID: targetFlightID)
            lockReleased = true
            if let destLockLease {
                await AsyncDestinationLock.shared.release(destLockLease)
                destLockReleased = true
            }

            logger.info("Imported bundle \(loaded.manifest.sessionID) (flightID=\(flightID), new=\(insertedNew), tracks=\(trackCount))")
            return ImportedFlightResult(
                flightID: flightID,
                sessionID: loaded.manifest.sessionID,
                trackPointCount: trackCount,
                phaseMarkerCount: phaseCount,
                eventCount: eventCount,
                stitchedAudioURL: resultingWAVURL,
                insertedNewRecord: insertedNew
            )
        } catch {
            importContext.rollback()
            do {
                try Self.restoreFromJournal(
                    journal,
                    journalFileURL: journalFileURL,
                    trustedBundleURL: promoteBundleTo,
                    recordingDatabase: recordingDatabase,
                    beforeRollbackRestore: beforeRollbackRestore,
                    beforeJournalDelete: beforeJournalDelete
                )
            } catch let recoveryError {
                let rollbackErr = FlightImportError.rollbackFailed(
                    flightID: flightID,
                    originalDescription: error.localizedDescription,
                    recoveryDescription: recoveryError.localizedDescription
                )
                // Publish quarantine BEFORE releasing AsyncDestinationLock / FlightImportExclusion so any
                // waiting reader observes quarantine immediately when its lock wait unblocks.
                await onRollbackFailed?(flightID, rollbackErr.localizedDescription)
                await FlightImportExclusion.shared.release(flightID: targetFlightID)
                lockReleased = true
                if let destLockLease {
                    await AsyncDestinationLock.shared.release(destLockLease)
                    destLockReleased = true
                }
                throw rollbackErr
            }
            await FlightImportExclusion.shared.release(flightID: targetFlightID)
            lockReleased = true
            if let destLockLease {
                await AsyncDestinationLock.shared.release(destLockLease)
                destLockReleased = true
            }
            throw error
        }
    }
}
