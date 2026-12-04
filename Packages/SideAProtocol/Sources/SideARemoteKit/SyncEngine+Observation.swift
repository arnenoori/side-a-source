import Foundation

extension SyncEngine {
    /// Independent observers never take updates away from the primary UI consumer.
    public func observe() -> AsyncStream<RemoteState> {
        let (stream, continuation) = AsyncStream.makeStream(of: RemoteState.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        observers[id] = continuation
        continuation.yield(stored)
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }
}
