import Foundation
import DictationKit

/// An in-memory fake audio capture adapter.
///
/// Enables all capture paths to run completely offline, unpermitted and silent (AD-13),
/// without touching AVFoundation or prompting for microphone permissions.
public actor FakeAudioCapture: AudioCapturePort {

    /// How many times `startRecording` was called.
    public private(set) var startCount = 0

    /// How many times `stopRecording` was called.
    public private(set) var stopCount = 0

    /// Whether recording is actively in progress.
    public private(set) var isRecording = false

    /// The destination URL of the most recent recording.
    public private(set) var lastDestination: URL?

    /// The dictation ID of the most recent recording.
    public private(set) var lastID: DictationID?

    /// Whether simulated microphone permission is granted.
    public var permissionGranted: Bool = true

    /// The duration in seconds that `stopRecording` will return.
    public var simulatedDuration: TimeInterval = 2.0

    /// Next failure to throw on `startRecording`.
    public var nextStartFailure: AudioCaptureFailure?

    /// Next failure to throw on `stopRecording`.
    public var nextStopFailure: AudioCaptureFailure?

    /// Whether continuous recording is actively in progress.
    public private(set) var isContinuous: Bool = false

    /// How many times `startContinuousRecording` was called.
    public private(set) var continuousStartCount: Int = 0

    /// Destination provider for continuous chunks.
    public private(set) var destinationProvider: (@Sendable (Int) -> URL)?

    /// The configured pause threshold for continuous recording.
    public private(set) var pauseThreshold: TimeInterval = 1.5

    /// Chunk callback for continuous recording.
    public private(set) var onChunk: (@Sendable (AudioClip) async -> Void)?

    /// The current chunk index being recorded.
    public private(set) var chunkIndex: Int = 0

    /// Chunks emitted so far in continuous mode.
    public private(set) var emittedChunks: [AudioClip] = []

    /// Alias for emittedChunks matching coordinator chunk collection.
    public var recordedChunks: [AudioClip] { emittedChunks }

    /// Associated pause detector instance for synthetic power simulation.
    public private(set) var pauseDetector: PauseDetector?

    /// Duration returned for the trailing chunk in continuous mode on stopRecording.
    public var simulatedTrailingDuration: TimeInterval?

    private var onStop: (@Sendable () async -> Void)?
    private var onStart: (@Sendable (DictationID) async -> Void)?
    private var failureHandler: (@Sendable (AudioCaptureFailure) async -> Void)?
    private var continuousStatusHandler: (@Sendable (PauseDetectorEvent) async -> Void)?

    public func setContinuousStatusHandler(_ handler: (@Sendable (PauseDetectorEvent) async -> Void)?) {
        continuousStatusHandler = handler
    }

    public func setFailureHandler(_ handler: (@Sendable (AudioCaptureFailure) async -> Void)?) {
        failureHandler = handler
    }

    public func simulateTerminalFailure() async {
        nextStopFailure = .captureFailed
        isRecording = false
        await failureHandler?(.captureFailed)
    }

    public init(permissionGranted: Bool = true, simulatedDuration: TimeInterval = 2.0) {
        self.permissionGranted = permissionGranted
        self.simulatedDuration = simulatedDuration
    }

    public func startRecording(to destination: URL, for id: DictationID) async throws(AudioCaptureFailure) {
        await onStart?(id)
        if let failure = nextStartFailure {
            self.nextStartFailure = nil
            throw failure
        }

        guard permissionGranted else {
            throw .microphonePermissionDenied
        }

        startCount += 1
        isRecording = true
        isContinuous = false
        lastDestination = destination
        lastID = id
    }

    public func startContinuousRecording(
        for id: DictationID,
        destinationProvider: @escaping @Sendable (Int) -> URL,
        pauseThreshold: TimeInterval,
        onChunk: @escaping @Sendable (AudioClip) async -> Void
    ) async throws(AudioCaptureFailure) {
        await onStart?(id)
        if let failure = nextStartFailure {
            self.nextStartFailure = nil
            throw failure
        }

        guard permissionGranted else {
            throw .microphonePermissionDenied
        }

        startCount += 1
        continuousStartCount += 1
        isRecording = true
        isContinuous = true
        lastID = id
        self.destinationProvider = destinationProvider
        self.pauseThreshold = pauseThreshold
        self.onChunk = onChunk
        self.chunkIndex = 0
        self.emittedChunks = []
        let initialDestination = destinationProvider(0)
        self.lastDestination = initialDestination

        let config = PauseDetectorConfiguration(pauseThreshold: pauseThreshold)
        self.pauseDetector = PauseDetector(configuration: config)
    }

    public func simulatePower(level: Float, timestamp: Date = Date()) async {
        guard isRecording, isContinuous, let pauseDetector else { return }
        let event = pauseDetector.process(power: level, timestamp: timestamp.timeIntervalSince1970)
        if let event, event != .pauseTriggered { await continuousStatusHandler?(event) }
        if event == .pauseTriggered {
            let id = lastID ?? DictationID()
            let destination = destinationProvider?(chunkIndex) ?? lastDestination ?? URL(fileURLWithPath: "/tmp/\(id.stringValue)_chunk_\(chunkIndex).m4a")
            let clip = AudioClip(id: id, url: destination, duration: simulatedDuration)
            emittedChunks.append(clip)
            if let onChunk {
                await onChunk(clip)
            }
            chunkIndex += 1
            lastDestination = destinationProvider?(chunkIndex)
        }
    }

    public func simulatePower(level: Float, timestamp: TimeInterval) async {
        await simulatePower(level: level, timestamp: Date(timeIntervalSince1970: timestamp))
    }

    public func simulateChunk(duration: TimeInterval = 2.0) async {
        guard isRecording, isContinuous else { return }
        let id = lastID ?? DictationID()
        let destination = destinationProvider?(chunkIndex) ?? lastDestination ?? URL(fileURLWithPath: "/tmp/\(id.stringValue)_chunk_\(chunkIndex).m4a")
        let clip = AudioClip(id: id, url: destination, duration: duration)
        emittedChunks.append(clip)
        if let onChunk {
            await onChunk(clip)
        }
        chunkIndex += 1
        lastDestination = destinationProvider?(chunkIndex)
    }

    public func stopRecording() async throws(AudioCaptureFailure) -> AudioClip {
        if let onStop { await onStop() }

        if let failure = nextStopFailure {
            self.nextStopFailure = nil
            throw failure
        }

        guard isRecording, let id = lastID else {
            throw .captureFailed
        }

        stopCount += 1
        isRecording = false

        if isContinuous {
            isContinuous = false
            let trailingDuration = simulatedTrailingDuration ?? simulatedDuration
            let destination = destinationProvider?(chunkIndex) ?? lastDestination ?? URL(fileURLWithPath: "/tmp/\(id.stringValue)_chunk_\(chunkIndex).m4a")

            if trailingDuration < 0.5 {
                throw .recordingTooShort
            }

            return AudioClip(id: id, url: destination, duration: trailingDuration)
        } else {
            guard let destination = lastDestination else {
                throw .captureFailed
            }
            if simulatedDuration < 0.5 {
                throw .recordingTooShort
            }
            return AudioClip(id: id, url: destination, duration: simulatedDuration)
        }
    }

    public func setPermissionGranted(_ granted: Bool) {
        self.permissionGranted = granted
    }

    public func setSimulatedDuration(_ duration: TimeInterval) {
        self.simulatedDuration = duration
    }

    public func setSimulatedTrailingDuration(_ duration: TimeInterval?) {
        self.simulatedTrailingDuration = duration
    }

    public func setNextStartFailure(_ failure: AudioCaptureFailure?) {
        self.nextStartFailure = failure
    }

    public func setNextStopFailure(_ failure: AudioCaptureFailure?) {
        self.nextStopFailure = failure
    }

    public func setOnStop(_ callback: (@Sendable () async -> Void)?) {
        onStop = callback
    }

    public func setOnStart(_ callback: (@Sendable (DictationID) async -> Void)?) {
        onStart = callback
    }
}
