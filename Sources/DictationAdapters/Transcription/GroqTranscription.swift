import Darwin
import Foundation
import OSLog
import Synchronization
import DictationKit

/// URLSession-based transcription adapter for the Groq Whisper API (AR-19, AR-20, AD-8).
///
/// Sends recorded audio clips as multipart form data to Groq's `/openai/v1/audio/transcriptions`
/// endpoint with `language=it`, model resolution from `UserDefaults`, and complete
/// isolation of HTTP status codes and JSON response parsing within this adapter.
public final class GroqTranscription: TranscriptionPort, Sendable {

    private static let log = Logger(subsystem: AdapterLog.subsystem, category: "transcription")

    public static let defaultEndpointURL = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
    public static let defaultModel = "whisper-large-v3-turbo"
    public static let modelConfigKey = "groq_model_identifier"
    public static let requestTimeout: TimeInterval = 90
    public static let maximumResponseBytes = 1_024 * 1_024

    public let endpointURL: URL
    private let sessionConfiguration: URLSessionConfiguration?
    private let modelResolver: (@Sendable () -> String?)?

    /// Initializes a Groq transcription adapter.
    ///
    /// - Parameters:
    ///   - endpointURL: The base endpoint URL for Groq Whisper transcriptions.
    ///   - session: The `URLSession` used for HTTP requests.
    ///   - modelResolver: Optional closure to resolve configured model (useful for unit testing without altering global defaults).
    public convenience init(
        endpointURL: URL = GroqTranscription.defaultEndpointURL,
        modelResolver: (@Sendable () -> String?)? = nil
    ) {
        self.init(endpointURL: endpointURL, session: nil, modelResolver: modelResolver)
    }

    init(
        endpointURL: URL = GroqTranscription.defaultEndpointURL,
        session: URLSession,
        modelResolver: (@Sendable () -> String?)? = nil
    ) {
        self.endpointURL = endpointURL
        self.sessionConfiguration = session.configuration
        self.modelResolver = modelResolver
    }

    private init(
        endpointURL: URL,
        session: URLSession?,
        modelResolver: (@Sendable () -> String?)?
    ) {
        self.endpointURL = endpointURL
        self.sessionConfiguration = session?.configuration
        self.modelResolver = modelResolver
    }

    /// Transcribes the given audio clip using Groq's Whisper API.
    ///
    /// - Parameters:
    ///   - clip: The audio clip containing the `.m4a` file.
    ///   - apiKey: The API key for authentication.
    ///   - model: Optional model override. If `nil`, the model is read from `UserDefaults` (default `whisper-large-v3-turbo`).
    /// - Returns: A `Transcript` containing the verbatim transcribed text.
    /// - Throws: `TranscriptionFailure` with typed domain classification or `CancellationError` if cancelled.
    public func transcribe(
        clip: AudioClip,
        apiKey: String,
        model: String? = nil
    ) async throws -> Transcript {
        try await performTranscription(clip: clip, apiKey: apiKey, model: model)
    }

    private func performTranscription(
        clip: AudioClip,
        apiKey: String,
        model: String?
    ) async throws -> Transcript {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSafeHeaderValue(trimmedKey) else {
            Self.log.error("Transcription attempted with empty API key")
            throw TranscriptionFailure.account(reason: "API key is empty or invalid")
        }
        guard Self.isAllowedEndpoint(endpointURL) else {
            throw TranscriptionFailure.unprocessable(reason: "Invalid transcription endpoint")
        }

        // Resolve model identifier: parameter override -> custom resolver / UserDefaults.standard -> default (AR-19, AR-23)
        let configuredModel = modelResolver?() ?? UserDefaults.standard.string(forKey: Self.modelConfigKey)
        let resolvedModel = model ?? configuredModel ?? Self.defaultModel
        guard Self.isSafeMultipartValue(resolvedModel) else {
            throw TranscriptionFailure.unprocessable(reason: "Invalid model identifier")
        }

        guard (try? clip.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map({ $0 > 0 }) == true else {
            throw TranscriptionFailure.unprocessable(reason: "Audio file is empty or unreadable")
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.requestTimeout
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let spoolURL: URL
        do { spoolURL = try Self.buildMultipartFile(boundary: boundary, model: resolvedModel, audioURL: clip.url) }
        catch { throw TranscriptionFailure.unprocessable(reason: "Could not prepare audio upload") }

        Self.log.info("Submitting transcription request for dictation \(clip.id.stringValue, privacy: .public) with model \(resolvedModel, privacy: .public)")
        AdapterMetrics.mark(.request, id: clip.id)

        let transfer: Result<(Data, URLResponse), any Error>
        do {
            transfer = .success(try await Self.uploadBounded(
                request: request,
                fromFile: spoolURL,
                configuration: sessionConfiguration
            ))
        } catch {
            transfer = .failure(error)
        }
        do {
            try Self.removeMultipartFile(spoolURL)
        } catch {
            Self.log.error("Temporary upload cleanup failed")
            throw TranscriptionFailure.unprocessable(reason: "Could not remove temporary audio upload")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try transfer.get()
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as TranscriptionFailure {
            throw failure
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            Self.log.error("URLError during transcription: \(error.errorCode, privacy: .public)")
            switch error.code {
            case .timedOut:
                throw TranscriptionFailure.timeout
            case .dataLengthExceedsMaximum:
                throw TranscriptionFailure.malformedResponse
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost, .resourceUnavailable:
                throw TranscriptionFailure.network
            default:
                throw TranscriptionFailure.network
            }
        } catch {
            Self.log.error("URLSession error during transcription: \(String(describing: error), privacy: .public)")
            throw TranscriptionFailure.network
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            Self.log.error("Received non-HTTP response")
            throw TranscriptionFailure.malformedResponse
        }
        guard data.count <= Self.maximumResponseBytes else { throw TranscriptionFailure.malformedResponse }

        let statusCode = httpResponse.statusCode
        AdapterMetrics.mark(.response, id: clip.id)
        Self.log.info("Transcription response status: HTTP \(statusCode, privacy: .public)")

        switch statusCode {
        case 200...299:
            do {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let text = json["text"] as? String else {
                    Self.log.error("Missing or invalid 'text' field in 200 response")
                    throw TranscriptionFailure.malformedResponse
                }
                // Verbatim text: kept exactly as returned with no modification (FR-5)
                return Transcript(id: clip.id, text: text)
            } catch let failure as TranscriptionFailure {
                throw failure
            } catch {
                Self.log.error("Failed to parse JSON response: \(String(describing: error), privacy: .public)")
                throw TranscriptionFailure.malformedResponse
            }

        case 401, 403:
            let reason = Self.sanitize(Self.extractErrorMessage(from: data) ?? "Authentication failed (HTTP \(statusCode))", apiKey: trimmedKey)
            Self.log.error("Account error: HTTP \(statusCode, privacy: .public)")
            throw TranscriptionFailure.account(reason: reason)

        case 400, 422:
            let reason = Self.sanitize(Self.extractErrorMessage(from: data) ?? "Audio unprocessable (HTTP \(statusCode))", apiKey: trimmedKey)
            Self.log.error("Unprocessable audio error: HTTP \(statusCode, privacy: .public)")
            throw TranscriptionFailure.unprocessable(reason: reason)

        case 429:
            Self.log.error("Rate limit exceeded: HTTP 429")
            throw TranscriptionFailure.rateLimited

        case 504:
            Self.log.error("Gateway timeout: HTTP 504")
            throw TranscriptionFailure.timeout

        case 500, 502, 503:
            Self.log.error("Provider server error: HTTP \(statusCode, privacy: .public)")
            throw TranscriptionFailure.provider

        default:
            if statusCode >= 500 {
                Self.log.error("Provider server error: HTTP \(statusCode, privacy: .public)")
                throw TranscriptionFailure.provider
            } else {
                let reason = Self.sanitize(Self.extractErrorMessage(from: data) ?? "HTTP \(statusCode)", apiKey: trimmedKey)
                Self.log.error("Unprocessable error: HTTP \(statusCode, privacy: .public)")
                throw TranscriptionFailure.unprocessable(reason: reason)
            }
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let errorObj = json["error"] as? [String: Any], let message = errorObj["message"] as? String {
            return message
        }
        if let message = json["message"] as? String {
            return message
        }
        return nil
    }

    static func isAllowedEndpoint(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "api.groq.com" && url.port == nil &&
        url.path == "/openai/v1/audio/transcriptions" && url.user == nil &&
        url.password == nil && url.query == nil && url.fragment == nil
    }

    static func isSafeHeaderValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && value.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }
    }

    static func isSafeMultipartValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 &&
        value.unicodeScalars.allSatisfy { $0.value != 0x0D && $0.value != 0x0A }
    }

    static func sanitize(_ reason: String, apiKey: String) -> String {
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"))
        let singleLine = reason.unicodeScalars.map { forbidden.contains($0) ? " " : String($0) }.joined()
        let redacted = apiKey.isEmpty ? singleLine : singleLine.replacingOccurrences(of: apiKey, with: "<redacted>")
        return String(redacted.prefix(256))
    }

    private static func uploadBounded(
        request: URLRequest,
        fromFile file: URL,
        configuration suppliedConfiguration: URLSessionConfiguration?
    ) async throws -> (Data, URLResponse) {
        let cancellation = UploadCancellation()
        return try await withTaskCancellationHandler {
            let result = try await withCheckedThrowingContinuation { continuation in
                let delegate = BoundedUpload(limit: maximumResponseBytes) { result in
                    continuation.resume(with: result)
                }
                let configuration = suppliedConfiguration ?? URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = requestTimeout
                configuration.timeoutIntervalForResource = requestTimeout
                configuration.waitsForConnectivity = false
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
                delegate.session = session
                let task = session.uploadTask(with: request, fromFile: file)
                task.resume()
                cancellation.attach(task)
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            cancellation.cancel()
        }
    }

    static func buildMultipartFile(boundary: String, model: String, audioURL: URL) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("groq-upload-\(UUID().uuidString).body")
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            func write(_ value: String) throws { try output.write(contentsOf: Data(value.utf8)) }
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(model)\r\n")
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nit\r\n")
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"\r\nContent-Type: audio/m4a\r\n\r\n")
            let input = try FileHandle(forReadingFrom: audioURL)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 64 * 1_024), !chunk.isEmpty { try output.write(contentsOf: chunk) }
            try write("\r\n--\(boundary)--\r\n")
            try output.close()
            return url
        } catch {
            try? output.close()
            do { try removeMultipartFile(url) }
            catch { throw TranscriptionFailure.unprocessable(reason: "Could not remove incomplete audio upload") }
            throw error
        }
    }

    static func removeMultipartFile(_ url: URL) throws {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        guard parent == temporary, url.lastPathComponent.hasPrefix("groq-upload-"), url.pathExtension == "body" else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.removeItem(at: url)
    }
}

/// URLSession callback bridge; all mutable state is serialized by its delegate queue.
final class BoundedUpload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private var data = Data()
    private var response: URLResponse?
    private var completion: (@Sendable (Result<(Data, URLResponse), any Error>) -> Void)?
    var session: URLSession?

    init(limit: Int, completion: @escaping @Sendable (Result<(Data, URLResponse), any Error>) -> Void) {
        self.limit = limit
        self.completion = completion
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard response.expectedContentLength < 0 || response.expectedContentLength <= Int64(limit) else {
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
            completionHandler(.cancel)
            return
        }
        self.response = response
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive incoming: Data) {
        guard incoming.count <= limit, data.count <= limit - incoming.count else {
            dataTask.cancel()
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        data.append(incoming)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error { finish(.failure(error)); return }
        guard let response else { finish(.failure(URLError(.badServerResponse))); return }
        finish(.success((data, response)))
    }

    private func finish(_ result: Result<(Data, URLResponse), any Error>) {
        guard let completion else { return }
        self.completion = nil
        completion(result)
        session?.finishTasksAndInvalidate()
        session = nil
    }
}

private final class UploadCancellation: Sendable {
    private struct State: Sendable {
        var task: URLSessionTask?
        var cancelled = false
    }
    private let state = Mutex(State())

    func attach(_ task: URLSessionTask) {
        let cancelNow = state.withLock { state in
            state.task = task
            return state.cancelled
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let task = state.withLock { state in
            state.cancelled = true
            return state.task
        }
        task?.cancel()
    }
}
