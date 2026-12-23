import Foundation

/// Why a dictation's recording stopped.
///
/// Read by the shell so the Overlay can show a distinct indication for an
/// automatic stop versus a user-initiated one.
public enum StopReason: Sendable, Equatable {

    /// The user toggled the shortcut to stop recording.
    case manual

    /// Recording reached `DictationCoordinator.maxRecordingDuration` and was
    /// stopped automatically.
    case durationLimitReached

    /// A terminal capture error stopped the session without waiting for a shortcut.
    case captureFailure

    /// Processing could not keep up; retained audio allows recovery without unbounded tasks.
    case backlogLimitReached
}
