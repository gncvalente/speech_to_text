import Foundation

/// The completed text produced for a dictation.
///
/// Standard and continuous modes contain verbatim provider text. Assisted mode
/// contains the final generated text ready for delivery.
public struct Transcript: Hashable, Sendable {

    /// The identity of the owning dictation.
    public let id: DictationID

    /// The completed text ready for persistence and delivery.
    public let text: String

    /// Creates a transcript entity.
    ///
    /// - Parameters:
    ///   - id: The identity of the owning dictation.
    ///   - text: The completed dictation text.
    public init(id: DictationID, text: String) {
        self.id = id
        self.text = text
    }
}
