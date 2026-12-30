import Foundation

/// Bounds how many intent model requests run and wait at once.
actor InferenceBudget {
    static let shared = InferenceBudget()
    enum AdmissionError: Error { case full }
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<UUID, Error>
    }
    private let capacity: Int
    private var active: Set<UUID> = []
    private var waiters: [Waiter] = []
    init(capacity: Int = 2) { self.capacity = max(1, capacity) }

    func acquire() async throws -> UUID {
        try Task.checkCancellation()
        let id = UUID()
        if active.count < capacity { active.insert(id); return id }
        guard waiters.count < 8 else { throw AdmissionError.full }
        let permit = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UUID, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: { Task { await self.cancel(id) } }
        if Task.isCancelled {
            release(permit)
            throw CancellationError()
        }
        return permit
    }
    func release(_ id: UUID) {
        guard active.remove(id) != nil else { return }
        drain()
    }
    private func drain() {
        while active.count < capacity, !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            active.insert(waiter.id); waiter.continuation.resume(returning: waiter.id)
        }
    }
    private func cancel(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }
    func run<T>(operation: () async throws -> T) async throws -> T {
        let permit = try await acquire()
        do {
            try Task.checkCancellation()
            let result = try await operation()
            release(permit); return result
        } catch { release(permit); throw error }
    }
}
