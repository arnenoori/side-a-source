import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// A server whose every route, like the app's, waits on one queue: here a stand-in for the main thread, which a test can
/// stop without stopping the suite's.
private func makeServer(_ keychain: TestKeychain, token: String, main: DispatchQueue) throws -> (RemoteServer, StallWatchdog, UInt16, Data) {
    let identity = try #require(try keychain.store.identity())
    let server = RemoteServer(identity: identity, epoch: "e1") { request, _ in
        await withCheckedContinuation { done in
            main.async {
                done.resume(returning: HTTPResponse.json(200, Data(#"{"path":"\#(request.path.joined(separator: "/"))"}"#.utf8)))
            }
        }
    }
    let watchdog = StallWatchdog(probes: [StallWatchdog.Probe(name: "test main", part: .main) { main.async(execute: $0) }], report: { _ in })
    server.watchdog = watchdog
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    let port = freePort()
    server.serve(addresses: ["127.0.0.1"], port: port)
    return (server, watchdog, port, identity.spkiHash)
}

private func ask(_ request: String, port: UInt16, pin: Data, until marker: String = "\r\n\r\n") async -> String {
    let client = PinnedClient(port: port, pin: pin)
    defer { client.close() }
    client.send(request)
    return await client.text(until: marker, within: 30)
}

@Test func aRequestTheMacCannotGetToIsAnsweredBusyAndPingStillAnswers() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let main = DispatchQueue(label: "test.main")
    let (server, watchdog, port, pin) = try makeServer(keychain, token: token, main: main)
    defer { server.stop() }
    watchdog.start()
    defer { watchdog.stop() }
    #expect(await eventually { server.listenerStates.values.first == .ready })
    let head = "Host: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"

    #expect(await ask("GET /v1/sessions HTTP/1.1\r\n\(head)\r\n", port: port, pin: pin).hasPrefix("HTTP/1.1 200"))
    let calm = await ask("GET /v1/ping HTTP/1.1\r\n\(head)Connection: close\r\n\r\n", port: port, pin: pin, until: "}")
    #expect(calm.hasPrefix("HTTP/1.1 200") && calm.contains(#""t":"#) && !calm.contains("stall"))
    #expect(await ask("GET /v1/ping HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n", port: port, pin: pin).hasPrefix("HTTP/1.1 401"))

    // The main thread stops just as a GET comes in: it hears busy once the watchdog sees the stall, not never.
    let gate = DispatchSemaphore(value: 0)
    main.async { _ = gate.wait(timeout: .now() + 120) }
    defer { gate.signal() }
    let started = ContinuousClock.now
    let waiting = await ask("GET /v1/sessions HTTP/1.1\r\n\(head)\r\n", port: port, pin: pin, until: "}}")
    let took = ContinuousClock.now - started
    #expect(waiting.hasPrefix("HTTP/1.1 503") && waiting.contains(#""code":"busy""#) && waiting.contains("Retry-After: 5"), "\(waiting)")
    #expect(waiting.contains(#""what":"main""#) && waiting.contains(#""retryable":true"#))
    // Two seconds of stall, plus up to a second for the watchdog to look and a quarter for the server to: well inside the
    // phone's eight over the relay, and the time a phone allows a request at all.
    #expect(took < .seconds(8), "\(took)")

    // Now stuck: anything else is refused at once, a POST before it starts, so a retry with its key runs it later.
    let post = "POST /v1/sessions/s/reply HTTP/1.1\r\n\(head)Idempotency-Key: k1\r\nContent-Length: 2\r\n\r\n{}"
    let refused = ContinuousClock.now
    #expect(await ask(post, port: port, pin: pin, until: "}}").hasPrefix("HTTP/1.1 503"))
    #expect(ContinuousClock.now - refused < .seconds(5))
    let stuck = await ask("GET /v1/ping HTTP/1.1\r\n\(head)Connection: close\r\n\r\n", port: port, pin: pin, until: "}}")
    #expect(stuck.hasPrefix("HTTP/1.1 200") && stuck.contains(#""stall":{"#) && stuck.contains(#""what":"main""#), "\(stuck)")

    gate.signal()
    #expect(await eventually { watchdog.stall() == nil })
    let ran = await ask(post, port: port, pin: pin, until: "}")
    #expect(ran.hasPrefix("HTTP/1.1 200") && ran.contains("v1/sessions/s/reply") && !ran.contains("Idempotent-Replay"), "\(ran)")
}

@Test func aServerWhoseWatchdogNeverStartedNeverSaysBusy() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let main = DispatchQueue(label: "test.unwatched")
    let (server, watchdog, port, pin) = try makeServer(keychain, token: token, main: main)
    defer { server.stop() }
    #expect(await eventually { server.listenerStates.values.first == .ready })
    #expect(watchdog.stall() == nil)
    let ping = await ask("GET /v1/ping HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n", port: port, pin: pin, until: "}")
    #expect(ping.hasPrefix("HTTP/1.1 200") && !ping.contains("stall"))
}

@MainActor @Test func thePingWireIsWhatTheDocsSay() throws {
    let stuck = Ping(t: 1_764_000_000, stall: Stall(what: .main, seconds: 42))
    let data = try JSONEncoder().encode(stuck)
    #expect(try JSONDecoder().decode(Ping.self, from: data) == stuck)
    let calm = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Ping(t: 1))) as? [String: Any]
    #expect(calm?.keys.sorted() == ["t"])
    #expect(try JSONDecoder().decode(Stall.self, from: Data(#"{"what":"later","seconds":1}"#.utf8)).what.rawValue == "later")
    #expect(RemoteController.capabilities.contains(.ping))
}
