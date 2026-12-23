import Foundation
import DictationKit

/// An in-memory fake delivery adapter for offline testing.
///
/// Records delivered transcripts and returns configurable delivery outcomes
/// without interacting with AppKit or NSPasteboard (AR-17, AD-13).
public actor FakeDelivery: DeliveryPort {

    /// Transcripts delivered so far in chronological order.
    public private(set) var deliveredTranscripts: [Transcript] = []

    /// How many deliveries have occurred.
    public var deliveryCount: Int {
        deliveredTranscripts.count
    }

    /// The outcome to return on `deliver(_:)` (defaults to `.copied`).
    public var simulatedOutcome: DeliveryOutcome = .copied

    /// The most recently targeted insertion target, if any.
    public private(set) var lastDeliveredTarget: InsertionTarget?

    /// Targets delivered so far in chronological order.
    public private(set) var deliveredTargets: [InsertionTarget?] = []

    /// Creates a fake delivery adapter.
    ///
    /// - Parameter simulatedOutcome: The outcome returned when transcripts are delivered.
    public init(simulatedOutcome: DeliveryOutcome = .copied) {
        self.simulatedOutcome = simulatedOutcome
    }

    @discardableResult
    public func deliver(_ transcript: Transcript, target: InsertionTarget? = nil) async -> DeliveryOutcome {
        deliveredTranscripts.append(transcript)
        deliveredTargets.append(target)
        lastDeliveredTarget = target
        return simulatedOutcome
    }

    /// Returns the most recently delivered transcript, if any.
    public var lastDeliveredTranscript: Transcript? {
        deliveredTranscripts.last
    }

    /// Resets captured state.
    public func reset() {
        deliveredTranscripts.removeAll()
        deliveredTargets.removeAll()
        lastDeliveredTarget = nil
    }

    /// Configures the simulated outcome for future deliveries.
    public func setSimulatedOutcome(_ outcome: DeliveryOutcome) {
        self.simulatedOutcome = outcome
    }
}
