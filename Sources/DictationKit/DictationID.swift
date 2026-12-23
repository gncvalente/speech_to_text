import Foundation

/// Stable identity of a single dictation.
///
/// A `DictationID` is created once when a dictation starts and never changes
/// afterwards. Its string form is stable across processes, which makes it safe
/// to persist and to use as a log correlation key.
public struct DictationID: RawRepresentable, Codable, Hashable, Sendable {

    /// The underlying value.
    public let rawValue: UUID

    /// Creates a brand new, unique identity.
    public init() {
        self.rawValue = UUID()
    }

    /// Creates an identity from an existing `UUID`.
    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    /// Recreates an identity from its stable string form.
    ///
    /// Returns `nil` when `string` is not a valid identity.
    public init?(string: String) {
        guard let uuid = UUID(uuidString: string) else { return nil }
        self.rawValue = uuid
    }

    /// The stable string form of this identity.
    public var stringValue: String {
        rawValue.uuidString
    }
}

extension DictationID: CustomStringConvertible {
    public var description: String { stringValue }
}

