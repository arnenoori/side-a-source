#if canImport(Network)
import Foundation

/// One delegate per session so all pool requests keep sharing its upstream connections.
final class PoolUpstream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Chunks = AsyncThrowingStream<Data, any Error>

    private struct Pending {
        var response: CheckedContinuation<HTTPURLResponse, any Error>?
        let chunks: Chunks.Continuation
    }

    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]

    func send(_ request: URLRequest, on session: URLSession) async throws -> PoolAnswer {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let (chunks, continuation) = Chunks.makeStream()
        continuation.onTermination = { result in
            if case .cancelled = result { task.cancel() }
        }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { response in
                lock.withLock {
                    pending[task.taskIdentifier] = Pending(response: response, chunks: continuation)
                }
                // Register first so even a cancellation of the suspended task has a callback to receive it.
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            if self.lock.withLock({ self.pending[task.taskIdentifier] != nil }) { task.cancel() }
        }
        return PoolAnswer(response: response, chunks: chunks, task: task)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            complete(dataTask, error: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        let waiting = lock.withLock {
            let waiting = pending[dataTask.taskIdentifier]?.response
            pending[dataTask.taskIdentifier]?.response = nil
            return waiting
        }
        completionHandler(.allow)
        waiting?.resume(returning: http)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let chunks = lock.withLock { pending[dataTask.taskIdentifier]?.chunks }
        chunks?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        complete(task, error: error)
    }

    private func complete(_ task: URLSessionTask, error: (any Error)?) {
        let request = lock.withLock { pending.removeValue(forKey: task.taskIdentifier) }
        request?.response?.resume(throwing: error ?? URLError(.badServerResponse))
        request?.chunks.finish(throwing: error)
    }
}
#endif
