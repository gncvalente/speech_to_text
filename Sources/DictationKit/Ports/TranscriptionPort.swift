import Foundation

/// Service port for converting recorded audio into verbatim text (AR-4, AR-20).
///
/// Audio clips are submitted to a remote speech-to-text provider. Network details,
/// HTTP status codes, and JSON parsing are encapsulated within the adapter.
public protocol TranscriptionPort: Sendable {

    /// Submits an audio clip for transcription.
    ///
    /// - Parameters:
    ///   - clip: The audio clip containing the recorded `.m4a` file.
    ///   - apiKey: The API key for authentication.
    ///   - model: Optional model identifier. If `nil`, the adapter uses configured default.
    /// - Returns: A `Transcript` containing the verbatim transcribed text.
    /// - Throws: `TranscriptionFailure` or `CancellationError` if transcription fails or is cancelled.
    func transcribe(clip: AudioClip, apiKey: String, model: String?) async throws -> Transcript
}

public extension TranscriptionPort {

    /// Submits an audio clip for transcription using the default configured model.
    func transcribe(clip: AudioClip, apiKey: String) async throws -> Transcript {
        try await transcribe(clip: clip, apiKey: apiKey, model: nil)
    }
}
