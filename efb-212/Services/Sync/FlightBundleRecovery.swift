//
//  FlightBundleRecovery.swift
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

nonisolated struct StartupRecoveryReport: Sendable, Equatable {
    let recoveredFlightIDs: Set<UUID>
    let quarantinedFlightIDs: Set<UUID>
    let quarantinedReasons: [UUID: String]
    let requiresGlobalQuarantine: Bool
    let errors: [String]
    let cleanupWarnings: [String]

    init(
        recoveredFlightIDs: Set<UUID>,
        quarantinedFlightIDs: Set<UUID>,
        quarantinedReasons: [UUID: String],
        requiresGlobalQuarantine: Bool,
        errors: [String],
        cleanupWarnings: [String] = []
    ) {
        self.recoveredFlightIDs = recoveredFlightIDs
        self.quarantinedFlightIDs = quarantinedFlightIDs
        self.quarantinedReasons = quarantinedReasons
        self.requiresGlobalQuarantine = requiresGlobalQuarantine
        self.errors = errors
        self.cleanupWarnings = cleanupWarnings
    }

    var recoveredCount: Int { recoveredFlightIDs.count }
}

nonisolated enum FlightImportError: LocalizedError, Sendable, Equatable {
    case rollbackFailed(flightID: UUID, originalDescription: String, recoveryDescription: String)
    case invalidRecoveryJournal(String)
    case ambiguousBundleRevision(flightID: UUID, detail: String)
    case importsBlockedByGlobalQuarantine(String)
    case flightQuarantined(UUID)

    var errorDescription: String? {
        switch self {
        case .rollbackFailed(_, let original, let recovery):
            return "Import failed (\(original)) and recovery failed (\(recovery)). Backup retained for manual recovery."
        case .invalidRecoveryJournal(let detail):
            return "Recovery journal failed ownership validation: \(detail)"
        case .ambiguousBundleRevision(_, let detail):
            return "Bundle revision ownership is ambiguous: \(detail)"
        case .importsBlockedByGlobalQuarantine(let detail):
            return "Imports are blocked during recovery quarantine: \(detail)"
        case .flightQuarantined(let flightID):
            return "Flight \(flightID.uuidString) is quarantined pending recovery; resolve recovery before importing."
        }
    }
}

nonisolated struct FlightImportRecoveryJournal: Codable, Sendable {
    let transactionID: UUID
    let flightID: UUID
    let sessionID: String?
    let hadPriorFlightRecord: Bool
    let priorImportTransactionID: String?
    let finalAudioPath: String
    let backupAudioPath: String
    let hadExistingAudio: Bool
    let promoteBundlePath: String?
    let backupBundlePath: String?
    let hadExistingBundle: Bool
    let priorAudioSHA256: String?
    let priorBundleDigestSHA256: String?
    let promotedBundleDigestSHA256: String?
    let priorTracks: [TrackPointRecord]
    let priorPhases: [PhaseMarkerRecord]
    let priorEvents: [BundleEventDBRecord]

    enum CodingKeys: String, CodingKey {
        case transactionID
        case flightID
        case sessionID
        case hadPriorFlightRecord
        case priorImportTransactionID
        case finalAudioPath
        case backupAudioPath
        case hadExistingAudio
        case promoteBundlePath
        case backupBundlePath
        case hadExistingBundle
        case priorAudioSHA256
        case priorBundleDigestSHA256
        case promotedBundleDigestSHA256
        case priorTracks
        case priorPhases
        case priorEvents
    }

    init(
        transactionID: UUID,
        flightID: UUID,
        sessionID: String? = nil,
        hadPriorFlightRecord: Bool,
        priorImportTransactionID: String?,
        finalAudioPath: String,
        backupAudioPath: String,
        hadExistingAudio: Bool,
        promoteBundlePath: String? = nil,
        backupBundlePath: String? = nil,
        hadExistingBundle: Bool = false,
        priorAudioSHA256: String? = nil,
        priorBundleDigestSHA256: String? = nil,
        promotedBundleDigestSHA256: String? = nil,
        priorTracks: [TrackPointRecord],
        priorPhases: [PhaseMarkerRecord],
        priorEvents: [BundleEventDBRecord]
    ) {
        self.transactionID = transactionID
        self.flightID = flightID
        self.sessionID = sessionID
        self.hadPriorFlightRecord = hadPriorFlightRecord
        self.priorImportTransactionID = priorImportTransactionID
        self.finalAudioPath = finalAudioPath
        self.backupAudioPath = backupAudioPath
        self.hadExistingAudio = hadExistingAudio
        self.promoteBundlePath = promoteBundlePath
        self.backupBundlePath = backupBundlePath
        self.hadExistingBundle = hadExistingBundle
        self.priorAudioSHA256 = priorAudioSHA256
        self.priorBundleDigestSHA256 = priorBundleDigestSHA256
        self.promotedBundleDigestSHA256 = promotedBundleDigestSHA256
        self.priorTracks = priorTracks
        self.priorPhases = priorPhases
        self.priorEvents = priorEvents
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.transactionID = try container.decode(UUID.self, forKey: .transactionID)
        self.flightID = try container.decode(UUID.self, forKey: .flightID)
        self.sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        self.hadPriorFlightRecord = try container.decode(Bool.self, forKey: .hadPriorFlightRecord)
        self.priorImportTransactionID = try container.decodeIfPresent(String.self, forKey: .priorImportTransactionID)
        self.finalAudioPath = try container.decode(String.self, forKey: .finalAudioPath)
        self.backupAudioPath = try container.decode(String.self, forKey: .backupAudioPath)
        self.hadExistingAudio = try container.decode(Bool.self, forKey: .hadExistingAudio)
        self.promoteBundlePath = try container.decodeIfPresent(String.self, forKey: .promoteBundlePath)
        self.backupBundlePath = try container.decodeIfPresent(String.self, forKey: .backupBundlePath)
        self.hadExistingBundle = try container.decodeIfPresent(Bool.self, forKey: .hadExistingBundle) ?? false
        self.priorAudioSHA256 = try container.decodeIfPresent(String.self, forKey: .priorAudioSHA256)
        self.priorBundleDigestSHA256 = try container.decodeIfPresent(String.self, forKey: .priorBundleDigestSHA256)
        self.promotedBundleDigestSHA256 = try container.decodeIfPresent(String.self, forKey: .promotedBundleDigestSHA256)
        self.priorTracks = try container.decode([TrackPointRecord].self, forKey: .priorTracks)
        self.priorPhases = try container.decode([PhaseMarkerRecord].self, forKey: .priorPhases)
        self.priorEvents = try container.decode([BundleEventDBRecord].self, forKey: .priorEvents)
    }
}

extension FlightBundleImporter {

    /// Reconcile any interrupted imports left behind by process termination.
    /// Consults SwiftData `importTransactionID` before deciding whether to clean up an already
    /// committed import OR non-destructively roll back GRDB and WAV from backup.
    private nonisolated static func parseJournalFlightID(from fileURL: URL) -> UUID? {
        let name = fileURL.lastPathComponent
        guard name.hasPrefix(".recovery-"), name.hasSuffix(".json") else { return nil }
        let start = name.index(name.startIndex, offsetBy: ".recovery-".count)
        let end = name.index(name.endIndex, offsetBy: -".json".count)
        guard start < end else { return nil }
        return UUID(uuidString: String(name[start..<end]))
    }

    private nonisolated static func peekJournalSessionID(at journalURL: URL) -> String? {
        guard let data = try? Data(contentsOf: journalURL) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        guard let decoded = try? dec.decode(FlightImportRecoveryJournal.self, from: data) else {
            return nil
        }
        if let sid = decoded.sessionID, LocalSyncSecurity.isSafeBundleComponent(sid) {
            return sid
        }
        if let rawPromote = decoded.promoteBundlePath, !rawPromote.isEmpty {
            let candidate = URL(fileURLWithPath: rawPromote).lastPathComponent
            if LocalSyncSecurity.isSafeBundleComponent(candidate) {
                return candidate
            }
        }
        return nil
    }

    @discardableResult
    nonisolated static func recoverPendingImports(
        modelContainer: ModelContainer,
        recordingsDirectory: URL = defaultRecordingsDirectory(),
        bundlesDirectory: URL = FlightBundleReader.defaultBundlesDirectory(),
        recordingDatabase: RecordingDatabase,
        removeBackupFile: (@Sendable (URL) throws -> Void)? = nil,
        onWaitingForExclusion: (@Sendable (UUID) -> Void)? = nil,
        onJournalProcessed: (@Sendable (UUID) -> Void)? = nil
    ) async throws -> StartupRecoveryReport {
        let fm = FileManager.default
        guard fm.fileExists(atPath: recordingsDirectory.path) else {
            return StartupRecoveryReport(
                recoveredFlightIDs: [],
                quarantinedFlightIDs: [],
                quarantinedReasons: [:],
                requiresGlobalQuarantine: false,
                errors: [],
                cleanupWarnings: []
            )
        }
        let items = try fm.contentsOfDirectory(
            at: recordingsDirectory,
            includingPropertiesForKeys: nil,
            options: []
        )
        .filter { $0.lastPathComponent.hasPrefix(".recovery-") && $0.pathExtension == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var recoveredFlightIDs: Set<UUID> = []
        var quarantinedFlightIDs: Set<UUID> = []
        var quarantinedReasons: [UUID: String] = [:]
        var requiresGlobalQuarantine = false
        var errors: [String] = []
        var cleanupWarnings: [String] = []

        for item in items {
            guard let flightID = parseJournalFlightID(from: item) else {
                requiresGlobalQuarantine = true
                let msg = "Unidentifiable recovery journal \(item.lastPathComponent)"
                errors.append(msg)
                logger.error("\(msg)")
                continue
            }

            // Global lock order: AsyncDestinationLock (if session-scoped) -> FlightImportExclusion
            let peekedSessionID = peekJournalSessionID(at: item)
            let lockedDestURL = peekedSessionID.map {
                bundlesDirectory.appendingPathComponent($0, isDirectory: true)
            }
            let lockedDestLease: DestinationLockLease? = try await {
                if let lockedDestURL {
                    return try await AsyncDestinationLock.shared.acquire(for: lockedDestURL)
                }
                return nil
            }()
            var destLockReleased = (lockedDestLease == nil)

            await FlightImportExclusion.shared.acquire(
                flightID: flightID,
                onWaiting: onWaitingForExclusion.map { hook in { hook(flightID) } }
            )
            var exclusionReleased = false

            func releaseLocks() async {
                if !exclusionReleased {
                    await FlightImportExclusion.shared.release(flightID: flightID)
                    exclusionReleased = true
                }
                if !destLockReleased, let lockedDestLease {
                    await AsyncDestinationLock.shared.release(lockedDestLease)
                    destLockReleased = true
                }
            }

            // Re-check after acquiring exclusion in case an active import finished cleanly
            if !fm.fileExists(atPath: item.path) {
                await releaseLocks()
                continue
            }

            do {
                let warnings = try reconcileJournal(
                    at: item,
                    expectedFlightID: flightID,
                    recordingsDirectory: recordingsDirectory,
                    bundlesDirectory: bundlesDirectory,
                    lockedDestinationURL: lockedDestURL,
                    modelContainer: modelContainer,
                    recordingDatabase: recordingDatabase,
                    removeBackupFile: removeBackupFile
                )
                recoveredFlightIDs.insert(flightID)
                cleanupWarnings.append(contentsOf: warnings)
            } catch {
                let message = "\(item.lastPathComponent): \(error.localizedDescription)"
                quarantinedFlightIDs.insert(flightID)
                quarantinedReasons[flightID] = message
                if case FlightImportError.invalidRecoveryJournal = error {
                    // Untrusted journal path or mismatched flight identity: quarantine both the locked filename ID
                    // and any differing body flightID, plus require global quarantine.
                    requiresGlobalQuarantine = true
                    if let raw = try? Data(contentsOf: item) {
                        let dec = JSONDecoder()
                        dec.dateDecodingStrategy = .secondsSince1970
                        if let decoded = try? dec.decode(FlightImportRecoveryJournal.self, from: raw) {
                            quarantinedFlightIDs.insert(decoded.flightID)
                            quarantinedReasons[decoded.flightID] = message
                        }
                    }
                }
                errors.append(message)
                logger.error("Startup recovery quarantined journal \(item.lastPathComponent): \(error.localizedDescription)")
            }

            await releaseLocks()
            onJournalProcessed?(flightID)
        }
        return StartupRecoveryReport(
            recoveredFlightIDs: recoveredFlightIDs,
            quarantinedFlightIDs: quarantinedFlightIDs,
            quarantinedReasons: quarantinedReasons,
            requiresGlobalQuarantine: requiresGlobalQuarantine,
            errors: errors,
            cleanupWarnings: cleanupWarnings
        )
    }

    nonisolated static func validateAudioDestinationPath(
        _ rawPath: String,
        inCanonicalRecordingsDir recordingsDir: URL,
        expectedFlightID: UUID,
        isBackup: Bool
    ) throws -> URL {
        guard !rawPath.isEmpty else {
            throw FlightImportError.invalidRecoveryJournal("Empty audio path in recovery journal")
        }
        let url = URL(fileURLWithPath: rawPath)
        let resourceValues = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
        if resourceValues?.isSymbolicLink == true {
            throw FlightImportError.invalidRecoveryJournal("Symbolic link audio path \(url.lastPathComponent)")
        }
        let resolvedParent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard resolvedParent.path == recordingsDir.path else {
            throw FlightImportError.invalidRecoveryJournal("Audio path outside recordings directory: \(url.lastPathComponent)")
        }
        let name = url.lastPathComponent
        if isBackup {
            guard name.hasPrefix(".backup-\(expectedFlightID.uuidString)-"), url.pathExtension == "wav" else {
                throw FlightImportError.invalidRecoveryJournal("Unexpected backup filename \(name) for flight \(expectedFlightID.uuidString)")
            }
        } else {
            guard name == "\(expectedFlightID.uuidString).wav" else {
                throw FlightImportError.invalidRecoveryJournal("Unexpected final audio filename \(name) for flight \(expectedFlightID.uuidString)")
            }
        }
        return url
    }

    @discardableResult
    private nonisolated static func validateJournal(
        _ journal: FlightImportRecoveryJournal,
        expectedFlightID: UUID,
        recordingsDirectory: URL,
        bundlesDirectory: URL,
        lockedDestinationURL: URL? = nil
    ) throws -> URL? {
        guard journal.flightID == expectedFlightID else {
            throw FlightImportError.invalidRecoveryJournal(
                "Journal flightID \(journal.flightID.uuidString) does not match locked flight \(expectedFlightID.uuidString)"
            )
        }
        guard journal.priorTracks.allSatisfy({ $0.flightID == expectedFlightID }) else {
            throw FlightImportError.invalidRecoveryJournal("Track rows belong to mismatched flightID")
        }
        guard journal.priorPhases.allSatisfy({ $0.flightID == expectedFlightID }) else {
            throw FlightImportError.invalidRecoveryJournal("Phase rows belong to mismatched flightID")
        }
        guard journal.priorEvents.allSatisfy({ $0.flightID == expectedFlightID }) else {
            throw FlightImportError.invalidRecoveryJournal("Event rows belong to mismatched flightID")
        }

        let canonicalDir = recordingsDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let finalURL = try validateAudioDestinationPath(
            journal.finalAudioPath,
            inCanonicalRecordingsDir: canonicalDir,
            expectedFlightID: expectedFlightID,
            isBackup: false
        )
        let backupURL = try validateAudioDestinationPath(
            journal.backupAudioPath,
            inCanonicalRecordingsDir: canonicalDir,
            expectedFlightID: expectedFlightID,
            isBackup: true
        )
        guard finalURL.standardizedFileURL.path != backupURL.standardizedFileURL.path else {
            throw FlightImportError.invalidRecoveryJournal("Backup path matches final audio path")
        }

        if journal.promoteBundlePath != nil || journal.backupBundlePath != nil || journal.hadExistingBundle || journal.sessionID != nil {
            guard let rawPromote = journal.promoteBundlePath, !rawPromote.isEmpty,
                  let rawBackupBundle = journal.backupBundlePath, !rawBackupBundle.isEmpty else {
                throw FlightImportError.invalidRecoveryJournal("Incomplete saved bundle recovery paths in journal")
            }

            let promoteURL = URL(fileURLWithPath: rawPromote)
            let backupBundleURL = URL(fileURLWithPath: rawBackupBundle)

            // Support legacy R13 journals (which recorded promoteBundlePath + backupBundlePath + hadExistingBundle
            // without explicit sessionID) by deriving candidate sessionID from the destination leaf while
            // strictly verifying the canonical path resides under the trusted `bundlesDirectory`.
            let resolvedSessionID: String
            if let explicitSID = journal.sessionID {
                guard LocalSyncSecurity.isSafeBundleComponent(explicitSID) else {
                    throw FlightImportError.invalidRecoveryJournal("Unsafe sessionID for saved bundle recovery")
                }
                resolvedSessionID = explicitSID
            } else {
                let derivedSID = promoteURL.lastPathComponent
                guard LocalSyncSecurity.isSafeBundleComponent(derivedSID) else {
                    throw FlightImportError.invalidRecoveryJournal("Unsafe legacy saved bundle name \(derivedSID)")
                }
                resolvedSessionID = derivedSID
            }

            if (try? promoteURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true ||
               (try? backupBundleURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw FlightImportError.invalidRecoveryJournal("Symbolic link bundle path in recovery journal")
            }

            let canonicalBundlesDir = bundlesDirectory.standardizedFileURL.resolvingSymlinksInPath()
            let trustedPromoteURL = canonicalBundlesDir.appendingPathComponent(resolvedSessionID, isDirectory: true)
            let resolvedPromoteParent = promoteURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            let canonicalPromotePath = resolvedPromoteParent.appendingPathComponent(promoteURL.lastPathComponent).standardizedFileURL.path
            guard canonicalPromotePath == trustedPromoteURL.standardizedFileURL.path else {
                throw FlightImportError.invalidRecoveryJournal(
                    "Saved bundle path \(promoteURL.path) does not match trusted bundle root destination \(trustedPromoteURL.path)"
                )
            }
            if let lockedDestinationURL {
                let lockedCanonical = lockedDestinationURL
                    .deletingLastPathComponent()
                    .standardizedFileURL
                    .resolvingSymlinksInPath()
                    .appendingPathComponent(lockedDestinationURL.lastPathComponent)
                    .standardizedFileURL.path
                guard lockedCanonical == trustedPromoteURL.standardizedFileURL.path else {
                    throw FlightImportError.invalidRecoveryJournal("Locked destination disagrees with validated bundle path")
                }
            }

            let resolvedBackupParent = backupBundleURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            guard resolvedBackupParent.path == canonicalDir.path,
                  backupBundleURL.lastPathComponent.hasPrefix(".backup-bundle-\(expectedFlightID.uuidString)-") else {
                throw FlightImportError.invalidRecoveryJournal("Unexpected bundle backup path \(backupBundleURL.lastPathComponent)")
            }
            guard trustedPromoteURL.standardizedFileURL.path != backupBundleURL.standardizedFileURL.path else {
                throw FlightImportError.invalidRecoveryJournal("Saved bundle path conflicts with backup path")
            }

            let fm = FileManager.default
            if journal.hadExistingBundle && fm.fileExists(atPath: backupBundleURL.path) {
                let backupLoaded = try FlightBundleReader.read(bundleURL: backupBundleURL, verifyChecksums: false)
                guard backupLoaded.manifest.flightID == expectedFlightID else {
                    throw FlightImportError.invalidRecoveryJournal("Backup bundle belongs to mismatched flightID")
                }
            }
            if fm.fileExists(atPath: trustedPromoteURL.path) {
                let promoteLoaded = try FlightBundleReader.read(bundleURL: trustedPromoteURL, verifyChecksums: false)
                guard promoteLoaded.manifest.flightID == expectedFlightID,
                      promoteLoaded.manifest.sessionID == resolvedSessionID else {
                    throw FlightImportError.invalidRecoveryJournal("Saved bundle belongs to mismatched flightID or sessionID")
                }
            }
            return trustedPromoteURL
        }
        return nil
    }

    @discardableResult
    private nonisolated static func deleteBackupAudioSafely(
        at backupAudioURL: URL,
        removeBackupFile: (@Sendable (URL) throws -> Void)? = nil
    ) -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: backupAudioURL.path) else { return [] }
        do {
            if let removeBackupFile {
                try removeBackupFile(backupAudioURL)
            } else {
                try fm.removeItem(at: backupAudioURL)
            }
            return []
        } catch {
            let warning = "Backup cleanup failed for \(backupAudioURL.lastPathComponent): \(error.localizedDescription)"
            logger.warning("\(warning)")
            return [warning]
        }
    }

    @discardableResult
    nonisolated static func reconcileJournal(
        at journalFileURL: URL,
        expectedFlightID: UUID,
        recordingsDirectory: URL,
        bundlesDirectory: URL,
        lockedDestinationURL: URL? = nil,
        modelContainer: ModelContainer,
        recordingDatabase: RecordingDatabase,
        beforeJournalDelete: (@Sendable () throws -> Void)? = nil,
        removeBackupFile: (@Sendable (URL) throws -> Void)? = nil
    ) throws -> [String] {
        let fm = FileManager.default
        let data = try Data(contentsOf: journalFileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let journal = try decoder.decode(FlightImportRecoveryJournal.self, from: data)
        let trustedBundleURL = try validateJournal(
            journal,
            expectedFlightID: expectedFlightID,
            recordingsDirectory: recordingsDirectory,
            bundlesDirectory: bundlesDirectory,
            lockedDestinationURL: lockedDestinationURL
        )

        // Verify SwiftData matches EITHER this exact journal transaction (commit cleanup) OR
        // the exact pre-import prior state recorded in the journal (safe rollback).
        // Any third state (e.g. a newer transaction B committed later) must quarantine without mutating stores!
        let checkContext = ModelContext(modelContainer)
        let targetFlightID = journal.flightID
        let targetTxID = journal.transactionID.uuidString
        let descriptor = FetchDescriptor<SchemaV1.FlightRecord>(
            predicate: #Predicate<SchemaV1.FlightRecord> {
                $0.id == targetFlightID
            }
        )
        let matchingRecords = try checkContext.fetch(descriptor)
        guard matchingRecords.count <= 1 else {
            throw FlightImportError.invalidRecoveryJournal("Multiple FlightRecord rows exist for \(targetFlightID.uuidString)")
        }

        let currentRecord = matchingRecords.first
        let currentExists = (currentRecord != nil)
        let currentTxID = currentRecord?.importTransactionID

        if currentExists && currentTxID == targetTxID {
            // SwiftData committed after GRDB + WAV + bundle promotion succeeded: finalize cleanup ONLY
            try beforeJournalDelete?()
            if fm.fileExists(atPath: journalFileURL.path) {
                try fm.removeItem(at: journalFileURL)
            }
            var warnings = deleteBackupAudioSafely(
                at: URL(fileURLWithPath: journal.backupAudioPath),
                removeBackupFile: removeBackupFile
            )
            if let backupBundlePath = journal.backupBundlePath {
                warnings.append(contentsOf: deleteBackupAudioSafely(
                    at: URL(fileURLWithPath: backupBundlePath),
                    removeBackupFile: removeBackupFile
                ))
            }
            return warnings
        }

        guard currentExists == journal.hadPriorFlightRecord && currentTxID == journal.priorImportTransactionID else {
            throw FlightImportError.invalidRecoveryJournal(
                "SwiftData state (exists=\(currentExists), tx=\(currentTxID ?? "nil")) does not match journal \(targetTxID) or prior state (exists=\(journal.hadPriorFlightRecord), tx=\(journal.priorImportTransactionID ?? "nil"))"
            )
        }

        return try restoreFromJournal(
            journal,
            journalFileURL: journalFileURL,
            trustedBundleURL: trustedBundleURL,
            recordingDatabase: recordingDatabase,
            beforeRollbackRestore: nil,
            beforeJournalDelete: beforeJournalDelete,
            removeBackupFile: removeBackupFile
        )
    }

    private nonisolated enum BundleRollbackAction {
        case alreadyAtPriorRevision
        case restoreFromBackup(URL)
        case removePromoted
        case nothingToModify
    }

    /// Canonical SHA-256 digest covering `manifest.json`, `files.json`, and the actual byte contents of
    /// every regular file inside a bundle directory in sorted filename order. Two bundles with byte-identical
    /// `manifest.json` metadata and different WAV chunks or telemetry produce distinct digests.
    nonisolated static func bundleRevisionDigest(at bundleURL: URL) throws -> String {
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(
            at: bundleURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        var records: [String] = []
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let rv = try item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if rv.isSymbolicLink == true {
                throw FlightImportError.invalidRecoveryJournal("Symbolic link inside bundle: \(item.lastPathComponent)")
            }
            guard rv.isRegularFile == true else { continue }
            let attrs = try fm.attributesOfItem(atPath: item.path)
            let byteCount = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let sha = try BundleFormatting.sha256Hex(fileURL: item).lowercased()
            records.append("\(item.lastPathComponent)\0\(byteCount)\0\(sha)\n")
        }
        guard !records.isEmpty else {
            throw CocoaError(.fileReadUnknown)
        }
        let digest = SHA256.hash(data: Data(records.joined().utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func validatedBackupBundleURL(for journal: FlightImportRecoveryJournal) throws -> URL {
        let fm = FileManager.default
        guard let backupBundlePath = journal.backupBundlePath else {
            throw CocoaError(.fileNoSuchFile)
        }
        let backupBundleURL = URL(fileURLWithPath: backupBundlePath)
        guard fm.fileExists(atPath: backupBundleURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let backedUp: LoadedFlightBundle
        do {
            backedUp = try FlightBundleReader.read(bundleURL: backupBundleURL, verifyChecksums: true)
        } catch {
            throw FlightImportError.ambiguousBundleRevision(
                flightID: journal.flightID,
                detail: "Backup bundle failed integrity verification: \(error.localizedDescription)"
            )
        }
        guard backedUp.manifest.flightID == journal.flightID else {
            throw FlightImportError.ambiguousBundleRevision(
                flightID: journal.flightID,
                detail: "Backup bundle flightID \(backedUp.manifest.flightID.uuidString) does not match journal \(journal.flightID.uuidString)"
            )
        }
        if let priorDigest = journal.priorBundleDigestSHA256?.lowercased() {
            let actualDigest = try bundleRevisionDigest(at: backupBundleURL)
            guard actualDigest == priorDigest else {
                throw FlightImportError.ambiguousBundleRevision(
                    flightID: journal.flightID,
                    detail: "Backup bundle digest \(actualDigest) does not match recorded prior digest \(priorDigest)"
                )
            }
        }
        return backupBundleURL
    }

    private nonisolated static func evaluateBundleRollbackAction(
        journal: FlightImportRecoveryJournal,
        promoteURL: URL
    ) throws -> BundleRollbackAction {
        let fm = FileManager.default
        let destExists = fm.fileExists(atPath: promoteURL.path)

        if destExists {
            let existing = try FlightBundleReader.read(bundleURL: promoteURL, verifyChecksums: false)
            guard existing.manifest.flightID == journal.flightID else {
                throw FlightImportError.invalidRecoveryJournal(
                    "Refusing to modify bundle owned by another flight \(existing.manifest.flightID.uuidString)"
                )
            }
            let currentDigest = try bundleRevisionDigest(at: promoteURL)

            if let promotedDigest = journal.promotedBundleDigestSHA256?.lowercased() {
                if journal.hadExistingBundle,
                   let priorDigest = journal.priorBundleDigestSHA256?.lowercased(),
                   currentDigest == priorDigest {
                    return .alreadyAtPriorRevision
                }
                guard currentDigest == promotedDigest else {
                    throw FlightImportError.ambiguousBundleRevision(
                        flightID: journal.flightID,
                        detail: "Installed bundle digest \(currentDigest) matches neither prior nor promoted transaction revision"
                    )
                }
            } else {
                // Legacy R13 journal without revision digests: if a valid prior backup proves identical to what
                // is currently installed, recovery already succeeded; otherwise refuse to overwrite or delete
                // an existing bundle whose transaction provenance cannot be proven.
                if journal.hadExistingBundle,
                   let validBackup = try? validatedBackupBundleURL(for: journal),
                   (try? bundleRevisionDigest(at: validBackup)) == currentDigest {
                    return .alreadyAtPriorRevision
                }
                throw FlightImportError.ambiguousBundleRevision(
                    flightID: journal.flightID,
                    detail: "Legacy recovery journal lacks revision digest to verify ownership of installed bundle at \(promoteURL.lastPathComponent)"
                )
            }

            if journal.hadExistingBundle {
                return .restoreFromBackup(try validatedBackupBundleURL(for: journal))
            }
            return .removePromoted
        }

        // Destination does not currently exist on disk
        if journal.hadExistingBundle {
            return .restoreFromBackup(try validatedBackupBundleURL(for: journal))
        }
        return .nothingToModify
    }

    @discardableResult
    nonisolated static func restoreFromJournal(
        _ journal: FlightImportRecoveryJournal,
        journalFileURL: URL,
        trustedBundleURL: URL? = nil,
        recordingDatabase: RecordingDatabase,
        beforeRollbackRestore: (@Sendable () throws -> Void)? = nil,
        beforeJournalDelete: (@Sendable () throws -> Void)? = nil,
        removeBackupFile: (@Sendable (URL) throws -> Void)? = nil
    ) throws -> [String] {
        try beforeRollbackRestore?()

        let fm = FileManager.default
        let finalAudioURL = URL(fileURLWithPath: journal.finalAudioPath)
        let backupAudioURL = URL(fileURLWithPath: journal.backupAudioPath)

        // Preflight ALL rollback preconditions read-only BEFORE mutating GRDB, WAV, or saved bundle.
        if journal.hadExistingAudio {
            guard fm.fileExists(atPath: backupAudioURL.path) else {
                throw CocoaError(.fileNoSuchFile)
            }
            if let expectedAudioSHA = journal.priorAudioSHA256?.lowercased() {
                let actualAudioSHA = try BundleFormatting.sha256Hex(fileURL: backupAudioURL).lowercased()
                guard actualAudioSHA == expectedAudioSHA else {
                    throw FlightImportError.ambiguousBundleRevision(
                        flightID: journal.flightID,
                        detail: "Backup audio SHA-256 \(actualAudioSHA) does not match recorded prior digest \(expectedAudioSHA)"
                    )
                }
            }
        }
        if let promoteURL = trustedBundleURL {
            _ = try BundleDestinationCoordinator.shared.withLock(for: promoteURL) {
                try evaluateBundleRollbackAction(journal: journal, promoteURL: promoteURL)
            }
        }

        try recordingDatabase.replaceFlightBundleData(
            flightID: journal.flightID,
            trackPoints: journal.priorTracks,
            phaseMarkers: journal.priorPhases,
            events: journal.priorEvents
        )

        if journal.hadExistingAudio {
            // Restore from a COPY so backupAudioURL remains intact if interrupted before journal deletion
            let tempRestoreURL = finalAudioURL
                .deletingLastPathComponent()
                .appendingPathComponent(".restore-\(journal.flightID.uuidString)-\(UUID().uuidString).wav")
            try? fm.removeItem(at: tempRestoreURL)
            try fm.copyItem(at: backupAudioURL, to: tempRestoreURL)
            do {
                if fm.fileExists(atPath: finalAudioURL.path) {
                    _ = try fm.replaceItemAt(
                        finalAudioURL,
                        withItemAt: tempRestoreURL,
                        backupItemName: nil,
                        options: [.usingNewMetadataOnly]
                    )
                } else {
                    try fm.moveItem(at: tempRestoreURL, to: finalAudioURL)
                }
            } catch {
                try? fm.removeItem(at: tempRestoreURL)
                throw error
            }
        } else {
            if fm.fileExists(atPath: finalAudioURL.path) {
                try fm.removeItem(at: finalAudioURL)
            }
        }

        if let promoteURL = trustedBundleURL {
            try BundleDestinationCoordinator.shared.withLock(for: promoteURL) {
                let action = try evaluateBundleRollbackAction(journal: journal, promoteURL: promoteURL)
                switch action {
                case .alreadyAtPriorRevision, .nothingToModify:
                    break
                case .removePromoted:
                    if fm.fileExists(atPath: promoteURL.path) {
                        try fm.removeItem(at: promoteURL)
                    }
                case .restoreFromBackup(let backupBundleURL):
                    let tempRestoreBundleURL = promoteURL
                        .deletingLastPathComponent()
                        .appendingPathComponent(".restore-bundle-\(journal.flightID.uuidString)-\(UUID().uuidString)", isDirectory: true)
                    try? fm.removeItem(at: tempRestoreBundleURL)
                    try fm.copyItem(at: backupBundleURL, to: tempRestoreBundleURL)
                    do {
                        if fm.fileExists(atPath: promoteURL.path) {
                            _ = try fm.replaceItemAt(
                                promoteURL,
                                withItemAt: tempRestoreBundleURL,
                                backupItemName: nil,
                                options: [.usingNewMetadataOnly]
                            )
                        } else {
                            try fm.moveItem(at: tempRestoreBundleURL, to: promoteURL)
                        }
                    } catch {
                        try? fm.removeItem(at: tempRestoreBundleURL)
                        throw error
                    }
                }
            }
        }

        try beforeJournalDelete?()

        // Delete journal FIRST, and treat post-journal backup removal failures as non-quarantining
        // cleanup warnings because recovery is already complete.
        if fm.fileExists(atPath: journalFileURL.path) {
            try fm.removeItem(at: journalFileURL)
        }
        var warnings = deleteBackupAudioSafely(
            at: backupAudioURL,
            removeBackupFile: removeBackupFile
        )
        if let backupBundlePath = journal.backupBundlePath {
            warnings.append(contentsOf: deleteBackupAudioSafely(
                at: URL(fileURLWithPath: backupBundlePath),
                removeBackupFile: removeBackupFile
            ))
        }
        return warnings
    }

}
