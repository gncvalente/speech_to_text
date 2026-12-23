import Testing

import DictationKit

@Suite("DictationID")
struct DictationIDTests {

    @Test("Two fresh identities differ")
    func freshIdentitiesDiffer() {
        let first = DictationID()
        let second = DictationID()
        #expect(first != second)
        #expect(first.stringValue != second.stringValue)
    }

    @Test("Equal identities have equal hashes")
    func equalIdentitiesHaveEqualHashes() throws {
        let original = DictationID()
        let restored = try #require(DictationID(string: original.stringValue))
        #expect(restored == original)
        #expect(restored.hashValue == original.hashValue)
    }

    @Test("An identity survives its string round-trip")
    func identitySurvivesStringRoundTrip() throws {
        let original = DictationID()
        let restored = try #require(DictationID(string: original.stringValue))
        #expect(restored == original)
        #expect(restored.stringValue == original.stringValue)
    }

    @Test("An invalid string produces no identity")
    func invalidStringProducesNoIdentity() {
        #expect(DictationID(string: "not-a-dictation-id") == nil)
    }
}
