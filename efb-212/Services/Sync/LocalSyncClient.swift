//
//  LocalSyncClient.swift
//  efb-212
//
//  Client & Bonjour browser for pulling sealed Capture Bundle v1 sessions from
//  Cockpit Recorder peers over encrypted TLS-PSK peer-to-peer Wi-Fi (NWEndpoint
//  preserving link-local IPv6/AWDL zones) or direct HTTPS URL.
//  Enforces per-operation idle deadlines, task cancellation, bounded metadata & file
//  response sizes, existing-bundle flightID collision defense, HTTP 206 Range resume,
//  and strict SHA-256 verification.
//

import CryptoKit
import Darwin
import Foundation
import Network
import Observation
import os

nonisolated struct DestinationLockLease: Sendable, Equatable {
    let key: String
}

actor AsyncDestinationLock {
    static let shared = AsyncDestinationLock()

    private var lockedPaths: Set<String> = []
    private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Void, Error>)]] = [:]
    private var liveWaiterTokens: Set<UUID> = []
    private var cancelledWaiterIDs: Set<UUID> = []

    private static func key(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
    }

    private func cancelWaiter(id: UUID, key: String) {
        guard liveWaiterTokens.contains(id) else { return }
        if var queue = waiters[key], let idx = queue.firstIndex(where: { $0.id == id }) {
            let entry = queue.remove(at: idx)
            if queue.isEmpty {
                waiters.removeValue(forKey: key)
            } else {
                waiters[key] = queue
            }
            entry.continuation.resume(throwing: CancellationError())
        } else {
            cancelledWaiterIDs.insert(id)
        }
    }

    private func popNextWaiter(forKey key: String) -> CheckedContinuation<Void, Error>? {
        guard var queue = waiters[key], !queue.isEmpty else { return nil }
        let next = queue.removeFirst()
        if queue.isEmpty {
            waiters.removeValue(forKey: key)
        } else {
            waiters[key] = queue
        }
        return next.continuation
    }

    @discardableResult
    func acquire(for url: URL, onWaiting: (@Sendable () -> Void)? = nil) async throws -> DestinationLockLease {
        try Task.checkCancellation()
        let k = Self.key(for: url)
        while lockedPaths.contains(k) {
            let waiterID = UUID()
            liveWaiterTokens.insert(waiterID)
            defer {
                liveWaiterTokens.remove(waiterID)
                cancelledWaiterIDs.remove(waiterID)
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if cancelledWaiterIDs.remove(waiterID) != nil || Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if !lockedPaths.contains(k) {
                        cont.resume()
                        return
                    }
                    waiters[k, default: []].append((id: waiterID, continuation: cont))
                    onWaiting?()
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID, key: k) }
            }
            if Task.isCancelled {
                if !lockedPaths.contains(k), let next = popNextWaiter(forKey: k) {
                    next.resume()
                }
                throw CancellationError()
            }
        }
        if Task.isCancelled {
            if let next = popNextWaiter(forKey: k) {
                next.resume()
            }
            throw CancellationError()
        }
        lockedPaths.insert(k)
        return DestinationLockLease(key: k)
    }

    func withLock<T: Sendable>(
        for url: URL,
        onWaiting: (@Sendable () -> Void)? = nil,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        let lease = try await acquire(for: url, onWaiting: onWaiting)
        do {
            let result = try await body()
            release(lease)
            return result
        } catch {
            release(lease)
            throw error
        }
    }

    func release(_ lease: DestinationLockLease) {
        lockedPaths.remove(lease.key)
        if let next = popNextWaiter(forKey: lease.key) {
            next.resume()
        }
    }
}

nonisolated struct DownloadedBundleForImport: Sendable {
    let bundle: LoadedFlightBundle
    let promotedBundleURL: URL
    let immutableImportCopyURL: URL
}

nonisolated enum LocalSyncTarget: @unchecked Sendable {
    case url(URL)
    case endpoint(NWEndpoint)
}

@Observable
@MainActor
final class LocalSyncBrowser {
    private(set) var peers: [LocalSyncPeer] = []
    private(set) var isBrowsing: Bool = false

    private var browser: NWBrowser?
    private var activeSessionID: UUID?
    private let queue = DispatchQueue(label: "openefb.local-sync.browser", qos: .utility)

    var currentSessionID: UUID? { activeSessionID }

    func start() {
        guard !isBrowsing else { return }
        let sid = UUID()
        activeSessionID = sid

        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: LocalSyncConstants.serviceType,
            domain: LocalSyncConstants.bonjourDomain
        )
        let nwBrowser = NWBrowser(for: descriptor, using: params)
        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let discovered = results.compactMap { Self.parseBrowseResult($0) }
                .sorted { $0.name < $1.name }
            Task { @MainActor [weak self] in
                self?.applyBrowseResults(discovered, forSession: sid)
            }
        }
        nwBrowser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor [weak self] in
                    self?.handleTerminalState(forSession: sid)
                }
            default:
                break
            }
        }
        self.browser = nwBrowser
        self.isBrowsing = true
        nwBrowser.start(queue: queue)
    }

    func stop() {
        activeSessionID = nil
        browser?.browseResultsChangedHandler = nil
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        browser = nil
        isBrowsing = false
        peers = []
    }

    func applyBrowseResults(_ discovered: [LocalSyncPeer], forSession sessionID: UUID) {
        guard isBrowsing, activeSessionID == sessionID else { return }
        peers = discovered
    }

    func handleTerminalState(forSession sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        browser?.browseResultsChangedHandler = nil
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        browser = nil
        isBrowsing = false
        peers = []
    }

    nonisolated static func parseBrowseResult(_ result: NWBrowser.Result) -> LocalSyncPeer? {
        guard case .service(let name, _, _, _) = result.endpoint else { return nil }
        var bundleCount = 0
        if case .bonjour(let txt) = result.metadata,
           let countStr = txt.dictionary["bundles"],
           let parsed = Int(countStr) {
            bundleCount = parsed
        }
        return LocalSyncPeer(
            id: name,
            name: name,
            endpoint: result.endpoint,
            bundleCount: bundleCount
        )
    }
}

private final class RejectRedirectsDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

nonisolated struct LocalSyncClient: Sendable {
    private let session: URLSession
    private let redirectDelegate = RejectRedirectsDelegate()
    private let ioTimeoutSeconds: TimeInterval
    private let maxMetadataBytes: Int
    private let allowInsecureURLForTesting: Bool

    init(
        session: URLSession? = nil,
        ioTimeoutSeconds: TimeInterval = 15,
        maxMetadataBytes: Int = LocalSyncConstants.maxMetadataResponseBytes,
        allowInsecureURLForTesting: Bool = false
    ) {
        self.ioTimeoutSeconds = max(0.05, ioTimeoutSeconds)
        self.maxMetadataBytes = max(1, maxMetadataBytes)
        self.allowInsecureURLForTesting = allowInsecureURLForTesting
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = self.ioTimeoutSeconds
            config.timeoutIntervalForResource = 300
            self.session = URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
        }
    }

    // MARK: - Target-agnostic Public API

    func checkHealth(target: LocalSyncTarget, pin: String) async throws -> LocalSyncHealthResponse {
        let data = try await getData(target: target, path: "/v1/health", pin: pin)
        return try JSONDecoder().decode(LocalSyncHealthResponse.self, from: data)
    }

    func checkHealth(baseURL: URL, pin: String) async throws -> LocalSyncHealthResponse {
        try await checkHealth(target: .url(baseURL), pin: pin)
    }

    func listBundles(target: LocalSyncTarget, pin: String) async throws -> [LocalSyncBundleSummary] {
        let data = try await getData(target: target, path: "/v1/bundles", pin: pin)
        return try JSONDecoder().decode([LocalSyncBundleSummary].self, from: data)
    }

    func listBundles(baseURL: URL, pin: String) async throws -> [LocalSyncBundleSummary] {
        try await listBundles(target: .url(baseURL), pin: pin)
    }

    func fetchManifest(sessionID: String, from target: LocalSyncTarget, pin: String) async throws -> LocalSyncManifestPayload {
        guard LocalSyncSecurity.isSafeBundleComponent(sessionID) else {
            throw LocalSyncError.invalidFileName(sessionID)
        }
        let data = try await getData(target: target, path: "/v1/bundles/\(sessionID)/manifest", pin: pin)
        return try JSONDecoder().decode(LocalSyncManifestPayload.self, from: data)
    }

    func fetchManifest(sessionID: String, from baseURL: URL, pin: String) async throws -> LocalSyncManifestPayload {
        try await fetchManifest(sessionID: sessionID, from: .url(baseURL), pin: pin)
    }

    @discardableResult
    func downloadBundle(
        sessionID: String,
        from baseURL: URL,
        pin: String,
        into destinationDirectory: URL,
        validateFlightAllowed: @escaping @Sendable (UUID) throws -> Void,
        onFileTransfer: (@Sendable (LocalSyncFileTransferRecord) async -> Void)? = nil,
        onProgress: (@Sendable (LocalSyncTransferProgress) async -> Void)? = nil
    ) async throws -> LoadedFlightBundle {
        try await downloadBundle(
            sessionID: sessionID,
            target: .url(baseURL),
            pin: pin,
            into: destinationDirectory,
            validateFlightAllowed: validateFlightAllowed,
            onFileTransfer: onFileTransfer,
            onProgress: onProgress
        )
    }

    @discardableResult
    func downloadBundle(
        sessionID: String,
        target: LocalSyncTarget,
        pin: String,
        into destinationDirectory: URL,
        expectedFlightID: UUID? = nil,
        validateFlightAllowed: @escaping @Sendable (UUID) throws -> Void,
        onFileTransfer: (@Sendable (LocalSyncFileTransferRecord) async -> Void)? = nil,
        onProgress: (@Sendable (LocalSyncTransferProgress) async -> Void)? = nil
    ) async throws -> LoadedFlightBundle {
        try await downloadBundleInternal(
            sessionID: sessionID,
            target: target,
            pin: pin,
            into: destinationDirectory,
            expectedFlightID: expectedFlightID,
            createImmutableImportCopy: false,
            validateFlightAllowed: validateFlightAllowed,
            onFileTransfer: onFileTransfer,
            onProgress: onProgress
        ).bundle
    }

    nonisolated static func stagingDirectory(for destinationDirectory: URL, sessionID: String) -> URL {
        let resolvedParent = destinationDirectory
            .deletingLastPathComponent()
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let canonicalDestKey = resolvedParent.appendingPathComponent(destinationDirectory.lastPathComponent).path + "::" + sessionID
        let digest = SHA256.hash(data: Data(canonicalDestKey.utf8))
        let suffix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return resolvedParent.appendingPathComponent(".staging-\(sessionID)-\(suffix)", isDirectory: true)
    }

    @discardableResult
    func downloadBundleForImport(
        sessionID: String,
        target: LocalSyncTarget,
        pin: String,
        into destinationDirectory: URL,
        expectedFlightID: UUID? = nil,
        validateFlightAllowed: @escaping @Sendable (UUID) throws -> Void,
        beforeFinalImportCopyRead: (@Sendable (URL) throws -> Void)? = nil,
        onFileTransfer: (@Sendable (LocalSyncFileTransferRecord) async -> Void)? = nil,
        onProgress: (@Sendable (LocalSyncTransferProgress) async -> Void)? = nil
    ) async throws -> DownloadedBundleForImport {
        try await downloadBundleInternal(
            sessionID: sessionID,
            target: target,
            pin: pin,
            into: destinationDirectory,
            expectedFlightID: expectedFlightID,
            createImmutableImportCopy: true,
            validateFlightAllowed: validateFlightAllowed,
            beforeFinalImportCopyRead: beforeFinalImportCopyRead,
            onFileTransfer: onFileTransfer,
            onProgress: onProgress
        )
    }

    private func downloadBundleInternal(
        sessionID: String,
        target: LocalSyncTarget,
        pin: String,
        into destinationDirectory: URL,
        expectedFlightID: UUID? = nil,
        createImmutableImportCopy: Bool,
        validateFlightAllowed: @escaping @Sendable (UUID) throws -> Void,
        beforeFinalImportCopyRead: (@Sendable (URL) throws -> Void)? = nil,
        onFileTransfer: (@Sendable (LocalSyncFileTransferRecord) async -> Void)? = nil,
        onProgress: (@Sendable (LocalSyncTransferProgress) async -> Void)? = nil
    ) async throws -> DownloadedBundleForImport {
        let lockLease = try await AsyncDestinationLock.shared.acquire(for: destinationDirectory)
        var asyncLockReleased = false
        defer {
            if !asyncLockReleased {
                Task { await AsyncDestinationLock.shared.release(lockLease) }
            }
        }

        let payload = try await fetchManifest(sessionID: sessionID, from: target, pin: pin)
        try validateFlightAllowed(payload.manifest.flightID)
        if let expectedFlightID, payload.manifest.flightID != expectedFlightID {
            throw LocalSyncError.flightIDCollision(
                sessionID: sessionID,
                existingFlightID: expectedFlightID,
                incomingFlightID: payload.manifest.flightID
            )
        }
        let totalBytes = try LocalSyncSecurity.validatedTotalBytes(for: payload.files)

        let fm = FileManager.default
        try BundleDestinationCoordinator.verifyDestinationCanBeReplaced(
            at: destinationDirectory,
            incomingFlightID: payload.manifest.flightID,
            sessionID: sessionID
        )

        let parentDir = destinationDirectory.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let stagingDir = Self.stagingDirectory(for: destinationDirectory, sessionID: sessionID)
        try Self.ensureRegularNonSymlinkDirectory(at: stagingDir)

        let sortedFiles = payload.files.sorted { $0.name < $1.name }
        var completedBytes: Int64 = 0

        for (index, entry) in sortedFiles.enumerated() {
            try Task.checkCancellation()
            let finalStagedURL = stagingDir.appendingPathComponent(entry.name)
            let partURL = stagingDir.appendingPathComponent("\(entry.name).part")

            if fm.fileExists(atPath: finalStagedURL.path) {
                let existingBytes = (try? fm.attributesOfItem(atPath: finalStagedURL.path)[.size] as? NSNumber)?.int64Value ?? -1
                let existingSHA = (try? BundleFormatting.sha256Hex(fileURL: finalStagedURL)) ?? ""
                if existingBytes == entry.bytes && existingSHA.lowercased() == entry.sha256.lowercased() {
                    let (next, overflow) = completedBytes.addingReportingOverflow(entry.bytes)
                    completedBytes = overflow ? totalBytes : next
                    await onProgress?(
                        LocalSyncTransferProgress(
                            sessionID: sessionID,
                            completedFiles: index + 1,
                            totalFiles: sortedFiles.count,
                            bytesTransferred: completedBytes,
                            totalBytes: totalBytes,
                            currentFileName: entry.name
                        )
                    )
                    continue
                }
                try? fm.removeItem(at: finalStagedURL)
            }

            let record = try await downloadSingleFileWithResume(
                sessionID: sessionID,
                entry: entry,
                target: target,
                pin: pin,
                partURL: partURL,
                finalURL: finalStagedURL
            )
            await onFileTransfer?(record)

            let (next, overflow) = completedBytes.addingReportingOverflow(entry.bytes)
            completedBytes = overflow ? totalBytes : next
            await onProgress?(
                LocalSyncTransferProgress(
                    sessionID: sessionID,
                    completedFiles: index + 1,
                    totalFiles: sortedFiles.count,
                    bytesTransferred: completedBytes,
                    totalBytes: totalBytes,
                    currentFileName: entry.name
                )
            )
        }

        try Task.checkCancellation()

        // Assemble a clean promotion directory containing ONLY the exact verified files listed in the
        // current manifest payload so orphan files or `.part` leftovers from interrupted revisions are never promoted.
        let cleanStageDir = parentDir.appendingPathComponent(".clean-bundle-\(UUID().uuidString)", isDirectory: true)
        try? fm.removeItem(at: cleanStageDir)
        try fm.createDirectory(at: cleanStageDir, withIntermediateDirectories: true)
        var cleanPromoted = false
        defer {
            if !cleanPromoted {
                try? fm.removeItem(at: cleanStageDir)
            }
        }

        for entry in sortedFiles {
            guard LocalSyncSecurity.isSafeBundleComponent(entry.name) else {
                throw LocalSyncError.invalidFileName(entry.name)
            }
            let src = stagingDir.appendingPathComponent(entry.name)
            let srcAttrs = try fm.attributesOfItem(atPath: src.path)
            guard (srcAttrs[.type] as? FileAttributeType) == .typeRegular else {
                throw LocalSyncError.invalidFileName("Unsafe non-regular staged file \(entry.name)")
            }
            let dst = cleanStageDir.appendingPathComponent(entry.name)
            try fm.copyItem(at: src, to: dst)
        }

        // Require explicit manifest.json whose identity & sealed state match requested bundle AND existing destination
        let stagedManifestFile = cleanStageDir.appendingPathComponent("manifest.json")
        guard fm.fileExists(atPath: stagedManifestFile.path) else {
            throw LocalSyncError.badRequest("Downloaded bundle is missing manifest.json")
        }
        let stagedLoaded = try FlightBundleReader.read(bundleURL: cleanStageDir, verifyChecksums: true)
        if let expectedFlightID, stagedLoaded.manifest.flightID != expectedFlightID {
            throw LocalSyncError.flightIDCollision(
                sessionID: sessionID,
                existingFlightID: expectedFlightID,
                incomingFlightID: stagedLoaded.manifest.flightID
            )
        }
        guard stagedLoaded.manifest.sealed == true,
              stagedLoaded.manifest.sessionID == sessionID,
              stagedLoaded.manifest.flightID == payload.manifest.flightID else {
            throw LocalSyncError.badRequest("Staged bundle manifest identity or sealed state mismatch")
        }

        if createImmutableImportCopy {
            // For transactional imports, verify quarantine + destination compatibility read-only without
            // mutating `destinationDirectory`; `FlightBundleImporter.importBundle` promotes and journals it atomically.
            try BundleDestinationCoordinator.shared.withLock(for: destinationDirectory) {
                try validateFlightAllowed(stagedLoaded.manifest.flightID)
                try BundleDestinationCoordinator.verifyDestinationCanBeReplaced(
                    at: destinationDirectory,
                    incomingFlightID: stagedLoaded.manifest.flightID,
                    sessionID: sessionID
                )
            }
            try Task.checkCancellation()
            let immutableImportCopyURL = parentDir.appendingPathComponent(".import-copy-\(UUID().uuidString)", isDirectory: true)
            var createdImportCopyURL: URL?
            var handedOffImportCopy = false
            defer {
                if !handedOffImportCopy, let orphanedCopy = createdImportCopyURL {
                    try? fm.removeItem(at: orphanedCopy)
                }
            }
            try fm.moveItem(at: cleanStageDir, to: immutableImportCopyURL)
            createdImportCopyURL = immutableImportCopyURL
            cleanPromoted = true
            try beforeFinalImportCopyRead?(immutableImportCopyURL)
            let copyBundle = try FlightBundleReader.read(bundleURL: immutableImportCopyURL, verifyChecksums: true)
            if let expectedFlightID, copyBundle.manifest.flightID != expectedFlightID {
                throw LocalSyncError.flightIDCollision(
                    sessionID: sessionID,
                    existingFlightID: expectedFlightID,
                    incomingFlightID: copyBundle.manifest.flightID
                )
            }
            guard copyBundle.manifest.sealed == true,
                  copyBundle.manifest.sessionID == sessionID,
                  copyBundle.manifest.flightID == stagedLoaded.manifest.flightID else {
                throw LocalSyncError.badRequest("Immutable import copy manifest identity or sealed state mismatch")
            }
            try validateFlightAllowed(copyBundle.manifest.flightID)
            handedOffImportCopy = true
            try? fm.removeItem(at: stagingDir)
            await AsyncDestinationLock.shared.release(lockLease)
            asyncLockReleased = true
            return DownloadedBundleForImport(
                bundle: copyBundle,
                promotedBundleURL: destinationDirectory,
                immutableImportCopyURL: immutableImportCopyURL
            )
        }

        let promotedBundle = try BundleDestinationCoordinator.shared.withLock(for: destinationDirectory) {
            try validateFlightAllowed(stagedLoaded.manifest.flightID)
            try BundleDestinationCoordinator.verifyDestinationCanBeReplaced(
                at: destinationDirectory,
                incomingFlightID: stagedLoaded.manifest.flightID,
                sessionID: sessionID
            )
            try Task.checkCancellation()
            let preparedBundle = Self.relocateLoadedBundle(stagedLoaded, toDirectory: destinationDirectory)
            if fm.fileExists(atPath: destinationDirectory.path) {
                _ = try fm.replaceItemAt(
                    destinationDirectory,
                    withItemAt: cleanStageDir,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly]
                )
            } else {
                try fm.moveItem(at: cleanStageDir, to: destinationDirectory)
            }
            cleanPromoted = true
            return preparedBundle
        }
        try? fm.removeItem(at: stagingDir)
        await AsyncDestinationLock.shared.release(lockLease)
        asyncLockReleased = true
        return DownloadedBundleForImport(
            bundle: promotedBundle,
            promotedBundleURL: destinationDirectory,
            immutableImportCopyURL: destinationDirectory
        )
    }

    private func downloadSingleFileWithResume(
        sessionID: String,
        entry: BundleFileEntry,
        target: LocalSyncTarget,
        pin: String,
        partURL: URL,
        finalURL: URL
    ) async throws -> LocalSyncFileTransferRecord {
        let fm = FileManager.default
        var existingSize: Int64 = 0
        if let attrs = try? fm.attributesOfItem(atPath: partURL.path) {
            let fileType = attrs[.type] as? FileAttributeType
            if fileType != .typeRegular {
                try? fm.removeItem(at: partURL)
                existingSize = 0
            } else {
                existingSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if existingSize > entry.bytes || existingSize < 0 {
                try? fm.removeItem(at: partURL)
                existingSize = 0
            } else if existingSize == entry.bytes && entry.bytes > 0 {
                let sha = try BundleFormatting.sha256Hex(fileURL: partURL)
                if sha.lowercased() == entry.sha256.lowercased() {
                    if fm.fileExists(atPath: finalURL.path) {
                        try? fm.removeItem(at: finalURL)
                    }
                    try fm.moveItem(at: partURL, to: finalURL)
                    return LocalSyncFileTransferRecord(
                        fileName: entry.name,
                        requestedRangeHeader: nil,
                        statusCode: 200,
                        responseContentRange: nil,
                        bytesReceivedFromNetwork: 0
                    )
                }
                try? fm.removeItem(at: partURL)
                existingSize = 0
            }
            }
        }

        let rangeHeader = existingSize > 0 ? "bytes=\(existingSize)-" : nil
        let path = "/v1/bundles/\(sessionID)/files/\(entry.name)"

        let transferMeta: (statusCode: Int, contentRange: String?, bytesReceived: Int64)
        switch target {
        case .url(let baseURL):
            try validateURLTransport(baseURL)
            transferMeta = try await streamViaURLSession(
                baseURL: baseURL,
                path: path,
                entry: entry,
                pin: pin,
                rangeHeader: rangeHeader,
                existingSize: existingSize,
                partURL: partURL
            )
        case .endpoint(let endpoint):
            transferMeta = try await streamViaNWConnection(
                endpoint: endpoint,
                path: path,
                entry: entry,
                pin: pin,
                rangeHeader: rangeHeader,
                existingSize: existingSize,
                partURL: partURL
            )
        }

        let actualAttrs = try fm.attributesOfItem(atPath: partURL.path)
        let actualBytes = (actualAttrs[.size] as? NSNumber)?.int64Value ?? -1
        guard actualBytes == entry.bytes else {
            try? fm.removeItem(at: partURL)
            throw LocalSyncError.httpError(0, "File \(entry.name) size mismatch (expected \(entry.bytes), got \(actualBytes))")
        }

        let actualSHA = try BundleFormatting.sha256Hex(fileURL: partURL)
        guard actualSHA.lowercased() == entry.sha256.lowercased() else {
            try? fm.removeItem(at: partURL)
            throw LocalSyncError.checksumMismatch(
                fileName: entry.name,
                expected: entry.sha256,
                actual: actualSHA
            )
        }

        if fm.fileExists(atPath: finalURL.path) {
            try? fm.removeItem(at: finalURL)
        }
        try fm.moveItem(at: partURL, to: finalURL)

        return LocalSyncFileTransferRecord(
            fileName: entry.name,
            requestedRangeHeader: rangeHeader,
            statusCode: transferMeta.statusCode,
            responseContentRange: transferMeta.contentRange,
            bytesReceivedFromNetwork: transferMeta.bytesReceived
        )
    }

    // MARK: - Transport Helpers (Bounded URLSession + Encrypted TLS-PSK NWConnection)

    private func validateURLTransport(_ baseURL: URL) throws {
        let scheme = baseURL.scheme?.lowercased() ?? ""
        if scheme == "https" { return }
        if allowInsecureURLForTesting && scheme == "http" { return }
        throw LocalSyncError.invalidEndpoint("Unencrypted HTTP URL rejected; use HTTPS or P2P endpoint")
    }

    private static func relocateLoadedBundle(_ loaded: LoadedFlightBundle, toDirectory destinationDirectory: URL) -> LoadedFlightBundle {
        let relocatedChunks = loaded.chunks.map { chunk in
            VerifiedChunkInfo(
                fileName: chunk.fileName,
                fileURL: destinationDirectory.appendingPathComponent(chunk.fileName),
                receipt: chunk.receipt,
                frames: chunk.frames,
                bytes: chunk.bytes,
                sha256: chunk.sha256,
                receiptVerified: chunk.receiptVerified
            )
        }
        return LoadedFlightBundle(
            directoryURL: destinationDirectory,
            manifest: loaded.manifest,
            audioProtocol: loaded.audioProtocol,
            chunks: relocatedChunks,
            trackPoints: loaded.trackPoints,
            phaseMarkers: loaded.phaseMarkers,
            events: loaded.events,
            files: loaded.files,
            totalAudioDurationSeconds: loaded.totalAudioDurationSeconds,
            totalBytes: loaded.totalBytes
        )
    }

    private func getData(target: LocalSyncTarget, path: String, pin: String) async throws -> Data {
        switch target {
        case .url(let baseURL):
            try validateURLTransport(baseURL)
            guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
                throw LocalSyncError.invalidEndpoint(path)
            }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue(LocalSyncSecurity.normalizePairingSecret(pin), forHTTPHeaderField: LocalSyncConstants.pinHeader)
            let (asyncBytes, response) = try await session.bytes(for: req, delegate: redirectDelegate)
            guard let http = response as? HTTPURLResponse else {
                throw LocalSyncError.httpError(0, "Non-HTTP response")
            }
            if http.value(forHTTPHeaderField: "Transfer-Encoding") != nil {
                throw LocalSyncError.httpError(http.statusCode, "Unsupported Transfer-Encoding header")
            }
            if let rawCL = http.value(forHTTPHeaderField: "Content-Length")?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawCL.isEmpty,
               (rawCL.contains(",") || Int64(rawCL) == nil) {
                throw LocalSyncError.httpError(http.statusCode, "Conflicting or invalid Content-Length header: \(rawCL)")
            }
            if http.expectedContentLength > Int64(maxMetadataBytes) {
                throw LocalSyncError.responseTooLarge("Metadata Content-Length \(http.expectedContentLength) exceeds \(maxMetadataBytes)")
            }
            var body = Data()
            for try await byte in asyncBytes {
                try Task.checkCancellation()
                body.append(byte)
                if body.count > maxMetadataBytes {
                    throw LocalSyncError.responseTooLarge("Metadata response exceeded \(maxMetadataBytes) bytes")
                }
            }
            try Self.validateJSONStatus(http.statusCode, data: body)
            return body

        case .endpoint(let endpoint):
            let response = try await Self.nwHTTPFetchData(
                endpoint: endpoint,
                path: path,
                pin: pin,
                ioTimeoutSeconds: ioTimeoutSeconds,
                maxMetadataBytes: maxMetadataBytes
            )
            try Self.validateJSONStatus(response.statusCode, data: response.body)
            return response.body
        }
    }

    private func streamViaURLSession(
        baseURL: URL,
        path: String,
        entry: BundleFileEntry,
        pin: String,
        rangeHeader: String?,
        existingSize: Int64,
        partURL: URL
    ) async throws -> (statusCode: Int, contentRange: String?, bytesReceived: Int64) {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw LocalSyncError.invalidEndpoint(path)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(LocalSyncSecurity.normalizePairingSecret(pin), forHTTPHeaderField: LocalSyncConstants.pinHeader)
        if let rangeHeader {
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }

        let (asyncBytes, response) = try await session.bytes(for: req, delegate: redirectDelegate)
        guard let http = response as? HTTPURLResponse else {
            throw LocalSyncError.httpError(0, "Non-HTTP response")
        }

        if http.value(forHTTPHeaderField: "Transfer-Encoding") != nil {
            throw LocalSyncError.httpError(http.statusCode, "Unsupported Transfer-Encoding header")
        }
        let rawCLHeader = http.value(forHTTPHeaderField: "Content-Length")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawCLHeader, !rawCLHeader.isEmpty, (rawCLHeader.contains(",") || Int64(rawCLHeader) == nil) {
            throw LocalSyncError.httpError(http.statusCode, "Conflicting or invalid Content-Length header: \(rawCLHeader)")
        }
        let contentRange = http.value(forHTTPHeaderField: "Content-Range")
        try Self.preparePartFileForResponse(
            statusCode: http.statusCode,
            contentRange: contentRange,
            existingSize: existingSize,
            expectedTotalBytes: entry.bytes,
            contentLengthHeader: rawCLHeader,
            entryName: entry.name,
            partURL: partURL
        )

        let maxBytesAllowed = http.statusCode == 206 ? (entry.bytes - existingSize) : entry.bytes
        if http.expectedContentLength > maxBytesAllowed {
            try? FileManager.default.removeItem(at: partURL)
            throw LocalSyncError.responseTooLarge("File \(entry.name) Content-Length exceeds expected \(maxBytesAllowed)")
        }

        let handle = try Self.openPartFileNoFollow(at: partURL, truncate: http.statusCode != 206)
        defer { try? handle.close() }
        if http.statusCode == 206 {
            try handle.seekToEnd()
        }

        var writtenBytes: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(LocalSyncConstants.streamChunkSize)
        do {
            for try await byte in asyncBytes {
                try Task.checkCancellation()
                writtenBytes += 1
                if writtenBytes > maxBytesAllowed {
                    throw LocalSyncError.responseTooLarge("File \(entry.name) exceeded expected \(maxBytesAllowed) bytes")
                }
                buffer.append(byte)
                if buffer.count >= LocalSyncConstants.streamChunkSize {
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
            }
            if http.expectedContentLength >= 0 && writtenBytes < http.expectedContentLength {
                throw LocalSyncError.httpError(0, "Truncated response for \(entry.name)")
            }
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            if case LocalSyncError.responseTooLarge = error {
                try? FileManager.default.removeItem(at: partURL)
            }
            throw error
        }
        return (http.statusCode, contentRange, writtenBytes)
    }

    private func streamViaNWConnection(
        endpoint: NWEndpoint,
        path: String,
        entry: BundleFileEntry,
        pin: String,
        rangeHeader: String?,
        existingSize: Int64,
        partURL: URL
    ) async throws -> (statusCode: Int, contentRange: String?, bytesReceived: Int64) {
        let timeout = ioTimeoutSeconds
        let conn = try await Self.connectNW(to: endpoint, pin: pin, timeoutSeconds: timeout)
        defer { conn.cancel() }

        return try await withTaskCancellationHandler {
            try await Self.sendHTTPGet(connection: conn, path: path, pin: pin, rangeHeader: rangeHeader, timeoutSeconds: timeout)
            let (statusCode, headers, initialBody) = try await Self.readHTTPHeaderAndRemainder(from: conn, timeoutSeconds: timeout)
            let contentRange = headers["content-range"]

            try Self.preparePartFileForResponse(
                statusCode: statusCode,
                contentRange: contentRange,
                existingSize: existingSize,
                expectedTotalBytes: entry.bytes,
                contentLengthHeader: headers["content-length"],
                entryName: entry.name,
                partURL: partURL
            )

            let maxBytesAllowed = statusCode == 206 ? (entry.bytes - existingSize) : entry.bytes
            let expectedLength = try Self.parseValidatedContentLength(
                headers["content-length"],
                statusCode: statusCode,
                maxAllowed: maxBytesAllowed
            )

            let handle = try Self.openPartFileNoFollow(at: partURL, truncate: statusCode != 206)
            defer { try? handle.close() }
            if statusCode == 206 {
                try handle.seekToEnd()
            }

            let effectiveCap = expectedLength.map { min($0, maxBytesAllowed) } ?? maxBytesAllowed
            var writtenBytes: Int64 = 0
            if !initialBody.isEmpty {
                if Int64(initialBody.count) > effectiveCap {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: partURL)
                    throw LocalSyncError.responseTooLarge("File \(entry.name) initial body exceeds expected \(effectiveCap) bytes")
                }
                try handle.write(contentsOf: initialBody)
                writtenBytes += Int64(initialBody.count)
            }

            while true {
                if let expectedLength, writtenBytes >= expectedLength {
                    break
                }
                try Task.checkCancellation()
                guard let chunk = try await Self.receiveNWChunk(from: conn, maxLength: LocalSyncConstants.streamChunkSize, timeoutSeconds: timeout) else {
                    break
                }
                if chunk.isEmpty { break }
                let remaining = effectiveCap - writtenBytes
                if Int64(chunk.count) > remaining {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: partURL)
                    throw LocalSyncError.responseTooLarge("File \(entry.name) exceeded expected \(effectiveCap) bytes")
                }
                try handle.write(contentsOf: chunk)
                writtenBytes += Int64(chunk.count)
            }
            if let expectedLength, writtenBytes < expectedLength {
                try? handle.close()
                throw LocalSyncError.httpError(0, "Truncated file stream for \(entry.name) (received \(writtenBytes) of \(expectedLength))")
            }
            try handle.synchronize()
            try handle.close()
            return (statusCode, contentRange, writtenBytes)
        } onCancel: {
            conn.cancel()
        }
    }

    // MARK: - Shared HTTP Validation & Idle-Timed NWConnection I/O

    private static func validateJSONStatus(_ statusCode: Int, data: Data) throws {
        if (300...399).contains(statusCode) {
            throw LocalSyncError.httpError(statusCode, "HTTP redirects are not permitted")
        }
        switch statusCode {
        case 200:
            return
        case 401:
            throw LocalSyncError.unauthorized
        case 429:
            throw LocalSyncError.tooManyAttempts
        case 400:
            let msg = String(data: data, encoding: .utf8) ?? "Bad request"
            throw LocalSyncError.badRequest(msg)
        case 404:
            let msg = String(data: data, encoding: .utf8) ?? "Not found"
            throw LocalSyncError.notFound(msg)
        default:
            let msg = String(data: data, encoding: .utf8) ?? "Error"
            throw LocalSyncError.httpError(statusCode, msg)
        }
    }

    private static func ensureRegularNonSymlinkDirectory(at dir: URL) throws {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: dir.path) {
            if (attrs[.type] as? FileAttributeType) != .typeDirectory {
                try fm.removeItem(at: dir)
            }
        }
        try fm.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let resolvedAttrs = try fm.attributesOfItem(atPath: dir.path)
        guard (resolvedAttrs[.type] as? FileAttributeType) == .typeDirectory else {
            throw LocalSyncError.invalidFileName("Unsafe staging directory \(dir.lastPathComponent)")
        }
    }

    private static func openPartFileNoFollow(at partURL: URL, truncate: Bool) throws -> FileHandle {
        if truncate {
            _ = Darwin.unlink(partURL.path)
            let fd = Darwin.open(partURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                throw LocalSyncError.invalidFileName("Cannot securely create staging file \(partURL.lastPathComponent)")
            }
            var st = stat()
            guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                Darwin.close(fd)
                throw LocalSyncError.invalidFileName("Staging path is not a regular file \(partURL.lastPathComponent)")
            }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            let fd = Darwin.open(partURL.path, O_RDWR | O_NOFOLLOW)
            guard fd >= 0 else {
                throw LocalSyncError.invalidFileName("Cannot securely resume non-regular staging file \(partURL.lastPathComponent)")
            }
            var st = stat()
            guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                Darwin.close(fd)
                throw LocalSyncError.invalidFileName("Resume target is not a regular file \(partURL.lastPathComponent)")
            }
            if st.st_nlink == 1 {
                return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
            // Existing .part shares an inode with another hard link; copy its contents into a
            // fresh private inode before resuming so 206 writes cannot mutate external files.
            let privURL = partURL.deletingLastPathComponent()
                .appendingPathComponent(".\(partURL.lastPathComponent).priv-\(UUID().uuidString)")
            _ = Darwin.unlink(privURL.path)
            let privFd = Darwin.open(privURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard privFd >= 0 else {
                Darwin.close(fd)
                throw LocalSyncError.invalidFileName("Cannot allocate private staging inode for \(partURL.lastPathComponent)")
            }
            do {
                let srcHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                let dstHandle = FileHandle(fileDescriptor: privFd, closeOnDealloc: false)
                while let chunk = try srcHandle.read(upToCount: LocalSyncConstants.streamChunkSize), !chunk.isEmpty {
                    try dstHandle.write(contentsOf: chunk)
                }
                try dstHandle.synchronize()
            } catch {
                Darwin.close(fd)
                Darwin.close(privFd)
                _ = Darwin.unlink(privURL.path)
                throw error
            }
            Darwin.close(fd)
            Darwin.close(privFd)
            guard Darwin.rename(privURL.path, partURL.path) == 0 else {
                _ = Darwin.unlink(privURL.path)
                throw LocalSyncError.invalidFileName("Cannot isolate private staging inode for \(partURL.lastPathComponent)")
            }
            let freshFd = Darwin.open(partURL.path, O_WRONLY | O_NOFOLLOW)
            guard freshFd >= 0 else {
                throw LocalSyncError.invalidFileName("Cannot reopen isolated staging file \(partURL.lastPathComponent)")
            }
            var freshSt = stat()
            guard Darwin.fstat(freshFd, &freshSt) == 0,
                  (freshSt.st_mode & S_IFMT) == S_IFREG,
                  freshSt.st_nlink == 1 else {
                Darwin.close(freshFd)
                throw LocalSyncError.invalidFileName("Isolated staging file link count invalid for \(partURL.lastPathComponent)")
            }
            return FileHandle(fileDescriptor: freshFd, closeOnDealloc: true)
        }
    }

    private static func preparePartFileForResponse(
        statusCode: Int,
        contentRange: String?,
        existingSize: Int64,
        expectedTotalBytes: Int64,
        contentLengthHeader: String?,
        entryName: String,
        partURL: URL
    ) throws {
        if (300...399).contains(statusCode) {
            throw LocalSyncError.httpError(statusCode, "HTTP redirects are not permitted")
        }
        let fm = FileManager.default
        switch statusCode {
        case 200:
            _ = Darwin.unlink(partURL.path)
        case 206:
            guard let attrs = try? fm.attributesOfItem(atPath: partURL.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular else {
                try? fm.removeItem(at: partURL)
                throw LocalSyncError.rangeNotSatisfiable
            }
            guard existingSize > 0,
                  let contentRange,
                  let parsedRange = parseContentRange(contentRange),
                  parsedRange.start == existingSize,
                  parsedRange.end >= parsedRange.start,
                  parsedRange.total == expectedTotalBytes,
                  parsedRange.end == expectedTotalBytes - 1 else {
                try? fm.removeItem(at: partURL)
                throw LocalSyncError.rangeNotSatisfiable
            }
            if let rawCL = contentLengthHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawCL.isEmpty,
               let parsedCL = Int64(rawCL),
               parsedCL != (parsedRange.end - parsedRange.start + 1) {
                try? fm.removeItem(at: partURL)
                throw LocalSyncError.rangeNotSatisfiable
            }
        case 401:
            throw LocalSyncError.unauthorized
        case 429:
            throw LocalSyncError.tooManyAttempts
        case 400:
            throw LocalSyncError.badRequest(entryName)
        case 404:
            throw LocalSyncError.notFound(entryName)
        case 416:
            try? fm.removeItem(at: partURL)
            throw LocalSyncError.rangeNotSatisfiable
        default:
            throw LocalSyncError.httpError(statusCode, entryName)
        }
    }

    private static func connectNW(to endpoint: NWEndpoint, pin: String, timeoutSeconds: TimeInterval) async throws -> NWConnection {
        try Task.checkCancellation()
        let params = LocalSyncSecurity.makeTLSParameters(pin: pin)
        let conn = NWConnection(to: endpoint, using: params)
        let queue = DispatchQueue(label: "openefb.local-sync.client-nw", qos: .userInitiated)
        let handlerCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let stateLock = OSAllocatedUnfairLock<(settled: Bool, timer: DispatchSourceTimer?)>(initialState: (false, nil))

                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(0.05, timeoutSeconds))
                timer.setEventHandler {
                    let won = stateLock.withLock { s -> Bool in
                        guard !s.settled else { return false }
                        s.settled = true
                        s.timer = nil
                        return true
                    }
                    if won {
                        conn.cancel()
                        cont.resume(throwing: LocalSyncError.networkTimeout)
                    }
                }
                if stateLock.withLock({ s in guard !s.settled else { return false }; s.timer = timer; return true }) {
                    timer.resume()
                }

                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let won = stateLock.withLock { s -> Bool in
                            guard !s.settled else { return false }
                            s.settled = true
                            s.timer?.cancel()
                            s.timer = nil
                            return true
                        }
                        if won { cont.resume(returning: conn) }
                    case .failed(let error):
                        let won = stateLock.withLock { s -> Bool in
                            guard !s.settled else { return false }
                            s.settled = true
                            s.timer?.cancel()
                            s.timer = nil
                            return true
                        }
                        if won {
                            conn.cancel()
                            if case .tls = error {
                                cont.resume(throwing: LocalSyncError.unauthorized)
                            } else {
                                cont.resume(throwing: LocalSyncError.invalidEndpoint(error.localizedDescription))
                            }
                        }
                    case .waiting(let error):
                        let won = stateLock.withLock { s -> Bool in
                            guard !s.settled else { return false }
                            s.settled = true
                            s.timer?.cancel()
                            s.timer = nil
                            return true
                        }
                        if won {
                            conn.cancel()
                            cont.resume(throwing: LocalSyncError.invalidEndpoint("Peer endpoint unavailable: \(error.localizedDescription)"))
                        }
                    case .cancelled:
                        let won = stateLock.withLock { s -> Bool in
                            guard !s.settled else { return false }
                            s.settled = true
                            s.timer?.cancel()
                            s.timer = nil
                            return true
                        }
                        if won {
                            if handlerCancelled.withLock({ $0 }) || Task.isCancelled {
                                cont.resume(throwing: CancellationError())
                            } else {
                                cont.resume(throwing: LocalSyncError.invalidEndpoint("Connection cancelled"))
                            }
                        }
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        } onCancel: {
            handlerCancelled.withLock { $0 = true }
            conn.cancel()
        }
    }

    private static func sendHTTPGet(
        connection: NWConnection,
        path: String,
        pin: String,
        rangeHeader: String?,
        timeoutSeconds: TimeInterval
    ) async throws {
        var lines = [
            "GET \(path) HTTP/1.1",
            "Host: openefb.local",
            "\(LocalSyncConstants.pinHeader): \(LocalSyncSecurity.normalizePairingSecret(pin))",
            "Connection: close"
        ]
        if let rangeHeader {
            lines.append("Range: \(rangeHeader)")
        }
        lines.append("")
        lines.append("")
        let requestData = Data(lines.joined(separator: "\r\n").utf8)
        let queue = DispatchQueue(label: "openefb.local-sync.send-timer")

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let lock = OSAllocatedUnfairLock<(settled: Bool, timer: DispatchSourceTimer?)>(initialState: (false, nil))
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(0.05, timeoutSeconds))
                timer.setEventHandler {
                    let won = lock.withLock { s -> Bool in
                        guard !s.settled else { return false }
                        s.settled = true
                        s.timer = nil
                        return true
                    }
                    if won {
                        connection.cancel()
                        cont.resume(throwing: LocalSyncError.networkTimeout)
                    }
                }
                if lock.withLock({ s in guard !s.settled else { return false }; s.timer = timer; return true }) {
                    timer.resume()
                }

                connection.send(content: requestData, completion: .contentProcessed { error in
                    let won = lock.withLock { s -> Bool in
                        guard !s.settled else { return false }
                        s.settled = true
                        s.timer?.cancel()
                        s.timer = nil
                        return true
                    }
                    guard won else { return }
                    if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if let error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume()
                    }
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func receiveNWChunk(
        from connection: NWConnection,
        maxLength: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> Data? {
        try Task.checkCancellation()
        let queue = DispatchQueue(label: "openefb.local-sync.recv-timer")
        let handlerCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let lock = OSAllocatedUnfairLock<(settled: Bool, timer: DispatchSourceTimer?)>(initialState: (false, nil))
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(0.05, timeoutSeconds))
                timer.setEventHandler {
                    let won = lock.withLock { s -> Bool in
                        guard !s.settled else { return false }
                        s.settled = true
                        s.timer = nil
                        return true
                    }
                    if won {
                        connection.cancel()
                        cont.resume(throwing: LocalSyncError.networkTimeout)
                    }
                }
                if lock.withLock({ s in guard !s.settled else { return false }; s.timer = timer; return true }) {
                    timer.resume()
                }

                connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, isComplete, error in
                    let won = lock.withLock { s -> Bool in
                        guard !s.settled else { return false }
                        s.settled = true
                        s.timer?.cancel()
                        s.timer = nil
                        return true
                    }
                    guard won else { return }
                    if handlerCancelled.withLock({ $0 }) || Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    if let data, !data.isEmpty {
                        cont.resume(returning: data)
                        return
                    }
                    if isComplete {
                        cont.resume(returning: nil)
                        return
                    }
                    cont.resume(returning: Data())
                }
            }
        } onCancel: {
            handlerCancelled.withLock { $0 = true }
            connection.cancel()
        }
    }

    private static func readHTTPHeaderAndRemainder(
        from connection: NWConnection,
        timeoutSeconds: TimeInterval
    ) async throws -> (statusCode: Int, headers: [String: String], bodyPrefix: Data) {
        var buffer = Data()
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])

        while true {
            guard let chunk = try await receiveNWChunk(from: connection, maxLength: 8192, timeoutSeconds: timeoutSeconds),
                  !chunk.isEmpty else {
                try Task.checkCancellation()
                throw LocalSyncError.httpError(0, "Unexpected EOF before HTTP headers")
            }
            buffer.append(chunk)
            if let range = buffer.range(of: delimiter) {
                guard range.lowerBound <= LocalSyncConstants.maxResponseHeaderBytes else {
                    throw LocalSyncError.responseTooLarge("HTTP response headers exceeded \(LocalSyncConstants.maxResponseHeaderBytes) bytes")
                }
                let headerData = buffer.subdata(in: 0..<range.lowerBound)
                let bodyPrefix = buffer.subdata(in: range.upperBound..<buffer.count)
                guard let text = String(data: headerData, encoding: .utf8) else {
                    throw LocalSyncError.httpError(0, "Invalid HTTP header encoding")
                }
                let lines = text.components(separatedBy: "\r\n")
                guard let statusLine = lines.first else {
                    throw LocalSyncError.httpError(0, "Empty HTTP status line")
                }
                let parts = statusLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2, let code = Int(parts[1]) else {
                    throw LocalSyncError.httpError(0, "Malformed HTTP status line: \(statusLine)")
                }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if k == "content-length" && headers["content-length"] != nil {
                        throw LocalSyncError.httpError(code, "Conflicting duplicate Content-Length headers")
                    }
                    if k == "transfer-encoding" {
                        throw LocalSyncError.httpError(code, "Unsupported Transfer-Encoding header")
                    }
                    headers[k] = v
                }
                return (code, headers, bodyPrefix)
            }
            if buffer.count > LocalSyncConstants.maxResponseHeaderBytes + delimiter.count {
                throw LocalSyncError.responseTooLarge("HTTP response headers exceeded \(LocalSyncConstants.maxResponseHeaderBytes) bytes")
            }
        }
    }

    private static func parseValidatedContentLength(
        _ rawHeader: String?,
        statusCode: Int,
        maxAllowed: Int64?
    ) throws -> Int64? {
        guard let rawHeader = rawHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHeader.isEmpty else {
            return nil
        }
        guard let parsed = Int64(rawHeader), parsed >= 0 else {
            throw LocalSyncError.httpError(statusCode, "Invalid Content-Length header: \(rawHeader)")
        }
        if let maxAllowed, parsed > maxAllowed {
            throw LocalSyncError.responseTooLarge("Response Content-Length (\(parsed)) exceeds maximum allowed (\(maxAllowed))")
        }
        return parsed
    }

    private static func nwHTTPFetchData(
        endpoint: NWEndpoint,
        path: String,
        pin: String,
        ioTimeoutSeconds: TimeInterval,
        maxMetadataBytes: Int
    ) async throws -> (statusCode: Int, body: Data) {
        let conn = try await connectNW(to: endpoint, pin: pin, timeoutSeconds: ioTimeoutSeconds)
        defer { conn.cancel() }

        return try await withTaskCancellationHandler {
            try await sendHTTPGet(connection: conn, path: path, pin: pin, rangeHeader: nil, timeoutSeconds: ioTimeoutSeconds)
            let (statusCode, headers, initialBody) = try await readHTTPHeaderAndRemainder(from: conn, timeoutSeconds: ioTimeoutSeconds)
            let maxAllowed64 = Int64(maxMetadataBytes)
            let expectedLength = try parseValidatedContentLength(
                headers["content-length"],
                statusCode: statusCode,
                maxAllowed: maxAllowed64
            )

            var body = initialBody
            if body.count > maxMetadataBytes {
                throw LocalSyncError.responseTooLarge("Metadata response exceeded maximum allowed size (\(maxMetadataBytes))")
            }

            while expectedLength == nil || Int64(body.count) < expectedLength! {
                try Task.checkCancellation()
                guard let chunk = try await receiveNWChunk(from: conn, maxLength: 65_536, timeoutSeconds: ioTimeoutSeconds),
                      !chunk.isEmpty else {
                    break
                }
                guard body.count + chunk.count <= maxMetadataBytes else {
                    throw LocalSyncError.responseTooLarge("Metadata response exceeded maximum allowed size (\(maxMetadataBytes))")
                }
                body.append(chunk)
            }
            if let expectedLength {
                guard Int64(body.count) >= expectedLength else {
                    throw LocalSyncError.httpError(0, "Truncated HTTP metadata response (expected \(expectedLength), got \(body.count))")
                }
                let cappedCount = Int(expectedLength)
                if body.count > cappedCount {
                    body = body.prefix(cappedCount)
                }
            }
            return (statusCode, body)
        } onCancel: {
            conn.cancel()
        }
    }

    private static func parseContentRange(_ header: String) -> (start: Int64, end: Int64, total: Int64)? {
        let parts = header.trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let slashParts = parts[1].split(separator: "/")
        guard slashParts.count == 2,
              let total = Int64(slashParts[1]) else {
            return nil
        }
        let rangeParts = slashParts[0].split(separator: "-")
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0]),
              let end = Int64(rangeParts[1]) else {
            return nil
        }
        return (start, end, total)
    }
}
