//
//  FlightBundleV1.swift
//  efb-212
//
//  OpenEFB Capture Bundle v1 canonical layout, writer, reader, SHA-256 verification,
//  and sfr-pi compatibility importer.
//

import CryptoKit
import Darwin
import Foundation
import os

// MARK: - Canonical Bundle v1 Models

nonisolated enum BundleSource: String, Codable, Sendable, Equatable {
    case iphone
    case pi
}

nonisolated struct BundleManifestV1: Codable, Sendable, Equatable {
    let schemaVersion: Int
    let flightID: UUID
    let sessionID: String
    let source: BundleSource
    let startedAtUTC: String
    var endedAtUTC: String?
    let timeTrusted: Bool
    var hasGPS: Bool
    var aircraftTail: String?
    var sealed: Bool

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case flightID = "flight_id"
        case sessionID = "session_id"
        case source
        case startedAtUTC = "started_at_utc"
        case endedAtUTC = "ended_at_utc"
        case timeTrusted = "time_trusted"
        case hasGPS = "has_gps"
        case aircraftTail = "aircraft_tail"
        case sealed
    }
}

nonisolated struct BundleProtocolV1: Codable, Sendable, Equatable {
    let rate: Int
    let channels: Int
    let sampwidth: Int
    let chunkS: Int

    static let standard = BundleProtocolV1(rate: 16_000, channels: 1, sampwidth: 2, chunkS: 60)

    enum CodingKeys: String, CodingKey {
        case rate
        case channels
        case sampwidth
        case chunkS = "chunk_s"
    }
}

nonisolated struct ChunkReceiptV1: Codable, Sendable, Equatable {
    let bytes: Int64
    let frames: Int64
    let sha256: String
    let startedUTC: String
    let endedUTC: String
    var salvaged: Bool?

    enum CodingKeys: String, CodingKey {
        case bytes
        case frames
        case sha256
        case startedUTC = "started_utc"
        case endedUTC = "ended_utc"
        case salvaged
    }
}

nonisolated struct BundleEventRecord: Codable, Sendable, Equatable {
    let timestampUTC: String
    let eventType: String
    let detail: String

    enum CodingKeys: String, CodingKey {
        case timestampUTC = "timestamp_utc"
        case eventType = "event_type"
        case detail
    }
}

nonisolated struct BundleFileEntry: Codable, Sendable, Equatable {
    let name: String
    let bytes: Int64
    let sha256: String
}

nonisolated struct VerifiedChunkInfo: Sendable, Equatable {
    let fileName: String
    let fileURL: URL
    let receipt: ChunkReceiptV1?
    let frames: Int64
    let bytes: Int64
    let sha256: String
    let receiptVerified: Bool
}

nonisolated struct LoadedFlightBundle: Sendable {
    let directoryURL: URL
    let manifest: BundleManifestV1
    let audioProtocol: BundleProtocolV1
    let chunks: [VerifiedChunkInfo]
    let trackPoints: [TrackPointRecord]
    let phaseMarkers: [PhaseMarkerRecord]
    let events: [BundleEventRecord]
    let files: [BundleFileEntry]
    let totalAudioDurationSeconds: TimeInterval
    let totalBytes: Int64
}

nonisolated struct StagedVerifiedBundle: Sendable {
    let bundle: LoadedFlightBundle
    let stagingRootURL: URL

    fileprivate init(bundle: LoadedFlightBundle, stagingRootURL: URL) {
        self.bundle = bundle
        self.stagingRootURL = stagingRootURL
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: stagingRootURL)
    }
}

/// Capability token representing a standalone regular audio file copied into an isolated
/// temporary directory after `openat(..., O_NOFOLLOW)` + `fstat` regular-file verification.
nonisolated struct StagedAudioFile: Sendable {
    let fileURL: URL
    let stagingRootURL: URL

    fileprivate init(fileURL: URL, stagingRootURL: URL) {
        self.fileURL = fileURL
        self.stagingRootURL = stagingRootURL
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: stagingRootURL)
    }
}

nonisolated enum FlightBundleError: LocalizedError, Sendable, Equatable {
    case directoryNotFound(String)
    case audioFileNotFound(String)
    case invalidManifest(String)
    case checksumMismatch(fileName: String, expected: String, actual: String)
    case noAudioChunks(String)
    case invalidWAVHeader(String)

    var errorDescription: String? {
        switch self {
        case .directoryNotFound(let path):
            return "Flight bundle directory not found: \(path)"
        case .audioFileNotFound(let name):
            return "Audio file not found: \(name)"
        case .invalidManifest(let detail):
            return "Invalid bundle manifest: \(detail)"
        case .checksumMismatch(let fileName, let expected, let actual):
            return "SHA-256 mismatch for \(fileName): expected \(expected), got \(actual)"
        case .noAudioChunks(let sessionID):
            return "No valid audio chunks in bundle \(sessionID)"
        case .invalidWAVHeader(let name):
            return "Invalid WAV header in \(name)"
        }
    }
}

// MARK: - Date & Hashing Helpers

nonisolated enum BundleFormatting {
    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    private static let isoFormatterBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    private static let folderFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f
    }()

    static func utcString(from date: Date) -> String {
        isoFormatterWithFractional.string(from: date)
    }

    static func parseUTC(_ string: String) -> Date? {
        isoFormatterWithFractional.date(from: string) ?? isoFormatterBasic.date(from: string)
    }

    static func sessionFolderName(date: Date = Date(), deviceShortID: String) -> String {
        let cleanID = deviceShortID
            .lowercased()
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let suffix = cleanID.isEmpty ? "ios" : String(cleanID.prefix(12))
        return "\(folderFormatter.string(from: date))-\(suffix)"
    }

    static func sha256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 65_536) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func atomicWrite(_ data: Data, to destinationURL: URL) throws {
        let tempURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: tempURL, options: .atomic)
        if let fd = openForFsync(tempURL) {
            fsync(fd)
            close(fd)
        }
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        }
    }

    static func appendLineAndFsync(_ data: Data, to fileURL: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var line = data
        line.append(0x0A) // \n
        try handle.write(contentsOf: line)
        try handle.synchronize()
    }

    private static func openForFsync(_ url: URL) -> Int32? {
        let fd = open(url.path, O_RDONLY)
        return fd >= 0 ? fd : nil
    }
}

// MARK: - FlightBundleWriter

actor FlightBundleWriter {

    nonisolated let bundleURL: URL
    nonisolated let sessionID: String
    nonisolated let flightID: UUID
    private(set) var manifest: BundleManifestV1
    nonisolated let audioProtocol: BundleProtocolV1

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private let prettyEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    init(
        rootDirectory: URL,
        flightID: UUID = UUID(),
        sessionID: String? = nil,
        source: BundleSource = .iphone,
        startedAt: Date = Date(),
        timeTrusted: Bool = true,
        hasGPS: Bool = false,
        aircraftTail: String? = nil,
        audioProtocol: BundleProtocolV1 = .standard
    ) throws {
        let resolvedSessionID = sessionID ?? BundleFormatting.sessionFolderName(
            date: startedAt,
            deviceShortID: String(flightID.uuidString.prefix(8))
        )
        let dirURL = rootDirectory.appendingPathComponent(resolvedSessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        self.bundleURL = dirURL
        self.sessionID = resolvedSessionID
        self.flightID = flightID
        self.audioProtocol = audioProtocol
        self.manifest = BundleManifestV1(
            schemaVersion: 1,
            flightID: flightID,
            sessionID: resolvedSessionID,
            source: source,
            startedAtUTC: BundleFormatting.utcString(from: startedAt),
            endedAtUTC: nil,
            timeTrusted: timeTrusted,
            hasGPS: hasGPS,
            aircraftTail: aircraftTail,
            sealed: false
        )

        try persistProtocol()
        try persistManifest()
    }

    func appendTrackPoint(_ point: TrackPointRecord) throws {
        if !manifest.hasGPS {
            manifest.hasGPS = true
            try persistManifest()
        }
        let data = try encoder.encode(point)
        try BundleFormatting.appendLineAndFsync(data, to: bundleURL.appendingPathComponent("track.jsonl"))
    }

    func appendPhaseMarker(_ marker: PhaseMarkerRecord) throws {
        let data = try encoder.encode(marker)
        try BundleFormatting.appendLineAndFsync(data, to: bundleURL.appendingPathComponent("phases.jsonl"))
    }

    func appendEvent(type: String, detail: String, at timestamp: Date = Date()) throws {
        let record = BundleEventRecord(
            timestampUTC: BundleFormatting.utcString(from: timestamp),
            eventType: type,
            detail: detail
        )
        let data = try encoder.encode(record)
        try BundleFormatting.appendLineAndFsync(data, to: bundleURL.appendingPathComponent("events.jsonl"))
    }

    func seal(endedAt: Date = Date()) throws {
        manifest.endedAtUTC = BundleFormatting.utcString(from: endedAt)
        manifest.sealed = true
        try persistManifest()
    }

    private func persistManifest() throws {
        let data = try prettyEncoder.encode(manifest)
        try BundleFormatting.atomicWrite(data, to: bundleURL.appendingPathComponent("manifest.json"))
    }

    private func persistProtocol() throws {
        let data = try prettyEncoder.encode(audioProtocol)
        try BundleFormatting.atomicWrite(data, to: bundleURL.appendingPathComponent("protocol.json"))
    }
}

// MARK: - FlightBundleReader

nonisolated struct FlightBundleReader: Sendable {

    private static let logger = Logger(subsystem: "quartermint.efb-212", category: "FlightBundleReader")

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Default bundles storage root in App Documents (`Documents/FlightBundles`).
    static func defaultBundlesDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("FlightBundles", isDirectory: true)
    }

    /// Read and verify a Capture Bundle v1 or sfr-pi session directory.
    /// - Parameters:
    ///   - bundleURL: Session directory URL.
    ///   - verifyChecksums: When true (default), computes SHA-256 of every chunk with a `.done.json` receipt and throws `checksumMismatch` on mismatch.
    static func read(bundleURL: URL, verifyChecksums: Bool = true) throws -> LoadedFlightBundle {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: bundleURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw FlightBundleError.directoryNotFound(bundleURL.path)
        }

        // Load protocol.json if present; fall back to standard 16 kHz mono s16 PCM
        let protocolURL = bundleURL.appendingPathComponent("protocol.json")
        let audioProtocol: BundleProtocolV1
        do {
            let data = try readBoundedRegularFile(at: protocolURL)
            audioProtocol = try JSONDecoder().decode(BundleProtocolV1.self, from: data)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            audioProtocol = .standard
        }

        // Enumerate directory items (ignoring hidden files & orphaned .part files)
        let contents = try fm.contentsOfDirectory(
            at: bundleURL,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        )

        let wavURLs = contents
            .filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let receiptURLs = contents
            .filter { $0.lastPathComponent.lowercased().hasSuffix(".wav.done.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var verifiedChunks: [VerifiedChunkInfo] = []
        var totalFrames: Int64 = 0

        for wavURL in wavURLs {
            let (fileBytes, actualSHA) = try readRegularFileDigestAndSize(at: wavURL)
            let receiptURL = bundleURL.appendingPathComponent("\(wavURL.lastPathComponent).done.json")

            let receipt: ChunkReceiptV1?
            do {
                let receiptData = try readBoundedRegularFile(at: receiptURL)
                receipt = try JSONDecoder().decode(ChunkReceiptV1.self, from: receiptData)
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                receipt = nil
            }
            var receiptVerified = false
            if let receipt {
                if verifyChecksums && receipt.sha256.lowercased() != actualSHA.lowercased() {
                    throw FlightBundleError.checksumMismatch(
                        fileName: wavURL.lastPathComponent,
                        expected: receipt.sha256,
                        actual: actualSHA
                    )
                }
                receiptVerified = (receipt.sha256.lowercased() == actualSHA.lowercased())
            }

            // Compute frame count from actual WAV file bytes (handles truncated/power-cut Pi WAVs safely)
            let bytesPerFrame = Int64(max(1, audioProtocol.channels * audioProtocol.sampwidth))
            let payloadBytes = max(Int64(0), fileBytes - 44)
            let computedFrames = payloadBytes / bytesPerFrame
            let frames = receipt?.frames ?? computedFrames

            totalFrames += frames
            verifiedChunks.append(
                VerifiedChunkInfo(
                    fileName: wavURL.lastPathComponent,
                    fileURL: wavURL,
                    receipt: receipt,
                    frames: frames,
                    bytes: fileBytes,
                    sha256: actualSHA,
                    receiptVerified: receiptVerified
                )
            )
        }

        // Parse optional JSONL streams
        let trackPoints: [TrackPointRecord] = try readJSONL(
            at: bundleURL.appendingPathComponent("track.jsonl")
        )
        let phaseMarkers: [PhaseMarkerRecord] = try readJSONL(
            at: bundleURL.appendingPathComponent("phases.jsonl")
        )
        let events: [BundleEventRecord] = try readJSONL(
            at: bundleURL.appendingPathComponent("events.jsonl")
        )

        // Load manifest.json if present; synthesize Pi-compatible manifest when absent (sfr-pi fixture)
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        let manifest: BundleManifestV1
        var loadedManifestData: Data?
        do {
            loadedManifestData = try readBoundedRegularFile(at: manifestURL)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            loadedManifestData = nil
        }
        if let data = loadedManifestData {
            var decoded = try JSONDecoder().decode(BundleManifestV1.self, from: data)
            if !trackPoints.isEmpty {
                decoded.hasGPS = true
            }
            manifest = decoded
        } else {
            let sessionID = bundleURL.lastPathComponent
            let startUTC = verifiedChunks.first?.receipt?.startedUTC
                ?? BundleFormatting.utcString(from: Date())
            let endUTC = verifiedChunks.last?.receipt?.endedUTC
            manifest = BundleManifestV1(
                schemaVersion: 1,
                flightID: deterministicUUID(forSessionID: sessionID),
                sessionID: sessionID,
                source: .pi,
                startedAtUTC: startUTC,
                endedAtUTC: endUTC,
                timeTrusted: false,
                hasGPS: !trackPoints.isEmpty,
                aircraftTail: nil,
                sealed: !verifiedChunks.isEmpty && verifiedChunks.allSatisfy { $0.receipt != nil }
            )
        }

        if verifyChecksums && manifest.sealed {
            for chunk in verifiedChunks {
                guard let receipt = chunk.receipt,
                      !receipt.sha256.isEmpty,
                      receipt.bytes > 0,
                      chunk.receiptVerified,
                      chunk.bytes == receipt.bytes else {
                    throw FlightBundleError.invalidManifest(
                        "Sealed bundle chunk \(chunk.fileName) is missing a valid verified receipt."
                    )
                }
            }
            let verifiedWAVNames = Set(verifiedChunks.map(\.fileName))
            for receiptURL in receiptURLs {
                let receiptName = receiptURL.lastPathComponent
                let expectedWAVName = String(receiptName.dropLast(".done.json".count))
                guard verifiedWAVNames.contains(expectedWAVName) else {
                    throw FlightBundleError.invalidManifest(
                        "Sealed bundle receipt \(receiptName) references missing audio chunk \(expectedWAVName)."
                    )
                }
            }
        }

        // Build complete regular-file inventory (excluding .part and hidden files) for sync protocol
        var inventory: [BundleFileEntry] = []
        var totalBytes: Int64 = 0
        for itemURL in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = itemURL.lastPathComponent
            if name.hasSuffix(".part") || name.contains(".tmp-") {
                continue
            }
            let values = try itemURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let (size, sha) = try readRegularFileDigestAndSize(at: itemURL)
            inventory.append(BundleFileEntry(name: name, bytes: size, sha256: sha))
            totalBytes += size
        }

        let sampleRate = Double(max(1, audioProtocol.rate))
        let totalDuration = Double(totalFrames) / sampleRate

        return LoadedFlightBundle(
            directoryURL: bundleURL,
            manifest: manifest,
            audioProtocol: audioProtocol,
            chunks: verifiedChunks,
            trackPoints: trackPoints,
            phaseMarkers: phaseMarkers,
            events: events,
            files: inventory,
            totalAudioDurationSeconds: totalDuration,
            totalBytes: totalBytes
        )
    }

    static let maxManifestBytes: Int64 = 1_048_576

    /// Open a metadata file with `O_NONBLOCK | O_NOFOLLOW`, verify via `fstat` that it is a regular
    /// file within `maxBytes`, and read its contents boundedly so special files (FIFOs) cannot block.
    static func readBoundedRegularFile(
        at url: URL,
        maxBytes: Int64 = maxManifestBytes
    ) throws -> Data {
        let fd = url.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
            }
            throw FlightBundleError.invalidManifest(
                "Failed to open \(url.lastPathComponent) (errno \(err))."
            )
        }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw FlightBundleError.invalidManifest("\(url.lastPathComponent) is not a regular file.")
        }
        guard Int64(st.st_size) <= maxBytes else {
            Darwin.close(fd)
            throw FlightBundleError.invalidManifest(
                "\(url.lastPathComponent) exceeds maximum allowed size (\(maxBytes) bytes)."
            )
        }

        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var data = Data()
        while true {
            let remaining = maxBytes - Int64(data.count)
            if remaining <= 0 {
                let extra = try handle.read(upToCount: 1) ?? Data()
                if !extra.isEmpty {
                    throw FlightBundleError.invalidManifest(
                        "\(url.lastPathComponent) exceeds maximum allowed size (\(maxBytes) bytes)."
                    )
                }
                break
            }
            let block = try handle.read(upToCount: Int(min(65_536, remaining))) ?? Data()
            if block.isEmpty { break }
            data.append(block)
        }
        return data
    }

    /// Open a chunk source relative to a pinned bundle directory fd using `O_RDONLY | O_NONBLOCK | O_NOFOLLOW`,
    /// rejecting symlink escapes outside the bundle and verifying `fstat` reports a regular file matching `expectedBytes`.
    private static func openVerifiedRegularSourceFD(
        for chunk: VerifiedChunkInfo,
        inDirectoryFD bundleDirFD: Int32,
        canonicalBundleDir: URL
    ) throws -> (reader: FileHandle, expectedBytes: Int64?, expectedSHA: String) {
        let name = chunk.fileName
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              name != ".",
              name != ".." else {
            throw FlightBundleError.invalidManifest("Invalid chunk filename '\(name)'.")
        }
        let chunkParentCanonical = chunk.fileURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard chunk.fileURL.lastPathComponent == name,
              chunkParentCanonical.path == canonicalBundleDir.path else {
            throw FlightBundleError.invalidManifest("Chunk \(name) is outside pinned bundle directory.")
        }

        guard let receipt = chunk.receipt,
              !receipt.sha256.isEmpty,
              receipt.bytes > 0 else {
            throw FlightBundleError.invalidManifest("Sealed chunk \(name) is missing a valid receipt.")
        }
        let expectedSHA = receipt.sha256.lowercased()
        let expectedBytes: Int64? = receipt.bytes

        let fd = name.withCString { cName in
            Darwin.openat(bundleDirFD, cName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw FlightBundleError.invalidManifest("Failed to open source chunk \(name) without following symlinks (errno \(errno)).")
        }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw FlightBundleError.invalidManifest("Chunk \(name) is not a regular file.")
        }
        if let expectedBytes, Int64(st.st_size) != expectedBytes {
            Darwin.close(fd)
            throw FlightBundleError.invalidManifest(
                "Chunk \(name) byte count \(st.st_size) does not match expected \(expectedBytes)."
            )
        }

        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), expectedBytes, expectedSHA)
    }

    /// Copy all verified chunks from a sealed bundle into isolated regular temporary files,
    /// verifying each opened source fd and newly written regular file's byte count and SHA-256 digest.
    static func stageVerifiedBundle(_ bundle: LoadedFlightBundle) throws -> StagedVerifiedBundle {
        guard bundle.manifest.sealed else {
            throw FlightBundleError.invalidManifest("Bundle \(bundle.manifest.flightID) is not sealed.")
        }
        guard !bundle.chunks.isEmpty else {
            throw FlightBundleError.noAudioChunks(bundle.manifest.sessionID)
        }

        let canonicalBundleDir = bundle.directoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let bundleDirFD = canonicalBundleDir.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_DIRECTORY)
        }
        guard bundleDirFD >= 0 else {
            throw FlightBundleError.directoryNotFound(bundle.directoryURL.path)
        }
        defer { Darwin.close(bundleDirFD) }

        let fm = FileManager.default
        let stagingRootURL = fm.temporaryDirectory.appendingPathComponent("openefb-staged-\(UUID().uuidString)", isDirectory: true)
        let stagedDir = stagingRootURL.appendingPathComponent("staged", isDirectory: true)
        try fm.createDirectory(at: stagedDir, withIntermediateDirectories: true)

        do {
            var seenNames = Set<String>()
            var stagedChunks: [VerifiedChunkInfo] = []
            for chunk in bundle.chunks.sorted(by: { $0.fileName < $1.fileName }) {
                let name = chunk.fileName
                guard !name.isEmpty,
                      !name.contains("/"),
                      !name.contains("\\"),
                      name != ".",
                      name != "..",
                      seenNames.insert(name).inserted else {
                    throw FlightBundleError.invalidManifest("Invalid or duplicate chunk filename '\(name)'.")
                }

                let (reader, expectedBytes, expectedSHA) = try openVerifiedRegularSourceFD(
                    for: chunk,
                    inDirectoryFD: bundleDirFD,
                    canonicalBundleDir: canonicalBundleDir
                )
                defer { try? reader.close() }

                let stagedURL = stagedDir.appendingPathComponent(name)
                let outFD = stagedURL.path.withCString { cPath in
                    Darwin.open(cPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
                }
                guard outFD >= 0 else {
                    throw FlightBundleError.invalidManifest("Failed to create regular staged chunk \(name) (errno \(errno)).")
                }

                let writer = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
                var hasher = SHA256()
                var totalBytesRead: Int64 = 0
                while true {
                    let maxRead: Int
                    if let expectedBytes {
                        let remaining = expectedBytes - totalBytesRead
                        if remaining <= 0 {
                            let extra = try reader.read(upToCount: 1) ?? Data()
                            if !extra.isEmpty {
                                throw FlightBundleError.invalidManifest(
                                    "Chunk \(name) exceeded expected byte count \(expectedBytes)."
                                )
                            }
                            break
                        }
                        maxRead = Int(min(65_536, remaining))
                    } else {
                        maxRead = 65_536
                    }
                    let block = try reader.read(upToCount: maxRead) ?? Data()
                    if block.isEmpty { break }
                    totalBytesRead += Int64(block.count)
                    try writer.write(contentsOf: block)
                    hasher.update(data: block)
                }
                try writer.close()

                if let expectedBytes, totalBytesRead != expectedBytes {
                    throw FlightBundleError.invalidManifest(
                        "Chunk \(name) byte count \(totalBytesRead) does not match expected \(expectedBytes)."
                    )
                }

                let stagedValues = try stagedURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard stagedValues.isRegularFile == true, stagedValues.isSymbolicLink != true else {
                    throw FlightBundleError.invalidManifest("Staged chunk \(name) is not a regular non-symlink file.")
                }

                let digest = hasher.finalize()
                let actualSHA = digest.map { String(format: "%02x", $0) }.joined()
                guard actualSHA == expectedSHA else {
                    throw FlightBundleError.checksumMismatch(fileName: name, expected: expectedSHA, actual: actualSHA)
                }

                stagedChunks.append(
                    VerifiedChunkInfo(
                        fileName: name,
                        fileURL: stagedURL,
                        receipt: chunk.receipt,
                        frames: chunk.frames,
                        bytes: chunk.bytes,
                        sha256: expectedSHA,
                        receiptVerified: chunk.receiptVerified
                    )
                )
            }

            let stagedBundle = LoadedFlightBundle(
                directoryURL: bundle.directoryURL,
                manifest: bundle.manifest,
                audioProtocol: bundle.audioProtocol,
                chunks: stagedChunks,
                trackPoints: bundle.trackPoints,
                phaseMarkers: bundle.phaseMarkers,
                events: bundle.events,
                files: bundle.files,
                totalAudioDurationSeconds: bundle.totalAudioDurationSeconds,
                totalBytes: bundle.totalBytes
            )
            return StagedVerifiedBundle(bundle: stagedBundle, stagingRootURL: stagingRootURL)
        } catch {
            try? fm.removeItem(at: stagingRootURL)
            throw error
        }
    }

    private static func relativeSubpath(of path: String, inside rootPath: String) -> String? {
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let subpath = String(path.dropFirst(prefix.count))
        guard !subpath.isEmpty else { return nil }
        let components = subpath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return nil
        }
        return subpath
    }

    private static func readRegularFileDigestAndSize(at url: URL) throws -> (bytes: Int64, sha256: String) {
        let fd = url.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw FlightBundleError.invalidManifest("Failed to open \(url.lastPathComponent) (errno \(errno)).")
        }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw FlightBundleError.invalidManifest("\(url.lastPathComponent) is not a regular file.")
        }

        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalBytes: Int64 = 0
        while true {
            let block = try handle.read(upToCount: 65_536) ?? Data()
            if block.isEmpty { break }
            totalBytes += Int64(block.count)
            hasher.update(data: block)
        }
        let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (totalBytes, sha)
    }

    /// Open `sourceURL` strictly inside `trustedRoot` without resolving leaf symlinks, walking every
    /// path component with `openat(..., O_NOFOLLOW)` and verifying `fstat` reports a regular file.
    static func openTrustedRegularFileFD(
        from sourceURL: URL,
        trustedRoot: URL
    ) throws -> (fd: Int32, canonicalURL: URL) {
        let rawRootPath = trustedRoot.standardizedFileURL.path
        let canonicalRoot = trustedRoot.standardizedFileURL.resolvingSymlinksInPath()
        let rawSourcePath = sourceURL.standardizedFileURL.path
        let relSubpath: String
        if let rel = relativeSubpath(of: rawSourcePath, inside: canonicalRoot.path) {
            relSubpath = rel
        } else if let rel = relativeSubpath(of: rawSourcePath, inside: rawRootPath) {
            relSubpath = rel
        } else if canonicalRoot.path.hasPrefix("/private/var/"),
                  rawSourcePath.hasPrefix("/var/"),
                  let rel = relativeSubpath(of: "/private" + rawSourcePath, inside: canonicalRoot.path) {
            relSubpath = rel
        } else {
            throw FlightBundleError.invalidManifest(
                "Audio file \(sourceURL.lastPathComponent) is outside the trusted recordings directory."
            )
        }

        let rootFD = canonicalRoot.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_DIRECTORY)
        }
        guard rootFD >= 0 else {
            let openErrno = errno
            if openErrno == ENOENT {
                throw FlightBundleError.audioFileNotFound(sourceURL.lastPathComponent)
            }
            throw FlightBundleError.invalidManifest(
                "Failed to open trusted recordings directory (errno \(openErrno))."
            )
        }

        let components = relSubpath.split(separator: "/").map(String.init)
        var dirFD = rootFD
        for component in components.dropLast() {
            let nextFD = component.withCString { cName in
                Darwin.openat(dirFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            }
            let openErrno = errno
            Darwin.close(dirFD)
            guard nextFD >= 0 else {
                if openErrno == ENOENT {
                    throw FlightBundleError.audioFileNotFound(sourceURL.lastPathComponent)
                }
                throw FlightBundleError.invalidManifest(
                    "Audio path component \(component) is inaccessible or a symbolic link (errno \(openErrno))."
                )
            }
            dirFD = nextFD
        }

        let leafName = components.last ?? sourceURL.lastPathComponent
        let inFD = leafName.withCString { cName in
            Darwin.openat(dirFD, cName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        }
        let openErrno = errno
        Darwin.close(dirFD)
        guard inFD >= 0 else {
            if openErrno == ENOENT {
                throw FlightBundleError.audioFileNotFound(sourceURL.lastPathComponent)
            }
            throw FlightBundleError.invalidManifest(
                "Failed to open source audio \(sourceURL.lastPathComponent) without following symlinks (errno \(openErrno))."
            )
        }

        var st = Darwin.stat()
        guard Darwin.fstat(inFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(inFD)
            throw FlightBundleError.invalidManifest("Audio file \(sourceURL.lastPathComponent) is not a regular file.")
        }

        return (inFD, canonicalRoot.appendingPathComponent(relSubpath))
    }

    /// Copy one regular audio file strictly within `trustedRoot` into an isolated temporary directory via
    /// `openat` + `O_NOFOLLOW` + `fstat` regular-file validation, returning a `StagedAudioFile` capability token.
    static func stageRegularFile(
        from sourceURL: URL,
        trustedRoot: URL = FlightBundleImporter.defaultRecordingsDirectory(),
        fileNamePrefix: String = "standalone-source",
        stagingParentDirectory: URL? = nil,
        onBlockCopied: (@Sendable (Int) throws -> Void)? = nil
    ) throws -> StagedAudioFile {
        let cleanPrefix = fileNamePrefix.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let safePrefix = cleanPrefix.isEmpty ? "staged-audio" : cleanPrefix
        let ext = sourceURL.pathExtension.filter { $0.isLetter || $0.isNumber }
        let fileName = "\(safePrefix).\(ext.isEmpty ? "wav" : ext)"

        let (inFD, _) = try openTrustedRegularFileFD(from: sourceURL, trustedRoot: trustedRoot)

        let flags = Darwin.fcntl(inFD, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(inFD, F_SETFL, flags & ~O_NONBLOCK)
        }
        let reader = FileHandle(fileDescriptor: inFD, closeOnDealloc: true)
        defer { try? reader.close() }

        let fm = FileManager.default
        let stagingParent = stagingParentDirectory ?? fm.temporaryDirectory
        let stagingRootURL = stagingParent.appendingPathComponent("openefb-staged-audio-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRootURL, withIntermediateDirectories: true)

        do {
            let stagedURL = stagingRootURL.appendingPathComponent(fileName)
            let outFD = stagedURL.path.withCString { cPath in
                Darwin.open(cPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            }
            guard outFD >= 0 else {
                throw FlightBundleError.invalidManifest("Failed to create staged audio \(fileName) (errno \(errno)).")
            }

            let writer = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
            do {
                var blockIndex = 0
                while true {
                    try Task.checkCancellation()
                    let block = try reader.read(upToCount: 65_536) ?? Data()
                    if block.isEmpty { break }
                    try onBlockCopied?(blockIndex)
                    try Task.checkCancellation()
                    try writer.write(contentsOf: block)
                    blockIndex += 1
                }
                try writer.close()
            } catch {
                try? writer.close()
                throw error
            }

            let stagedValues = try stagedURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard stagedValues.isRegularFile == true, stagedValues.isSymbolicLink != true else {
                throw FlightBundleError.invalidManifest("Staged audio \(fileName) is not a regular non-symlink file.")
            }
            return StagedAudioFile(fileURL: stagedURL, stagingRootURL: stagingRootURL)
        } catch {
            try? fm.removeItem(at: stagingRootURL)
            throw error
        }
    }

    /// Maximum PCM payload bytes representable in a 32-bit RIFF WAV container (`UInt32.max - 36`).
    static let maxWAVPCMByteCount: Int64 = Int64(UInt32.max) - 36

    /// Checked 64-bit accumulator enforcing that WAV PCM payload size never wraps or exceeds `maxWAVPCMByteCount`.
    static func checkedAccumulateWAVPCMBytes(
        current: Int64,
        adding: Int64,
        context: String
    ) throws -> Int64 {
        guard current >= 0, adding >= 0 else {
            throw FlightBundleError.invalidWAVHeader("\(context) has negative PCM byte count.")
        }
        let (sum, overflow) = current.addingReportingOverflow(adding)
        guard !overflow, sum <= maxWAVPCMByteCount else {
            throw FlightBundleError.invalidWAVHeader(
                "\(context) exceeds maximum RIFF WAV PCM byte limit (\(maxWAVPCMByteCount))."
            )
        }
        return sum
    }

    /// Stitch verified chunks into one playable 16 kHz mono WAV while re-verifying every opened regular-file
    /// descriptor's byte count and SHA-256 directly as bytes stream before atomically publishing to `destinationURL`.
    static func stitchVerifiedChunks(
        _ chunks: [VerifiedChunkInfo],
        audioProtocol: BundleProtocolV1,
        destinationURL: URL,
        bundleDirectoryURL: URL? = nil
    ) throws -> TimeInterval {
        let orderedChunks = chunks.sorted { $0.fileName < $1.fileName }
        guard !orderedChunks.isEmpty else {
            throw FlightBundleError.noAudioChunks(destinationURL.lastPathComponent)
        }

        var expectedTotalPCMBytes: Int64 = 0
        for chunk in orderedChunks {
            guard let receipt = chunk.receipt,
                  !receipt.sha256.isEmpty,
                  receipt.bytes >= 44,
                  chunk.bytes >= 44 else {
                throw FlightBundleError.invalidManifest(
                    "Sealed chunk \(chunk.fileName) is missing a valid receipt with at least a 44-byte WAV header."
                )
            }
            expectedTotalPCMBytes = try checkedAccumulateWAVPCMBytes(
                current: expectedTotalPCMBytes,
                adding: receipt.bytes - 44,
                context: chunk.fileName
            )
        }

        let baseDirURL = bundleDirectoryURL ?? orderedChunks[0].fileURL.deletingLastPathComponent()
        let canonicalBundleDir = baseDirURL.standardizedFileURL.resolvingSymlinksInPath()
        let bundleDirFD = canonicalBundleDir.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_DIRECTORY)
        }
        guard bundleDirFD >= 0 else {
            throw FlightBundleError.directoryNotFound(baseDirURL.path)
        }
        defer { Darwin.close(bundleDirFD) }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tempURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempURL) }

        let placeholderHeader = makeWAVHeader(
            dataByteCount: 0,
            sampleRate: audioProtocol.rate,
            channels: audioProtocol.channels,
            bitsPerSample: audioProtocol.sampwidth * 8
        )
        try placeholderHeader.write(to: tempURL)

        let outHandle = try FileHandle(forUpdating: tempURL)
        defer { try? outHandle.close() }
        try outHandle.seekToEnd()

        var totalPCMBytes: Int64 = 0
        for chunk in orderedChunks {
            let (inHandle, expectedBytes, expectedSHA) = try openVerifiedRegularSourceFD(
                for: chunk,
                inDirectoryFD: bundleDirFD,
                canonicalBundleDir: canonicalBundleDir
            )
            defer { try? inHandle.close() }

            var hasher = SHA256()
            let headerData = try inHandle.read(upToCount: 44) ?? Data()
            guard headerData.count == 44,
                  String(data: headerData.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
                  String(data: headerData.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
                throw FlightBundleError.invalidWAVHeader(chunk.fileName)
            }
            var totalBytesRead = Int64(headerData.count)
            if let expectedBytes, totalBytesRead > expectedBytes {
                throw FlightBundleError.invalidManifest(
                    "Chunk \(chunk.fileName) exceeded expected byte count \(expectedBytes)."
                )
            }
            hasher.update(data: headerData)

            while true {
                let maxRead: Int
                if let expectedBytes {
                    let remaining = expectedBytes - totalBytesRead
                    if remaining <= 0 {
                        let extra = try inHandle.read(upToCount: 1) ?? Data()
                        if !extra.isEmpty {
                            throw FlightBundleError.invalidManifest(
                                "Chunk \(chunk.fileName) exceeded expected byte count \(expectedBytes)."
                            )
                        }
                        break
                    }
                    maxRead = Int(min(65_536, remaining))
                } else {
                    maxRead = 65_536
                }
                let block = try inHandle.read(upToCount: maxRead) ?? Data()
                if block.isEmpty { break }
                totalBytesRead += Int64(block.count)
                totalPCMBytes = try checkedAccumulateWAVPCMBytes(
                    current: totalPCMBytes,
                    adding: Int64(block.count),
                    context: chunk.fileName
                )
                hasher.update(data: block)
                try outHandle.write(contentsOf: block)
            }

            if let expectedBytes, totalBytesRead != expectedBytes {
                throw FlightBundleError.invalidManifest(
                    "Chunk \(chunk.fileName) byte count \(totalBytesRead) does not match expected \(expectedBytes)."
                )
            }

            let actualSHA = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard actualSHA == expectedSHA else {
                throw FlightBundleError.checksumMismatch(fileName: chunk.fileName, expected: expectedSHA, actual: actualSHA)
            }
        }

        try outHandle.seek(toOffset: 0)
        let finalHeader = makeWAVHeader(
            dataByteCount: UInt32(totalPCMBytes),
            sampleRate: audioProtocol.rate,
            channels: audioProtocol.channels,
            bitsPerSample: audioProtocol.sampwidth * 8
        )
        try outHandle.write(contentsOf: finalHeader)
        try outHandle.synchronize()
        try outHandle.close()

        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }

        let bytesPerSecond = Double(max(1, audioProtocol.rate * audioProtocol.channels * audioProtocol.sampwidth))
        return Double(totalPCMBytes) / bytesPerSecond
    }

    /// Stitch all verified WAV chunks in a bundle sequentially into one playable 16 kHz mono WAV file.
    static func stitchChunksToWAV(bundleURL: URL, destinationURL: URL) throws -> TimeInterval {
        let loaded = try read(bundleURL: bundleURL, verifyChecksums: true)
        guard !loaded.chunks.isEmpty else {
            throw FlightBundleError.noAudioChunks(loaded.manifest.sessionID)
        }
        _ = try stitchVerifiedChunks(
            loaded.chunks,
            audioProtocol: loaded.audioProtocol,
            destinationURL: destinationURL,
            bundleDirectoryURL: loaded.directoryURL
        )
        return loaded.totalAudioDurationSeconds
    }

    static func stitchWAVFiles(
        _ chunkURLs: [URL],
        audioProtocol: BundleProtocolV1,
        destinationURL: URL
    ) throws -> TimeInterval {
        guard !chunkURLs.isEmpty else {
            throw FlightBundleError.noAudioChunks(destinationURL.lastPathComponent)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tempURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempURL) }

        // Write placeholder 44-byte WAV header first
        let placeholderHeader = makeWAVHeader(
            dataByteCount: 0,
            sampleRate: audioProtocol.rate,
            channels: audioProtocol.channels,
            bitsPerSample: audioProtocol.sampwidth * 8
        )
        try placeholderHeader.write(to: tempURL)

        let outHandle = try FileHandle(forUpdating: tempURL)
        defer { try? outHandle.close() }
        try outHandle.seekToEnd()

        var totalPCMBytes: Int64 = 0
        for chunkURL in chunkURLs {
            let inHandle = try FileHandle(forReadingFrom: chunkURL)
            defer { try? inHandle.close() }

            let headerData = try inHandle.read(upToCount: 44) ?? Data()
            guard headerData.count == 44,
                  String(data: headerData.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
                  String(data: headerData.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
                throw FlightBundleError.invalidWAVHeader(chunkURL.lastPathComponent)
            }

            // Stream remaining PCM bytes in 64 KB blocks
            while true {
                let block = try inHandle.read(upToCount: 65_536) ?? Data()
                if block.isEmpty { break }
                totalPCMBytes = try checkedAccumulateWAVPCMBytes(
                    current: totalPCMBytes,
                    adding: Int64(block.count),
                    context: chunkURL.lastPathComponent
                )
                try outHandle.write(contentsOf: block)
            }
        }

        // Patch final RIFF + data sizes in 44-byte header
        try outHandle.seek(toOffset: 0)
        let finalHeader = makeWAVHeader(
            dataByteCount: UInt32(totalPCMBytes),
            sampleRate: audioProtocol.rate,
            channels: audioProtocol.channels,
            bitsPerSample: audioProtocol.sampwidth * 8
        )
        try outHandle.write(contentsOf: finalHeader)
        try outHandle.synchronize()
        try outHandle.close()

        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }

        let bytesPerSecond = Double(max(1, audioProtocol.rate * audioProtocol.channels * audioProtocol.sampwidth))
        return Double(totalPCMBytes) / bytesPerSecond
    }

    static func makeWAVHeader(
        dataByteCount: UInt32,
        sampleRate: Int,
        channels: Int,
        bitsPerSample: Int
    ) -> Data {
        var header = Data(capacity: 44)
        let byteRate = UInt32(sampleRate * channels * (bitsPerSample / 8))
        let blockAlign = UInt16(channels * (bitsPerSample / 8))
        let riffSize = UInt32(36) + min(dataByteCount, UInt32.max - 36)

        header.append(contentsOf: "RIFF".utf8)
        header.appendLittleEndian(riffSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.appendLittleEndian(UInt32(16))         // Subchunk1Size (PCM)
        header.appendLittleEndian(UInt16(1))          // AudioFormat (1 = PCM)
        header.appendLittleEndian(UInt16(channels))
        header.appendLittleEndian(UInt32(sampleRate))
        header.appendLittleEndian(byteRate)
        header.appendLittleEndian(blockAlign)
        header.appendLittleEndian(UInt16(bitsPerSample))
        header.append(contentsOf: "data".utf8)
        header.appendLittleEndian(dataByteCount)
        return header
    }

    private static func readJSONL<T: Decodable>(at url: URL) throws -> [T] {
        let rawData: Data
        do {
            rawData = try readBoundedRegularFile(at: url, maxBytes: 64 * 1024 * 1024)
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return []
        }
        guard let content = String(data: rawData, encoding: .utf8) else {
            throw FlightBundleError.invalidManifest("\(url.lastPathComponent) is not valid UTF-8.")
        }
        var items: [T] = []
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { continue }
            do {
                items.append(try decoder.decode(T.self, from: data))
            } catch {
                logger.warning("Skipping malformed JSONL line in \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return items
    }

    /// Generate a stable UUIDv5-style identifier from a Pi session folder name so duplicate imports remain idempotent.
    static func deterministicUUID(forSessionID sessionID: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data("openefb.session:\(sessionID)".utf8)))
        var bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        bytes.6 = (bytes.6 & 0x0F) | 0x50 // version 5
        bytes.8 = (bytes.8 & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: bytes)
    }
}

nonisolated private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
