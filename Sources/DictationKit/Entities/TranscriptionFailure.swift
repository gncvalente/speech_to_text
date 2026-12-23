import Foundation

/// Closed enum defining typed transcription failure classifications (AR-11, AD-8).
///
/// HTTP status codes and provider response payloads are classified exclusively
/// at the adapter boundary into these domain error cases.
public enum TranscriptionFailure: Error, Hashable, Sendable, CustomStringConvertible {

    /// Network connectivity issue or offline (e.g. cannot connect to host, connection lost).
    case network

    /// Request timed out waiting for provider response.
    case timeout

    /// HTTP 429 Too Many Requests rate limit reached.
    case rateLimited

    /// HTTP 500/502/503 server error response from the provider.
    case provider

    /// HTTP 401/403 authentication or account permission failure.
    case account(reason: String)

    /// HTTP 200 response with invalid JSON or missing `text` property.
    case malformedResponse

    /// HTTP 400/422 unprocessable audio container, corrupt file, or unsupported format.
    case unprocessable(reason: String)

    /// Whether a manual retry could potentially succeed (AD-8).
    ///
    /// Only `.unprocessable` writes `retryable = false` to the database;
    /// all other failure cases write `retryable = true`.
    public var isRetryable: Bool {
        switch self {
        case .unprocessable:
            return false
        case .network, .timeout, .rateLimited, .provider, .account, .malformedResponse:
            return true
        }
    }

    /// Human-readable explanation suitable for logging, persistence, and display.
    public var description: String {
        switch self {
        case .network:
            return "Network connection error"
        case .timeout:
            return "Transcription request timed out"
        case .rateLimited:
            return "Rate limit exceeded"
        case .provider:
            return "Transcription provider error"
        case .account(let reason):
            return "Account error: \(reason)"
        case .malformedResponse:
            return "Invalid response from provider"
        case .unprocessable(let reason):
            return "Audio unprocessable: \(reason)"
        }
    }
}
