import Observation

import DictationKit

/// What the interface believes the current dictation state to be.
///
/// A projection, not the truth: `DictationCoordinator` owns the state and this
/// is written only by the task observing its transitions. Nothing else assigns
/// to it, and no view infers state from anywhere else.
@MainActor
@Observable
final class DictationStatus {

    /// The most recent state observed from the coordinator.
    var state: DictationState = .idle
    var hasLastTranscript = false
}
