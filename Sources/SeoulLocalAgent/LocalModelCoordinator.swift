import Foundation

/// One expensive local model at a time. Recording never
/// enter this queue. Interactive dictation takes the next slot, without preemption.
actor LocalModelCoordinator {
    static let shared = LocalModelCoordinator()
    struct Snapshot: Sendable { var active: String?; var waiting: [String] }
    private struct Waiter {
        var id: UUID
        var name: String
        var interactive: Bool
        var continuation: CheckedContinuation<UUID, Error>
    }
    private var active: (id: UUID, name: String)?
    private var waiting: [Waiter] = []
    private var observers: [UUID: AsyncStream<Snapshot>.Continuation] = [:]

    func snapshot() -> Snapshot { Snapshot(active: active?.name, waiting: waiting.map(\.name)) }

    /// The current state at once, then again on every change. Screens used to ask
    /// for a snapshot every two seconds for as long as they were in the view tree —
    /// 개요 is the default section, so that was a wake-up every two seconds for the
    /// life of the app even when no model ever ran.
    func updates() -> AsyncStream<Snapshot> {
        let (stream, continuation) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        observers[id] = continuation
        continuation.onTermination = { _ in Task { await self.removeObserver(id) } }
        continuation.yield(snapshot())
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    private func notifyObservers() {
        let current = snapshot()
        for observer in observers.values { observer.yield(current) }
    }

    func acquire(_ name: String, interactive: Bool = false) async throws -> UUID {
        let id = UUID()
        let token = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if active == nil { active = (id, name); continuation.resume(returning: id) }
                else { waiting.append(Waiter(id: id, name: name, interactive: interactive, continuation: continuation)) }
                notifyObservers()
            }
        } onCancel: { Task { await self.cancelWaiting(id) } }
        do { try Task.checkCancellation(); return token }
        catch { release(token); throw error }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        notifyObservers()
    }

    func release(_ id: UUID) {
        guard active?.id == id else { return }
        active = nil
        defer { notifyObservers() }
        guard !waiting.isEmpty else { return }
        let index = waiting.firstIndex(where: \.interactive) ?? 0
        let next = waiting.remove(at: index)
        active = (next.id, next.name)
        next.continuation.resume(returning: next.id)
    }
}

/// A daemon retains this even when its caller cancels, until the actual Python
/// response arrives. Cancellation must not let the next GPU model overlap it.
final class LocalModelPermit: Sendable {
    let id: UUID
    init(_ id: UUID) { self.id = id }
    deinit { let token = id; Task { await LocalModelCoordinator.shared.release(token) } }
}
