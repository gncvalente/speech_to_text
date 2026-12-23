import Foundation

/// The path taken to deliver a completed transcript.
///
/// A synthesized paste request is reported without claiming verified insertion.
public enum DeliveryOutcome: String, Hashable, Sendable {

    /// The transcript was written to the system clipboard.
    case copied

    /// The app posted a paste request at the validated cursor position.
    case pasteRequested

    /// No paste was sent. The previous clipboard is preserved; the transcript
    /// remains available through the explicit Paste Last Transcript command.
    case notPasted
}
