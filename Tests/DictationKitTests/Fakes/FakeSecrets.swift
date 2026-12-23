import Foundation
import DictationKit

/// In-memory fake implementation of `SecretsPort` for offline unit testing (AR-17).
///
/// Enables unit tests to verify key storage, retrieval, deletion, presence checks,
/// and error handling without touching the macOS Keychain.
public actor FakeSecrets: SecretsPort, CustomStringConvertible, CustomDebugStringConvertible {

    private var storedKey: String?

    /// Number of times `saveAPIKey` was called.
    public private(set) var saveCount = 0

    /// Number of times `fetchAPIKey` was called.
    public private(set) var fetchCount = 0

    /// Number of times `deleteAPIKey` was called.
    public private(set) var deleteCount = 0

    /// Number of times `hasAPIKey` was called.
    public private(set) var hasCount = 0

    /// Set to inject a failure on the next secrets operation.
    public var nextFailure: SecretsFailure?

    public init(initialKey: String? = nil) {
        self.storedKey = initialKey
    }

    public func saveAPIKey(_ key: String) async throws(SecretsFailure) {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }
        saveCount += 1
        storedKey = key
    }

    public func fetchAPIKey() async throws(SecretsFailure) -> String? {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }
        fetchCount += 1
        return storedKey
    }

    public func deleteAPIKey() async throws(SecretsFailure) {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }
        deleteCount += 1
        storedKey = nil
    }

    public func hasAPIKey() async throws(SecretsFailure) -> Bool {
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }
        hasCount += 1
        return storedKey != nil
    }

    /// Test helper to directly set stored key.
    public func setAPIKey(_ key: String?) {
        self.storedKey = key
    }

    /// Test helper to inject failure.
    public func setNextFailure(_ failure: SecretsFailure?) {
        self.nextFailure = failure
    }

    /// Test helper to inspect stored key.
    public func getStoredKey() -> String? {
        return storedKey
    }

    nonisolated public var description: String {
        "FakeSecrets"
    }

    nonisolated public var debugDescription: String {
        "FakeSecrets"
    }
}
