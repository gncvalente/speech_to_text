import Foundation

import DictationKit

/// Real time source backing the duration timer.
///
/// Mirrors the `Task.sleep(nanoseconds:)` idiom already used by
/// `OverlayController.update(state:)`.
public struct SystemClock: ClockPort {

    public init() {}

    public func sleep(for duration: TimeInterval) async throws {
        // A non-finite or non-positive duration must never reach the `UInt64`
        // conversion below, which would trap.
        let nanoseconds = (duration * 1_000_000_000).rounded(.up)
        guard duration.isFinite, duration > 0, nanoseconds < Double(UInt64.max) else { return }
        try await Task.sleep(nanoseconds: UInt64(nanoseconds))
    }
}
