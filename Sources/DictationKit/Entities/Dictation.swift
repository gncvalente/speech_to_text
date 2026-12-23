import Foundation

/// A single act of dictation, from the moment it starts until it resolves.
///
/// A `Dictation` is created by `DictationCoordinator` when the user starts one,
/// and is the only place its identity and state live while it is in progress.
/// Mutable snapshots compare by value; use `DictationID` as a dictionary/set key.
public struct Dictation: Equatable, Sendable {

    /// The identity of this dictation. Generated here, in the core, when the
    /// dictation starts — never by a database and never by an adapter.
    public let id: DictationID

    /// The instant the dictation started, in absolute time.
    ///
    /// The core keeps a `Date`. Rendering it as UTC ISO-8601 text is the store
    /// adapter's concern, and converting it to local time is the view layer's.
    public let startedAt: Date

    /// Where this dictation currently is in its lifecycle.
    public var state: DictationState

    /// Available text: verbatim for standard/continuous, generated for assisted.
    public var transcript: String?

    /// The reason for failure, if the dictation failed.
    public var failureReason: String?

    /// Whether a manual retry could potentially succeed (AD-8).
    public var retryable: Bool

    /// Creates a dictation that has just started recording.
    public init(id: DictationID, startedAt: Date) {
        self.id = id
        self.startedAt = startedAt
        self.state = .recording
        self.transcript = nil
        self.failureReason = nil
        self.retryable = true
    }

    /// Reconstructs a dictation loaded from disk with an existing state and metadata.
    public init(
        id: DictationID,
        startedAt: Date,
        state: DictationState,
        transcript: String? = nil,
        failureReason: String? = nil,
        retryable: Bool = true
    ) {
        self.id = id
        self.startedAt = startedAt
        self.state = state
        self.transcript = transcript
        self.failureReason = failureReason
        self.retryable = retryable
    }
}
