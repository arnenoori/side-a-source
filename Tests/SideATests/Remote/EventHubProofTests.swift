import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import Testing

@Test func replayIsACompleteSuffixOrRequiresASnapshot() {
    for capacity in 1...4 {
        var ring = EventRing<Int>(epoch: "e1", capacity: capacity, maxAge: 3)
        for sequence in 1...12 {
            let appended = ring.append(at: Double(sequence)) { $0 }
            #expect(appended == sequence && ring.seq == sequence)
            for age in [0, 3, 4] {
                for requested in -1...(sequence + 1) {
                    let oldest = max(1, sequence - capacity + 1, sequence + age - 3)
                    let replay = ring.replay(epoch: "e1", after: requested, now: Double(sequence + age))
                    let expected = requested == sequence ? [] : requested < oldest - 1 || requested > sequence ? nil : Array((requested + 1)...sequence)
                    #expect(replay == expected, "capacity \(capacity), seq \(sequence), age \(age), cursor \(requested)")
                    #expect(ring.replay(epoch: "other", after: requested, now: Double(sequence + age)) == nil)
                }
            }
        }
    }
}

@Test func hubWelcomesWithReplayOrSnapshotBeforeContinuingTheSequence() async throws {
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let server = RemoteServer(identity: identity, epoch: "e1") { _, _ in HTTPResponse(status: 404) }
    defer { server.stop() }
    let hub = EventHub(queue: server.queue, epoch: "e1", snapshot: { { seq, epoch in
        StateSnapshot(seq: seq, epoch: epoch)
    } }, hello: {
        Hello(app: "", build: 0, mac: MacInfo(id: "alex", name: "Mac"), capabilities: [.events], epoch: "e1", serverTime: 0,
              endpoints: Endpoints(tailnet: ""), keyID: "")
    })
    server.opened = { hub.attach($0) }
    let token = DeviceToken.make()
    server.setDevices([(id: "alex", hash: DeviceToken.hash(token))])
    let port = try await listening(server)
    var request = URLRequest(url: try #require(URL(string: "wss://127.0.0.1:\(port)/v1/ws/events")))
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    for (epoch, cursor) in [("e1", 0), ("old", 1), ("e1", 99)] {
        // Other tests can keep the main thread busy: nothing saved, so this waits for it. `FrozenMacTests` has the saved state.
        hub.forgetState()
        let before = server.queue.sync {
            hub.record(.accountRemove(id: "alex"), at: 100)
            return hub.seq
        }
        let socket = URLSessionTransport(trust: PinnedTrust(.pinned(identity.spkiHash.base64URL))).socket(request)
        defer { socket.close(code: 1000, reason: nil) }
        try await socket.send(.text(String(decoding: try JSONEncoder().encode(ClientMessage.hello(epoch: epoch, lastSeq: cursor, capabilities: [.events])), as: UTF8.self)))
        func receive() async throws -> EventEnvelope {
            guard case .text(let text) = try await socket.receive() else { throw CocoaError(.coderInvalidValue) }
            return try JSONDecoder().decode(EventEnvelope.self, from: Data(text.utf8))
        }
        let greeting = try await receive()
        guard case .welcome(let welcome) = greeting.event else { Issue.record("Expected welcome"); return }
        #expect(welcome.seq == before && welcome.epoch == "e1")
        if epoch == "e1" && cursor == 0 {
            #expect(welcome.replay)
            for expected in 1...before {
                let envelope = try await receive()
                #expect(envelope.seq == expected && envelope.event == .accountRemove(id: "alex"))
            }
        } else {
            #expect(!welcome.replay)
            let envelope = try await receive()
            guard case .snapshot(let snapshot) = envelope.event else { Issue.record("Expected snapshot"); return }
            #expect(snapshot.seq == before && snapshot.epoch == "e1")
        }
        server.setDevices(nil)
        server.queue.sync { hub.record(.accountRemove(id: "you"), at: 101) }
        let live = try await receive()
        #expect(live.seq == before + 1 && live.event == .accountRemove(id: "you"))
        server.setDevices([(id: "alex", hash: DeviceToken.hash(token))])
        if cursor == 99 {
            server.revoke("alex")
            await #expect(throws: SocketClosed(code: 4401, reason: "revoked")) { try await socket.receive() }
        }
    }
    keychain.unlock()
}

@MainActor @Test func mailCanBeClaimedOnceAcrossEveryClaimBoundary() throws {
    for mask in 0..<8 {
        let store = AccountStore.forTest()
        store.island.installed[.claude] = true
        let live = try mailSession()
        let file = store.root.appendingPathComponent("runtime/mail/4343.json")
        let claim = file.appendingPathExtension("hook")
        var delivered: [String] = []
        func take() throws {
            guard rename(file.path, claim.path) == 0 else { return }
            let payload = try JSONDecoder().decode(SessionMailRecord.self, from: Data(contentsOf: claim))
            try FileManager.default.removeItem(at: claim)
            delivered += payload.text?.components(separatedBy: "\n\n") ?? []
        }
        for index in 0..<3 {
            try store.sessions.leaveMail(.note, text: "note \(index)", to: live)
            if mask & (1 << index) != 0 { try take() }
        }
        try take()
        try take()
        #expect(delivered == ["note 0", "note 1", "note 2"], "claim mask \(mask)")
        try store.sessions.leaveMail(.note, text: "revoked", to: live)
        let revoked = store.sessions.cancelMail(live)
        #expect(revoked)
        try take()
        #expect(delivered.count == 3)
        #expect(!FileManager.default.fileExists(atPath: file.appendingPathExtension("joining").path))
    }
}

private func mailSession() throws -> LiveSession {
    let data = Data(#"{"pid":4343,"id":"s-mail","status":"busy","agent":"claude","cwd":"/tmp/app","started":1700000000}"#.utf8)
    return try JSONDecoder().decode(LiveSession.self, from: data)
}

@MainActor @Test func inboxWillNotReplaceLiveMailAndReclaimsExpiredMail() throws {
    let store = AccountStore.forTest(), live = try mailSession()
    let inbox = store.remote.inbox
    let file = store.root.appendingPathComponent("runtime/inbox/4343.json")
    #expect(!inbox.watching(live))
    let left = inbox.leave("first", to: live)
    try #require(left)
    let first = try Data(contentsOf: file)
    let duplicate = inbox.leave("second", to: live)
    let unchanged = try Data(contentsOf: file)
    #expect(!duplicate && unchanged == first)
    let expired = Date(timeIntervalSince1970: 100)
    try FileManager.default.setAttributes([.modificationDate: expired], ofItemAtPath: file.path)
    let replaced = inbox.leave("next", to: live)
    try #require(replaced)
    let next = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
    #expect(next["text"] == "next")
    let claim = file.appendingPathExtension("hook")
    #expect(rename(file.path, claim.path) == 0)
    #expect(rename(file.path, claim.path) != 0)
}
