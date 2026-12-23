import Testing
import Foundation

import DictationKit

@Suite("Dictation")
struct DictationTests {

    /// Review follow-up, Story 1.2: the initializer has no `state` parameter
    /// precisely so that every dictation is born `.recording` — the only
    /// state `DictationCoordinator.start()` ever produces.
    @Test("A newly created dictation is recording with default retryable status")
    func newDictationIsRecording() {
        let dictation = Dictation(id: DictationID(), startedAt: Date())
        #expect(dictation.state == .recording)
        #expect(dictation.transcript == nil)
        #expect(dictation.failureReason == nil)
        #expect(dictation.retryable == true)
    }

    @Test("A dictation carries the identity and start time it was given")
    func dictationCarriesItsIdentityAndStartTime() {
        let id = DictationID()
        let startedAt = Date()
        let dictation = Dictation(id: id, startedAt: startedAt)
        #expect(dictation.id == id)
        #expect(dictation.startedAt == startedAt)
    }

    @Test("A reconstructed dictation preserves transcript, failureReason, and retryable")
    func reconstructedDictationPreservesProperties() {
        let id = DictationID()
        let startedAt = Date()
        let dictation = Dictation(
            id: id,
            startedAt: startedAt,
            state: .idle,
            transcript: "Trascrizione fedele",
            failureReason: "None",
            retryable: false
        )

        #expect(dictation.id == id)
        #expect(dictation.startedAt == startedAt)
        #expect(dictation.state == .idle)
        #expect(dictation.transcript == "Trascrizione fedele")
        #expect(dictation.failureReason == "None")
        #expect(dictation.retryable == false)
    }
}
