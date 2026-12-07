import Foundation
import Network
import os
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@Suite struct CPUPerformanceTests {
    @Test func lineReaderFramesLongAndPartialLines() {
        let reader = LineReader()
        let chunk = Data(repeating: 0x61, count: 4096)
        for _ in 0..<512 { #expect(reader.feed(chunk).isEmpty) }
        #expect(reader.feed(Data()).isEmpty)
        let complete = reader.feed(Data("\n\nsecond\npart".utf8))
        #expect(complete == [Data(repeating: 0x61, count: 512 * chunk.count), Data(), Data("second".utf8)])
        #expect(reader.feed(Data("ial\nlast\n".utf8)) == [Data("partial".utf8), Data("last".utf8)])
        #expect(reader.feed(Data("next\n".utf8)) == [Data("next".utf8)])
    }

    @MainActor @Test func lockedIndexPreservesProgressAndBacksOff() async {
        let store = AccountStore.forTest()
        let sessions = store.sessions
        for (reported, displayed) in [(-1, 0), (12, 12), (-1, 12), (0, 0)] {
            store.testBridge = { _ in Data(#"{"remaining":\#(reported),"indexed":0,"sessions":0}"#.utf8) }
            #expect(await sessions.index() == reported)
            #expect(sessions.remaining == displayed)
            if reported < 0 { #expect(sessions.indexDelay(after: reported) >= .seconds(5)) }
            else { #expect(sessions.indexDelay(after: reported) == .seconds(reported == 0 ? 20 : 1)) }
        }
    }

    @Test func asciiMarkdownChecksMatchTheOriginalPatterns() {
        let headings = ["", "#", "# ", "# hi", "###### Héllo", "####### hi", " ## hi", "#\thi", "#\u{a0}hi", "# \u{301}hi", "＃ hi", "###  hi"]
        for heading in headings {
            let original = heading.range(of: "^#{1,6} ", options: .regularExpression).map { String(heading[$0.upperBound...]) }
            #expect(MessageText.headingText(heading) == original, "\(heading.debugDescription)")
        }
        let separators = ["", "-", "---", ":---", "---:", ":---:", "::---", "---::", ":", "::", "-- --", "–", "-\n", "-\r", "--\u{2028}", "-\u{301}"]
        for cell in separators {
            let original = cell.range(of: "^:?-+:?$", options: .regularExpression) != nil
            #expect(MessageText.isTableSeparator(cell) == original, "\(cell.debugDescription)")
        }
        #expect(MessageText.table("| First | Second |\n| :--- | ---: |\n| 1 | ---x |").count == 2)
    }

    @Test func publishedPricesRoundTripThroughTheCompactCache() throws {
        let root = TestRoots.make()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("prices.json")
        let model: [String: Any] = [
            "input_cost_per_token": 0.000003, "output_cost_per_token": 0.000015,
            "cache_read_input_token_cost": 0.0000003, "irrelevant": String(repeating: "x", count: 16_384),
        ]
        let ids = (1...5).map { "claude-model-\($0)" }
        var full = Dictionary(uniqueKeysWithValues: ids.map { ($0, model) })
        full["openai-model"] = model
        full["claude-model/alias"] = model
        full["claude-incomplete"] = ["input_cost_per_token": 0.000003]
        let data = try JSONSerialization.data(withJSONObject: full)
        let prices = APIPrice.parsePublished(data)
        try data.write(to: url)
        #expect(PublishedPriceCache.read(url)?.prices == prices)
        #expect(PublishedPriceCache.update(from: data, at: url) == prices)

        let saved = try Data(contentsOf: url)
        let filtered = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: [String: Double]])
        #expect(Set(filtered.keys) == Set(ids))
        #expect(filtered.values.allSatisfy { $0.count == 3 })
        #expect(saved.count < 1024)
        #expect(PublishedPriceCache.read(url)?.prices == prices)
        #expect(PublishedPriceCache.read(url)?.modifiedAt != nil)
        #expect(PublishedPriceCache.update(from: Data("{}".utf8), at: url) == nil)
        #expect(try Data(contentsOf: url) == saved)
    }
}

extension CPUPerformanceTests {
    @MainActor @Test func eventHubReadsSubscriptionAndPresenceWhileItsQueueIsBusy() async throws {
        let keychain = try TestKeychain()
        let identity = try #require(try keychain.store.identity())
        let server = RemoteServer(identity: identity, epoch: "test") { _, _ in HTTPResponse(status: 404) }
        let queue = server.queue
        let hub = EventHub(queue: queue, epoch: "test", snapshot: { { seq, epoch in StateSnapshot(seq: seq, epoch: epoch) } }, hello: {
            Hello(app: "", build: 0, mac: MacInfo(id: "", name: ""), capabilities: [], epoch: "test", serverTime: 0,
                  remoteOn: true, endpoints: Endpoints(tailnet: ""), keyID: "")
        })
        // The peer only feeds the hub's callbacks. No listener or network connection is started.
        let connection = HTTPConnection(id: 1, connection: NWConnection(host: "127.0.0.1", port: .any, using: .tcp), server: server)
        let peer = WebSocketPeer(id: 1, device: "phone", path: ["v1", "ws", "events"], connection: connection)
        let initial: [SessionKey: Cursor?] = ["reading": nil, "leaving": Cursor("old")]
        let subscribe = try encoded(.subscribe(sessions: initial))
        let hello = try encoded(.hello(epoch: nil, lastSeq: nil, capabilities: []))
        let presence = try encoded(.presence(foreground: true, viewing: "reading"))
        queue.sync {
            hub.attach(peer)
            peer.message?(subscribe)
        }
        #expect(hub.subscriptions == Set(initial.keys))
        #expect(hub.cursors("reading").isEmpty)
        queue.sync {
            peer.message?(hello)
            peer.message?(presence)
        }
        try #require(await eventually { hub.cursors("reading").keys.contains(peer.id) })
        #expect(hub.cursors("reading")[peer.id] == .some(nil))
        let next = Cursor("next")
        hub.advance([peer.id], session: "reading", from: nil, to: next)
        let unsubscribe = try encoded(.unsubscribe(sessions: ["leaving"]))
        let release = DispatchSemaphore(value: 0)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        await withCheckedContinuation { continuation in
            queue.async {
                peer.message?(unsubscribe)
                continuation.resume()
                if release.wait(timeout: .now() + 5) == .timedOut { timedOut.withLock { $0 = true } }
            }
        }
        #expect(hub.subscriptions == ["reading"])
        #expect(hub.cursors("reading")[peer.id] == .some(next))
        #expect(hub.presence("phone")?.viewing == "reading")
        #expect(hub.presence("phone")?.foreground == true)
        #expect(!timedOut.withLock { $0 })
        release.signal()
        queue.sync { peer.ended() }
        #expect(hub.subscriptions.isEmpty)
        #expect(hub.cursors("reading").isEmpty)
        #expect(hub.presence("phone") == nil)
    }

    private func encoded(_ message: ClientMessage) throws -> WebSocketCodec.Message {
        .text(String(decoding: try JSONEncoder().encode(message), as: UTF8.self))
    }
}
