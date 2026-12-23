import Foundation

/// The display state of the non-activating floating overlay panel.
///
/// Encapsulates the visual state of the overlay and its lifecycle classification
/// rules (whether a state auto-dismisses after a timeout or persists until
/// explicitly dismissed or overwritten).
public enum OverlayState: Equatable, Hashable, Sendable {

    /// No overlay is visible.
    case idle

    /// Active dictation recording is underway, started at `startedAt`.
    ///
    /// Displays a prominent recording indicator and a live mode-specific countdown.
    case recording(startedAt: Date, durationLimit: TimeInterval)

    /// Continuous dictation is active and has no duration countdown.
    case continuousRecording(startedAt: Date)

    /// Continuous dictation is actively receiving speech.
    case continuousSpeaking(startedAt: Date)

    /// Continuous dictation is counting sustained silence before rollover.
    case continuousPausing(startedAt: Date, pauseStartedAt: Date)

    /// A continuous chunk is being sent to the transcription service.
    case continuousTranscribing(startedAt: Date)

    /// A continuous chunk was inserted and capture is ready for more speech.
    case continuousInserted(startedAt: Date)

    /// Audio recording has completed and speech is actively being converted to text.
    case transcribing

    /// Recording was stopped automatically because it reached
    /// the active mode's duration limit, and transcription is now
    /// in flight for the audio captured so far.
    ///
    /// Visually distinct from every user-initiated-stop indication. The
    /// coordinator's `.idle` resolution supersedes this with the eventual
    /// outcome (`.copied`/`.success`/`.error`) — it never persists forever.
    case timeLimitReached

    /// The verbatim transcript was placed onto the clipboard. Auto-dismisses after 2.0s.
    case copied

    /// A paste request was posted at the validated cursor position. Auto-dismisses after 2.0s.
    case pasteRequested

    /// A successful operation or terminal confirmation state (e.g., transcription complete, copied to clipboard).
    /// Auto-dismisses after a 2-second delay.
    case success(String)

    /// A failure or permission error (e.g., microphone permission denied, audio capture failure).
    /// Persists indefinitely until dismissed by user interaction or the next dictation starts.
    case error(String)

    /// Whether this state should automatically dismiss after a duration.
    ///
    /// Extensible classification property (AR-13): success and confirmation states
    /// return `true`, while idle, recording, transcribing, and error states return `false`.
    public var autoDismisses: Bool {
        switch self {
        case .idle, .recording, .continuousRecording, .continuousSpeaking, .continuousPausing,
             .continuousTranscribing, .continuousInserted, .transcribing, .timeLimitReached, .error:
            return false
        case .copied, .pasteRequested, .success:
            return true
        }
    }

    /// Whether this state represents an active recording.
    public var isRecording: Bool {
        if case .recording = self { return true }
        if case .continuousRecording = self { return true }
        if case .continuousSpeaking = self { return true }
        if case .continuousPausing = self { return true }
        if case .continuousTranscribing = self { return true }
        if case .continuousInserted = self { return true }
        return false
    }

    /// Whether this state represents active transcription.
    public var isTranscribing: Bool {
        if case .transcribing = self { return true }
        if case .continuousTranscribing = self { return true }
        return false
    }

    /// Whether this state represents the automatic duration-limit stop.
    public var isTimeLimitReached: Bool {
        if case .timeLimitReached = self { return true }
        return false
    }

    /// Whether this state represents copied to clipboard.
    public var isCopied: Bool {
        if case .copied = self { return true }
        return false
    }

    /// Whether this state represents a posted paste request.
    public var isPasteRequested: Bool {
        if case .pasteRequested = self { return true }
        return false
    }

    /// Whether this state represents a success or confirmation.
    public var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    /// Whether this state represents an error condition.
    public var isError: Bool {
        if case .error = self { return true }
        return false
    }

    /// Whether this state is idle.
    public var isIdle: Bool {
        if case .idle = self { return true }
        return false
    }

    /// The default auto-dismiss duration in seconds for auto-dismissing states.
    public var autoDismissDuration: TimeInterval {
        2.0
    }
}
