import Foundation
import Synchronization
import Testing

@testable import DictationAdapters
@testable import DictationKit

/// Mock URL protocol to intercept HTTP requests and return offline fixture responses (AR-17).
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var shouldStall = false
    nonisolated(unsafe) static var onStart: (@Sendable () -> Void)?
    nonisolated(unsafe) static var onStop: (@Sendable () -> Void)?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.onStart?()
        if Self.shouldStall { return }
        guard let handler = MockURLProtocol.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() { Self.onStop?() }
}

extension URLRequest {
    var fullBodyData: Data? {
        if let httpBody {
            return httpBody
        }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }
}

@Suite("Transcription", .serialized)
struct TranscriptionTests {

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func loadFixture(named name: String) throws -> Data {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/DictationKitTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/\(name)")
        return try Data(contentsOf: fixtureURL)
    }

    private func makeTempAudioClip(bytes: [UInt8] = [0x00, 0x01, 0x02, 0x03]) throws -> (URL, AudioClip) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio_tests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let fileURL = tempDir.appendingPathComponent("test_audio.m4a")
        try Data(bytes).write(to: fileURL)
        let id = DictationID()
        let clip = AudioClip(id: id, url: fileURL, duration: 1.5)
        return (tempDir, clip)
    }

    @Test("GroqTranscription constructs compliant POST multipart request")
    func requestConstruction() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        var capturedRequest: URLRequest?
        MockURLProtocol.requestHandler = { request in
            capturedRequest = request
            let successData = try self.loadFixture(named: "groq_200_success.json")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, successData)
        }

        let transcript = try await client.transcribe(clip: clip, apiKey: "test-api-key-123", model: "custom-whisper-model")

        #expect(transcript.id == clip.id)
        #expect(transcript.text == "Questa è una trascrizione di prova completata con successo.")

        #expect(capturedRequest != nil)
        #expect(capturedRequest?.httpMethod == "POST")
        #expect(capturedRequest?.url?.absoluteString == "https://api.groq.com/openai/v1/audio/transcriptions")
        #expect(capturedRequest?.timeoutInterval == GroqTranscription.requestTimeout)
        #expect(capturedRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer test-api-key-123")

        let contentType = capturedRequest?.value(forHTTPHeaderField: "Content-Type") ?? ""
        #expect(contentType.starts(with: "multipart/form-data; boundary="))

        let spool = try GroqTranscription.buildMultipartFile(boundary: "test-boundary", model: "custom-whisper-model", audioURL: clip.url)
        defer { try? FileManager.default.removeItem(at: spool) }
        let body = try Data(contentsOf: spool)
        let bodyString = String(decoding: body, as: UTF8.self)
        #expect(bodyString.contains("name=\"model\""))
        #expect(bodyString.contains("custom-whisper-model"))
        #expect(bodyString.contains("name=\"language\""))
        #expect(bodyString.contains("name=\"file\"; filename=\"audio.m4a\""))
        #expect(bodyString.contains("Content-Type: audio/m4a"))
        #expect(body.range(of: try Data(contentsOf: clip.url)) != nil)
        #expect(bodyString.hasSuffix("\r\n--test-boundary--\r\n"))
        let mode = (try FileManager.default.attributesOfItem(atPath: spool.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
    }

    @Test("Model identifier defaults to whisper-large-v3-turbo and reads from resolver / UserDefaults")
    func modelIdentifierResolution() async throws {
        let session = makeSession()
        let originalModel = UserDefaults.standard.string(forKey: GroqTranscription.modelConfigKey)
        defer {
            if let originalModel {
                UserDefaults.standard.set(originalModel, forKey: GroqTranscription.modelConfigKey)
            } else {
                UserDefaults.standard.removeObject(forKey: GroqTranscription.modelConfigKey)
            }
            MockURLProtocol.requestHandler = nil
        }

        UserDefaults.standard.removeObject(forKey: GroqTranscription.modelConfigKey)

        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Case 1: Default fallback
        var capturedBodyString: String?
        MockURLProtocol.requestHandler = { request in
            capturedBodyString = String(data: request.fullBodyData ?? Data(), encoding: .utf8)
            let successData = try self.loadFixture(named: "groq_200_success.json")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, successData)
        }

        _ = try await client.transcribe(clip: clip, apiKey: "key", model: nil)
        #expect(capturedBodyString?.contains("whisper-large-v3-turbo") == true)

        // Case 2: Configured in UserDefaults
        UserDefaults.standard.set("whisper-large-v3", forKey: GroqTranscription.modelConfigKey)
        _ = try await client.transcribe(clip: clip, apiKey: "key", model: nil)
        #expect(capturedBodyString?.contains("whisper-large-v3") == true)

        // Case 3: Explicit model parameter overrides UserDefaults
        _ = try await client.transcribe(clip: clip, apiKey: "key", model: "custom-model-override")
        #expect(capturedBodyString?.contains("custom-model-override") == true)
    }

    @Test("Classification of 401 invalid key fixture")
    func classify401InvalidKey() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        let fixtureData = try loadFixture(named: "groq_401_invalid_key.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (response, fixtureData)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "invalid-key")
            Issue.record("Expected TranscriptionFailure.account")
        } catch {
            let failure = error
            if case .account(let reason) = failure as? TranscriptionFailure {
                #expect(reason.contains("Invalid API Key"))
            } else {
                Issue.record("Expected .account failure, got \(failure)")
            }
        }
    }

    @Test("Classification of 403 forbidden fixture")
    func classify403Forbidden() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        let fixtureData = try loadFixture(named: "groq_403_forbidden.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (response, fixtureData)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "forbidden-key")
            Issue.record("Expected TranscriptionFailure.account")
        } catch {
            let failure = error
            if case .account(let reason) = failure as? TranscriptionFailure {
                #expect(reason.contains("permission"))
            } else {
                Issue.record("Expected .account failure, got \(failure)")
            }
        }
    }

    @Test("Classification of 429 rate limit fixture")
    func classify429RateLimit() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        let fixtureData = try loadFixture(named: "groq_429_rate_limit.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
            return (response, fixtureData)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.rateLimited")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .rateLimited)
            #expect(failure?.isRetryable == true)
        }
    }

    @Test("Classification of 400 and 422 unprocessable audio fixtures")
    func classifyUnprocessableAudio() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        // Test 400
        let fixture400 = try loadFixture(named: "groq_400_unprocessable.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (response, fixture400)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.unprocessable")
        } catch {
            let failure = error
            if case .unprocessable(let reason) = failure as? TranscriptionFailure {
                #expect(reason.contains("corrupted") || reason.contains("not supported"))
            } else {
                Issue.record("Expected .unprocessable, got \(failure)")
            }
            #expect((failure as? TranscriptionFailure)?.isRetryable == false) // AD-8: only unprocessable is retryable = false
        }

        // Test 422
        let fixture422 = try loadFixture(named: "groq_422_unprocessable.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 422, httpVersion: nil, headerFields: nil)!
            return (response, fixture422)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.unprocessable")
        } catch {
            let failure = error
            if case .unprocessable(let reason) = failure as? TranscriptionFailure {
                #expect(reason.contains("empty") || reason.contains("corrupted"))
            } else {
                Issue.record("Expected .unprocessable, got \(failure)")
            }
            #expect((failure as? TranscriptionFailure)?.isRetryable == false)
        }
    }

    @Test("Classification of 500 and 503 provider errors")
    func classifyProviderErrors() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        // Test 500
        let fixture500 = try loadFixture(named: "groq_500_provider.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (response, fixture500)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.provider")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .provider)
            #expect(failure?.isRetryable == true)
        }

        // Test 503
        let fixture503 = try loadFixture(named: "groq_503_unavailable.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (response, fixture503)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.provider")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .provider)
            #expect(failure?.isRetryable == true)
        }
    }

    @Test("Classification of 504 gateway timeout")
    func classify504Timeout() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 504, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.timeout")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .timeout)
            #expect(failure?.isRetryable == true)
        }
    }

    @Test("Classification of malformed 200 JSON responses")
    func classifyMalformedResponses() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        // Case 1: Missing text property
        let malformedData = try loadFixture(named: "groq_200_malformed.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, malformedData)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.malformedResponse")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .malformedResponse)
            #expect(failure?.isRetryable == true)
        }

        // Case 2: Invalid JSON syntax
        let invalidJsonData = try loadFixture(named: "groq_200_invalid_json.json")
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, invalidJsonData)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.malformedResponse")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .malformedResponse)
            #expect(failure?.isRetryable == true)
        }
    }

    @Test("Classification of URLSession errors (offline, timeout, connection lost)")
    func classifyURLSessionErrors() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        // Timeout
        MockURLProtocol.requestHandler = { _ in
            throw URLError(.timedOut)
        }
        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.timeout")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .timeout)
            #expect(failure?.isRetryable == true)
        }

        // Network offline
        MockURLProtocol.requestHandler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.network")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .network)
            #expect(failure?.isRetryable == true)
        }

        // Host cannot connect
        MockURLProtocol.requestHandler = { _ in
            throw URLError(.cannotConnectToHost)
        }
        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected TranscriptionFailure.network")
        } catch {
            let failure = error as? TranscriptionFailure
            #expect(failure == .network)
            #expect(failure?.isRetryable == true)
        }
    }

    @Test("Cancellation surfaces CancellationError without converting to network failure")
    func cancellationErrorSurfacesDirectly() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.requestHandler = nil
        }

        MockURLProtocol.requestHandler = { _ in
            throw URLError(.cancelled)
        }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
    }

    @Test("Empty audio clip throws unprocessable error before network request")
    func emptyAudioClipValidation() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip(bytes: [])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected unprocessable error")
        } catch {
            let failure = error
            if case .unprocessable(let reason) = failure as? TranscriptionFailure {
                #expect(reason.contains("empty"))
            } else {
                Issue.record("Expected .unprocessable, got \(failure)")
            }
            #expect((failure as? TranscriptionFailure)?.isRetryable == false)
        }
    }

    @Test("Missing audio clip file throws unprocessable error")
    func missingAudioClipValidation() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let clip = AudioClip(id: DictationID(), url: URL(fileURLWithPath: "/nonexistent/clip.m4a"), duration: 1.0)

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "key")
            Issue.record("Expected unprocessable error")
        } catch {
            let failure = error
            if case .unprocessable(let reason) = failure as? TranscriptionFailure {
                #expect(!reason.isEmpty)
            } else {
                Issue.record("Expected .unprocessable, got \(failure)")
            }
            #expect((failure as? TranscriptionFailure)?.isRetryable == false)
        }
    }

    @Test("Empty API key throws account error")
    func emptyApiKeyValidation() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            _ = try await client.transcribe(clip: clip, apiKey: "   ")
            Issue.record("Expected account error")
        } catch {
            let failure = error
            if case .account(let reason) = failure as? TranscriptionFailure {
                #expect(reason.contains("empty"))
            } else {
                Issue.record("Expected .account, got \(failure)")
            }
            #expect((failure as? TranscriptionFailure)?.isRetryable == true)
        }
    }

    @Test("Only the exact Groq HTTPS transcription endpoint is accepted")
    func endpointValidation() {
        #expect(GroqTranscription.isAllowedEndpoint(GroqTranscription.defaultEndpointURL))
        #expect(!GroqTranscription.isAllowedEndpoint(URL(string: "http://api.groq.com/openai/v1/audio/transcriptions")!))
        #expect(!GroqTranscription.isAllowedEndpoint(URL(string: "https://evil.example/openai/v1/audio/transcriptions")!))
        #expect(!GroqTranscription.isAllowedEndpoint(URL(string: "https://api.groq.com/openai/v1/audio/transcriptions?redirect=1")!))
        #expect(!GroqTranscription.isAllowedEndpoint(URL(string: "https://api.groq.com:443/openai/v1/audio/transcriptions")!))
        #expect(!GroqTranscription.isAllowedEndpoint(URL(string: "https://user:pass@api.groq.com/openai/v1/audio/transcriptions")!))
        #expect(!GroqTranscription.isAllowedEndpoint(URL(string: "https://api.groq.com/openai/v1/audio/other")!))
        #expect(!GroqTranscription.isAllowedEndpoint(URL(string: "https://api.groq.com/openai/v1/audio/transcriptions#fragment")!))
        #expect(!GroqTranscription.isSafeHeaderValue("key\r\nInjected: true"))
        #expect(!GroqTranscription.isSafeMultipartValue("model\r\n--boundary"))
    }

    @Test("Production upload delegate rejects redirects and cancels oversized responses while streaming")
    func boundedUploadDelegatePolicy() {
        let rejectedLength = Mutex(false)
        let delegate = BoundedUpload(limit: 4) { result in
            if case .failure = result { rejectedLength.withLock { $0 = true } }
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = GroqTranscription.defaultEndpointURL
        let task = session.dataTask(with: url)
        let oversized = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                        headerFields: ["Content-Length": "5"])!
        var disposition: URLSession.ResponseDisposition?
        delegate.urlSession(session, dataTask: task, didReceive: oversized) { disposition = $0 }
        #expect(disposition == .cancel)
        #expect(rejectedLength.withLock { $0 })

        let redirectDelegate = BoundedUpload(limit: 4) { _ in }
        var redirected: URLRequest? = URLRequest(url: URL(string: "https://evil.example")!)
        redirectDelegate.urlSession(session, task: task, willPerformHTTPRedirection: oversized,
                                    newRequest: redirected!) { redirected = $0 }
        #expect(redirected == nil)

        let rejectedChunk = Mutex(false)
        let chunkDelegate = BoundedUpload(limit: 4) { result in
            if case .failure = result { rejectedChunk.withLock { $0 = true } }
        }
        let normal = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        chunkDelegate.urlSession(session, dataTask: task, didReceive: normal) { disposition = $0 }
        chunkDelegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 1, count: 5))
        #expect(rejectedChunk.withLock { $0 })
    }

    @Test("Provider diagnostics are single-line, bounded, bidi-free, and redact key echoes")
    func diagnosticSanitization() {
        let key = "gsk_private"
        let reason = "bad\n\u{202E}\(key)" + String(repeating: "x", count: 400)
        let sanitized = GroqTranscription.sanitize(reason, apiKey: key)
        #expect(sanitized.count <= 256)
        #expect(!sanitized.contains("\n"))
        #expect(!sanitized.contains("\u{202E}"))
        #expect(!sanitized.contains(key))
        #expect(sanitized.contains("<redacted>"))
    }

    @Test("Oversized responses fail and cancellation removes only the upload spool")
    func boundedResponseAndSpoolCleanup() async throws {
        let session = makeSession()
        let client = GroqTranscription(session: session)
        let (tempDir, clip) = try makeTempAudioClip()
        let originalAudio = try Data(contentsOf: clip.url)
        defer { try? FileManager.default.removeItem(at: tempDir); MockURLProtocol.requestHandler = nil }
        let temporary = FileManager.default.temporaryDirectory
        func spools() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("groq-upload-") })
        }
        let before = try spools()
        MockURLProtocol.requestHandler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
             Data(repeating: 0x41, count: GroqTranscription.maximumResponseBytes + 1))
        }
        await #expect(throws: TranscriptionFailure.malformedResponse) {
            try await client.transcribe(clip: clip, apiKey: "key")
        }
        #expect(FileManager.default.fileExists(atPath: clip.url.path))
        #expect(try Data(contentsOf: clip.url) == originalAudio)
        #expect(try spools() == before)

        MockURLProtocol.requestHandler = { _ in throw URLError(.cancelled) }
        await #expect(throws: CancellationError.self) {
            try await client.transcribe(clip: clip, apiKey: "key")
        }
        #expect(FileManager.default.fileExists(atPath: clip.url.path))
        #expect(try Data(contentsOf: clip.url) == originalAudio)
        #expect(try spools() == before)
        #expect(throws: (any Error).self) { try GroqTranscription.removeMultipartFile(clip.url) }
        #expect(FileManager.default.fileExists(atPath: clip.url.path))
    }

    @Test("Caller cancellation stops the production upload and removes its spool")
    func productionUploadCancellation() async throws {
        let client = GroqTranscription(session: makeSession())
        let (tempDir, clip) = try makeTempAudioClip()
        let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let stopped = Mutex(false)
        MockURLProtocol.shouldStall = true
        MockURLProtocol.onStart = { started.continuation.yield() }
        MockURLProtocol.onStop = { stopped.withLock { $0 = true } }
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            MockURLProtocol.shouldStall = false
            MockURLProtocol.onStart = nil
            MockURLProtocol.onStop = nil
        }
        let temporary = FileManager.default.temporaryDirectory
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("groq-upload-") })
        let operation = Task { try await client.transcribe(clip: clip, apiKey: "key") }
        var starts = started.stream.makeAsyncIterator()
        _ = await starts.next()
        operation.cancel()
        await #expect(throws: CancellationError.self) { try await operation.value }
        for _ in 0..<100 where !stopped.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
        #expect(stopped.withLock { $0 })
        #expect(FileManager.default.fileExists(atPath: clip.url.path))
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("groq-upload-") })
        #expect(after == before)
    }
}
