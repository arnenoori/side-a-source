import Foundation
import SideAProtocol
@testable import SideARemoteKit
import Testing

/// A Mac at a direct address and on the relay, each answering only once the test says so.
private actor ScriptedMac {
    private var answering: Set<Paths.Path> = []
    private var waiting: [Paths.Path: [AsyncStream<Void>.Continuation]] = [:]
    private var refusing: Set<Paths.Path> = []
    private(set) var asked: [Paths.Path: Int] = [:]

    func refuse(on path: Paths.Path) { refusing.insert(path) }

    func answer(on path: Paths.Path) {
        answering.insert(path)
        for waiter in waiting.removeValue(forKey: path) ?? [] { waiter.finish() }
    }

    func ask(_ path: Paths.Path) async -> Error? {
        asked[path, default: 0] += 1
        if refusing.contains(path) { return URLError(.cannotConnectToHost) }
        if !answering.contains(path) {
            // A stream, so that a race's loser stops when it is cancelled, as a real probe does.
            let (answers, waiter) = AsyncStream.makeStream(of: Void.self)
            waiting[path, default: []].append(waiter)
            for await _ in answers {}
        }
        return Task.isCancelled ? CancellationError() : nil
    }
}

private struct RouteChoice: Sendable {
    let direct: Paths.Path
    let mac = ScriptedMac()
    let paths: Paths
    nonisolated(unsafe) let defaults: UserDefaults
    let suite: String

    /// `preferDirect` is an hour, so a race that waits for the direct address never ends inside a test.
    init(relayLast: Bool, preferDirect: TimeInterval = 3_600) throws {
        suite = "route-choice-\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        let base = try proofEndpoint()
        let relay = RelayRoute(url: try #require(URL(string: "http://127.0.0.1:1")), installID: "you", deviceID: "alex")
        let endpoint = Endpoint(macID: base.macID, baseURL: base.baseURL, serverKeyHash: base.serverKeyHash, name: base.name, relay: relay)
        direct = .direct(endpoint.addresses[0])
        LastRoute(macID: endpoint.macID, in: defaults).relay = relayLast
        var timing = Paths.Timing()
        timing.preferDirect = preferDirect
        timing.recheck = 3_600
        paths = Paths(endpoint: endpoint, timing: timing, monitorNetwork: false, lastRoute: LastRoute(macID: endpoint.macID, in: defaults),
                      ask: { [mac] in await mac.ask($0) }, authorization: { nil })
    }

    var remembersRelay: Bool { LastRoute(macID: "you", in: defaults).relay }

    /// Lets every probe still held go, so nothing outlives the test.
    func end() async {
        await mac.answer(on: direct)
        await mac.answer(on: .relay)
        defaults.removePersistentDomain(forName: suite)
    }
}

@Test func theRelayIsTakenAtOnceWhenItCarriedTheMacLastTime() async throws {
    let choice = try RouteChoice(relayLast: true)
    await choice.mac.answer(on: .relay)
    let opening = Task { await choice.paths.path() }
    #expect(await eventually { await choice.paths.current == .relay })
    #expect(choice.remembersRelay)
    await choice.end()
    _ = await opening.value
}

@Test func aDirectAddressThatAnswersAfterTheRelayTakesOver() async throws {
    let choice = try RouteChoice(relayLast: true)
    await choice.mac.answer(on: .relay)
    let opening = Task { await choice.paths.path() }
    #expect(await eventually { await choice.paths.current == .relay })
    await choice.mac.answer(on: choice.direct)
    #expect(await eventually { await choice.paths.current == choice.direct })
    #expect(!choice.remembersRelay)
    await choice.end()
    _ = await opening.value
}

@Test func aMacLastReachedDirectlyStillGetsItsWait() async throws {
    let choice = try RouteChoice(relayLast: false)
    await choice.mac.answer(on: .relay)
    let opening = Task { await choice.paths.path() }
    #expect(await eventually { await choice.mac.asked[.relay] == 1 })
    for _ in 0..<20 { await Task.yield() }
    await choice.mac.answer(on: choice.direct)
    #expect(await opening.value == choice.direct)
    #expect(!choice.remembersRelay)
    await choice.end()
}

/// It had its wait and lost: moving to it a moment later would drop every socket twice on each return to the app.
@Test func aSlowDirectAddressWaitsForTheRecheck() async throws {
    let choice = try RouteChoice(relayLast: false, preferDirect: 0.01)
    await choice.mac.answer(on: .relay)
    #expect(await choice.paths.path() == .relay)
    await choice.mac.answer(on: choice.direct)
    #expect(await choice.mac.asked[choice.direct] == 1)
    #expect(await choice.paths.late == nil)
    await choice.end()
}

@Test func aSlowLateAnswerLeavesTheRelayInPlace() async throws {
    let choice = try RouteChoice(relayLast: true, preferDirect: 0.01)
    await choice.mac.answer(on: .relay)
    #expect(await choice.paths.path() == .relay)
    #expect(await eventually { await choice.mac.asked[choice.direct] == 2 })
    try await Task.sleep(for: .milliseconds(50))
    await choice.mac.answer(on: choice.direct)
    await choice.paths.late?.value
    #expect(await choice.paths.current == .relay)
    await choice.end()
}

@Test func anAddressThatRefusedIsntAskedAgain() async throws {
    let choice = try RouteChoice(relayLast: true)
    await choice.mac.refuse(on: choice.direct)
    let opening = Task { await choice.paths.path() }
    #expect(await eventually { await choice.mac.asked[choice.direct] == 1 })
    await choice.mac.answer(on: .relay)
    #expect(await opening.value == .relay)
    #expect(await choice.paths.late == nil)
    await choice.end()
}

private actor Returned {
    private(set) var value = false
    func set() { value = true }
}

/// Back from the background on the relay: the engine checks its socket only once this returns.
@Test func theForegroundDoesntWaitForADirectAddressThatWasntThere() async throws {
    let choice = try RouteChoice(relayLast: true)
    await choice.mac.answer(on: .relay)
    let opening = Task { await choice.paths.path() }
    #expect(await eventually { await choice.paths.current == .relay })
    let returned = Returned()
    let returning = Task {
        await choice.paths.foreground()
        await returned.set()
    }
    #expect(await eventually { await returned.value })
    #expect(await choice.paths.current == .relay)
    await choice.end()
    _ = await opening.value
    await returning.value
}

@Test func forgettingAMacForgetsItsRoute() throws {
    let suite = "route-forget-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    Paths.routes = defaults
    defer {
        Paths.routes = nil
        defaults.removePersistentDomain(forName: suite)
    }
    let gone = LastRoute(macID: "gone-\(suite)", in: defaults), kept = LastRoute(macID: "kept-\(suite)", in: defaults)
    gone.relay = true
    kept.relay = true
    Paths.forget(macID: "gone-\(suite)")
    #expect(!gone.relay)
    #expect(kept.relay)
}
