//
//  LocalSyncProtocol.swift
//  efb-212
//
//  Wire types, constants, path-safety validators, 128-bit pairing secret generator,
//  TLS-PSK NWParameters, and per-destination serialization coordinator for
//  encrypted OpenEFB peer-to-peer cockpit recorder sync (_openefb-rec._tcp).
//

import CryptoKit
import Foundation
import Network
import Security

nonisolated enum LocalSyncConstants {
    static let serviceType = "_openefb-rec._tcp"
    static let bonjourDomain = "local."
    static let pinHeader = "X-OpenEFB-Pin"
    static let schemaVersion = 1
    static let streamChunkSize = 65_536
    static let maxRequestHeaderBytes = 16_384
    static let maxResponseHeaderBytes = 16_384
    static let maxMetadataResponseBytes = 16 * 1024 * 1024
}

nonisolated struct LocalSyncPeer: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let endpoint: NWEndpoint?
    let bundleCount: Int
    let advertisedPort: UInt16?
    let directURL: URL?

    init(
        id: String,
        name: String,
        endpoint: NWEndpoint? = nil,
        bundleCount: Int = 0,
        advertisedPort: UInt16? = nil,
        directURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.bundleCount = bundleCount
        self.advertisedPort = advertisedPort
        self.directURL = directURL
    }

    static func == (lhs: LocalSyncPeer, rhs: LocalSyncPeer) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.bundleCount == rhs.bundleCount
            && lhs.advertisedPort == rhs.advertisedPort
            && lhs.directURL == rhs.directURL
    }
}

nonisolated struct LocalSyncHealthResponse: Codable, Sendable, Equatable {
    let ok: Bool
    let schemaVersion: Int
    let bundleCount: Int

    enum CodingKeys: String, CodingKey {
        case ok
        case schemaVersion = "schema_version"
        case bundleCount = "bundle_count"
    }
}

nonisolated struct LocalSyncBundleSummary: Codable, Sendable, Identifiable, Equatable {
    var id: String { sessionID }

    let flightID: UUID
    let sessionID: String
    let source: BundleSource
    let startedAtUTC: String
    let endedAtUTC: String?
    let hasGPS: Bool
    let aircraftTail: String?
    let chunkCount: Int
    let totalAudioDurationSeconds: TimeInterval
    let totalBytes: Int64

    enum CodingKeys: String, CodingKey {
        case flightID = "flight_id"
        case sessionID = "session_id"
        case source
        case startedAtUTC = "started_at_utc"
        case endedAtUTC = "ended_at_utc"
        case hasGPS = "has_gps"
        case aircraftTail = "aircraft_tail"
        case chunkCount = "chunk_count"
        case totalAudioDurationSeconds = "total_audio_duration_seconds"
        case totalBytes = "total_bytes"
    }
}

nonisolated struct LocalSyncManifestPayload: Codable, Sendable {
    let manifest: BundleManifestV1
    let files: [BundleFileEntry]
}

nonisolated struct LocalSyncTransferProgress: Sendable, Equatable {
    let sessionID: String
    let completedFiles: Int
    let totalFiles: Int
    let bytesTransferred: Int64
    let totalBytes: Int64
    let currentFileName: String?
}

nonisolated struct LocalSyncFileTransferRecord: Sendable, Equatable {
    let fileName: String
    let requestedRangeHeader: String?
    let statusCode: Int
    let responseContentRange: String?
    let bytesReceivedFromNetwork: Int64
}

nonisolated enum LocalSyncError: LocalizedError, Sendable, Equatable {
    case unauthorized
    case tooManyAttempts
    case badRequest(String)
    case notFound(String)
    case rangeNotSatisfiable
    case httpError(Int, String)
    case invalidFileName(String)
    case checksumMismatch(fileName: String, expected: String, actual: String)
    case flightIDCollision(sessionID: String, existingFlightID: UUID, incomingFlightID: UUID)
    case destinationUnreadable(String)
    case responseTooLarge(String)
    case networkTimeout
    case invalidEndpoint(String)
    case serverFailed(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Pairing key rejected by recorder host (401)."
        case .tooManyAttempts:
            return "Too many failed pairing attempts (429). Restart Share Host for a new pairing key."
        case .badRequest(let detail):
            return "Invalid sync request: \(detail)"
        case .notFound(let detail):
            return "Requested bundle or file not found: \(detail)"
        case .rangeNotSatisfiable:
            return "Server rejected byte range resume request (416)."
        case .httpError(let code, let detail):
            return "Sync HTTP \(code): \(detail)"
        case .invalidFileName(let name):
            return "Rejected unsafe bundle path component: \(name)"
        case .checksumMismatch(let fileName, let expected, let actual):
            return "SHA-256 checksum mismatch for \(fileName) (expected \(expected), got \(actual))."
        case .flightIDCollision(let sessionID, let existingFlightID, let incomingFlightID):
            return "Flight identity collision for session \(sessionID): existing \(existingFlightID), incoming \(incomingFlightID)."
        case .destinationUnreadable(let detail):
            return "Existing bundle manifest at destination is unreadable; refusing to overwrite recoverable audio (\(detail))."
        case .responseTooLarge(let detail):
            return "Peer response exceeded size limit: \(detail)"
        case .networkTimeout:
            return "Recorder sync connection timed out."
        case .invalidEndpoint(let detail):
            return "Cannot resolve recorder endpoint: \(detail)"
        case .serverFailed(let detail):
            return "Local sync server error: \(detail)"
        }
    }
}

nonisolated enum LocalSyncSecurity {
    /// Constant-time UTF-8 string comparison for pairing secret authentication.
    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var diff = UInt8(truncatingIfNeeded: a.count ^ b.count)
        let maxLen = max(a.count, b.count)
        for i in 0..<maxLen {
            let byteA: UInt8 = i < a.count ? a[i] : 0
            let byteB: UInt8 = i < b.count ? b[i] : 0
            diff |= (byteA ^ byteB)
        }
        return diff == 0 && a.count == b.count
    }

    /// Normalize user-entered pairing keys by uppercasing and stripping hyphens/whitespace.
    static func normalizePairingSecret(_ raw: String) -> String {
        raw.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    }

    /// Generate a 128-bit cryptographic random pairing secret encoded in grouped Base32 (26 chars).
    /// High entropy prevents offline dictionary guessing even if TLS handshake traces are captured.
    static func generatePairingSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices {
                bytes[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
            }
        }
        let encoded = encodeBase32(bytes)
        var groups: [String] = []
        var idx = encoded.startIndex
        while idx < encoded.endIndex {
            let end = encoded.index(idx, offsetBy: 4, limitedBy: encoded.endIndex) ?? encoded.endIndex
            groups.append(String(encoded[idx..<end]))
            idx = end
        }
        return groups.joined(separator: "-")
    }

    private static func encodeBase32(_ bytes: [UInt8]) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var result = ""
        var buffer: UInt32 = 0
        var bitsLeft = 0
        for byte in bytes {
            buffer = (buffer << 8) | UInt32(byte)
            bitsLeft += 8
            while bitsLeft >= 5 {
                let index = Int((buffer >> (bitsLeft - 5)) & 0x1F)
                result.append(alphabet[index])
                bitsLeft -= 5
            }
        }
        if bitsLeft > 0 {
            let index = Int((buffer << (5 - bitsLeft)) & 0x1F)
            result.append(alphabet[index])
        }
        return result
    }

    /// Derive a 256-bit pre-shared key from the normalized pairing secret via HKDF-SHA256
    /// and configure an encrypted, mutually authenticated TLS-PSK NWParameters transport.
    static func makeTLSParameters(pin: String) -> NWParameters {
        let normalized = normalizePairingSecret(pin)
        let tlsOptions = NWProtocolTLS.Options()
        let keyData = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(normalized.utf8)),
            salt: Data("openefb-p2p-sync-v1".utf8),
            info: Data("tls-psk".utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) }

        let psk = keyData.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("openefb-sync-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }

        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        if let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)) {
            sec_protocol_options_append_tls_ciphersuite(tlsOptions.securityProtocolOptions, suite)
        }
        sec_protocol_options_add_pre_shared_key(
            tlsOptions.securityProtocolOptions,
            psk as __DispatchData,
            identity as __DispatchData
        )

        let params = NWParameters(tls: tlsOptions)
        params.includePeerToPeer = true
        return params
    }

    /// Reject unsafe raw URI segments before percent-decoding (%2e, %2f, %5c, %00, ..).
    static func isSafeRawURISegment(_ rawSegment: String) -> Bool {
        guard !rawSegment.isEmpty else { return false }
        let lower = rawSegment.lowercased()
        if lower.contains("..") || lower.contains("%2e") || lower.contains("%2f") || lower.contains("%5c") || lower.contains("%00") {
            return false
        }
        if rawSegment.contains("/") || rawSegment.contains("\\") || rawSegment.contains("\0") {
            return false
        }
        guard let decoded = rawSegment.removingPercentEncoding else { return false }
        return isSafeBundleComponent(decoded)
    }

    /// Strict validation for single bundle directory names and filenames inside a bundle.
    static func isSafeBundleComponent(_ component: String) -> Bool {
        guard !component.isEmpty,
              component != ".",
              component != "..",
              !component.hasPrefix("."),
              !component.contains(".."),
              !component.contains("/"),
              !component.contains("\\"),
              !component.contains("\0"),
              !component.contains("%") else {
            return false
        }
        return component.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }

    /// Validate all manifest entries have safe names, nonnegative sizes, and Int64-safe total.
    static func validatedTotalBytes(for files: [BundleFileEntry]) throws -> Int64 {
        var total: Int64 = 0
        var seenNames = Set<String>()
        for entry in files {
            guard isSafeBundleComponent(entry.name) else {
                throw LocalSyncError.invalidFileName(entry.name)
            }
            guard seenNames.insert(entry.name.lowercased()).inserted else {
                throw LocalSyncError.badRequest("Duplicate destination filename in manifest: \(entry.name)")
            }
            guard entry.bytes >= 0 else {
                throw LocalSyncError.badRequest("Negative file size for \(entry.name)")
            }
            let (next, overflow) = total.addingReportingOverflow(entry.bytes)
            guard !overflow else {
                throw LocalSyncError.badRequest("Manifest total byte size overflows Int64")
            }
            total = next
        }
        return total
    }

    /// Parse manual host:port or https://host:port into a scoped NWEndpoint hostPort.
    static func parseHostPortEndpoint(_ rawInput: String) -> NWEndpoint? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let components = URLComponents(string: candidate),
              let host = components.host,
              !host.isEmpty,
              let portInt = components.port,
              portInt > 0,
              portInt <= Int(UInt16.max),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(portInt)) else {
            return nil
        }
        return .hostPort(host: NWEndpoint.Host(host), port: nwPort)
    }
}

/// Serializes identity verification and atomic replacement per canonical destination bundle path
/// across P2P sync downloads and AirDrop `.openefb` package imports.
nonisolated final class BundleDestinationCoordinator: Sendable {
    static let shared = BundleDestinationCoordinator()

    private final class LockEntry {
        let lock = NSLock()
        var activeCount: Int = 0
    }

    private let guardLock = NSLock()
    nonisolated(unsafe) private var pathLocks: [String: LockEntry] = [:]

    var activeEntryCount: Int {
        guardLock.lock()
        defer { guardLock.unlock() }
        return pathLocks.count
    }

    private func acquireEntry(for url: URL) -> (key: String, entry: LockEntry) {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
        guardLock.lock()
        defer { guardLock.unlock() }
        let entry: LockEntry
        if let existing = pathLocks[key] {
            entry = existing
        } else {
            entry = LockEntry()
            pathLocks[key] = entry
        }
        entry.activeCount += 1
        return (key, entry)
    }

    private func releaseEntry(key: String, entry: LockEntry) {
        guardLock.lock()
        defer { guardLock.unlock() }
        entry.activeCount = max(0, entry.activeCount - 1)
        if entry.activeCount == 0, pathLocks[key] === entry {
            pathLocks.removeValue(forKey: key)
        }
    }

    func withLock<T>(for destinationURL: URL, _ body: () throws -> T) rethrows -> T {
        let (key, entry) = acquireEntry(for: destinationURL)
        entry.lock.lock()
        defer {
            entry.lock.unlock()
            releaseEntry(key: key, entry: entry)
        }
        return try body()
    }

    /// Strict existing-destination guard: if `destinationURL` exists, its `manifest.json` MUST be readable
    /// AND its `flightID` MUST match `incomingFlightID`. Never swallows unreadable manifests with `try?`.
    static func verifyDestinationCanBeReplaced(
        at destinationURL: URL,
        incomingFlightID: UUID,
        sessionID: String
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destinationURL.path) else {
            return
        }
        let manifestURL = destinationURL.appendingPathComponent("manifest.json")
        let manifestData: Data
        let existingManifest: BundleManifestV1
        do {
            manifestData = try Data(contentsOf: manifestURL)
            existingManifest = try JSONDecoder().decode(BundleManifestV1.self, from: manifestData)
        } catch {
            throw LocalSyncError.destinationUnreadable(
                "\(destinationURL.lastPathComponent): \(error.localizedDescription)"
            )
        }
        guard existingManifest.flightID == incomingFlightID else {
            throw LocalSyncError.flightIDCollision(
                sessionID: sessionID,
                existingFlightID: existingManifest.flightID,
                incomingFlightID: incomingFlightID
            )
        }
    }
}
