/// Logging identity shared by every adapter.
///
/// Every adapter builds its own `os.Logger` category on top of this single
/// subsystem string, which is deliberately the same value as the application
/// bundle identifier so that log filtering by subsystem also selects the app.
public enum AdapterLog {

    /// The `os.Logger` subsystem used by every adapter in this package.
    public static let subsystem = "com.giancarlovalente.speechtotext"
}

public enum AdapterMetrics {
    public enum Event: String, Sendable { case stop, request, response, delivery }
    public struct Snapshot: Sendable {
        public let fallbackCount: Int
        public let errorCount: Int
        public let trackedDictations: Int
    }

    private struct State: Sendable {
        var starts: [DictationID: ContinuousClock.Instant] = [:]
        var fallbackCount = 0
        var errorCount = 0
    }
    private static let state = Mutex(State())
    private static let log = Logger(subsystem: AdapterLog.subsystem, category: "metrics")

    public static func mark(_ event: Event, id: DictationID) {
        let elapsed = state.withLock { state -> Duration in
            let now = ContinuousClock.now
            if event == .stop { state.starts[id] = now; return .zero }
            let elapsed = state.starts[id].map { $0.duration(to: now) } ?? .zero
            if event == .delivery { state.starts.removeValue(forKey: id) }
            return elapsed
        }
        log.info("dictation=\(id.stringValue, privacy: .public) event=\(event.rawValue, privacy: .public) elapsed=\(String(describing: elapsed), privacy: .public)")
    }

    public static func fallback(id: DictationID) {
        state.withLock { $0.fallbackCount += 1 }
        log.notice("dictation=\(id.stringValue, privacy: .public) delivery=automatic-paste-unavailable")
    }

    public static func error(id: DictationID) {
        state.withLock { state in
            state.errorCount += 1
            state.starts.removeValue(forKey: id)
        }
        log.error("dictation=\(id.stringValue, privacy: .public) terminal-error")
    }

    public static func snapshot() -> Snapshot {
        state.withLock { Snapshot(fallbackCount: $0.fallbackCount, errorCount: $0.errorCount, trackedDictations: $0.starts.count) }
    }
}
import OSLog
import Synchronization
import DictationKit
