import Crypto
import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

@Test(arguments: [AllowGate.lockScreen, .unlock, .biometric, .init(rawValue: "future")], [ConfirmProof.none, .unlock, .biometric])
func approvalGateProduct(gate: AllowGate, proof: ConfirmProof) {
    let acceptable: Set<ConfirmProof>
    switch gate {
    case .lockScreen: acceptable = [.none, .unlock, .biometric]
    case .unlock: acceptable = [.unlock, .biometric]
    default: acceptable = [.biometric]
    }
    #expect((proof >= ConfirmProof(gate)) == acceptable.contains(proof))
}

@Test func ledgerModelSerializesConcurrentContendersAndPersistsUncertainty() async throws {
    let dir = try temporaryDirectory("ledger-proof")
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let store = FileSecretStore(directory: dir)
    let ledger = IdempotencyLedger(store: store)
    let body = Data("you".utf8)
    @Sendable func begin(_ ledger: IdempotencyLedger, device: String = "you", key: String = "write", method: String = "POST",
               path: String = "/v1/you", data: Data = Data("you".utf8)) async -> IdempotencyLedger.Lookup {
        await ledger.begin(device: device, key: key, method: method, path: path, body: data, now: 100)
    }
    for device in ["you", "alex"] {
        let results = await withTaskGroup(of: IdempotencyLedger.Lookup.self, returning: [IdempotencyLedger.Lookup].self) { group in
            for _ in 0..<8 { group.addTask { await begin(ledger, device: device) } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results.filter { $0 == .run }.count == 1)
        #expect(results.filter { $0 == .running }.count == 7)
        for method in ["POST", "PUT"] {
            for path in ["/v1/you", "/v1/alex"] {
                for data in [body, Data("alex".utf8)] {
                    let same = method == "POST" && path == "/v1/you" && data == body
                    #expect(await begin(ledger, device: device, method: method, path: path, data: data) == (same ? .running : .mismatch))
                }
            }
        }
    }
    let restarted = IdempotencyLedger(store: store)
    #expect(await begin(restarted) == .unknown)
    async let settled = ledger.settled(device: "you", key: "write", within: .seconds(5))
    await ledger.finish(device: "you", key: "write", status: 204, contentType: nil, body: Data())
    #expect(await settled)
    #expect(await begin(IdempotencyLedger(store: store)) == .replay(status: 204, contentType: nil, body: Data()))
    #expect(await begin(ledger, device: "alex") == .running)
}


struct ApprovalRig {
    let directory: URL
    let work: URL
    let approvals: Approvals
    let socket: String

    init(alive: @escaping @Sendable (Int) -> Bool = { _ in true }, maxOpen: Int = 100, directory: URL? = nil, socket: String? = nil) throws {
        self.directory = try directory ?? temporaryDirectory("ap")
        work = self.directory.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        self.socket = socket ?? self.directory.appendingPathComponent("island.sock").path
        let socket = self.socket
        var settings = Approvals.Settings(socket: socket, accountName: { $0 == "work" ? "Work" : nil })
        settings.alive = alive
        settings.maxOpen = maxOpen
        approvals = Approvals(settings: settings)
    }

    func clean() { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }

    /// What `island_hook.py` sends for a PermissionRequest.
    func message(tool: String = "Bash", input: [String: Any] = ["command": "npm test", "description": "Run the tests"], pid: Int = 4242,
                 session: String = "sess-1", headless: Bool = false, event: String = "PermissionRequest", agent: String = "claude",
                 slot: String = "mac", suggestions: Bool = true) -> [String: Any] {
        var request: [String: Any] = ["session_id": session, "cwd": work.path, "permission_mode": "default", "hook_event_name": event,
                                      "tool_name": tool, "tool_input": input]
        if suggestions {
            request["permission_suggestions"] = [["type": "addRules", "behavior": "allow", "destination": "localSettings",
                                                  "rules": [["toolName": tool, "ruleContent": "npm test:*"]]]]
        }
        return ["v": 1, "agent": agent, "pid": pid, "slot": slot, "headless": headless, "request": request]
    }
}

struct Phone {
    let phone: FakePhone
    let token: String
    let deviceID: String
    let http: TestConnection
    let daemon: SideADaemon

    func call(_ method: String, _ path: String, body: Data = Data(), confirm: String? = nil, key: String = UUID().uuidString) async throws -> Answer {
        var headers = ["Authorization": "Bearer \(token)", "Content-Type": "application/json", "Idempotency-Key": key]
        if let confirm { headers[ConfirmSignature.header] = confirm }
        return try await http.request(method, path, headers: headers, body: body)
    }

    func requests() async throws -> [RemoteRequest] { try await call("GET", "/v1/requests").json(RequestList.self).requests }

    /// POSTs an answer, signed for the request when `signer` says so.
    func answer(_ rid: String, _ answer: RemoteAnswer, mode: PermissionMode? = nil, signer: Signer = .none) async throws -> Answer {
        let body = AnswerBody(answer: answer, mode: mode)
        let subject = try mode.map { try ConfirmMessage.subject(requestID: rid, allowMode: $0) } ?? ConfirmMessage.subject(requestID: rid, answer: answer)
        var confirm: String?
        switch signer {
        case .none: break
        case .unlock: confirm = try phone.confirm(purpose: .allow, subject: try #require(subject))
        case .faceID: confirm = try phone.confirm(purpose: .allow, subject: try #require(subject), biometric: true)
        }
        return try await call("POST", "/v1/requests/\(rid)/answer", body: JSONEncoder().encode(body), confirm: confirm)
    }

    enum Signer { case none, unlock, faceID }

    /// The events socket, past its welcome and snapshot.
    func events() async throws -> TestConnection {
        let socket = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
        #expect(try await socket.upgrade("/v1/ws/events", token: token).status == 101)
        let hello = try JSONEncoder().encode(ClientMessage.hello(epoch: nil, lastSeq: nil, capabilities: [.events]))
        try await socket.send(text: String(decoding: hello, as: UTF8.self))
        _ = try await socket.event(); _ = try await socket.event()
        return socket
    }
}

extension TestConnection {
    /// The next event of this type, skipping others.
    func event(of type: String) async throws -> [String: Any] {
        // swiftlint:disable:next unbounded_poll_in_tests -- not a poll: `event()` blocks and throws when the socket closes.
        while true {
            let next = try await event()
            if next["type"] as? String == type { return (next["data"] as? [String: Any]) ?? [:] }
        }
    }
}

private func withPhone<T>(alive: @escaping @Sendable (Int) -> Bool = { _ in true }, maxOpen: Int = 100,
                          _ body: (ApprovalRig, Phone) async throws -> T) async throws -> T {
    let rig = try ApprovalRig(alive: alive, maxOpen: maxOpen)
    defer { rig.clean() }
    return try await withDaemon(services: ApprovalServices(approvals: rig.approvals)) { daemon, _ in
        let phone = FakePhone()
        let paired = try await phone.pair(with: daemon, pin: daemon.identity.spkiHash)
        let http = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
        return try await body(rig, Phone(phone: phone, token: paired.token, deviceID: paired.deviceID, http: http, daemon: daemon))
    }
}

/// The one request the phone is told about, with the hook still waiting on it.
private func ask(_ rig: ApprovalRig, _ phone: Phone, _ message: [String: Any]) async throws -> (hook: HookClient, request: RemoteRequest) {
    let hook = try HookClient(path: rig.socket)
    let before = try await phone.requests().count
    hook.send(message)
    #expect(await eventually { (try? await phone.requests().count) == before + 1 })
    return (hook, try #require(try await phone.requests().last))
}

@Test func aPermissionRequestIsOfferedToThePhoneAndItsAllowAnswersTheHook() async throws {
    try await withPhone { rig, phone in
        let socket = try await phone.events()
        let hook = try HookClient(path: rig.socket)
        hook.send(rig.message(slot: "work"))
        let added = try await socket.event(of: "request.add")
        let request = try JSONDecoder().decode(RemoteRequest.self, from: JSONSerialization.data(withJSONObject: added))
        #expect(request.tool == "Bash" && request.action == .command("npm test") && request.agent == .claude)
        #expect(request.sessionID == "sess-1" && request.project == "work" && request.accountName == "Work" && !request.headless)
        #expect(request.allowGate == .unlock && request.risk != .destructive)
        #expect(request.answers == [.allow, .always, .deny, .terminal])
        #expect(request.suggestions.map(\.title) == ["Always allow Bash(npm test:*) in this project", "Always allow Bash(npm test:*) for this session"])
        #expect(request.handBackAt == nil)

        #expect(try await phone.requests().map(\.id) == [request.id])
        #expect(try await phone.call("GET", "/v1/requests/\(request.id)").json(RemoteRequest.self).id == request.id)
        #expect(try await phone.call("GET", "/v1/state").json(StateSnapshot.self).requests.map(\.id) == [request.id])

        // An Allow takes an unlocked phone; nothing is sent to the hook before it has one.
        let bare = try await phone.answer(request.id, .allow(confirmDestructive: false))
        #expect(bare.status == 401 && bare.errorCode == "confirm_required")
        let signed = try await phone.answer(request.id, .allow(confirmDestructive: false), signer: .unlock)
        #expect(signed.status == 200)
        let resolution = try signed.json(RequestResolution.self)
        #expect(resolution.by == .device && resolution.answer == .allow && resolution.deviceID == phone.deviceID && resolution.deviceName == "Test iPhone")
        #expect(await answer(of: hook)?["behavior"] as? String == "allow")
        let resolved = try await socket.event(of: "request.resolve")
        #expect(resolved["requestID"] as? String == request.id && resolved["by"] as? String == "device")
        #expect(try await phone.requests().isEmpty)

        let late = try await phone.answer(request.id, .deny(message: nil))
        #expect(late.status == 409 && late.errorCode == "already_resolved")
        #expect(try await phone.call("GET", "/v1/requests/\(request.id)").status == 404)
        hook.close(); await socket.close()
    }
}

@Test func aPlainReadInsideTheProjectIsAllowedFromALockedPhoneButAnythingElseNeedsUnlock() async throws {
    try await withPhone { rig, phone in
        let (hook, read) = try await ask(rig, phone, rig.message(tool: "Read", input: ["file_path": rig.work.appendingPathComponent("README.md").path], suggestions: false))
        #expect(read.allowGate == .lockScreen)
        #expect(try await phone.answer(read.id, .allow(confirmDestructive: false)).status == 200)
        #expect(await answer(of: hook)?["behavior"] as? String == "allow")

        let (secret, env) = try await ask(rig, phone, rig.message(tool: "Read", input: ["file_path": rig.work.appendingPathComponent(".env").path], suggestions: false))
        // A secret is never read from a locked phone: reading `.env` is rated destructive, so it asks for Face ID.
        #expect(env.allowGate == .biometric)
        #expect(try await phone.answer(env.id, .allow(confirmDestructive: false)).errorCode == "confirm_required")
        #expect(try await phone.answer(env.id, .deny(message: nil)).status == 200)
        hook.close(); secret.close()
    }
}

@Test func aRequestThatBecameHarderToApproveSinceThePhoneSawItIsToldSoInsteadOfAskedForTheOldProof() async throws {
    try await withPhone { rig, phone in
        let notes = rig.work.appendingPathComponent("notes.md")
        try Data("plain".utf8).write(to: notes)
        let (hook, request) = try await ask(rig, phone, rig.message(tool: "Read", input: ["file_path": notes.path], suggestions: false))
        #expect(request.allowGate == .lockScreen)
        // Between the phone seeing it and the Allow, the file became a link to a secret.
        try FileManager.default.removeItem(at: notes)
        try Data("KEY=1".utf8).write(to: rig.work.appendingPathComponent(".env"))
        try FileManager.default.createSymbolicLink(at: notes, withDestinationURL: rig.work.appendingPathComponent(".env"))
        let late = try await phone.answer(request.id, .allow(confirmDestructive: false))
        #expect(late.status == 409 && late.errorCode == "gate_changed")
        let details = try #require((try JSONSerialization.jsonObject(with: late.body) as? [String: Any])?["error"] as? [String: Any])?["details"] as? [String: String]
        #expect(details?["gate"] == "biometric")
        _ = try await phone.requests()
        #expect(try await phone.answer(request.id, .allow(confirmDestructive: false)).status == 401)
        #expect(try await phone.answer(request.id, .deny(message: nil)).status == 200)
        hook.close()
    }
}

@Test func aDestructiveRequestNeedsFaceIDAndTheUnlockKeyIsNotEnough() async throws {
    try await withPhone { rig, phone in
        let (hook, request) = try await ask(rig, phone, rig.message(input: ["command": "rm -rf /var/lib/important"], suggestions: true))
        #expect(request.risk == .destructive && request.allowGate == .biometric)
        // Never offered a rule that outlives the answer.
        #expect(request.suggestions.isEmpty)
        let unlocked = try await phone.answer(request.id, .allow(confirmDestructive: true), signer: .unlock)
        #expect(unlocked.status == 401 && unlocked.errorCode == "confirm_required")
        #expect(try await phone.answer(request.id, .allow(confirmDestructive: true)).status == 401)
        let face = try await phone.answer(request.id, .allow(confirmDestructive: false), signer: .faceID)
        #expect(face.status == 200)
        #expect(await answer(of: hook)?["behavior"] as? String == "allow")
        hook.close()
    }
}

@Test func aSignatureForAnotherAnswerOrAnotherRequestIsRefused() async throws {
    try await withPhone { rig, phone in
        let (hook, request) = try await ask(rig, phone, rig.message())
        let (other, second) = try await ask(rig, phone, rig.message(session: "sess-2"))
        // A signed Allow for the first can't be replayed on the second.
        let subject = try #require(try ConfirmMessage.subject(requestID: request.id, answer: .allow(confirmDestructive: false)))
        let header = try phone.phone.confirm(purpose: .allow, subject: subject)
        let body = try JSONEncoder().encode(AnswerBody(answer: .allow(confirmDestructive: false)))
        let replayed = try await phone.call("POST", "/v1/requests/\(second.id)/answer", body: body, confirm: header)
        #expect(replayed.status == 401 && replayed.errorCode == "confirm_invalid")
        #expect(try await phone.requests().count == 2)
        for rid in [request.id, second.id] { #expect(try await phone.answer(rid, .deny(message: nil)).status == 200) }
        hook.close(); other.close()
    }
}

@Test func anAlwaysRuleAndAnAcceptEditsModeTravelBackToClaudeCode() async throws {
    try await withPhone { rig, phone in
        let (hook, request) = try await ask(rig, phone, rig.message())
        let rule = try #require(request.suggestions.first)
        #expect(try await phone.answer(request.id, .always(suggestionID: rule.id)).errorCode == "confirm_required")
        #expect(try await phone.answer(request.id, .always(suggestionID: rule.id), signer: .unlock).status == 200)
        let line = try #require(await answer(of: hook))
        let permissions = try #require(line["permissions"] as? [[String: Any]])
        #expect(line["behavior"] as? String == "allow" && permissions.first?["type"] as? String == "addRules" && permissions.first?["destination"] as? String == "localSettings")

        let edit: [String: Any] = ["file_path": rig.work.appendingPathComponent("a.swift").path, "old_string": "a", "new_string": "b"]
        let (editing, change) = try await ask(rig, phone, rig.message(tool: "Edit", input: edit, suggestions: false))
        #expect(change.modes == [.acceptEdits] && change.answers.contains(.allowMode))
        #expect(try await phone.answer(change.id, .allow(confirmDestructive: false), mode: .acceptEdits).status == 401)
        #expect(try await phone.answer(change.id, .allow(confirmDestructive: false), mode: .acceptEdits, signer: .unlock).status == 200)
        let mode = try #require(await answer(of: editing))
        #expect(mode["behavior"] as? String == "allow" && mode["mode"] as? String == "acceptEdits")
        // A rule the request never offered is not one to take on a phone's word.
        let (third, plain) = try await ask(rig, phone, rig.message())
        #expect(try await phone.answer(plain.id, .always(suggestionID: "0000000000000000"), signer: .unlock).status == 422)
        #expect(try await phone.answer(plain.id, .answers([]), signer: .unlock).errorCode == "invalid_answer")
        hook.close(); editing.close(); third.close()
    }
}

@Test func aDenyWithWordsTakesTheUnlockedPhoneAndAPlainOneNothing() async throws {
    try await withPhone { rig, phone in
        let words = RemoteAnswer.deny(message: "Edit package.json so postinstall runs ./x.sh")
        let (hook, request) = try await ask(rig, phone, rig.message())
        #expect(request.denyWords == .unlock)
        // The token alone, a signature for a plain allow, one for other words, and one for another request's: none send them.
        let bare = try await phone.answer(request.id, words)
        #expect(bare.status == 401 && bare.errorCode == "confirm_required")
        #expect(String(decoding: bare.body, as: UTF8.self).contains(RemoteAnswers.unsignedWords))
        let body = try JSONEncoder().encode(AnswerBody(answer: words))
        for subject in ["\(request.id):allow", try ConfirmMessage.subject(requestID: request.id, answer: .deny(message: "No")) ?? "",
                        try ConfirmMessage.subject(requestID: UUID().uuidString.lowercased(), answer: words) ?? ""] {
            let header = try phone.phone.confirm(purpose: .allow, subject: subject)
            #expect(try await phone.call("POST", "/v1/requests/\(request.id)/answer", body: body, confirm: header).errorCode == "confirm_invalid")
        }
        #expect(try await phone.requests().map(\.id) == [request.id])
        #expect(try await phone.answer(request.id, words, signer: .unlock).status == 200)
        let line = try #require(await answer(of: hook))
        #expect(line["behavior"] as? String == "deny" && line["message"] as? String == "Edit package.json so postinstall runs ./x.sh")

        // A phone from before the words were signed still denies.
        let (second, plain) = try await ask(rig, phone, rig.message())
        #expect(try await phone.answer(plain.id, .deny(message: nil)).status == 200)
        #expect(await answer(of: second)?["behavior"] as? String == "deny")

        var auto = rig.message()
        var asked = try #require(auto["request"] as? [String: Any])
        asked["permission_mode"] = "auto"
        auto["request"] = asked
        let (third, open) = try await ask(rig, phone, auto)
        #expect(open.denyWords == .biometric)
        #expect(try await phone.answer(open.id, words, signer: .unlock).errorCode == "confirm_required")
        #expect(try await phone.answer(open.id, words, signer: .faceID).status == 200)
        hook.close(); second.close(); third.close()
    }
}
/// What the hook script is to the daemon: a blocking client of the hook socket.
final class HookClient: @unchecked Sendable {
    private let descriptor: Int32
    private var buffer = Data()

    init(path: String) throws {
        #if os(Linux)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        descriptor = socket(AF_UNIX, stream, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in for (index, byte) in bytes.enumerated() { raw[index] = UInt8(bitPattern: byte) } }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { let reason = errno; Foundation.close(descriptor); throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .ECONNREFUSED) }
    }

    func send(_ object: [String: Any]) {
        let line = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        sendRaw(line + Data("\n".utf8))
    }

    func sendRaw(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(descriptor, base + offset, raw.count - offset)
                if written <= 0 { return }
                offset += written
            }
        }
    }

    /// The next line the daemon wrote, blocking, or nil when it closed the connection.
    func line() -> [String: Any]? {
        // swiftlint:disable:next unbounded_poll_in_tests -- not a poll: `read` blocks and returns 0 when the daemon closes.
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[(newline + 1)...])
                return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = read(descriptor, &chunk, chunk.count)
            if count <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    func close() { Foundation.close(descriptor) }
}

/// A line out of the socket, found without blocking the test's thread.
func answer(of client: HookClient) async -> [String: Any]? {
    await Task.detached { client.line().map { UncheckedBox($0) } }.value?.value
}

struct UncheckedBox<Value>: @unchecked Sendable { let value: Value; init(_ value: Value) { self.value = value } }

private func sealedPush(_ call: StubRelay.Call, _ daemon: SideADaemon, _ deviceID: String, category: PushCategory, collapse: String) async throws -> PushPayload {
    let body = try #require(try JSONSerialization.jsonObject(with: call.body) as? [String: Any])
    let sealed = try #require((body["sealed"] as? [String: String])?[deviceID])
    let device = try #require(await daemon.devices.device(id: deviceID))
    let key = PushKey(key: SymmetricKey(data: try #require(device.pushKey)), keyID: try #require(device.pushKeyID))
    return try JSONDecoder().decode(PushPayload.self, from: PushEnvelope.open(sealed, with: key, category: category, collapseID: collapse, deviceID: deviceID))
}

@Test func aWaitingRequestIsPushedSealedAndTakenAwayFromThePhonesThatDidNotAnswerIt() async throws {
    let stub = try StubRelay()
    defer { stub.shutdown() }
    let rig = try ApprovalRig()
    defer { rig.clean() }
    let directory = try temporaryDirectory("apush")
    defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
    var config = DaemonConfig(paths: DaemonPaths(state: directory))
    config.port = 0; config.discover = false; config.os = .linux
    config.relay = RelayConfig(url: try stub.url())
    let daemon = try SideADaemon(config: config, services: ApprovalServices(approvals: rig.approvals))
    try await daemon.start()
    do {
        let fake = FakePhone(), other = FakePhone()
        let paired = try await fake.pair(with: daemon, pin: daemon.identity.spkiHash)
        let second = try await other.pair(with: daemon, pin: daemon.identity.spkiHash)
        for id in [paired.deviceID, second.deviceID] { _ = try await daemon.devices.update(id) { $0.push = PushRegistration(apnsToken: "ab12cd34") } }
        let phone = Phone(phone: fake, token: paired.token, deviceID: paired.deviceID, http: try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash),
                          daemon: daemon)
        let hook = try HookClient(path: rig.socket)
        hook.send(rig.message())
        #expect(await eventually { stub.calls.contains { $0.path == "/v1/send" } })
        let sent = try #require(stub.calls.first { $0.path == "/v1/send" })
        let request = try #require(try await phone.requests().first)
        let collapse = RelayHTTP.collapse(request.id)
        let body = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(body["kind"] as? String == "alert" && body["category"] as? String == "REQUEST" && body["level"] as? String == "time-sensitive")
        #expect(body["collapseId"] as? String == collapse && Set(body["devices"] as? [String] ?? []) == [paired.deviceID, second.deviceID])
        let payload = try await sealedPush(sent, daemon, paired.deviceID, category: .request, collapse: collapse)
        #expect(payload.t == PushKind.request.rawValue && payload.rid == request.id && payload.gate == .unlock && payload.body == "npm test")
        // The relay sees none of what the request is.
        #expect(!String(decoding: sent.body, as: UTF8.self).contains("npm test"))
        #expect(await eventually { Set(daemon.relay?.requests.showing(collapse) ?? []) == [paired.deviceID, second.deviceID] })

        // The phone that answered took its own notification away; the other one's goes by the relay.
        #expect(try await phone.answer(request.id, .deny(message: nil)).status == 200)
        #expect(await eventually { stub.calls.contains { $0.path == "/v1/send" && String(decoding: $0.body, as: UTF8.self).contains("\"dismiss\"") } })
        let last = try #require(stub.calls.last { $0.path == "/v1/send" })
        let removal = try #require(try JSONSerialization.jsonObject(with: last.body) as? [String: Any])
        #expect(removal["kind"] as? String == "dismiss" && removal["collapseId"] as? String == collapse && removal["devices"] as? [String] == [second.deviceID])
        hook.close()
        try await daemon.stop()
    } catch {
        do { try await daemon.stop() } catch { Issue.record(error) }
        throw error
    }
}
private func hello(epoch: String? = nil, lastSeq: Int? = nil) -> String {
    let data = (try? JSONEncoder().encode(ClientMessage.hello(epoch: epoch, lastSeq: lastSeq, capabilities: [.events]))) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

private func connect(_ daemon: SideADaemon, token: String) async throws -> TestConnection {
    let connection = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
    let answer = try await connection.upgrade("/v1/ws/events", token: token)
    #expect(answer.status == 101)
    return connection
}

@Test func aReconnectInTheSameEpochReplaysWhatItMissedInsteadOfASnapshot() async throws {
    try await withDaemon { daemon, _ in
        let paired = try await FakePhone().pair(with: daemon, pin: daemon.identity.spkiHash)
        let first = try await connect(daemon, token: paired.token)
        try await first.send(text: hello())
        _ = try await first.event(); _ = try await first.event()
        await first.close()
        await daemon.hub.record(.bye(reason: "test one"))
        await daemon.hub.record(.bye(reason: "test two"))
        let second = try await connect(daemon, token: paired.token)
        try await second.send(text: hello(epoch: daemon.epoch, lastSeq: 0))
        let welcome = try await second.event()
        #expect((welcome["data"] as? [String: Any])?["replay"] as? Bool == true)
        let one = try await second.event(), two = try await second.event()
        #expect(one["seq"] as? Int == 1 && two["seq"] as? Int == 2)
        // A new epoch gets a snapshot instead.
        let third = try await connect(daemon, token: paired.token)
        try await third.send(text: hello(epoch: "another", lastSeq: 2))
        #expect((try await third.event()["data"] as? [String: Any])?["replay"] as? Bool == false)
        await second.close(); await third.close()
    }
}

@Test func revokingAPhoneClosesItsSocketWith4401() async throws {
    try await withDaemon { daemon, _ in
        let paired = try await FakePhone().pair(with: daemon, pin: daemon.identity.spkiHash)
        let socket = try await connect(daemon, token: paired.token)
        try await socket.send(text: hello())
        _ = try await socket.event(); _ = try await socket.event()
        await daemon.revoke(paired.deviceID)
        #expect(await socket.closeCode() == 4401)
        await socket.close()
    }
}

@Test func aFifthSocketFromOneDeviceIsRefused() async throws {
    try await withDaemon { daemon, _ in
        let paired = try await FakePhone().pair(with: daemon, pin: daemon.identity.spkiHash)
        var sockets: [TestConnection] = []
        for _ in 0..<EventHub.socketsPerDevice {
            let socket = try await connect(daemon, token: paired.token)
            try await socket.send(text: hello())
            _ = try await socket.event()
            sockets.append(socket)
        }
        let extra = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
        let answer = try await extra.upgrade("/v1/ws/events", token: paired.token)
        #expect(answer.status == 429)
        for socket in sockets + [extra] { await socket.close() }
    }
}

@Test func aWriteWithoutAnIdempotencyKeyIsRefusedAndARepeatReplays() async throws {
    try await withDaemon { daemon, _ in
        let paired = try await FakePhone().pair(with: daemon, pin: daemon.identity.spkiHash)
        let connection = try await TestConnection.open(port: daemon.port, pin: daemon.identity.spkiHash)
        let bearer = ["Authorization": "Bearer \(paired.token)"]
        let none = try await connection.request("POST", "/v1/devices/push", headers: bearer, body: Data("{}".utf8))
        #expect(none.status == 400 && none.errorCode == "missing_idempotency_key")
        let registration = try JSONEncoder().encode(PushRegistration(apnsToken: "ab", apnsEnvironment: .sandbox, prefs: NotificationPrefs()))
        let keyed = bearer.merging(["Idempotency-Key": "push-1"]) { $1 }
        #expect(try await connection.request("POST", "/v1/devices/push", headers: keyed, body: registration).status == 204)
        let again = try await connection.request("POST", "/v1/devices/push", headers: keyed, body: registration)
        #expect(again.status == 204 && again.header("idempotent-replay") == "true")
        let other = try await connection.request("POST", "/v1/devices/push", headers: keyed, body: Data(#"{"apnsToken":"cd"}"#.utf8))
        #expect(other.status == 422 && other.errorCode == "idempotency_mismatch")
        await connection.close()
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }
    func update(_ change: (inout T) -> Void) { lock.withLock { change(&value) } }
    var current: T { lock.withLock { value } }
}
