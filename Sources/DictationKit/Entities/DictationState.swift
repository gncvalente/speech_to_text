/// The state of the current dictation.
///
/// Only the states a dictation can actually reach today are declared here.
/// The remaining lifecycle states arrive with the stories that make them
/// reachable: `delivering` with clipboard delivery.
public enum DictationState: String, Hashable, Sendable {

    /// No dictation is in progress. The shortcut starts one.
    case idle

    /// Audio recording is in progress. The shortcut stops it.
    case recording

    /// Audio recording has completed and transcription is in flight.
    case transcribing
}
