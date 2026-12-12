import Foundation

final class UniAppCredentialRequests: @unchecked Sendable {
    private struct Pending {
        let id: String
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<NewIMCredential, Error>
        let timer: Task<Void, Never>
    }

    private enum Failure: Error { case unavailable }

    private let lock = NSLock()
    private let clock = ContinuousClock()
    private var pending: Pending?
    private var closed = false

    func acquire(notify: @escaping @Sendable (String) -> Void) async throws -> NewIMCredential {
        let id = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let installed = lock.withLock {
                    guard !Task.isCancelled, !closed, pending == nil else { return false }
                    let deadline = clock.now + .seconds(8)
                    let timer = Task { [weak self, clock] in
                        do { try await clock.sleep(until: deadline) } catch { return }
                        self?.cancel(id)
                    }
                    pending = Pending(id: id, deadline: deadline, continuation: continuation, timer: timer)
                    return true
                }
                if installed {
                    notify(id)
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            self.cancel(id)
        }
    }

    func isActive(_ id: String) -> Bool {
        lock.withLock { pending.map { $0.id == id && clock.now < $0.deadline } ?? false }
    }

    func provide(_ id: String, bearer: String, expiry: String) -> Bool {
        guard let milliseconds = Int64(expiry), String(milliseconds) == expiry, milliseconds > 0,
              !bearer.isEmpty, bearer.utf8.count <= 8192,
              bearer.utf8.allSatisfy({ (33...126).contains($0) }) else { return false }
        let until = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        guard until > Date() else { return false }
        return finish(id, beforeDeadline: true, .success(NewIMCredential(bearer: bearer, expiresAt: until)))
    }

    func reject(_ id: String) -> Bool {
        finish(id, beforeDeadline: true, .failure(Failure.unavailable))
    }

    func close() {
        let removed = lock.withLock {
            closed = true
            defer { pending = nil }
            return pending
        }
        removed?.timer.cancel()
        removed?.continuation.resume(throwing: CancellationError())
    }

    private func cancel(_ id: String) {
        _ = finish(id, beforeDeadline: false, .failure(CancellationError()))
    }

    private func finish(_ id: String, beforeDeadline: Bool, _ result: Result<NewIMCredential, Error>) -> Bool {
        let removed = lock.withLock { () -> Pending? in
            guard let request = pending, request.id == id,
                  !beforeDeadline || clock.now < request.deadline else { return nil }
            pending = nil
            return request
        }
        guard let removed else { return false }
        removed.timer.cancel()
        removed.continuation.resume(with: result)
        return true
    }
}
