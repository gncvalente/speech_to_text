import DictationKit

public actor FakeTextGeneration: TextGenerationPort {
    public var nextResult = "Testo generato"
    public var nextFailure: TextGenerationFailure?
    public private(set) var calls: [(transcript: String, rules: [PromptRule], apiKey: String)] = []

    public init() {}

    public func generate(transcript: String, rules: [PromptRule], apiKey: String) async throws -> String {
        calls.append((transcript, rules, apiKey))
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }
        return nextResult
    }
}
