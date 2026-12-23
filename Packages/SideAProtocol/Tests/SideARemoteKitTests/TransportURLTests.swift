import Foundation
import Testing
@testable import SideARemoteKit

@Test func relaySocketURLMapsSchemesAndTrimsTrailingSlash() throws {
    let https = RelayRoute(url: try #require(URL(string: "https://push.example.com/")), installID: "i1")
    #expect(https.socketURL?.absoluteString == "wss://push.example.com/v1/tunnel/phone")

    let http = RelayRoute(url: try #require(URL(string: "http://127.0.0.1:8799/base")), installID: "i1")
    #expect(http.socketURL?.absoluteString == "ws://127.0.0.1:8799/base/v1/tunnel/phone")
}

@Test func nwTransportHeadEncodesHostPortPathAndUpgrade() throws {
    let url = try #require(URL(string: "https://example.local:47800/v1/events?since=3"))
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    let head = String(decoding: NWTransport.head(request, url: url, host: "example.local", port: 47800, upgrade: "abc=="), as: UTF8.self)
    #expect(head.contains("GET /v1/events?since=3 HTTP/1.1\r\n"))
    #expect(head.contains("Host: example.local:47800\r\n"))
    #expect(head.contains("Sec-WebSocket-Key: abc==\r\n"))
}

@Test func nwTransportRejectsZeroPortAsBadURL() async throws {
    let transport = NWTransport(trust: PinnedTrust(.pinned("pin")), poolSize: 1)
    let request = URLRequest(url: try #require(URL(string: "https://example.local:0/v1/hello")))
    do {
        _ = try await transport.send(request)
        Issue.record("Expected badURL for port 0")
    } catch let error as URLError {
        #expect(error.code == .badURL)
    }
}
