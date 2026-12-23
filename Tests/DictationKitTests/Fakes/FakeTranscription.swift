import Foundation
import DictationKit

/// In-memory fake implementation of `TranscriptionPort` for offline unit testing (AR-17, AD-13).
public actor FakeTranscription: TranscriptionPort {

    public var nextTranscript: Transcript?
    public var nextFailure: TranscriptionFailure?
    public var responseQueue: [Result<Transcript, TranscriptionFailure>] = []
    public var lastApiKey: String?
    public var lastModel: String?
    public var lastClip: AudioClip?
    public private(set) var transcribeCount = 0
    public private(set) var transcribedClips: [AudioClip] = []
    public var onTranscribe: (@Sendable () async -> Void)?
    public var simulateCancellation = false

    public init(
        nextTranscript: Transcript? = nil,
        nextFailure: TranscriptionFailure? = nil
    ) {
        self.nextTranscript = nextTranscript
        self.nextFailure = nextFailure
    }

    public func transcribe(
        clip: AudioClip,
        apiKey: String,
        model: String?
    ) async throws -> Transcript {
        transcribeCount += 1
        lastClip = clip
        transcribedClips.append(clip)
        lastApiKey = apiKey
        lastModel = model

        if let onTranscribe {
            await onTranscribe()
        }
        if simulateCancellation { throw CancellationError() }
        try Task.checkCancellation()

        if !responseQueue.isEmpty {
            return try responseQueue.removeFirst().get()
        }

        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }

        if let nextTranscript {
            return nextTranscript
        }

        return Transcript(id: clip.id, text: "Trascrizione di default")
    }

    public func setNextFailure(_ failure: TranscriptionFailure?) {
        self.nextFailure = failure
    }

    public func setNextTranscript(_ transcript: Transcript?) {
        self.nextTranscript = transcript
    }

    public func setResponseQueue(_ responses: [Result<Transcript, TranscriptionFailure>]) {
        self.responseQueue = responses
    }

    public func setOnTranscribe(_ callback: (@Sendable () async -> Void)?) {
        self.onTranscribe = callback
    }

    public func setSimulateCancellation(_ value: Bool) {
        simulateCancellation = value
    }
}
