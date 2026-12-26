import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

private enum PairStep: CaseIterable {
    case open, close, wrong, match, mismatch, approve, duplicate, at59, at60, rotate
}

private enum PairPhase: Hashable {
    case closed, code(Int, Int), checking(Bool), approved, raced, timedOut, expired
}

private struct PairTrace {
    var broker = PairingBroker()
    var phase = PairPhase.closed
    var pending: PairPending?
    var now = Date(timeIntervalSince1970: 10_000)

    mutating func apply(_ step: PairStep) async throws {
        switch (phase, step) {
        case (_, .open):
            await broker.open(now: now)
            phase = .code(0, 5)
        case (_, .close):
            let wasApproved = phase == .approved
            await broker.close()
            phase = .closed
            if let pending, wasApproved {
                #expect(await broker.wait(pending.attemptID) == .cancel)
                #expect(await broker.takeApproved(pending.attemptID) == nil)
            }
        case (.closed, .wrong):
            #expect(await submit("00000000", matching: true) == .failure(.closed))
        case (.code(let rotations, let tries), .wrong):
            let wrong = await broker.currentCode == "00000000" ? "11111111" : "00000000"
            let remaining = max(0, tries - 1)
            #expect(await submit(wrong, matching: true) == (remaining == 0 ? .failure(.expired) : .failure(.wrong(triesLeft: remaining))))
            phase = .code(rotations, remaining)
        case (.code(_, let tries), .match), (.code(_, let tries), .mismatch):
            let code = try #require(await broker.currentCode)
            let matches = step == .match
            let accepted = await submit(code, matching: matches)
            if tries == 0 {
                #expect(accepted == .failure(.expired))
            } else {
                pending = try accepted.get()
                phase = .checking(matches)
            }
        case (.checking(let matches), .approve):
            await broker.decide(.pair)
            let id = try #require(pending?.attemptID)
            #expect(await broker.wait(id) == (matches ? .pair : .mismatch))
            if matches { phase = .approved }
            else { #expect(await broker.takeApproved(id) == nil) }
        case (.checking, .duplicate):
            let code = try #require(await broker.currentCode)
            let result = await submit(code, matching: true, source: "alex")
            #expect(result == .failure(.busy))
            let id = try #require(pending?.attemptID)
            #expect(await broker.wait(id) == .cancel)
            #expect(await broker.takeApproved(id) == nil)
            phase = .raced
        case (.checking, .at59):
            await broker.tick(now: now.addingTimeInterval(59))
        case (.checking, .at60):
            await broker.tick(now: now.addingTimeInterval(60))
            let id = try #require(pending?.attemptID)
            #expect(await broker.wait(id) == .timeout)
            #expect(await broker.takeApproved(id) == nil)
            phase = .timedOut
        case (.code(let renewals, _), .rotate):
            now = now.addingTimeInterval(PairingCode.lifetime)
            await broker.tick(now: now)
            phase = renewals == 6 ? .expired : .code(renewals + 1, 5)
        default: break
        }
        let actual = await broker.phase
        switch (phase, actual) {
        case (.closed, nil), (.code, .code?), (.approved, .pairing?), (.raced, .stopped(.twoDevices)?),
             (.timedOut, .stopped(.timeout)?), (.expired, .stopped(.expired)?): break
        case (.checking(let matches), .confirm(let attempt)?):
            #expect(attempt.keyMatches == matches && pending?.expiresAt == now.timeIntervalSince1970 + 60)
        default: Issue.record("Unexpected pairing phase after \(step): \(String(describing: actual))")
        }
    }

    private func submit(_ code: String, matching: Bool, source: String = "you") async -> Result<PairPending, PairingBroker.Refusal> {
        let request = FakePhone().request(code: code, spki: matching ? "AAAA" : "AAAB")
        return await broker.submit(request, spki: Data([0, 0, 0]), source: source, now: now)
    }
}

@Test func pairingBrokerChecksEveryReachablePhaseEdge() async throws {
    var seen: Set<PairPhase> = [.closed]
    var frontier: [[PairStep]] = [[]]
    var index = 0
    while index < frontier.count {
        let prefix = frontier[index]
        index += 1
        for step in PairStep.allCases {
            let trace = prefix + [step]
            var live = PairTrace()
            for edge in trace { try await live.apply(edge) }
            if seen.insert(live.phase).inserted { frontier.append(trace) }
        }
    }
    #expect(seen.count == 49)
}


@Test func aPhoneThatPairsGetsATokenTheDaemonStoresOnlyAsAHash() async throws {
    try await withDaemon { daemon, directory in
        let phone = FakePhone()
        let response = try await phone.pair(with: daemon, pin: daemon.identity.spkiHash)
        #expect(response.token.hasPrefix("sa1_") && response.deviceID == phone.deviceID)
        #expect(response.mac.kind == .linux && response.mac.headless == true && response.relay == nil)
        let stored = try String(contentsOf: directory.appendingPathComponent("devices.json"), encoding: .utf8)
        #expect(!stored.contains(response.token))
        let devices = await daemon.devices.devices
        #expect(devices.count == 1 && devices[0].hash == DeviceToken.hash(response.token) && devices[0].name == "Test iPhone")
        let mode = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("devices.json").path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}

@Test func aPhoneThatSawAnotherKeyCannotBePaired() async throws {
    try await withDaemon { daemon, _ in
        let phone = FakePhone()
        let other = try DaemonIdentity.generate().spkiHash
        await daemon.pairing.open()
        let code = try #require(await daemon.pairing.currentCode)
        let connection = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
        let pending = try await connection.request("POST", "/v1/pair", body: try JSONEncoder().encode(phone.request(code: code, spki: other)))
        let attempt = try pending.json(PairPending.self)
        // Pair isn't offered, and the wait answers sas_mismatch at once.
        #expect(await eventually { await daemon.pairing.attempt?.keyMatches == false })
        let waiter = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
        let answer = try await waiter.request("POST", "/v1/pair/\(attempt.attemptID)/wait")
        #expect(answer.status == 403 && answer.errorCode == "sas_mismatch")
        await daemon.pairing.decide(.pair)
        #expect(await daemon.devices.devices.isEmpty)
        await connection.close(); await waiter.close()
    }
}

@Test func revokingADeviceClosesItsTokenAndSockets() async throws {
    try await withDaemon { daemon, _ in
        let pin = daemon.identity.spkiHash
        let paired = try await FakePhone().pair(with: daemon, pin: pin)
        let connection = try await TestConnection.open(port: daemon.port, pin: pin)
        #expect(try await connection.request("GET", "/v1/state", headers: ["Authorization": "Bearer \(paired.token)"]).status == 200)
        let revoked = try await connection.request("DELETE", "/v1/devices/self", headers: ["Authorization": "Bearer \(paired.token)", "Idempotency-Key": "k1"])
        #expect(revoked.status == 204)
        #expect(try await connection.request("GET", "/v1/state", headers: ["Authorization": "Bearer \(paired.token)"]).status == 401)
        #expect(await daemon.devices.devices.isEmpty)
        await connection.close()
    }
}

@Test func theDevicesSurviveARestart() async throws {
    let directory = try temporaryDirectory()
    defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
    var config = DaemonConfig(paths: DaemonPaths(state: directory))
    config.port = 0; config.discover = false
    let first = try SideADaemon(config: config)
    try await first.start()
    let paired = try await FakePhone().pair(with: first, pin: first.identity.spkiHash)
    try await first.stop()
    let second = try SideADaemon(config: config)
    try await second.start()
    #expect(second.identity.spkiHash == first.identity.spkiHash)
    let connection = try await TestConnection.open(port: second.port, pin: second.identity.spkiHash)
    let hello = try await connection.request("GET", "/v1/hello", headers: ["Authorization": "Bearer \(paired.token)"]).json(Hello.self)
    #expect(hello.paired == true)
    await connection.close()
    try await second.stop()
}

@Test func theCodeAndQRTextCarryWhatThePhoneNeeds() async throws {
    try await withDaemon { daemon, _ in
        let link = daemon.link(code: "K7Q29XMD")
        #expect(link.hasPrefix("https://getsidea.com/pair#v=2&a=127.0.0.1%3A\(daemon.port)") || link.contains("a=127.0.0.1:\(daemon.port)"))
        #expect(link.contains("&fp=\(daemon.identity.spkiHash)&") && link.contains("&c=K7Q29XMD") && link.contains("&m=\(HostInfo.machineID())"))
    }
}

private final class RefusingStore: SecretStore, @unchecked Sendable {
    let files: FileSecretStore
    private let lock = NSLock()
    private var refusing_ = false
    var refusing: Bool {
        get { lock.withLock { refusing_ } }
        set { lock.withLock { refusing_ = newValue } }
    }
    var kind: String { files.kind }

    init(directory: URL) { files = FileSecretStore(directory: directory) }

    func read(_ name: String) throws -> Data? { try files.read(name) }
    func write(_ name: String, _ data: Data) throws {
        if refusing { throw POSIXError(.ENOSPC) }
        try files.write(name, data)
    }
    func delete(_ name: String) throws { try files.delete(name) }
}

/// A phone that only says "iPhone" goes by its model, and `sidead rename` changes what this computer calls it, still so
/// after it pairs again and after a restart.
@Test func aPhoneIsListedByItsModelUntilItIsRenamed() async throws {
    let directory = try temporaryDirectory()
    defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
    var config = DaemonConfig(paths: DaemonPaths(state: directory))
    config.port = 0; config.discover = false; config.os = .linux
    let store = RefusingStore(directory: directory)
    let daemon = try SideADaemon(config: config, store: store)
    try await daemon.start()
    var phone = FakePhone()
    phone.name = "iPhone"
    let paired = try await phone.pair(with: daemon, pin: daemon.identity.spkiHash)
    let control = try await ControlServer.start(daemon: daemon, path: daemon.config.paths.socket.path)
    let client = try ControlClient(path: control.path)
    func ask(_ command: [String: Any]) throws -> [String: Any] { client.send(command); return try #require(client.receive()) }
    func listed() throws -> String { DaemonCLI.row(try #require((try ask(["cmd": "devices"])["devices"] as? [[String: Any]])?.first)) }

    #expect(try listed().hasPrefix("\(paired.deviceID.prefix(8))  iPhone 17 Pro  paired 20"))
    let short = String(paired.deviceID.prefix(8))
    #expect(try ask(["cmd": "rename", "id": short, "name": "Work\u{1B} phone\n"])["name"] as? String == "Work phone")
    #expect(try listed().hasPrefix("\(short)  Work phone  iPhone 17 Pro  paired 20"))
    _ = try await phone.pair(with: daemon, pin: daemon.identity.spkiHash)
    #expect(await daemon.devices.devices.map(\.shownName) == ["Work phone"])
    #expect(await DeviceRegistry(store: store).devices.map(\.shownName) == ["Work phone"])
    #expect(try ask(["cmd": "rename", "id": short, "name": ""])["name"] as? String == "iPhone 17 Pro")
    for unknown in ["", "nobody"] { #expect(try ask(["cmd": "revoke", "id": unknown])["ok"] as? Bool == false) }
    #expect(await daemon.devices.devices.count == 1)
    try await control.stop()
    try await daemon.stop()
}

/// `sidead unpair` says so when the device list can't be saved, and the phone is out all the same: its token opens
/// nothing while the daemon runs, and the list is saved without it once it can be.
@Test func aRevokeWhoseListCantBeSavedSaysSoAndTheDeviceStaysOut() async throws {
    let directory = try temporaryDirectory()
    defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
    var config = DaemonConfig(paths: DaemonPaths(state: directory))
    config.port = 0; config.discover = false; config.os = .linux
    let store = RefusingStore(directory: directory)
    let daemon = try SideADaemon(config: config, store: store)
    try await daemon.start()
    let paired = try await FakePhone().pair(with: daemon, pin: daemon.identity.spkiHash)
    let control = try await ControlServer.start(daemon: daemon, path: daemon.config.paths.socket.path)
    let client = try ControlClient(path: control.path)
    store.refusing = true
    client.send(["cmd": "revoke", "id": paired.deviceID])
    let answer = try #require(client.receive())
    #expect(answer["ok"] as? Bool == false && (answer["error"] as? String)?.contains("couldn't be saved") == true, "\(answer)")
    #expect(await daemon.devices.device(token: paired.token) == nil)
    let connection = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
    let hello = try await connection.request("GET", "/v1/hello", headers: ["Authorization": "Bearer \(paired.token)"]).json(Hello.self)
    #expect(hello.paired != true)
    await connection.close()
    try await control.stop()
    store.refusing = false
    try await daemon.stop()
    #expect(await DeviceRegistry(store: store).devices.isEmpty)
}

/// The person said yes and the phone went away before it was told: `sidead pair` waited for it for ever.
@Test func aPhoneThatNeverCollectsItsPairingEndsTheWait() async throws {
    let broker = PairingBroker(), now = Date(timeIntervalSince1970: 10_000)
    await broker.open(now: now)
    let code = try #require(await broker.currentCode)
    let accepted = await broker.submit(FakePhone().request(code: code, spki: "AAAA"), spki: Data([0, 0, 0]), source: "you", now: now)
    let id = try accepted.get().attemptID
    await broker.decide(.pair, now: now.addingTimeInterval(50))
    await broker.tick(now: now.addingTimeInterval(50 + PairingBroker.collectTime - 1))
    guard case .pairing = await broker.phase else { Issue.record("\(await broker.phase)"); return }
    await broker.tick(now: now.addingTimeInterval(50 + PairingBroker.collectTime))
    guard case .stopped(.uncollected) = await broker.phase else { Issue.record("\(await broker.phase)"); return }
    #expect(await broker.wait(id) == .cancel)
    #expect(await broker.takeApproved(id) == nil, "a phone that comes back late gets no token")
}

/// The wait route asks whether the attempt is known, then waits. A pairing closed in between used to leave the phone's
/// request without an answer until the next one opened.
@Test func aWaitForAnAttemptThePairingClosedOnIsAnsweredAtOnce() async throws {
    let broker = PairingBroker()
    await broker.open()
    let code = try #require(await broker.currentCode)
    let spki = Data(count: 32)
    let pending = try await broker.submit(FakePhone().request(code: code, spki: spki.base64URL), spki: spki, source: "you").get()
    #expect(await broker.knows(pending.attemptID))
    await broker.close()
    let answered = Answered()
    let waiting = Task { answered.set(await broker.wait(pending.attemptID)) }
    #expect(await eventually(5) { answered.value == .cancel })
    waiting.cancel()
}

private final class Answered: @unchecked Sendable {
    private let lock = NSLock()
    private var decision: PairingBroker.Decision?
    func set(_ value: PairingBroker.Decision) { lock.withLock { decision = value } }
    var value: PairingBroker.Decision? { lock.withLock { decision } }
}
