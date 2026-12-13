import Synchronization

/// A clock that moves only when a test moves it, or by `step` each time it's read, and tells the
/// test when it's read.
///
/// An extraction reads its clock once each time round the loop that watches its helper, before
/// it decides whether to end the helper. So once the clock has been read twice after it moved,
/// the extraction has decided at the new time: it reads it the second time only after that
/// first time round has ended.
final class ManualClock: Clock, Sendable {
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

    /// A task waiting for the clock to be read `reads` times in all, or to reach `deadline`.
    private struct Waiter {
        let id: Int
        let reads: Int?
        let deadline: Instant?
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var reads = 0
        /// Whether what reads it has ended: no wait for a read waits.
        var isFinished = false
        var lastID = 0
        var waiters: [Waiter] = []

        func isDue(_ waiter: Waiter) -> Bool {
            if let reads = waiter.reads, isFinished || self.reads >= reads {
                return true
            }
            if let deadline = waiter.deadline, now >= deadline {
                return true
            }
            return false
        }

        /// Takes out the waiters that are done waiting, to be resumed outside the lock.
        mutating func takeDue() -> [Waiter] {
            let due = waiters.filter(isDue)
            waiters.removeAll(where: isDue)
            return due
        }
    }

    private let state = Mutex(State())
    private let step: Duration

    /// A clock at zero, which moves on by `step` after each read.
    init(step: Duration = .zero) {
        self.step = step
    }

    var now: Instant {
        let (now, due) = state.withLock { state in
            let now = state.now
            state.reads += 1
            state.now = now.advanced(by: step)
            return (now, state.takeDue())
        }
        due.forEach { $0.continuation.resume() }
        return now
    }

    var minimumResolution: Duration { .zero }

    /// Moves the clock on by `duration`, waking any task sleeping till then.
    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now.advanced(by: duration)
            return state.takeDue()
        }
        due.forEach { $0.continuation.resume() }
    }

    /// Returns once the clock has been read `count` more times, or nothing will read it again.
    func reads(_ count: Int) async {
        let reads = state.withLock { $0.reads } + count
        try? await wait(reads: reads, deadline: nil)
    }

    /// Nothing will read it again: tasks waiting for it to be read stop waiting.
    func finish() {
        let due = state.withLock { state in
            state.isFinished = true
            return state.takeDue()
        }
        due.forEach { $0.continuation.resume() }
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try await wait(reads: nil, deadline: deadline)
    }

    /// Waits as `reads` and `deadline` say, or until the task is cancelled, and then throws.
    private func wait(reads: Int?, deadline: Instant?) async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(id: id, reads: reads, deadline: deadline, continuation: continuation)
                // Cancelled before it waits, its cancellation handler has found nothing to resume.
                let resume: Result<Void, any Error>? = state.withLock { state in
                    if Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    if state.isDue(waiter) {
                        return .success(())
                    }
                    state.waiters.append(waiter)
                    return nil
                }
                if let resume {
                    continuation.resume(with: resume)
                }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0) }
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }
}
