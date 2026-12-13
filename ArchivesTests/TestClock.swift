import Synchronization

/// A clock that moves only when a test moves it, and tells the test when a task sleeps on it.
final class TestClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        let offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (earlier: Instant, later: Instant) -> Bool {
            earlier.offset < later.offset
        }
    }

    /// A task sleeping until `deadline`, or, without one, waiting for a task to sleep.
    private struct Waiter {
        let id: Int
        let deadline: Instant?
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var lastID = 0
        var waiters: [Waiter] = []

        var sleepers: Int {
            waiters.count { $0.deadline != nil }
        }

        func isDue(_ waiter: Waiter) -> Bool {
            if let deadline = waiter.deadline {
                return now >= deadline
            }
            return sleepers > 0
        }

        /// Takes out the waiters that are done waiting, to be resumed outside the lock.
        mutating func takeDue() -> [Waiter] {
            let due = waiters.filter(isDue)
            waiters.removeAll(where: isDue)
            return due
        }
    }

    private let state = Mutex(State())

    var now: Instant {
        state.withLock { $0.now }
    }

    var minimumResolution: Duration { .zero }

    /// How many tasks sleep on it.
    var sleepers: Int {
        state.withLock { $0.sleepers }
    }

    /// Moves the clock on by `duration`, waking the tasks sleeping till then.
    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now.advanced(by: duration)
            return state.takeDue()
        }
        due.forEach { $0.continuation.resume() }
    }

    /// Returns once a task sleeps on it: at once, if one does.
    func sleeping() async {
        try? await wait(until: nil)
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try await wait(until: deadline)
    }

    /// Waits until `deadline`, or for a task to sleep, or until the task is cancelled, and then
    /// throws.
    private func wait(until deadline: Instant?) async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(id: id, deadline: deadline, continuation: continuation)
                // Cancelled before it waits, its cancellation handler has found nothing to resume.
                let (resume, due): (Result<Void, any Error>?, [Waiter]) = state.withLock { state in
                    if Task.isCancelled {
                        return (.failure(CancellationError()), [])
                    }
                    if state.isDue(waiter) {
                        return (.success(()), [])
                    }
                    state.waiters.append(waiter)
                    // A task sleeping now is what those waiting for one wait for.
                    return (nil, state.takeDue())
                }
                if let resume {
                    continuation.resume(with: resume)
                }
                due.forEach { $0.continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }
}

/// Holds the tasks that pass it until the test opens it, and then lets every task through.
final class Gate: Sendable {
    private let state = Mutex((isOpen: false, waiting: [CheckedContinuation<Void, Never>]()))

    func pass() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isOpen {
                    state.waiting.append(continuation)
                }
                return state.isOpen
            }
            if isOpen {
                continuation.resume()
            }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }
}
