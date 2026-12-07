#if canImport(Network)
import Foundation
@testable import SideACore
import Testing

private final class OpenEventStream: URLProtocol, @unchecked Sendable {
    static let firstEvent = Data("event: tick\ndata: {}\n\n".utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                                   headerFields: ["Content-Type": "text/event-stream"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.firstEvent)
    }

    override func stopLoading() {}
}

@Test func poolUpstreamDeliversAnEventBeforeEOFAndPropagatesCancellation() async throws {
    let delegate = PoolUpstream()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [OpenEventStream.self]
    configuration.timeoutIntervalForResource = 3
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let url = try #require(URL(string: "http://127.0.0.1/"))
    let answer = try await delegate.send(URLRequest(url: url), on: session)
    let chunks = try #require(answer.chunks)
    var iterator = chunks.makeAsyncIterator()
    #expect(answer.response.statusCode == 200)
    #expect(answer.response.value(forHTTPHeaderField: "Content-Type") == "text/event-stream")
    #expect(try await iterator.next() == OpenEventStream.firstEvent)
    answer.cancel()
    do {
        _ = try await iterator.next()
        Issue.record("Expected the unfinished stream to end with a cancellation error")
    } catch let error as URLError {
        #expect(error.code == .cancelled)
    }
}
#endif
