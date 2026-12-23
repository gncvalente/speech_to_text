import Foundation
import Synchronization

/// Configuration parameters for voice activity and technical pause detection.
public struct PauseDetectorConfiguration: Sendable, Hashable {

    /// Duration of sustained silence required to trigger a technical pause (default 1.5s).
    public let pauseThreshold: TimeInterval

    /// Minimum duration of continuous speech required before entering pause timing (default 0.5s).
    /// Speech shorter than this is treated as transient noise / click.
    public let minSpeechDuration: TimeInterval

    /// Initial estimate of ambient noise floor in dBFS (default -55.0 dBFS).
    public let initialNoiseFloor: Float

    /// Offset added to the noise floor to establish the speech detection threshold (default 10.0 dB).
    public let speechThresholdOffset: Float

    /// Minimum absolute speech detection threshold in dBFS (default -50.0 dBFS).
    public let minSpeechThreshold: Float

    /// Adaptation smoothing factor for noise floor auto-calibration (default 0.1).
    public let adaptationRate: Float

    /// Invalid or non-finite settings use the corresponding safe default.
    public init(
        pauseThreshold: TimeInterval = 1.5,
        minSpeechDuration: TimeInterval = 0.5,
        initialNoiseFloor: Float = -55.0,
        speechThresholdOffset: Float = 10.0,
        minSpeechThreshold: Float = -50.0,
        adaptationRate: Float = 0.1
    ) {
        self.pauseThreshold = pauseThreshold.isFinite && pauseThreshold > 0 ? pauseThreshold : 1.5
        self.minSpeechDuration = minSpeechDuration.isFinite && minSpeechDuration >= 0 ? minSpeechDuration : 0.5
        self.initialNoiseFloor = initialNoiseFloor.isFinite && (-160...0).contains(initialNoiseFloor) ? initialNoiseFloor : -55
        self.speechThresholdOffset = speechThresholdOffset.isFinite && (0...160).contains(speechThresholdOffset) ? speechThresholdOffset : 10
        self.minSpeechThreshold = minSpeechThreshold.isFinite && (-160...0).contains(minSpeechThreshold) ? minSpeechThreshold : -50
        self.adaptationRate = adaptationRate.isFinite && (0...1).contains(adaptationRate) ? adaptationRate : 0.1
    }
}

/// Operational state of the pause detector.
public enum PauseDetectorState: String, Sendable, Hashable, CaseIterable {
    /// Listening for voice onset while auto-calibrating the noise floor.
    case listening

    /// Actively detecting speech above the dynamic speech threshold.
    case speaking

    /// Silence detected following valid speech, measuring pause duration.
    case pausing
}

/// Significant events emitted by the pause detector during audio metering.
public enum PauseDetectorEvent: String, Sendable, Hashable, CaseIterable {
    /// Audio power crossed above the speech threshold from listening state.
    case voiceOnset

    /// Voice resumed during an intra-sentence pause before technical pause triggered.
    case voiceResumed

    /// Audio power dropped below speech threshold before reaching minSpeechDuration (< 0.5s).
    case transientNoiseDiscarded

    /// Sustained speech (>= 0.5s) ended and silence began.
    case silenceStarted

    /// Sustained silence reached the configured pauseThreshold (>= 1.5s).
    case pauseTriggered
}

/// Pure-Swift, platform-independent voice activity and technical pause detector
/// with an auto-calibrating noise floor.
public final class PauseDetector: Sendable {
    private struct State: Sendable {
        var configuration: PauseDetectorConfiguration
        var state: PauseDetectorState = .listening
        var noiseFloor: Float
        var speechStartTime: TimeInterval?
        var speechDuration: TimeInterval = 0
        var pauseStartTime: TimeInterval?
        var pauseDuration: TimeInterval = 0
        var lastTimestamp: TimeInterval?
    }

    private let storage: Mutex<State>

    public var configuration: PauseDetectorConfiguration {
        get { storage.withLock { value in value.configuration } }
        set { storage.withLock { value in value.configuration = newValue } }
    }

    public var state: PauseDetectorState {
        storage.withLock { value in value.state }
    }

    public var noiseFloor: Float {
        storage.withLock { value in value.noiseFloor }
    }

    public var speechThreshold: Float {
        storage.withLock { value in
            max(value.noiseFloor + value.configuration.speechThresholdOffset, value.configuration.minSpeechThreshold)
        }
    }

    public var speechStartTime: TimeInterval? {
        storage.withLock { value in value.speechStartTime }
    }

    public var speechDuration: TimeInterval {
        storage.withLock { value in value.speechDuration }
    }

    public var pauseStartTime: TimeInterval? {
        storage.withLock { value in value.pauseStartTime }
    }

    public var pauseDuration: TimeInterval {
        storage.withLock { value in value.pauseDuration }
    }

    public init(configuration: PauseDetectorConfiguration = PauseDetectorConfiguration()) {
        storage = Mutex(State(configuration: configuration, noiseFloor: configuration.initialNoiseFloor))
    }

    /// Resets the detector state machine back to `.listening` while retaining calibrated noise floor.
    public func reset() {
        storage.withLock { value in
            value.lastTimestamp = nil
            value.state = .listening
            value.speechStartTime = nil
            value.speechDuration = 0
            value.pauseStartTime = nil
            value.pauseDuration = 0
        }
    }

    /// Processes an audio power measurement using monotonic seconds, never wall time.
    ///
    /// - Parameters:
    ///   - power: The audio level in dBFS (typically -160.0 to 0.0 dBFS).
    ///   - timestamp: The timestamp of this measurement.
    /// - Returns: A `PauseDetectorEvent` if a significant state boundary occurred, otherwise `nil`.
    @discardableResult
    public func process(power: Float, timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PauseDetectorEvent? {
        guard power.isFinite, (-160...0).contains(power), timestamp.isFinite, timestamp >= 0 else { return nil }

        return storage.withLock { value in
            guard value.lastTimestamp.map({ timestamp >= $0 }) ?? true else { return nil }
            value.lastTimestamp = timestamp
            let threshold = max(value.noiseFloor + value.configuration.speechThresholdOffset, value.configuration.minSpeechThreshold)

            switch value.state {
            case .listening:
                if power >= threshold {
                    value.state = .speaking
                    value.speechStartTime = timestamp
                    value.speechDuration = 0
                    value.pauseStartTime = nil
                    value.pauseDuration = 0
                    return .voiceOnset
                } else {
                    value.noiseFloor += value.configuration.adaptationRate * (power - value.noiseFloor)
                    return nil
                }

            case .speaking:
                if power >= threshold {
                    if let start = value.speechStartTime {
                        value.speechDuration = timestamp - start
                    }
                    return nil
                } else {
                    let finalDuration: TimeInterval
                    if let start = value.speechStartTime {
                        finalDuration = timestamp - start
                    } else {
                        finalDuration = value.speechDuration
                    }

                    if finalDuration < value.configuration.minSpeechDuration {
                        value.state = .listening
                        value.speechStartTime = nil
                        value.speechDuration = 0
                        value.pauseStartTime = nil
                        value.pauseDuration = 0
                        return .transientNoiseDiscarded
                    } else {
                        value.state = .pausing
                        value.speechDuration = finalDuration
                        value.pauseStartTime = timestamp
                        value.pauseDuration = 0
                        return .silenceStarted
                    }
                }

            case .pausing:
                if power >= threshold {
                    value.state = .speaking
                    value.pauseStartTime = nil
                    value.pauseDuration = 0
                    return .voiceResumed
                } else {
                    if let start = value.pauseStartTime {
                        value.pauseDuration = timestamp - start
                    }
                    if value.pauseDuration >= value.configuration.pauseThreshold {
                        value.state = .listening
                        value.speechStartTime = nil
                        value.speechDuration = 0
                        value.pauseStartTime = nil
                        value.pauseDuration = 0
                        return .pauseTriggered
                    }
                    return nil
                }
            }
        }
    }

}
