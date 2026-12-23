import Foundation

/// An opaque token representing a captured application target for text insertion.
///
/// Kept platform-free (AD-1) in `DictationKit` without any dependency on `ApplicationServices`
/// or `AXUIElement`. The adapter layer encapsulates the underlying native element reference.
public struct InsertionTarget: Sendable {

    /// Unique identifier for this target capture instance.
    public let id: UUID

    /// Optional closure providing access to the underlying native element.
    public let payload: (@MainActor @Sendable () -> Any?)?

    public init(id: UUID = UUID(), payload: (@MainActor @Sendable () -> Any?)? = nil) {
        self.id = id
        self.payload = payload
    }
}

/// Defines the non-throwing delivery contract for completed transcripts.
///
/// The delivery port reports copying, a paste request, or a failure to send paste,
/// and never throws. A paste request does not confirm insertion by the recipient.
public protocol DeliveryPort: Sendable {

    /// Delivers the verbatim transcript to the user's workflow, optionally targeting a captured UI element.
    ///
    /// - Parameters:
    ///   - transcript: The completed transcript entity.
    ///   - target: The UI element that had focus when recording stopped, if any.
    /// - Returns: The outcome describing which delivery path was taken.
    @discardableResult
    func deliver(_ transcript: Transcript, target: InsertionTarget?) async -> DeliveryOutcome
}

extension DeliveryPort {
    /// Delivers without a target, defaulting to standard delivery.
    @discardableResult
    public func deliver(_ transcript: Transcript) async -> DeliveryOutcome {
        await deliver(transcript, target: nil)
    }
}
