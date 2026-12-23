import Foundation

import DictationKit

/// A fake `ClockPort` that lets a test decide exactly when a pending
/// `sleep(for:)` call resolves, instead of actually waiting (AR-17, AD-13).
public actor FakeClock: ClockPort {

    /// Every duration requested via `sleep(for:)`, in the order requested.
    public private(set) var requestedDurations: [TimeInterval] = []

    private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]

    /// Insertion order of `pending`, oldest first. Tracked explicitly because
    /// `Dictionary.keys` makes no ordering guarantee, so `resolveNext()`
    /// cannot rely on it to find the actually-oldest call.
    private var pendingOrder: [UUID] = []

    public var pendingSleepCount: Int { pending.count }

    public init() {}

    public func sleep(for duration: TimeInterval) async throws {
        requestedDurations.append(duration)

        // If cancellation has already been signalled, throw immediately
        // without ever registering a continuation. This closes the race
        // where `withTaskCancellationHandler`'s `onCancel` could otherwise
        // fire before the continuation below is stored in `pending`, leaving
        // a continuation nobody will ever resume.
        guard !Task.isCancelled else {
            throw CancellationError()
        }

        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                pending[id] = continuation
                pendingOrder.append(id)
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { await self.cancelPending(id) }
        }
    }

    /// Resolves every currently pending `sleep(for:)` call.
    public func fireAll() {
        let ids = pendingOrder
        pendingOrder.removeAll()
        for id in ids {
            pending.removeValue(forKey: id)?.resume()
        }
    }

    /// Resolves only the actually-oldest pending `sleep(for:)` call, if any.
    public func resolveNext() {
        guard !pendingOrder.isEmpty else { return }
        let id = pendingOrder.removeFirst()
        pending.removeValue(forKey: id)?.resume()
    }

    private func cancelPending(_ id: UUID) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        pendingOrder.removeAll { $0 == id }
        continuation.resume(throwing: CancellationError())
    }
}
