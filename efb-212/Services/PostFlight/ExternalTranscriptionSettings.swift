//
//  ExternalTranscriptionSettings.swift
//  efb-212
//
//  Generic, user-configured External STT endpoint settings (off by default).
//  Stores non-secret preferences in UserDefaults and bearer tokens strictly
//  in iOS Keychain — never in UserDefaults, git, or diagnostic logs.
//

import Foundation
import Security

nonisolated enum ExternalSTTKeychainError: Error, LocalizedError, Equatable, Sendable {
    case unexpectedStatus(OSStatus)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain operation failed (status \(status))."
        case .encodingFailed:
            return "Failed to encode credential for Keychain storage."
        }
    }
}

nonisolated protocol ExternalSTTKeychainStore: Sendable {
    func readToken(for account: String) throws -> String?
    func saveToken(_ token: String, for account: String) throws
    func deleteToken(for account: String) throws
}

nonisolated struct KeychainExternalSTTStore: ExternalSTTKeychainStore, Sendable {
    let service: String

    init(service: String = "app.openefb.external-stt") {
        self.service = service
    }

    private func baseQuery(for account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func readToken(for account: String) throws -> String? {
        var query = baseQuery(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw ExternalSTTKeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data,
              let token = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func saveToken(_ token: String, for account: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try deleteToken(for: account)
            return
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw ExternalSTTKeychainError.encodingFailed
        }

        let query = baseQuery(for: account)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw ExternalSTTKeychainError.unexpectedStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw ExternalSTTKeychainError.unexpectedStatus(addStatus)
        }
    }

    func deleteToken(for account: String) throws {
        let status = SecItemDelete(baseQuery(for: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ExternalSTTKeychainError.unexpectedStatus(status)
        }
    }
}

nonisolated struct ExternalTranscriptionConfig: Codable, Sendable, Equatable {
    static let defaultTimeoutSeconds: TimeInterval = 60.0
    static let validTimeoutRange: ClosedRange<TimeInterval> = 5.0...300.0

    var isEnabled: Bool
    var baseURLString: String
    var modelID: String
    var timeoutSeconds: TimeInterval

    init(
        isEnabled: Bool = false,
        baseURLString: String = "",
        modelID: String = "",
        timeoutSeconds: TimeInterval = Self.defaultTimeoutSeconds
    ) {
        self.isEnabled = isEnabled
        self.baseURLString = baseURLString
        self.modelID = modelID
        self.timeoutSeconds = Self.clampedTimeout(timeoutSeconds)
    }

    static func clampedTimeout(_ raw: TimeInterval) -> TimeInterval {
        guard raw.isFinite else { return defaultTimeoutSeconds }
        return min(max(raw, validTimeoutRange.lowerBound), validTimeoutRange.upperBound)
    }

    static func validatedBaseURL(from raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }
        return components.url
    }

    static func originKey(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        let effectivePort = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(effectivePort)"
    }

    var validatedBaseURL: URL? {
        Self.validatedBaseURL(from: baseURLString)
    }

    var normalizedModelID: String {
        modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isReadyForTranscription: Bool {
        isEnabled && validatedBaseURL != nil && !normalizedModelID.isEmpty
    }
}

nonisolated final class ExternalTranscriptionSettingsStore: @unchecked Sendable {
    static let enabledKey = "openefb.externalSTT.enabled"
    static let baseURLKey = "openefb.externalSTT.baseURL"
    static let modelIDKey = "openefb.externalSTT.modelID"
    static let timeoutSecondsKey = "openefb.externalSTT.timeoutSeconds"

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let keychain: any ExternalSTTKeychainStore

    init(
        defaults: UserDefaults = .standard,
        keychain: any ExternalSTTKeychainStore = KeychainExternalSTTStore()
    ) {
        self.defaults = defaults
        self.keychain = keychain
    }

    func loadConfig() -> ExternalTranscriptionConfig {
        lock.withLock {
            let isEnabled = defaults.bool(forKey: Self.enabledKey)
            let baseURLString = defaults.string(forKey: Self.baseURLKey) ?? ""
            let modelID = defaults.string(forKey: Self.modelIDKey) ?? ""
            let storedTimeout = defaults.object(forKey: Self.timeoutSecondsKey) as? Double
                ?? ExternalTranscriptionConfig.defaultTimeoutSeconds
            return ExternalTranscriptionConfig(
                isEnabled: isEnabled,
                baseURLString: baseURLString,
                modelID: modelID,
                timeoutSeconds: storedTimeout
            )
        }
    }

    func saveConfig(_ config: ExternalTranscriptionConfig) {
        lock.withLock {
            defaults.set(config.isEnabled, forKey: Self.enabledKey)
            defaults.set(config.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.baseURLKey)
            defaults.set(config.normalizedModelID, forKey: Self.modelIDKey)
            defaults.set(ExternalTranscriptionConfig.clampedTimeout(config.timeoutSeconds), forKey: Self.timeoutSecondsKey)
        }
    }

    func loadToken(for baseURL: URL) throws -> String? {
        guard let account = ExternalTranscriptionConfig.originKey(for: baseURL) else {
            return nil
        }
        return try keychain.readToken(for: account)
    }

    func saveToken(_ token: String, for baseURL: URL) throws {
        guard let account = ExternalTranscriptionConfig.originKey(for: baseURL) else {
            throw ExternalSTTError.invalidConfiguration("Enter a valid http:// or https:// base URL before saving a token.")
        }
        try keychain.saveToken(token, for: account)
    }

    func deleteToken(for baseURL: URL) throws {
        guard let account = ExternalTranscriptionConfig.originKey(for: baseURL) else {
            return
        }
        try keychain.deleteToken(for: account)
    }

    func buildClient(session: URLSession = .shared) throws -> ExternalSTTClient {
        let config = loadConfig()
        guard config.isEnabled else {
            throw ExternalSTTError.invalidConfiguration("External STT is disabled in Settings.")
        }
        guard let baseURL = config.validatedBaseURL else {
            throw ExternalSTTError.invalidConfiguration("Enter a valid http:// or https:// base URL for External STT.")
        }
        let model = config.normalizedModelID
        guard !model.isEmpty else {
            throw ExternalSTTError.invalidConfiguration("Enter a model ID in External STT Settings.")
        }
        let token = try loadToken(for: baseURL)
        return ExternalSTTClient(
            baseURL: baseURL,
            modelID: model,
            apiToken: token,
            timeoutSeconds: config.timeoutSeconds,
            session: session
        )
    }
}
