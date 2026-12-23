import Foundation

/// A finalized audio recording belonging to a dictation.
///
/// An `AudioClip` is produced when recording stops and holds the file location
/// and duration of the captured audio. Audio is captured directly as 16 kHz
/// mono AAC in an `.m4a` container (AD-14) in the store-owned clips directory (AD-7).
public struct AudioClip: Hashable, Sendable {

    /// The dictation this audio clip belongs to.
    public let id: DictationID

    /// The destination file URL of the `.m4a` audio container.
    public let url: URL

    /// The recorded duration of the audio clip in seconds.
    public let duration: TimeInterval

    /// Creates an audio clip entity.
    ///
    /// - Parameters:
    ///   - id: The identity of the owning dictation.
    ///   - url: The file URL on disk where the audio clip is located.
    ///   - duration: The duration of the recording in seconds.
    public init(id: DictationID, url: URL, duration: TimeInterval) {
        self.id = id
        self.url = url
        self.duration = duration
    }
}
