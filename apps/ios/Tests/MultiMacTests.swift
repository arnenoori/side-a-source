import os
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class MultiMacTests: XCTestCase {
    private let keychain = SharedKeychain.shared
    private let accounts = ["mac", "macs", "revoke", "token.m1", "token.m2", "secret.m1", "secret.m2", "pushKey.m1", "pushKey.m2"]
    private var saved: [String: Data] = [:]

    override func setUp() async throws {
        for account in accounts {
            if let data = keychain.data(account) { saved[account] = data }
            keychain.set(nil, for: account)
        }
    }

    override func tearDown() async throws {
        for account in accounts { keychain.set(saved[account], for: account) }
        for id in ["m1", "m2"] { MacNicknames.set(nil, for: id) }
    }

    func testACodeThatMayNotBeFromItsMacWarns() throws {
        XCTAssertTrue(keychain.set(try JSONEncoder().encode([mac("m1", tailnet: nil)]), for: "macs"))
        func invitation(fp: String, name: String?, id: String) -> PairingClient.Invitation {
            PairingClient.Invitation(address: "100.64.0.9:47800", fp: fp, macName: name, macID: id, code: "ABCD")
        }
        XCTAssertNil(PairedMac.identityWarning(invitation(fp: "km1", name: "MacBook Pro", id: "m1")), "Pair Again")
        XCTAssertNil(PairedMac.identityWarning(invitation(fp: "other", name: "Mac mini", id: "m9")), "another Mac")
        XCTAssertNotNil(PairedMac.identityWarning(invitation(fp: "evil", name: "MacBook Pro", id: "m1")), "the pin changes")
        XCTAssertNotNil(PairedMac.identityWarning(invitation(fp: "evil", name: "macbook pro ", id: "m9")), "a paired Mac's name")
    }

    /// "Work", which calls itself MacBook Pro: what the person reads says Work.
    func testTheNameGivenToAComputerIsTheOneSaid() throws {
        store([mac("m1", tailnet: nil)])
        MacNicknames.set("Work", for: "m1")
        XCTAssertEqual(PairedMac.load("m1")?.displayName, "Work")
        XCTAssertEqual(PairFirst.title(PairedMac.all()), "Work")

        func warning(fp: String, name: String, id: String) throws -> String {
            try XCTUnwrap(PairedMac.identityWarning(PairingClient.Invitation(address: "100.64.0.9:47800", fp: fp, macName: name, macID: id, code: "ABCD")))
        }
        let changed = try warning(fp: "evil", name: "MacBook Pro", id: "m1")
        XCTAssertTrue(changed.hasPrefix("This code's security key isn't the one Work paired with."), changed)
        let twin = try warning(fp: "k9", name: "MacBook Pro", id: "m9")
        XCTAssertTrue(twin.hasPrefix("Work is already paired and calls itself MacBook Pro, "), twin)
        let given = try warning(fp: "k9", name: "work", id: "m9")
        XCTAssertTrue(given.hasPrefix("Work is already paired, "), given)
    }

    /// The other computer's name comes from the host a session moves from, which can't know what the person calls it.
    func testAMovedSessionSaysTheNameGivenToTheOtherComputer() {
        MacNicknames.set("Work", for: "m1")
        let away = MoveRecord(id: "mv", conversationID: "c", agent: .claude, title: nil, project: "app", state: .away, computer: "m1",
                              computerName: "MacBook Pro", at: 0)
        XCTAssertEqual(MoveText.status(away), "On Work")
        XCTAssertEqual(RemoteComputer(id: "m2", name: "Mac mini").calledName, "Mac mini", "never named")
    }

    /// Named from the phone, or on the computer: both reach whoever words the link's errors.
    func testANewNameIsPassedOnOnceAndOnlyWhenItChanges() {
        let mac = MacConnection(name: "MacBook Pro", state: .live, lastSeen: .now)
        var heard: [String] = []
        mac.onRename = { [weak mac] in heard.append(mac?.name ?? "") }
        mac.nickname = "Work"
        mac.nickname = "Work"
        mac.nickname = nil
        mac.reportedName = "Studio"
        mac.reportedName = "Studio"
        XCTAssertEqual(heard, ["Work", "MacBook Pro", "Studio"])
    }

    private func mac(_ id: String, tailnet: String?, relay: Bool = false) -> PairedMac {
        PairedMac(endpoint: Endpoint(macID: id, baseURL: URL(string: "https://100.64.0.\(id.suffix(1)):47800") ?? URL(filePath: "/"), serverKeyHash: "k\(id)",
                                     name: id == "m1" ? "MacBook Pro" : "Mac mini"),
                  deviceID: "d\(id)", deviceName: "iPhone", relayInstallID: relay ? "i\(id)" : nil,
                  relayURL: relay ? "https://relay.example" : nil, tailnet: tailnet)
    }

    private func store(_ macs: [PairedMac]) {
        do {
            let data = try JSONEncoder().encode(macs)
            XCTAssertTrue(keychain.set(data, for: "macs"))
        } catch {
            XCTFail("Pairing fixture could not be encoded: \(error)")
        }
    }

    func testTheOneMacPairedBeforeMultiMacMovesIntoTheList() throws {
        keychain.set(try JSONEncoder().encode(mac("m1", tailnet: "a.ts.net")), for: "mac")
        XCTAssertEqual(PairedMac.all().map(\.endpoint.macID), ["m1"])
        XCTAssertNil(keychain.data("mac"))
        XCTAssertEqual(PairedMac.load("m1")?.endpoint.name, "MacBook Pro")
    }

    private func hello(_ id: String, name: String, paired: Bool?) -> Hello {
        Hello(app: "1", build: 1, mac: MacInfo(id: id, name: name), capabilities: [], epoch: "e", serverTime: 0, paired: paired,
              endpoints: Endpoints(tailnet: "100.64.0.1:47800"), keyID: "k")
    }

    /// Renamed in System Settings: the next hello brings the new name, and it's there at the next launch.
    func testAComputerRenamedOnTheComputerIsRenamedHere() throws {
        store([mac("m1", tailnet: nil), mac("m2", tailnet: nil)])
        let before = try XCTUnwrap(PairedMac.load("m1"))
        XCTAssertEqual(before.updating(hello("m1", name: "Studio", paired: true)).endpoint.name, "Studio")
        XCTAssertEqual(PairedMac.all().map(\.endpoint.name), ["Studio", "Mac mini"])

        for unknown in [false, nil] {
            XCTAssertEqual(before.updating(hello("m1", name: "Someone Else", paired: unknown)), before, "it doesn't know this phone")
        }
        XCTAssertEqual(before.updating(hello("m9", name: "Someone Else", paired: true)).endpoint.name, "MacBook Pro", "another computer's name")
        XCTAssertEqual(PairedMac.load("m1")?.endpoint.name, "MacBook Pro")
    }

    func testANewNameIsOneVisibleLine() {
        let old = mac("m1", tailnet: nil).endpoint
        XCTAssertEqual(old.updated(name: " Alex\u{2019}s\n\u{202E}Mac\u{200B}\u{7} mini ").name, "Alex\u{2019}s Mac mini")
        XCTAssertEqual(old.updated(name: "👩\u{200D}💻 Mac").name, "👩\u{200D}💻 Mac")
        for blank in ["", "  ", "\u{202E}\u{200B}", " \u{200D} "] { XCTAssertEqual(old.updated(name: blank), old) }
        XCTAssertEqual(old.updated(name: String(repeating: "a", count: 300)).name.count, 100)
        XCTAssertEqual(old.updated(name: "Studio").addresses, old.addresses)
    }

    func testForgetRemovesOnlyThatMacAndKeepsItsTokenForTheRevocation() {
        store([mac("m1", tailnet: nil), mac("m2", tailnet: nil)])
        keychain.set(Data("t1".utf8), for: "token.m1")
        keychain.set(Data("t2".utf8), for: "token.m2")
        PairedMac.load("m1")?.forget()
        XCTAssertEqual(PairedMac.all().map(\.endpoint.macID), ["m2"])
        XCTAssertEqual(Revocations.pending().map(\.mac.endpoint.macID), ["m1"])
        XCTAssertEqual(Revocations.pending().first?.token, "t1")
        XCTAssertNotNil(keychain.data("token.m2"))
    }

    func testPairingTheSameMacAgainCancelsItsRevocation() {
        store([mac("m1", tailnet: nil)])
        keychain.set(Data("t1".utf8), for: "token.m1")
        PairedMac.load("m1")?.forget()
        Revocations.cancel("m1")
        XCTAssertTrue(Revocations.pending().isEmpty)
    }

    /// Saving the new pairing drops a revocation still waiting for the Mac, so the new one names the device it replaces,
    /// or the Mac lists this phone twice.
    func testPairingAgainBeforeTheRevocationReplacesTheForgottenDevice() {
        store([mac("m1", tailnet: nil), mac("m2", tailnet: nil)])
        keychain.set(Data("t1".utf8), for: "token.m1")
        PairedMac.load("m1")?.forget()
        let again = PairingClient.Invitation(address: "100.64.0.1:47800", fp: "km1", macName: "MacBook Pro", macID: "m1", code: "ABCD2345")
        XCTAssertEqual(PairedMac.replacedDevice(again, current: PairedMac.matching(again)), "dm1")
        let current = PairingClient.Invitation(address: "100.64.0.2:47800", fp: "km2", macName: "Mac mini", macID: "m2", code: "ABCD2345")
        XCTAssertEqual(PairedMac.replacedDevice(current, current: PairedMac.matching(current)), "dm2", "Pair Again replaces the pairing in use")
        Revocations.cancel("m1")
        XCTAssertNil(PairedMac.replacedDevice(again, current: nil), "revoked already: nothing to replace")
    }

    /// The app and its extensions read the pairings while another process writes them: a write replaces the item in place,
    /// so a reader never finds no Macs between a delete and an add.
    func testAKeychainWriteNeverLeavesTheItemMissing() async {
        let shared = SharedKeychain(service: "test.multimac.\(UUID().uuidString)")
        defer { shared.set(nil, for: "macs") }
        shared.set(Data("a".utf8), for: "macs")
        let done = OSAllocatedUnfairLock(initialState: false)
        let reader = Task.detached {
            var missing = 0
            while !done.withLock({ $0 }) {
                if shared.data("macs") == nil { missing += 1 }
            }
            return missing
        }
        for round in 0..<300 { shared.set(Data(round.isMultiple(of: 2) ? "b".utf8 : "a".utf8), for: "macs") }
        done.withLock { $0 = true }
        let missing = await reader.value
        XCTAssertEqual(missing, 0)
        XCTAssertEqual(shared.data("macs"), Data("a".utf8))
        XCTAssertTrue(shared.set(nil, for: "macs"))
        XCTAssertNil(shared.data("macs"))
        XCTAssertTrue(shared.set(Data("c".utf8), for: "macs"), "added again once gone")
        XCTAssertEqual(shared.data("macs"), Data("c".utf8))
    }

    func testDifferentTailnetsWarnOnlyWithoutTheRelay() {
        store([mac("m1", tailnet: "home.ts.net")])
        let other = PairingClient.Invitation(address: "100.64.0.2:47800", fp: "f", macName: "Mac mini", macID: "m2",
                                             tailnet: "work.ts.net", code: "ABCD2345")
        let same = PairingClient.Invitation(address: "100.64.0.2:47800", fp: "f", macName: "Mac mini", macID: "m2",
                                            tailnet: "home.ts.net", code: "ABCD2345")
        XCTAssertEqual(PairedMac.otherTailnet(other)?.endpoint.macID, "m1")
        XCTAssertNil(PairedMac.otherTailnet(same))
        store([mac("m1", tailnet: "home.ts.net", relay: true)])
        XCTAssertNil(PairedMac.otherTailnet(other))
    }

    func testPairAgainReplacesOnlyTheSameMac() {
        store([mac("m1", tailnet: nil)])
        let again = PairingClient.Invitation(address: "100.64.0.1:47800", fp: "f", macID: "m1", code: "ABCD2345")
        let another = PairingClient.Invitation(address: "100.64.0.2:47800", fp: "f", macID: "m2", code: "ABCD2345")
        XCTAssertEqual(PairedMac.matching(again)?.endpoint.macID, "m1")
        XCTAssertNil(PairedMac.matching(another))
    }

    /// A host that answers each path with a fixed reply and remembers what it was asked.
    private final class Host: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URLRequest] = []
        private let replies: [String: (status: Int, body: Data)]
        var requests: [URLRequest] { lock.withLock { seen } }

        init(_ replies: [String: (status: Int, body: Data)]) { self.replies = replies }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { seen.append(request) }
            let reply = replies[request.url?.path ?? ""] ?? (404, Data())
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badURL)
            }
            return (reply.body, response)
        }

        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private struct Signed: Equatable {
        let signer: DeviceKeys.Signer
        let purpose: ConfirmPurpose
        let subject: String
    }

    private func tools(_ host: Host, sign: @escaping (Signed) -> String?) throws -> MacTools {
        let endpoint = Endpoint(macID: "moves", baseURL: try XCTUnwrap(URL(string: "https://100.64.0.9:47800")), serverKeyHash: "k", name: "MacBook Pro")
        let outbox = try proofOutbox()
        let engine = SyncEngine(endpoint: endpoint, credentials: KeychainCredentials(), outbox: outbox, transport: host)
        return MacTools(.live(.init(engine: engine, paired: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox) {
            signer, purpose, subject, _ in sign(Signed(signer: signer, purpose: purpose, subject: subject))
        }))
    }

    private func record(_ state: MoveRecord.State, conversation: String, to computer: String = "demo-2", named name: String = "Mac mini",
                        session: String? = nil) -> MoveRecord {
        MoveRecord(id: "mv-\(conversation)", conversationID: conversation, agent: .claude, title: "Fix the login redirect", project: "app",
                   state: state, computer: computer, computerName: name, at: 1_800_000_000, session: session)
    }

    func testAMoveIsSignedWithTheFaceIDKeyOverTheSessionAndWhereItGoes() async throws {
        let host = Host(["/v1/sessions/s/move": (202, try JSONEncoder().encode(record(.moving, conversation: "c", to: "mini")))])
        var asked: [Signed] = []
        let tools = try tools(host) { signed in
            asked.append(signed)
            return "v1.1.c.AAAA"
        }
        let session = RemoteSession(id: "s", conversationID: "c", agent: .claude, title: "t", project: "p", status: .idle, abilities: [.move])
        let started = try await tools.move(session, to: RemoteComputer(id: "mini", name: "Mac mini"), key: "key-1")

        let subject = try ConfirmMessage.subject(action: .moveSession, target: "s", body: MoveRequest(computer: "mini"))
        XCTAssertEqual(asked, [Signed(signer: .confirm, purpose: .action, subject: subject)])
        let sent = try XCTUnwrap(host.requests.last)
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.url?.path, "/v1/sessions/s/move")
        XCTAssertEqual(sent.value(forHTTPHeaderField: ConfirmSignature.header), "v1.1.c.AAAA")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Idempotency-Key"), "key-1")
        XCTAssertEqual(try JSONDecoder().decode(MoveRequest.self, from: XCTUnwrap(sent.httpBody)), MoveRequest(computer: "mini"))
        XCTAssertEqual(started.state, .moving)
        XCTAssertEqual(tools.moves.record(started.id)?.state, .moving)
    }

    func testACancelledFaceIDSendsNoMove() async throws {
        let host = Host([:])
        var asked: [DeviceKeys.Signer] = []
        let tools = try tools(host) { signed in
            asked.append(signed.signer)
            return nil
        }
        let session = RemoteSession(id: "s", conversationID: "c", agent: .claude, title: "t", project: "p", status: .idle, abilities: [.move])
        do {
            _ = try await tools.move(session, to: RemoteComputer(id: "mini", name: "Mac mini"), key: "key-1")
            XCTFail("moved without Face ID")
        } catch ToolError.cancelled {}
        XCTAssertEqual(asked, [.confirm], "never the unlock key")
        XCTAssertTrue(host.requests.isEmpty)
    }

    private let copy = StandbyCopy(conversationID: "c", agent: .claude, title: "Fix the login redirect", project: "app", computer: "book",
                                   computerName: "MacBook", at: 1_800_000_000)
    private let running = MoveState(id: "sb-1", status: .live, session: "sa-app-1a2b", folder: "/Users/you/Side A Sessions/app/.sidea-worktrees/sa-app-1a2b")

    func testACopyIsSignedWithTheFaceIDKeyOverTheConversation() async throws {
        let host = Host(["/v1/standby/c/copy": (201, try JSONEncoder().encode(running))])
        var asked: [Signed] = []
        let tools = try tools(host) { signed in
            asked.append(signed)
            return "v1.1.c.AAAA"
        }
        let started = try await tools.continueCopy(copy)

        XCTAssertEqual(asked, [Signed(signer: .confirm, purpose: .action, subject: ConfirmMessage.subject(action: .copyStandby, target: "c"))])
        let sent = try XCTUnwrap(host.requests.last)
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.url?.path, "/v1/standby/c/copy")
        XCTAssertEqual(sent.value(forHTTPHeaderField: ConfirmSignature.header), "v1.1.c.AAAA")
        XCTAssertFalse(sent.value(forHTTPHeaderField: "Idempotency-Key")?.isEmpty ?? true)
        XCTAssertNil(sent.httpBody)
        XCTAssertEqual(started.name, "sa-app-1a2b", "found by the hosted name once the host lists it")
        XCTAssertEqual(started.cwd, running.folder)
        XCTAssertEqual(started.agent, .claude)
    }

    func testACancelledFaceIDSendsNoCopy() async throws {
        let host = Host([:])
        var asked: [DeviceKeys.Signer] = []
        let tools = try tools(host) { signed in
            asked.append(signed.signer)
            return nil
        }
        do {
            _ = try await tools.continueCopy(copy)
            XCTFail("copied without Face ID")
        } catch ToolError.cancelled {}
        XCTAssertEqual(asked, [.confirm], "never the unlock key")
        XCTAssertTrue(host.requests.isEmpty)
    }

    func testAPairingForAnIdTheMacNoLongerAnswersToAsksToPairAgain() async throws {
        let old = Endpoint(macID: "old", baseURL: try XCTUnwrap(URL(string: "https://100.64.0.1:47800")), serverKeyHash: "k", name: "Studio")
        let outbox = try proofOutbox()
        let engine = SyncEngine(endpoint: old, credentials: KeychainCredentials(), outbox: outbox, transport: Host([:]))
        let tools = MacTools(.live(.init(engine: engine, paired: PairedMac(endpoint: old, deviceID: "d", deviceName: "iPhone"), outbox: outbox)))
        func answering(_ id: String) -> RemoteState {
            var state = RemoteState()
            state.hello = Hello(app: "1", build: 1, mac: MacInfo(id: id, name: "Studio"), capabilities: [.confirmSigned], epoch: "e", serverTime: 0,
                                endpoints: Endpoints(tailnet: "x"), keyID: "k")
            return state
        }
        tools.apply(answering("old"))
        XCTAssertNil(tools.answersAs)
        tools.apply(answering("new"))
        XCTAssertEqual(tools.answersAs, "new")
        XCTAssertTrue(tools.needsKeys)
    }

    func testTheSignedMoveAndThePreviewCarryWhen() async throws {
        let mini = RemoteComputer(id: "mini", name: "alex")
        let preview = MovePreview(computer: mini, landing: "/Users/you/Coding/app")
        let host = Host(["/v1/sessions/s/move": (202, try JSONEncoder().encode(record(.waiting, conversation: "c", to: "mini"))),
                         "/v1/sessions/s/move/preview": (200, try JSONEncoder().encode(preview))])
        var asked: [Signed] = []
        let tools = try tools(host) { signed in
            asked.append(signed)
            return "v1.1.c.AAAA"
        }
        tools.take([.moves, .movesWhen])
        let working = RemoteSession(id: "s", conversationID: "c", agent: .claude, title: "alex", project: "app", status: .working, abilities: [.move])

        _ = try await tools.movePreview(working.id, to: mini, when: .now)
        let previewed = try XCTUnwrap(host.requests.last { $0.url?.path == "/v1/sessions/s/move/preview" }?.httpBody)
        XCTAssertEqual(try JSONDecoder().decode(MoveRequest.self, from: previewed), MoveRequest(computer: "mini", when: .now))

        let started = try await tools.move(working, to: mini, when: .afterTurn, key: "key-1")
        let subject = try ConfirmMessage.subject(action: .moveSession, target: "s", body: MoveRequest(computer: "mini", when: .afterTurn))
        XCTAssertEqual(asked, [Signed(signer: .confirm, purpose: .action, subject: subject)])
        XCTAssertNotEqual(subject, try ConfirmMessage.subject(action: .moveSession, target: "s", body: MoveRequest(computer: "mini")),
                          "a host that drops when computes another subject and refuses")
        let sent = try XCTUnwrap(host.requests.last { $0.url?.path == "/v1/sessions/s/move" })
        XCTAssertEqual(try JSONDecoder().decode(MoveRequest.self, from: XCTUnwrap(sent.httpBody)), MoveRequest(computer: "mini", when: .afterTurn))
        XCTAssertEqual(started.state, .waiting)
        XCTAssertEqual(tools.moves.waiting(for: working), started)
    }
}
