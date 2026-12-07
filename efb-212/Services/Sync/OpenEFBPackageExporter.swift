//
//  OpenEFBPackageExporter.swift
//  efb-212
//
//  Exports a Capture Bundle v1 folder to a shareable `<session>.openefb` package
//  for AirDrop/Files sharing, and stages incoming `.openefb` URLs atomically into
//  local Documents/FlightBundles before FlightBundleImporter runs.
//

import Foundation

nonisolated struct StagedPackageResult: Sendable {
    let promotedBundleURL: URL
    let immutableImportCopyURL: URL
}

nonisolated struct VerifiedExportedPackage: Identifiable, Sendable, Equatable {
    let id = UUID()
    let flightID: UUID
    let sessionID: String
    let url: URL
    let cleanupRootURL: URL
}

nonisolated enum OpenEFBPackageExporter {

    /// Export a verified bundle folder into a unique per-preparation `.openefb` package directory
    /// while holding the bundle's AsyncDestinationLock and enforcing the recovery/quarantine gate atomically under lock.
    static func exportVerifiedPackage(
        bundleURL: URL,
        toDirectory destinationParent: URL,
        expectedFlightID: UUID? = nil,
        expectedSessionID: String? = nil,
        onWaitingForDestinationLock: (@Sendable () -> Void)? = nil,
        validateFlightAllowed: @escaping @Sendable (UUID) throws -> Void
    ) async throws -> VerifiedExportedPackage {
        let prepRoot = destinationParent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        do {
            let snapshot: (tempPackageURL: URL, packageURL: URL, flightID: UUID, sessionID: String) =
                try await AsyncDestinationLock.shared.withLock(
                    for: bundleURL,
                    onWaiting: onWaitingForDestinationLock
                ) {
                    try BundleDestinationCoordinator.shared.withLock(for: bundleURL) {
                        let loaded = try FlightBundleReader.read(bundleURL: bundleURL, verifyChecksums: false)
                        guard loaded.manifest.sealed else {
                            throw LocalSyncError.badRequest("Bundle is not sealed")
                        }
                        if let expectedFlightID, loaded.manifest.flightID != expectedFlightID {
                            throw LocalSyncError.flightIDCollision(
                                sessionID: loaded.manifest.sessionID,
                                existingFlightID: expectedFlightID,
                                incomingFlightID: loaded.manifest.flightID
                            )
                        }
                        if let expectedSessionID, loaded.manifest.sessionID != expectedSessionID {
                            throw LocalSyncError.badRequest("Selected session ID mismatch")
                        }
                        try validateFlightAllowed(loaded.manifest.flightID)
                        return try stageVerifiedPackageSnapshot(
                            bundleURL: bundleURL,
                            destinationParent: prepRoot,
                            loaded: loaded
                        )
                    }
                }
            let finalURL = try installStagedPackage(
                tempPackageURL: snapshot.tempPackageURL,
                packageURL: snapshot.packageURL
            )
            return VerifiedExportedPackage(
                flightID: snapshot.flightID,
                sessionID: snapshot.sessionID,
                url: finalURL,
                cleanupRootURL: prepRoot
            )
        } catch {
            try? fm.removeItem(at: prepRoot)
            throw error
        }
    }

    /// Export a verified bundle folder into a `.openefb` package directory in `destinationParent`.
    static func exportPackage(
        bundleURL: URL,
        toDirectory destinationParent: URL,
        expectedFlightID: UUID? = nil,
        expectedSessionID: String? = nil,
        validateFlightAllowed: @Sendable (UUID) throws -> Void
    ) throws -> URL {
        let snapshot: (tempPackageURL: URL, packageURL: URL, flightID: UUID, sessionID: String) =
            try BundleDestinationCoordinator.shared.withLock(for: bundleURL) {
                let loaded = try FlightBundleReader.read(bundleURL: bundleURL, verifyChecksums: true)
                if let expectedFlightID, loaded.manifest.flightID != expectedFlightID {
                    throw LocalSyncError.flightIDCollision(
                        sessionID: loaded.manifest.sessionID,
                        existingFlightID: expectedFlightID,
                        incomingFlightID: loaded.manifest.flightID
                    )
                }
                if let expectedSessionID, loaded.manifest.sessionID != expectedSessionID {
                    throw LocalSyncError.badRequest("Selected session ID mismatch")
                }
                try validateFlightAllowed(loaded.manifest.flightID)
                return try stageVerifiedPackageSnapshot(
                    bundleURL: bundleURL,
                    destinationParent: destinationParent,
                    loaded: loaded
                )
            }
        let fm = FileManager.default
        defer { try? fm.removeItem(at: snapshot.tempPackageURL) }
        return try installStagedPackage(
            tempPackageURL: snapshot.tempPackageURL,
            packageURL: snapshot.packageURL
        )
    }

    private static func stageVerifiedPackageSnapshot(
        bundleURL: URL,
        destinationParent: URL,
        loaded: LoadedFlightBundle
    ) throws -> (tempPackageURL: URL, packageURL: URL, flightID: UUID, sessionID: String) {
        guard LocalSyncSecurity.isSafeBundleComponent(loaded.manifest.sessionID) else {
            throw LocalSyncError.invalidFileName(loaded.manifest.sessionID)
        }
        let packageURL = destinationParent.appendingPathComponent("\(loaded.manifest.sessionID).openefb", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: destinationParent, withIntermediateDirectories: true)

        let tempPackageURL = destinationParent.appendingPathComponent(".tmp-\(UUID().uuidString).openefb", isDirectory: true)
        try fm.createDirectory(at: tempPackageURL, withIntermediateDirectories: true)
        do {
            for entry in loaded.files {
                guard LocalSyncSecurity.isSafeBundleComponent(entry.name) else {
                    throw LocalSyncError.invalidFileName(entry.name)
                }
                let src = bundleURL.appendingPathComponent(entry.name)
                let dst = tempPackageURL.appendingPathComponent(entry.name)
                try fm.copyItem(at: src, to: dst)
            }
            let stagedLoaded = try FlightBundleReader.read(bundleURL: tempPackageURL, verifyChecksums: true)
            guard stagedLoaded.manifest.sealed,
                  stagedLoaded.manifest.flightID == loaded.manifest.flightID,
                  stagedLoaded.manifest.sessionID == loaded.manifest.sessionID else {
                throw LocalSyncError.badRequest("Staged export manifest mismatch")
            }
            return (
                tempPackageURL: tempPackageURL,
                packageURL: packageURL,
                flightID: stagedLoaded.manifest.flightID,
                sessionID: stagedLoaded.manifest.sessionID
            )
        } catch {
            try? fm.removeItem(at: tempPackageURL)
            throw error
        }
    }

    private static func installStagedPackage(tempPackageURL: URL, packageURL: URL) throws -> URL {
        let fm = FileManager.default
        try BundleDestinationCoordinator.shared.withLock(for: packageURL) {
            if fm.fileExists(atPath: packageURL.path) {
                _ = try fm.replaceItemAt(
                    packageURL,
                    withItemAt: tempPackageURL,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly]
                )
            } else {
                try fm.moveItem(at: tempPackageURL, to: packageURL)
            }
        }
        return packageURL
    }

    /// Stage an incoming `.openefb` package URL (including security-scoped AirDrop/Files URLs)
    /// into `bundlesRoot/<sessionID>` with checksum verification and serialized flightID collision protection.
    static func stageIncomingPackage(
        from incomingURL: URL,
        into bundlesRoot: URL = FlightBundleReader.defaultBundlesDirectory(),
        validateFlightAllowed: @Sendable (UUID) throws -> Void,
        onWaitingForDestinationLock: (@Sendable () -> Void)? = nil,
        beforeCopyHook: (@Sendable () throws -> Void)? = nil
    ) async throws -> URL {
        let prepared = try prepareVerifiedStageCopy(
            from: incomingURL,
            into: bundlesRoot,
            validateFlightAllowed: validateFlightAllowed,
            beforeCopyHook: beforeCopyHook
        )
        let fm = FileManager.default
        defer { try? fm.removeItem(at: prepared.tempStageURL) }

        let lockLease = try await AsyncDestinationLock.shared.acquire(
            for: prepared.destBundleURL,
            onWaiting: onWaitingForDestinationLock
        )
        var lockReleased = false
        defer {
            if !lockReleased {
                Task { await AsyncDestinationLock.shared.release(lockLease) }
            }
        }

        try BundleDestinationCoordinator.shared.withLock(for: prepared.destBundleURL) {
            try validateFlightAllowed(prepared.stagedLoaded.manifest.flightID)
            try BundleDestinationCoordinator.verifyDestinationCanBeReplaced(
                at: prepared.destBundleURL,
                incomingFlightID: prepared.stagedLoaded.manifest.flightID,
                sessionID: prepared.stagedLoaded.manifest.sessionID
            )
            if fm.fileExists(atPath: prepared.destBundleURL.path) {
                _ = try fm.replaceItemAt(
                    prepared.destBundleURL,
                    withItemAt: prepared.tempStageURL,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly]
                )
            } else {
                try fm.moveItem(at: prepared.tempStageURL, to: prepared.destBundleURL)
            }
        }
        await AsyncDestinationLock.shared.release(lockLease)
        lockReleased = true
        return prepared.destBundleURL
    }

    /// Stage an incoming `.openefb` package for immediate import, returning both the shared
    /// promoted destination AND a private immutable verified copy unaffected by later transfers.
    static func stageIncomingPackageForImport(
        from incomingURL: URL,
        into bundlesRoot: URL = FlightBundleReader.defaultBundlesDirectory(),
        validateFlightAllowed: @Sendable (UUID) throws -> Void,
        beforeCopyHook: (@Sendable () throws -> Void)? = nil
    ) throws -> StagedPackageResult {
        let prepared = try prepareVerifiedStageCopy(
            from: incomingURL,
            into: bundlesRoot,
            validateFlightAllowed: validateFlightAllowed,
            beforeCopyHook: beforeCopyHook
        )
        let fm = FileManager.default
        var movedCopy = false
        defer {
            if !movedCopy {
                try? fm.removeItem(at: prepared.tempStageURL)
            }
        }

        try BundleDestinationCoordinator.shared.withLock(for: prepared.destBundleURL) {
            try validateFlightAllowed(prepared.stagedLoaded.manifest.flightID)
            try BundleDestinationCoordinator.verifyDestinationCanBeReplaced(
                at: prepared.destBundleURL,
                incomingFlightID: prepared.stagedLoaded.manifest.flightID,
                sessionID: prepared.stagedLoaded.manifest.sessionID
            )
        }
        let immutableImportCopyURL = bundlesRoot.appendingPathComponent(".import-copy-\(UUID().uuidString)", isDirectory: true)
        try fm.moveItem(at: prepared.tempStageURL, to: immutableImportCopyURL)
        movedCopy = true
        return StagedPackageResult(
            promotedBundleURL: prepared.destBundleURL,
            immutableImportCopyURL: immutableImportCopyURL
        )
    }

    private static func prepareVerifiedStageCopy(
        from incomingURL: URL,
        into bundlesRoot: URL,
        validateFlightAllowed: @Sendable (UUID) throws -> Void,
        beforeCopyHook: (@Sendable () throws -> Void)? = nil
    ) throws -> (tempStageURL: URL, destBundleURL: URL, stagedLoaded: LoadedFlightBundle) {
        let didAccess = incomingURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                incomingURL.stopAccessingSecurityScopedResource()
            }
        }

        let loaded = try FlightBundleReader.read(bundleURL: incomingURL, verifyChecksums: true)
        try validateFlightAllowed(loaded.manifest.flightID)
        guard LocalSyncSecurity.isSafeBundleComponent(loaded.manifest.sessionID) else {
            throw LocalSyncError.invalidFileName(loaded.manifest.sessionID)
        }
        let initialManifestSHA256 = try BundleFormatting.sha256Hex(
            fileURL: incomingURL.appendingPathComponent("manifest.json")
        ).lowercased()
        let initialInventory = loaded.files
            .map { (name: $0.name, bytes: $0.bytes, sha256: $0.sha256.lowercased()) }
            .sorted { $0.name < $1.name }

        let fm = FileManager.default
        try fm.createDirectory(at: bundlesRoot, withIntermediateDirectories: true)

        let tempStageURL = bundlesRoot.appendingPathComponent(".stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempStageURL, withIntermediateDirectories: true)
        do {
            try beforeCopyHook?()

            for entry in loaded.files {
                guard LocalSyncSecurity.isSafeBundleComponent(entry.name) else {
                    throw LocalSyncError.invalidFileName(entry.name)
                }
                let src = incomingURL.appendingPathComponent(entry.name)
                let dst = tempStageURL.appendingPathComponent(entry.name)
                try fm.copyItem(at: src, to: dst)
            }

            let stagedLoaded = try FlightBundleReader.read(bundleURL: tempStageURL, verifyChecksums: true)
            guard stagedLoaded.manifest.flightID == loaded.manifest.flightID,
                  stagedLoaded.manifest.sessionID == loaded.manifest.sessionID else {
                throw LocalSyncError.flightIDCollision(
                    sessionID: loaded.manifest.sessionID,
                    existingFlightID: loaded.manifest.flightID,
                    incomingFlightID: stagedLoaded.manifest.flightID
                )
            }
            let stagedManifestSHA256 = try BundleFormatting.sha256Hex(
                fileURL: tempStageURL.appendingPathComponent("manifest.json")
            ).lowercased()
            guard stagedManifestSHA256 == initialManifestSHA256 else {
                throw LocalSyncError.checksumMismatch(
                    fileName: "manifest.json",
                    expected: initialManifestSHA256,
                    actual: stagedManifestSHA256
                )
            }
            let stagedInventory = stagedLoaded.files
                .map { (name: $0.name, bytes: $0.bytes, sha256: $0.sha256.lowercased()) }
                .sorted { $0.name < $1.name }
            guard stagedInventory.count == initialInventory.count else {
                throw LocalSyncError.checksumMismatch(
                    fileName: "manifest.json",
                    expected: "\(initialInventory.count) files",
                    actual: "\(stagedInventory.count) files"
                )
            }
            for (expectedItem, actualItem) in zip(initialInventory, stagedInventory) {
                guard expectedItem.name == actualItem.name,
                      expectedItem.bytes == actualItem.bytes,
                      expectedItem.sha256 == actualItem.sha256 else {
                    throw LocalSyncError.checksumMismatch(
                        fileName: expectedItem.name,
                        expected: "\(expectedItem.bytes):\(expectedItem.sha256)",
                        actual: "\(actualItem.bytes):\(actualItem.sha256)"
                    )
                }
            }
            guard LocalSyncSecurity.isSafeBundleComponent(stagedLoaded.manifest.sessionID) else {
                throw LocalSyncError.invalidFileName(stagedLoaded.manifest.sessionID)
            }

            let destBundleURL = bundlesRoot.appendingPathComponent(stagedLoaded.manifest.sessionID, isDirectory: true)
            return (tempStageURL, destBundleURL, stagedLoaded)
        } catch {
            try? fm.removeItem(at: tempStageURL)
            throw error
        }
    }
}
