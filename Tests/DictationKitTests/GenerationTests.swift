import Foundation
import Testing

@testable import DictationAdapters
import DictationKit

private final class GenerationURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Text generation", .serialized)
struct GenerationTests {
    private func client() -> GroqTextGeneration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GenerationURLProtocol.self]
        return GroqTextGeneration(session: URLSession(configuration: configuration))
    }

    @Test("Groq generation sends routing rules and returns clean final text")
    func requestAndResponse() async throws {
        var captured: URLRequest?
        GenerationURLProtocol.handler = { request in
            captured = request
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"choices":[{"message":{"role":"assistant","content":"```c\nint value = 1;\n```"}}]}"#.utf8))
        }
        defer { GenerationURLProtocol.handler = nil }
        let rule = PromptRule(activationDescription: "Codice", prompt: "Scrivi codice C")

        let result = try await client().generate(
            transcript: "Scrivi una variabile intera",
            rules: [rule],
            apiKey: "gsk_test"
        )

        #expect(result == "int value = 1;")
        #expect(captured?.url == GroqTextGeneration.defaultEndpointURL)
        #expect(captured?.timeoutInterval == 90)
        #expect(captured?.value(forHTTPHeaderField: "Authorization") == "Bearer gsk_test")
        let body = try #require(captured?.fullBodyData)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "openai/gpt-oss-120b")
        #expect(json["max_completion_tokens"] as? Int == 8_192)
        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect((messages[1]["content"] as? String)?.contains("Scrivi una variabile intera") == true)
        #expect((messages[1]["content"] as? String)?.contains("Scrivi codice C") == true)
    }

    @Test("Groq generation classifies rate limiting without returning text")
    func rateLimit() async {
        GenerationURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        defer { GenerationURLProtocol.handler = nil }

        await #expect(throws: TextGenerationFailure.rateLimited) {
            try await client().generate(transcript: "Testo", rules: [], apiKey: "gsk_test")
        }
    }
}
