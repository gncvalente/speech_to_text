import Foundation
import OSLog
import Security

import DictationKit

/// macOS Keychain adapter implementing `SecretsPort` via `Security.framework`.
///
/// Persists the Groq API key securely in the system Keychain (AR-12, AD-9).
/// The API key is stored strictly in the Keychain; it never appears in `UserDefaults`,
/// preferences files, database columns, or logs.
public final class KeychainSecrets: SecretsPort, Sendable, CustomStringConvertible, CustomDebugStringConvertible {

    nonisolated private static let log = Logger(subsystem: AdapterLog.subsystem, category: "secrets")

    /// The Keychain service identifier.
    public let service: String

    /// The Keychain account identifier.
    public let account: String

    public init(
        service: String = "app_speech_to_text.groq",
        account: String = "groq-api-key"
    ) {
        self.service = service
        self.account = account
    }

    /// Persists the API key to macOS Keychain.
    public func saveAPIKey(_ key: String) async throws(SecretsFailure) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Self.log.error("Attempted to save empty API key to Keychain")
            throw .saveFailed
        }

        let data = Data(trimmed.utf8)

        let attributes: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecValueData: data
        ]

        let addStatus = SecItemAdd(attributes as CFDictionary, nil)

        if addStatus == errSecDuplicateItem {
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: account
            ]
            let updateAttributes: [CFString: Any] = [
                kSecValueData: data
            ]

            let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            if updateStatus != errSecSuccess {
                Self.log.error("Failed to update API key in Keychain: OSStatus \(updateStatus, privacy: .public)")
                throw .saveFailed
            }
        } else if addStatus != errSecSuccess {
            Self.log.error("Failed to add API key to Keychain: OSStatus \(addStatus, privacy: .public)")
            throw .saveFailed
        }

        Self.log.info("API key saved to Keychain")
    }

    /// Fetches the API key from macOS Keychain on point-of-use.
    public func fetchAPIKey() async throws(SecretsFailure) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }

        guard status == errSecSuccess else {
            Self.log.error("Failed to fetch API key from Keychain: OSStatus \(status, privacy: .public)")
            throw .readFailed
        }

        guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            Self.log.error("Keychain item data was corrupted or not valid UTF-8")
            throw .readFailed
        }

        return key
    }

    /// Removes the API key from macOS Keychain.
    public func deleteAPIKey() async throws(SecretsFailure) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]

        let status = SecItemDelete(query as CFDictionary)

        if status == errSecSuccess || status == errSecItemNotFound {
            Self.log.info("API key removed from Keychain")
            return
        }

        Self.log.error("Failed to delete API key from Keychain: OSStatus \(status, privacy: .public)")
        throw .deleteFailed
    }

    /// Checks whether an API key exists in the Keychain without loading secret data into memory.
    public func hasAPIKey() async throws(SecretsFailure) -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: false,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        let status = SecItemCopyMatching(query as CFDictionary, nil)

        if status == errSecSuccess {
            return true
        }

        if status == errSecItemNotFound {
            return false
        }

        Self.log.error("Failed to check API key presence in Keychain: OSStatus \(status, privacy: .public)")
        throw .readFailed
    }

    /// Operation type for error classification.
    public enum SecretOperation: Sendable {
        case save
        case read
        case delete
    }

    /// Classifies an OSStatus code into a typed `SecretsFailure` for a given operation.
    public static func classify(status: OSStatus, operation: SecretOperation) -> SecretsFailure? {
        if status == errSecSuccess { return nil }
        if (operation == .read || operation == .delete) && status == errSecItemNotFound { return nil }
        switch operation {
        case .save:
            return .saveFailed
        case .read:
            return .readFailed
        case .delete:
            return .deleteFailed
        }
    }

    public var description: String {
        "KeychainSecrets(service: \(service), account: \(account))"
    }

    public var debugDescription: String {
        "KeychainSecrets(service: \(service), account: \(account))"
    }
}
