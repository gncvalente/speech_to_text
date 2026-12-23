import Foundation

/// The operational mode of a dictation session.
public enum DictationMode: String, Hashable, Sendable {

    /// Single-shot standard dictation mode (stops manually or at the 120s duration cap, then transcribes).
    case standard

    /// Continuous long dictation mode.
    case continuous

    /// Single-shot dictation transformed by the configured AI rules.
    case assisted

    public var recordingDurationLimit: TimeInterval? {
        switch self {
        case .standard: return 120
        case .continuous: return nil
        case .assisted: return 300
        }
    }
}
