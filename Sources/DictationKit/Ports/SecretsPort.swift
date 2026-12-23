import Foundation

/// Persistent storage for sensitive API credentials.
///
/// The core interacts with secret storage exclusively through this port;
/// no macOS `Security.framework` types cross this boundary (AR-4, AR-20).
public protocol SecretsPort: Sendable {

    /// Persists the Groq API key to secure storage.
    ///
    /// - Parameter key: The plaintext API key to persist.
    /// - Throws: `SecretsFailure.saveFailed` if writing to secure storage fails.
    func saveAPIKey(_ key: String) async throws(SecretsFailure)

    /// Retrieves the stored Groq API key from secure storage.
    ///
    /// - Returns: The stored API key, or `nil` if no key is configured.
    /// - Throws: `SecretsFailure.readFailed` if querying secure storage fails.
    func fetchAPIKey() async throws(SecretsFailure) -> String?

    /// Removes the stored Groq API key from secure storage.
    ///
    /// - Throws: `SecretsFailure.deleteFailed` if removing from secure storage fails.
    func deleteAPIKey() async throws(SecretsFailure)

    /// Checks whether a Groq API key is currently stored.
    ///
    /// - Returns: `true` if a key is stored, `false` otherwise.
    /// - Throws: `SecretsFailure.readFailed` if checking secure storage fails.
    func hasAPIKey() async throws(SecretsFailure) -> Bool
}

/// Why a secret storage operation failed.
///
/// The core decides nothing about how this reads to a person: the shell turns
/// a case into a sentence. Platform errors (macOS Security OSStatus) are classified
/// at the adapter boundary into these typed cases.
public enum SecretsFailure: Error, Hashable, Sendable {

    /// Writing or updating a secret in secure storage failed.
    case saveFailed

    /// Reading or querying a secret from secure storage failed.
    case readFailed

    /// Deleting a secret from secure storage failed.
    case deleteFailed
}

/// A type-safe container for an API secret that redacts its value in descriptions and debug logs (AR-12).
public struct SecretKey: Sendable, Equatable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {

    /// The underlying secret string.
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    /// Redacted description to ensure secrets never leak into logs or string formatters.
    public var description: String {
        "<redacted>"
    }

    /// Redacted debug description to ensure secrets never leak into debug dumps.
    public var debugDescription: String {
        "<redacted>"
    }
}
