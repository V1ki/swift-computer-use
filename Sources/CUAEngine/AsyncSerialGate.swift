import Foundation

/// Non-reentrant FIFO async gate backed by `NSLock` so top-level `SkyEngine`
/// operations execute strictly one-at-a-time across `await` suspension points,
/// while cancelled waiters unwind immediately without blocking queued callers.
final class AsyncSerialGate: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [Waiter] = []

    func acquire() async throws {
        try Task.checkCancellation()
        if tryAcquireImmediate() {
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enqueueOrAcquire(id: waiterID, continuation: continuation)
            }
        } onCancel: {
            cancelWaiter(id: waiterID)
        }
    }

    private func tryAcquireImmediate() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isLocked else { return false }
        isLocked = true
        return true
    }

    private func enqueueOrAcquire(id: UUID, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        if !isLocked {
            isLocked = true
            lock.unlock()
            continuation.resume()
            return
        }
        waiters.append(Waiter(id: id, continuation: continuation))
        lock.unlock()
    }

    private func cancelWaiter(id: UUID) {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let removed = waiters.remove(at: index)
        lock.unlock()
        removed.continuation.resume(throwing: CancellationError())
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            isLocked = false
            lock.unlock()
            return
        }
        let next = waiters.removeFirst()
        lock.unlock()
        next.continuation.resume()
    }
}
