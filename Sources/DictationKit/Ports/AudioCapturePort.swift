import Foundation

/// Why an audio capture operation failed.
///
/// AVFoundation, CoreAudio, and platform errors are classified at the adapter
/// boundary into these typed cases (AD-8). Platform types never cross this port (AD-1).
public enum AudioCaptureFailure: Error, Hashable, Sendable {

    /// Microphone permission has not been granted or was denied.
    case microphonePermissionDenied

    /// The recording finalized with a duration under 0.5 seconds or empty.
    case recordingTooShort

    /// Audio hardware, session, or file output failed.
    case captureFailed
}

/// Captures audio from the microphone in the provider-accepted format (AD-14).
///
/// Audio is recorded directly as 16 kHz mono AAC in an `.m4a` container into
/// the store-owned clips directory (AD-7).
public protocol AudioCapturePort: Sendable {

    /// Receives voice-activity events while continuous capture is running.
    func setContinuousStatusHandler(_ handler: (@Sendable (PauseDetectorEvent) async -> Void)?) async

    /// Reports terminal capture failures. stopRecording still drains and closes the session.
    func setFailureHandler(_ handler: (@Sendable (AudioCaptureFailure) async -> Void)?) async

    /// Begins recording audio to the specified destination file URL.
    ///
    /// - Parameters:
    ///   - destination: File URL where the `.m4a` audio clip should be written.
    ///   - id: The identity of the dictation being recorded.
    /// - Throws: `AudioCaptureFailure.microphonePermissionDenied` if microphone permission is not granted,
    ///   or `AudioCaptureFailure.captureFailed` if the recording session cannot be started.
    func startRecording(to destination: URL, for id: DictationID) async throws(AudioCaptureFailure)

    /// Stops recording and finalizes the audio container on disk.
    ///
    /// - Returns: An `AudioClip` holding the dictation ID, file URL, and recorded duration.
    /// - Throws: `AudioCaptureFailure.recordingTooShort` if the recording duration is < 0.5s,
    ///   or `AudioCaptureFailure.captureFailed` if finalization fails.
    func stopRecording() async throws(AudioCaptureFailure) -> AudioClip

    /// Begins continuous audio recording with automatic technical pause detection and chunk rollover.
    ///
    /// Successive audio chunks are saved directly as 16 kHz mono AAC `.m4a` files to destinations
    /// provided by `destinationProvider`, and dispatched to `onChunk` without tearing down the audio engine.
    ///
    /// - Parameters:
    ///   - id: The identity of the dictation session being recorded.
    ///   - destinationProvider: A closure returning the destination file URL for a given chunk index (0-based).
    ///   - pauseThreshold: The duration of sustained silence in seconds required to trigger a technical pause.
    ///   - onChunk: Callback invoked whenever a chunk is finalized.
    /// - Throws: `AudioCaptureFailure.microphonePermissionDenied` if microphone permission is not granted,
    ///   or `AudioCaptureFailure.captureFailed` if continuous recording cannot be started.
    func startContinuousRecording(
        for id: DictationID,
        destinationProvider: @escaping @Sendable (Int) -> URL,
        pauseThreshold: TimeInterval,
        onChunk: @escaping @Sendable (AudioClip) async -> Void
    ) async throws(AudioCaptureFailure)
}

extension AudioCapturePort {

    public func setContinuousStatusHandler(_ handler: (@Sendable (PauseDetectorEvent) async -> Void)?) async {}

    public func setFailureHandler(_ handler: (@Sendable (AudioCaptureFailure) async -> Void)?) async {}

    /// Default implementation for backwards compatibility, starting single-shot recording to chunk 0.
    public func startContinuousRecording(
        for id: DictationID,
        destinationProvider: @escaping @Sendable (Int) -> URL,
        pauseThreshold: TimeInterval = 1.5,
        onChunk: @escaping @Sendable (AudioClip) async -> Void
    ) async throws(AudioCaptureFailure) {
        try await startRecording(to: destinationProvider(0), for: id)
    }

    /// Synchronous callback overload providing default 1.5s pause threshold.
    public func startContinuousRecording(
        for id: DictationID,
        destinationProvider: @escaping @Sendable (Int) -> URL,
        pauseThreshold: TimeInterval = 1.5,
        onChunk: @escaping @Sendable (AudioClip) -> Void
    ) async throws(AudioCaptureFailure) {
        let asyncHandler: @Sendable (AudioClip) async -> Void = { clip in
            onChunk(clip)
        }
        try await startContinuousRecording(
            for: id,
            destinationProvider: destinationProvider,
            pauseThreshold: pauseThreshold,
            onChunk: asyncHandler
        )
    }
}
