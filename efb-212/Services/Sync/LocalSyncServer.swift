//
//  LocalSyncServer.swift
//  efb-212
//
//  Read-only HTTP/1.1 + Bonjour (_openefb-rec._tcp) server on NWListener
//  with includePeerToPeer enabled. Serves ONLY sealed Capture Bundle v1 sessions
//  and sealed inventory files using 4-digit X-OpenEFB-Pin auth, path-traversal
//  defense, and 64 KB Range streaming.
//

import Foundation
import Network
import os

actor LocalSyncServer {

    nonisolated enum PINCheckResult: Sendable {
        case authorized
        case unauthorized
        case lockedOut
    }

    private let bundlesRootURL: URL
    private let configuredPIN: String?
    private var activePIN: String
    private let serviceName: String
    private let advertiseBonjour: Bool
    private let maxFailedPINAttempts: Int
    private let maxConcurrentConnections: Int
    private let headerReadTimeoutSeconds: TimeInterval
    private let isFlightShareable: @Sendable (UUID) async -> Bool
    private let onWaitingForDestinationLock: (@Sendable () -> Void)?
    private let onHTTPRequestPath: (@Sendable (String) -> Void)?
    private let queue = DispatchQueue(label: "openefb.local-sync.server", qos: .userInitiated)
    private let logger = Logger(subsystem: "com.openefb.efb-212", category: "LocalSyncServer")

    private var listener: NWListener?
    private var activeConnections: [UUID: NWConnection] = [:]
    private var currentSessionID: UUID = UUID()
    private var inFlightStartTask: Task<UInt16, Error>?
    private var pendingStartupID: UUID?
    private var pendingStartupLock: OSAllocatedUnfairLock<(result: Result<UInt16, Error>?, continuation: CheckedContinuation<UInt16, Error>?)>?
    private var failedPINAttempts: Int = 0
    private(set) var listeningPort: UInt16 = 0
    private(set) var activeTransferCount: Int = 0
    private(set) var isRunning: Bool = false

    var failedPINAttemptCount: Int { failedPINAttempts }
    var activeConnectionCount: Int { activeConnections.count }
    var currentSessionIDForTesting: UUID { currentSessionID }
    var hasInFlightStart: Bool { inFlightStartTask != nil }

    /// Test hooks for deterministic startup concurrency testing.
    var onBeforeBonjourScanHook: (@Sendable () async -> Void)?
    var beforeListenerStartHook: (@Sendable () async -> Void)?
    var onDidInstallStartupContinuationHook: (@Sendable () -> Void)?

    func setOnBeforeBonjourScanHook(_ hook: (@Sendable () async -> Void)?) {
        onBeforeBonjourScanHook = hook
    }

    func setBeforeListenerStartHook(_ hook: (@Sendable () async -> Void)?) {
        beforeListenerStartHook = hook
    }

    func setOnDidInstallStartupContinuationHook(_ hook: (@Sendable () -> Void)?) {
        onDidInstallStartupContinuationHook = hook
    }

    var deferListenerStartForTesting: (@Sendable (@escaping @Sendable () -> Void) -> Void)?

    func setDeferListenerStartForTesting(_ hook: (@Sendable (@escaping @Sendable () -> Void) -> Void)?) {
        deferListenerStartForTesting = hook
    }

    init(
        bundlesRootURL: URL = FlightBundleReader.defaultBundlesDirectory(),
        pin: String? = nil,
        serviceName: String = "OpenEFB Recorder",
        advertiseBonjour: Bool = true,
        maxFailedPINAttempts: Int = 5,
        maxConcurrentConnections: Int = 32,
        headerReadTimeoutSeconds: TimeInterval = 15,
        isFlightShareable: @escaping @Sendable (UUID) async -> Bool,
        onWaitingForDestinationLock: (@Sendable () -> Void)? = nil,
        onHTTPRequestPath: (@Sendable (String) -> Void)? = nil
    ) {
        self.bundlesRootURL = bundlesRootURL
        self.configuredPIN = pin
        self.activePIN = pin ?? LocalSyncSecurity.generatePairingSecret()
        self.serviceName = serviceName
        self.advertiseBonjour = advertiseBonjour
        self.maxFailedPINAttempts = max(1, maxFailedPINAttempts)
        self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        self.headerReadTimeoutSeconds = max(0.05, headerReadTimeoutSeconds)
        self.isFlightShareable = isFlightShareable
        self.onWaitingForDestinationLock = onWaitingForDestinationLock
        self.onHTTPRequestPath = onHTTPRequestPath
    }

    func checkAndRecordPIN(_ providedPIN: String, sessionID: UUID? = nil) -> PINCheckResult {
        if let sessionID {
            guard self.isRunning, self.currentSessionID == sessionID else {
                return .unauthorized
            }
        }
        if failedPINAttempts >= maxFailedPINAttempts {
            return .lockedOut
        }
        let normalizedProvided = LocalSyncSecurity.normalizePairingSecret(providedPIN)
        let normalizedExpected = LocalSyncSecurity.normalizePairingSecret(activePIN)
        if LocalSyncSecurity.constantTimeEqual(normalizedProvided, normalizedExpected) {
            failedPINAttempts = 0
            return .authorized
        }
        failedPINAttempts += 1
        if failedPINAttempts >= maxFailedPINAttempts {
            logger.warning("LocalSyncServer PIN locked after \(self.failedPINAttempts) failed attempts")
        }
        return .unauthorized
    }

    var currentPIN: String { activePIN }

    @discardableResult
    func start(port: UInt16 = 0) async throws -> UInt16 {
        if isRunning, listeningPort > 0 {
            return listeningPort
        }
        if let existingTask = inFlightStartTask {
            return try await existingTask.value
        }

        let startupID = UUID()
        let readyLock = OSAllocatedUnfairLock<(result: Result<UInt16, Error>?, continuation: CheckedContinuation<UInt16, Error>?)>(
            initialState: (nil, nil)
        )
        self.pendingStartupID = startupID
        self.pendingStartupLock = readyLock

        let task = Task<UInt16, Error> {
            try await self.runStart(port: port, startupID: startupID, readyLock: readyLock)
        }
        self.inFlightStartTask = task
        return try await task.value
    }

    private func clearStartupStateIfOwned(_ startupID: UUID) {
        guard self.pendingStartupID == startupID else { return }
        self.pendingStartupID = nil
        self.pendingStartupLock = nil
        self.inFlightStartTask = nil
    }

    private func runStart(
        port: UInt16,
        startupID: UUID,
        readyLock: OSAllocatedUnfairLock<(result: Result<UInt16, Error>?, continuation: CheckedContinuation<UInt16, Error>?)>
    ) async throws -> UInt16 {
        defer {
            clearStartupStateIfOwned(startupID)
        }

        let sessionID = UUID()
        self.currentSessionID = sessionID
        activePIN = configuredPIN ?? LocalSyncSecurity.generatePairingSecret()

        let params = LocalSyncSecurity.makeTLSParameters(pin: activePIN)
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        let newListener = try NWListener(using: params, on: nwPort)

        if advertiseBonjour {
            if let scanHook = onBeforeBonjourScanHook {
                await scanHook()
            }
            guard self.pendingStartupID == startupID else {
                throw LocalSyncError.serverFailed("Server stopped during startup")
            }
            let bundleCount = (try? await listSealedBundles().count) ?? 0
            guard self.pendingStartupID == startupID else {
                throw LocalSyncError.serverFailed("Server stopped during startup")
            }
            let txt = NWTXTRecord([
                "ver": "\(LocalSyncConstants.schemaVersion)",
                "bundles": "\(bundleCount)"
            ])
            newListener.service = NWListener.Service(
                name: serviceName,
                type: LocalSyncConstants.serviceType,
                domain: LocalSyncConstants.bonjourDomain,
                txtRecord: txt
            )
        }

        @Sendable func resolveStartup(_ result: Result<UInt16, Error>) {
            let cont = readyLock.withLock { s -> CheckedContinuation<UInt16, Error>? in
                guard s.result == nil else { return nil }
                s.result = result
                let c = s.continuation
                s.continuation = nil
                return c
            }
            cont?.resume(with: result)
        }

        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            switch state {
            case .ready:
                let boundPort = newListener?.port?.rawValue ?? 0
                if boundPort > 0 {
                    resolveStartup(.success(boundPort))
                } else {
                    resolveStartup(.failure(LocalSyncError.serverFailed("Bound port is zero")))
                }
            case .failed(let error):
                resolveStartup(.failure(LocalSyncError.serverFailed(error.localizedDescription)))
                Task { await self?.handleListenerFailure(for: newListener) }
            case .cancelled:
                resolveStartup(.failure(LocalSyncError.serverFailed("Listener cancelled before ready")))
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self, weak newListener] conn in
            Task { await self?.acceptConnection(conn, from: newListener) }
        }

        self.listener = newListener
        if let beforeHook = beforeListenerStartHook {
            await beforeHook()
        }

        // If stop() ran during beforeListenerStartHook, fail cleanly without calling start() on cancelled listener
        guard self.pendingStartupID == startupID, self.listener === newListener else {
            resolveStartup(.failure(LocalSyncError.serverFailed("Server stopped during startup")))
            throw LocalSyncError.serverFailed("Server stopped during startup")
        }

        let startBlock: @Sendable () -> Void = { [queue] in
            newListener.start(queue: queue)
        }
        if let deferHook = deferListenerStartForTesting {
            deferHook(startBlock)
        } else {
            startBlock()
        }

        let installedHook = onDidInstallStartupContinuationHook
        let boundPort = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let existingResult = readyLock.withLock { s -> Result<UInt16, Error>? in
                if let existing = s.result {
                    return existing
                }
                s.continuation = cont
                return nil
            }
            if let existingResult {
                cont.resume(with: existingResult)
            } else {
                installedHook?()
            }
        }

        guard self.pendingStartupID == startupID, self.listener === newListener else {
            throw LocalSyncError.serverFailed("Server stopped before start completed")
        }

        self.listeningPort = boundPort
        self.isRunning = true
        logger.info("LocalSyncServer listening on port \(boundPort)")
        return boundPort
    }

    func stop() {
        teardownActiveSession()
    }

    private func teardownActiveSession() {
        // Rotate session identity BEFORE settling and cancelling so delayed callbacks from prior session are ignored
        currentSessionID = UUID()
        // Settle any awaiting start() continuation BEFORE detaching callbacks and cancelling listener
        pendingStartupID = nil
        if let startupLock = pendingStartupLock {
            let stopFailure = Result<UInt16, Error>.failure(LocalSyncError.serverFailed("Server stopped before ready"))
            let pendingCont = startupLock.withLock { s -> CheckedContinuation<UInt16, Error>? in
                guard s.result == nil else { return nil }
                s.result = stopFailure
                let c = s.continuation
                s.continuation = nil
                return c
            }
            pendingCont?.resume(with: stopFailure)
            pendingStartupLock = nil
        }
        inFlightStartTask?.cancel()
        inFlightStartTask = nil

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for (_, conn) in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()
        listeningPort = 0
        isRunning = false
        activeTransferCount = 0
        failedPINAttempts = 0
    }

    func refreshBonjourTXTRecord() async {
        guard advertiseBonjour, let listener else { return }
        let count = (try? await listSealedBundles().count) ?? 0
        listener.service = NWListener.Service(
            name: serviceName,
            type: LocalSyncConstants.serviceType,
            domain: LocalSyncConstants.bonjourDomain,
            txtRecord: NWTXTRecord([
                "ver": "\(LocalSyncConstants.schemaVersion)",
                "bundles": "\(count)"
            ])
        )
    }

    func simulateListenerFailureForTesting() {
        handleListenerFailure(for: listener)
    }

    func handleListenerFailure(for sourceListener: NWListener?) {
        guard let sourceListener, self.listener === sourceListener else { return }
        teardownActiveSession()
    }

    func recordFailedPINAttempt(sessionID: UUID) {
        guard self.currentSessionID == sessionID, self.isRunning else { return }
        failedPINAttempts += 1
        if failedPINAttempts >= maxFailedPINAttempts {
            logger.warning("LocalSyncServer locked out after \(self.failedPINAttempts) failed PIN/TLS attempts")
        }
    }

    func acceptConnection(_ connection: NWConnection, from sourceListener: NWListener?) {
        guard let sourceListener,
              self.listener === sourceListener,
              self.isRunning,
              failedPINAttempts < maxFailedPINAttempts,
              activeConnections.count < maxConcurrentConnections else {
            connection.cancel()
            return
        }
        let connID = UUID()
        let sessionID = self.currentSessionID
        activeConnections[connID] = connection
        let reachedReady = OSAllocatedUnfairLock<Bool>(initialState: false)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                reachedReady.withLock { $0 = true }
            case .failed:
                let didHandshake = reachedReady.withLock { $0 }
                Task {
                    if !didHandshake {
                        await self?.recordFailedPINAttempt(sessionID: sessionID)
                    }
                    await self?.removeConnection(connID, sessionID: sessionID)
                }
            case .cancelled:
                Task { await self?.removeConnection(connID, sessionID: sessionID) }
            default:
                break
            }
        }
        connection.start(queue: queue)

        let rootURL = bundlesRootURL
        let serverQueue = queue
        let shareGate = isFlightShareable
        let headerTimeout = headerReadTimeoutSeconds
        let lockWaitHook = onWaitingForDestinationLock
        let reqHook = onHTTPRequestPath
        let serverLogger = logger
        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                Task { await self?.removeConnection(connID, sessionID: sessionID) }
            }
            await self?.incrementTransfers(sessionID: sessionID)
            defer {
                Task { await self?.decrementTransfers(sessionID: sessionID) }
            }
            guard let self else {
                connection.cancel()
                return
            }
            await Self.serveSingleHTTPRequest(
                connection: connection,
                queue: serverQueue,
                bundlesRootURL: rootURL,
                headerTimeoutSeconds: headerTimeout,
                logger: serverLogger,
                pinValidator: { provided in
                    await self.checkAndRecordPIN(provided, sessionID: sessionID)
                },
                isFlightShareable: shareGate,
                onWaitingForDestinationLock: lockWaitHook,
                onHTTPRequestPath: reqHook
            )
        }
    }

    private func removeConnection(_ id: UUID, sessionID: UUID) {
        guard self.currentSessionID == sessionID else { return }
        activeConnections.removeValue(forKey: id)
    }

    func incrementTransfers(sessionID: UUID) {
        guard self.currentSessionID == sessionID, self.isRunning else { return }
        activeTransferCount += 1
    }

    func decrementTransfers(sessionID: UUID) {
        guard self.currentSessionID == sessionID, self.isRunning else { return }
        activeTransferCount = max(0, activeTransferCount - 1)
    }

    // MARK: - Bundle Inventory

    private func listSealedBundles() async throws -> [LocalSyncBundleSummary] {
        try await Self.scanSealedBundles(at: bundlesRootURL, isFlightShareable: isFlightShareable)
    }

    private nonisolated static func scanSealedBundles(
        at rootURL: URL,
        isFlightShareable: @Sendable (UUID) async -> Bool
    ) async throws -> [LocalSyncBundleSummary] {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            return []
        }
        let dirs = try fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var items: [LocalSyncBundleSummary] = []
        for dir in dirs {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let summary: LocalSyncBundleSummary? = try? await AsyncDestinationLock.shared.withLock(for: dir) {
                let loadedOpt: LoadedFlightBundle? = BundleDestinationCoordinator.shared.withLock(for: dir) {
                    guard let loaded = try? FlightBundleReader.read(bundleURL: dir, verifyChecksums: false),
                          loaded.manifest.sealed else {
                        return nil
                    }
                    return loaded
                }
                guard let loaded = loadedOpt else { return nil }
                guard await isFlightShareable(loaded.manifest.flightID) else {
                    return nil
                }
                return LocalSyncBundleSummary(
                    flightID: loaded.manifest.flightID,
                    sessionID: loaded.manifest.sessionID,
                    source: loaded.manifest.source,
                    startedAtUTC: loaded.manifest.startedAtUTC,
                    endedAtUTC: loaded.manifest.endedAtUTC,
                    hasGPS: loaded.manifest.hasGPS,
                    aircraftTail: loaded.manifest.aircraftTail,
                    chunkCount: loaded.chunks.count,
                    totalAudioDurationSeconds: loaded.totalAudioDurationSeconds,
                    totalBytes: loaded.totalBytes
                )
            }
            if let summary {
                items.append(summary)
            }
        }
        return items.sorted { $0.startedAtUTC > $1.startedAtUTC }
    }

    // Strict allowlist of filenames belonging to a sealed Capture Bundle v1 directory
    private nonisolated static func isInventoryMember(_ fileName: String, in loaded: LoadedFlightBundle) -> Bool {
        loaded.files.contains { $0.name == fileName }
    }

    // MARK: - HTTP Request Parsing & Streaming Handler

    private nonisolated static func serveSingleHTTPRequest(
        connection: NWConnection,
        queue: DispatchQueue,
        bundlesRootURL: URL,
        headerTimeoutSeconds: TimeInterval,
        logger: Logger,
        pinValidator: @Sendable (String) async -> PINCheckResult,
        isFlightShareable: @Sendable (UUID) async -> Bool,
        onWaitingForDestinationLock: (@Sendable () -> Void)? = nil,
        onHTTPRequestPath: (@Sendable (String) -> Void)? = nil
    ) async {
        defer { connection.cancel() }
        do {
            guard let request = try await readHTTPRequest(
                from: connection,
                queue: queue,
                timeoutSeconds: headerTimeoutSeconds
            ) else {
                connection.cancel()
                return
            }

            guard request.method == "GET" else {
                try await sendTextResponse(
                    connection: connection,
                    statusCode: 405,
                    statusText: "Method Not Allowed",
                    extraHeaders: ["Allow": "GET"],
                    body: "Method Not Allowed\n"
                )
                return
            }

            let providedPIN = request.headers[LocalSyncConstants.pinHeader.lowercased()] ?? ""
            switch await pinValidator(providedPIN) {
            case .authorized:
                break
            case .unauthorized:
                try await sendJSONError(
                    connection: connection,
                    statusCode: 401,
                    statusText: "Unauthorized",
                    message: "Missing or invalid X-OpenEFB-Pin"
                )
                return
            case .lockedOut:
                try await sendJSONError(
                    connection: connection,
                    statusCode: 429,
                    statusText: "Too Many Requests",
                    message: "Too many failed PIN attempts; restart share host for a new PIN"
                )
                return
            }

            let pathOnly = request.rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
                .first
                .map(String.init) ?? "/"

            onHTTPRequestPath?(pathOnly)

            if pathOnly == "/v1/health" {
                let bundles = try await scanSealedBundles(at: bundlesRootURL, isFlightShareable: isFlightShareable)
                let health = LocalSyncHealthResponse(
                    ok: true,
                    schemaVersion: LocalSyncConstants.schemaVersion,
                    bundleCount: bundles.count
                )
                try await sendJSONResponse(connection: connection, value: health)
                return
            }

            if pathOnly == "/v1/bundles" {
                let bundles = try await scanSealedBundles(at: bundlesRootURL, isFlightShareable: isFlightShareable)
                try await sendJSONResponse(connection: connection, value: bundles)
                return
            }

            // Route: /v1/bundles/<id>/manifest or /v1/bundles/<id>/files/<name>
            let rawSegments = pathOnly.split(separator: "/", omittingEmptySubsequences: false)
            guard rawSegments.count >= 5,
                  rawSegments[0] == "",
                  rawSegments[1] == "v1",
                  rawSegments[2] == "bundles" else {
                try await sendJSONError(connection: connection, statusCode: 404, statusText: "Not Found", message: "Unknown route")
                return
            }

            let rawSessionID = String(rawSegments[3])
            guard LocalSyncSecurity.isSafeRawURISegment(rawSessionID),
                  let sessionID = rawSessionID.removingPercentEncoding else {
                try await sendJSONError(connection: connection, statusCode: 400, statusText: "Bad Request", message: "Unsafe session identifier")
                return
            }

            let bundleURL = bundlesRootURL.appendingPathComponent(sessionID, isDirectory: true)
            let rootResolved = bundlesRootURL.resolvingSymlinksInPath()
            let bundleResolved = bundleURL.resolvingSymlinksInPath()
            guard bundleResolved.path.hasPrefix(rootResolved.path + "/") else {
                try await sendJSONError(connection: connection, statusCode: 400, statusText: "Bad Request", message: "Path escapes bundles root")
                return
            }

            if rawSegments.count == 5 && rawSegments[4] == "manifest" {
                enum ManifestServeOutcome: Sendable {
                    case notFound(String)
                    case forbidden(String)
                    case ok(LocalSyncManifestPayload)
                }
                let outcome: ManifestServeOutcome = try await AsyncDestinationLock.shared.withLock(for: bundleResolved, onWaiting: onWaitingForDestinationLock) {
                    enum LockRead {
                        case notFound(String)
                        case loaded(LoadedFlightBundle)
                    }
                    let readResult: LockRead = try BundleDestinationCoordinator.shared.withLock(for: bundleResolved) {
                        var isDir: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: bundleResolved.path, isDirectory: &isDir), isDir.boolValue else {
                            return .notFound("Bundle not found")
                        }
                        let loaded = try FlightBundleReader.read(bundleURL: bundleResolved, verifyChecksums: true)
                        guard loaded.manifest.sealed else {
                            return .notFound("Bundle is not sealed")
                        }
                        return .loaded(loaded)
                    }
                    switch readResult {
                    case .notFound(let msg):
                        return .notFound(msg)
                    case .loaded(let loaded):
                        if await !isFlightShareable(loaded.manifest.flightID) {
                            return .forbidden("Flight is quarantined pending recovery")
                        }
                        return .ok(LocalSyncManifestPayload(manifest: loaded.manifest, files: loaded.files))
                    }
                }
                switch outcome {
                case .notFound(let msg):
                    try await sendJSONError(connection: connection, statusCode: 404, statusText: "Not Found", message: msg)
                case .forbidden(let msg):
                    try await sendJSONError(connection: connection, statusCode: 403, statusText: "Forbidden", message: msg)
                case .ok(let payload):
                    try await sendJSONResponse(connection: connection, value: payload)
                }
                return
            }

            if rawSegments.count == 6 && rawSegments[4] == "files" {
                let rawFileName = String(rawSegments[5])
                guard LocalSyncSecurity.isSafeRawURISegment(rawFileName),
                      let fileName = rawFileName.removingPercentEncoding else {
                    try await sendJSONError(connection: connection, statusCode: 400, statusText: "Bad Request", message: "Unsafe filename")
                    return
                }

                let targetURL = bundleResolved.appendingPathComponent(fileName)
                let targetResolved = targetURL.resolvingSymlinksInPath()
                guard targetResolved.path.hasPrefix(bundleResolved.path + "/") else {
                    try await sendJSONError(connection: connection, statusCode: 400, statusText: "Bad Request", message: "Symlink escapes bundle directory")
                    return
                }

                enum FileServeOutcome: Sendable {
                    case notFound(String)
                    case forbidden(String)
                    case integrityFailure(String)
                    case ok(snapshotURL: URL)
                }
                let outcome: FileServeOutcome = try await AsyncDestinationLock.shared.withLock(for: bundleResolved, onWaiting: onWaitingForDestinationLock) {
                    enum LockCheck {
                        case notFound(String)
                        case candidate(UUID, URL, BundleFileEntry)
                    }
                    let check: LockCheck = try BundleDestinationCoordinator.shared.withLock(for: bundleResolved) {
                        var isDir: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: bundleResolved.path, isDirectory: &isDir), isDir.boolValue else {
                            return .notFound("Bundle not found")
                        }
                        let loaded: LoadedFlightBundle
                        do {
                            loaded = try FlightBundleReader.read(bundleURL: bundleResolved, verifyChecksums: true)
                        } catch let bundleErr as FlightBundleError {
                            if case .checksumMismatch = bundleErr {
                                return .notFound("__INTEGRITY__:\(bundleErr.localizedDescription)")
                            }
                            throw bundleErr
                        }
                        guard loaded.manifest.sealed else {
                            return .notFound("Bundle is not sealed")
                        }
                        guard let entry = loaded.files.first(where: { $0.name == fileName }) else {
                            return .notFound("File not in sealed inventory")
                        }
                        var targetIsDir: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: targetResolved.path, isDirectory: &targetIsDir), !targetIsDir.boolValue else {
                            return .notFound("File not found")
                        }
                        return .candidate(loaded.manifest.flightID, targetResolved, entry)
                    }
                    switch check {
                    case .notFound(let msg):
                        if msg.hasPrefix("__INTEGRITY__:") {
                            return .integrityFailure(String(msg.dropFirst("__INTEGRITY__:".count)))
                        }
                        return .notFound(msg)
                    case .candidate(let flightID, let sourceFileURL, let entry):
                        if await !isFlightShareable(flightID) {
                            return .forbidden("Flight is quarantined pending recovery")
                        }
                        let snapshotURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent(".openefb-sync-snap-\(UUID().uuidString)-\(fileName)")
                        try? FileManager.default.removeItem(at: snapshotURL)
                        do {
                            try BundleDestinationCoordinator.shared.withLock(for: bundleResolved) {
                                try FileManager.default.copyItem(at: sourceFileURL, to: snapshotURL)
                            }
                            let attrs = try FileManager.default.attributesOfItem(atPath: snapshotURL.path)
                            let actualBytes = (attrs[.size] as? NSNumber)?.int64Value ?? -1
                            let actualSHA = try BundleFormatting.sha256Hex(fileURL: snapshotURL).lowercased()
                            guard actualBytes == entry.bytes, actualSHA == entry.sha256.lowercased() else {
                                try? FileManager.default.removeItem(at: snapshotURL)
                                return .integrityFailure("Sealed inventory checksum verification failed for \(fileName)")
                            }
                            return .ok(snapshotURL: snapshotURL)
                        } catch {
                            try? FileManager.default.removeItem(at: snapshotURL)
                            throw error
                        }
                    }
                }
                switch outcome {
                case .notFound(let msg):
                    try await sendJSONError(connection: connection, statusCode: 404, statusText: "Not Found", message: msg)
                case .forbidden(let msg):
                    try await sendJSONError(connection: connection, statusCode: 403, statusText: "Forbidden", message: msg)
                case .integrityFailure(let msg):
                    try await sendJSONError(connection: connection, statusCode: 500, statusText: "Internal Server Error", message: msg)
                case .ok(let snapshotURL):
                    defer { try? FileManager.default.removeItem(at: snapshotURL) }
                    try await streamFileResponse(
                        connection: connection,
                        fileURL: snapshotURL,
                        logger: logger,
                        rangeHeader: request.headers["range"]
                    )
                }
                return
            }

            if rawSegments.count > 6 && rawSegments[4] == "files" {
                try await sendJSONError(connection: connection, statusCode: 400, statusText: "Bad Request", message: "Nested file paths are not allowed")
                return
            }

            try await sendJSONError(connection: connection, statusCode: 404, statusText: "Not Found", message: "Unknown bundle route")
        } catch {
            try? await sendJSONError(
                connection: connection,
                statusCode: 500,
                statusText: "Internal Server Error",
                message: error.localizedDescription
            )
            connection.cancel()
        }
    }

    private nonisolated struct ParsedHTTPRequest: Sendable {
        let method: String
        let rawTarget: String
        let headers: [String: String]
    }

    private nonisolated static func receiveHeaderChunk(
        from connection: NWConnection,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval
    ) async throws -> Data? {
        try Task.checkCancellation()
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

                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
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

    private nonisolated static func readHTTPRequest(
        from connection: NWConnection,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval
    ) async throws -> ParsedHTTPRequest? {
        var buffer = Data()
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let deadline = ContinuousClock.now + .milliseconds(Int64(max(0.05, timeoutSeconds) * 1000))

        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let remainingSeconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
            guard remainingSeconds > 0 else {
                connection.cancel()
                throw LocalSyncError.networkTimeout
            }
            let chunk: Data? = try await receiveHeaderChunk(
                from: connection,
                queue: queue,
                timeoutSeconds: remainingSeconds
            )

            guard let chunk else { return nil }
            if chunk.isEmpty { return nil }
            buffer.append(chunk)
            if buffer.count > LocalSyncConstants.maxRequestHeaderBytes {
                try await sendJSONError(
                    connection: connection,
                    statusCode: 400,
                    statusText: "Bad Request",
                    message: "Request header exceeds limit"
                )
                return nil
            }

            if let range = buffer.range(of: delimiter) {
                let headerData = buffer.subdata(in: 0..<range.lowerBound)
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    try await sendJSONError(
                        connection: connection,
                        statusCode: 400,
                        statusText: "Bad Request",
                        message: "Non-UTF8 request headers"
                    )
                    return nil
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else { return nil }
                let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else { return nil }

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                }

                return ParsedHTTPRequest(
                    method: String(parts[0]).uppercased(),
                    rawTarget: String(parts[1]),
                    headers: headers
                )
            }
        }
    }

    private nonisolated enum ByteRangeParseResult {
        case full(Int64)
        case partial(start: Int64, endInclusive: Int64, total: Int64)
        case unsatisfiable(total: Int64)
    }

    private nonisolated static func parseByteRange(header: String?, fileSize: Int64) -> ByteRangeParseResult {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty else {
            return .full(fileSize)
        }
        guard fileSize > 0 else {
            return .unsatisfiable(total: 0)
        }
        let lower = header.lowercased()
        guard lower.hasPrefix("bytes=") else {
            return .unsatisfiable(total: fileSize)
        }
        let spec = String(lower.dropFirst(6))
        guard !spec.contains(",") else {
            return .unsatisfiable(total: fileSize)
        }
        let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2 else {
            return .unsatisfiable(total: fileSize)
        }
        let startStr = String(bounds[0]).trimmingCharacters(in: .whitespaces)
        let endStr = String(bounds[1]).trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            guard let suffix = Int64(endStr), suffix > 0 else {
                return .unsatisfiable(total: fileSize)
            }
            let start = max(0, fileSize - suffix)
            return .partial(start: start, endInclusive: fileSize - 1, total: fileSize)
        }

        guard let start = Int64(startStr), start >= 0, start < fileSize else {
            return .unsatisfiable(total: fileSize)
        }
        if endStr.isEmpty {
            return .partial(start: start, endInclusive: fileSize - 1, total: fileSize)
        }
        guard let requestedEnd = Int64(endStr), requestedEnd >= start else {
            return .unsatisfiable(total: fileSize)
        }
        let end = min(fileSize - 1, requestedEnd)
        return .partial(start: start, endInclusive: end, total: fileSize)
    }

    nonisolated static func streamFileResponse(
        connection: NWConnection,
        fileURL: URL,
        logger: Logger,
        rangeHeader: String?,
        readFailureTestHook: (@Sendable () throws -> Void)? = nil
    ) async throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let contentType = fileURL.pathExtension.lowercased() == "wav"
            ? "audio/wav"
            : (fileURL.pathExtension.lowercased() == "json" ? "application/json" : "application/octet-stream")

        let rangeSpec = parseByteRange(header: rangeHeader, fileSize: fileSize)
        let startOffset: Int64
        let bytesToSend: Int64
        let headerString: String

        switch rangeSpec {
        case .unsatisfiable(let total):
            let header = [
                "HTTP/1.1 416 Range Not Satisfiable",
                "Content-Range: bytes */\(total)",
                "Content-Length: 0",
                "Connection: close",
                "",
                ""
            ].joined(separator: "\r\n")
            try await sendData(Data(header.utf8), on: connection, isComplete: true)
            return
        case .full(let total):
            startOffset = 0
            bytesToSend = total
            headerString = [
                "HTTP/1.1 200 OK",
                "Content-Type: \(contentType)",
                "Accept-Ranges: bytes",
                "Content-Length: \(total)",
                "Connection: close",
                "",
                ""
            ].joined(separator: "\r\n")
        case .partial(let start, let endInclusive, let total):
            startOffset = start
            bytesToSend = endInclusive - start + 1
            headerString = [
                "HTTP/1.1 206 Partial Content",
                "Content-Type: \(contentType)",
                "Accept-Ranges: bytes",
                "Content-Range: bytes \(start)-\(endInclusive)/\(total)",
                "Content-Length: \(bytesToSend)",
                "Connection: close",
                "",
                ""
            ].joined(separator: "\r\n")
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        if startOffset > 0 {
            try handle.seek(toOffset: UInt64(startOffset))
        }

        try await sendData(Data(headerString.utf8), on: connection, isComplete: bytesToSend == 0)
        if bytesToSend == 0 { return }

        do {
            try readFailureTestHook?()
            var remaining = bytesToSend
            while remaining > 0 {
                let chunkCount = Int(min(Int64(LocalSyncConstants.streamChunkSize), remaining))
                let chunk = try handle.read(upToCount: chunkCount) ?? Data()
                if chunk.isEmpty {
                    logger.error("LocalSyncServer stream aborted early with \(remaining) bytes remaining for \(fileURL.lastPathComponent)")
                    connection.cancel()
                    return
                }
                remaining -= Int64(chunk.count)
                try await sendData(chunk, on: connection, isComplete: remaining == 0)
            }
        } catch {
            // Headers were already committed; abort connection instead of emitting post-header JSON error
            logger.error("LocalSyncServer post-header stream error for \(fileURL.lastPathComponent): \(error.localizedDescription)")
            connection.cancel()
        }
    }

    private nonisolated static func sendJSONResponse<T: Encodable>(
        connection: NWConnection,
        value: T
    ) async throws {
        let data = try JSONEncoder().encode(value)
        let header = [
            "HTTP/1.1 200 OK",
            "Content-Type: application/json",
            "Content-Length: \(data.count)",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")
        var payload = Data(header.utf8)
        payload.append(data)
        try await sendData(payload, on: connection, isComplete: true)
    }

    private nonisolated static func sendJSONError(
        connection: NWConnection,
        statusCode: Int,
        statusText: String,
        message: String
    ) async throws {
        struct ErrBody: Encodable {
            let error: String
        }
        let body = (try? JSONEncoder().encode(ErrBody(error: message))) ?? Data("{\"error\":\"unknown\"}".utf8)
        let header = [
            "HTTP/1.1 \(statusCode) \(statusText)",
            "Content-Type: application/json",
            "Content-Length: \(body.count)",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")
        var payload = Data(header.utf8)
        payload.append(body)
        try await sendData(payload, on: connection, isComplete: true)
    }

    private nonisolated static func sendTextResponse(
        connection: NWConnection,
        statusCode: Int,
        statusText: String,
        extraHeaders: [String: String] = [:],
        body: String
    ) async throws {
        let bodyData = Data(body.utf8)
        var lines = [
            "HTTP/1.1 \(statusCode) \(statusText)",
            "Content-Type: text/plain; charset=utf-8",
            "Content-Length: \(bodyData.count)"
        ]
        for (k, v) in extraHeaders {
            lines.append("\(k): \(v)")
        }
        lines.append("Connection: close")
        lines.append("")
        lines.append("")
        var payload = Data(lines.joined(separator: "\r\n").utf8)
        payload.append(bodyData)
        try await sendData(payload, on: connection, isComplete: true)
    }

    private nonisolated static func sendData(
        _ data: Data,
        on connection: NWConnection,
        isComplete: Bool
    ) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                contentContext: .defaultMessage,
                isComplete: isComplete,
                completion: .contentProcessed { error in
                    if let error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume()
                    }
                }
            )
        }
    }
}
