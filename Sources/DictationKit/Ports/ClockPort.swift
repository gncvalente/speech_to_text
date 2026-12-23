import Foundation

/// The fakeable seam for time-waiting.
///
/// `DictationCoordinator` waits for the duration cap through this port rather
/// than calling `Task.sleep` directly, so `swift test` can resolve elapsed
/// time instantly instead of actually waiting 120 real seconds (AR-17).
public protocol ClockPort: Sendable {

    /// Suspends for `duration` seconds.
    ///
    /// Throws `CancellationError` (or another error, for a fake) if the
    /// awaiting task is cancelled while suspended, exactly like `Task.sleep`.
    func sleep(for duration: TimeInterval) async throws
}
