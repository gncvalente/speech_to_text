import Foundation
import Testing

import DictationAdapters

@Suite("Clock")
struct ClockTests {

    @Test("SystemClock handles a real short sleep and rejects unsafe durations")
    func systemClockHandlesDurations() async throws {
        let clock = SystemClock()
        let monotonic = ContinuousClock()
        let startedAt = monotonic.now

        try await clock.sleep(for: 0.02)
        #expect(startedAt.duration(to: monotonic.now) >= .milliseconds(10))
        try await clock.sleep(for: -1)
        try await clock.sleep(for: .infinity)
        try await clock.sleep(for: .greatestFiniteMagnitude)
    }
}
