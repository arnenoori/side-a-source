import Foundation
@testable import SideA
import SideAProtocol
import Testing

@MainActor struct MCPBrokerTests {
    @MainActor private final class Fixture {
        var access = MCPAccess.control
        var linkKey = "first"
        var onRead: () -> Void = {}
        var starts: [StartHosted] = []
        var messages: [RemoteReply] = []
        var uncertain = false
        var finished: [FinishedSession] = []
        var rows = [RemoteSession(id: "current", conversationID: "current", agent: .codex, title: "private title", project: "site",
                                  accountName: "private account", status: .working, step: "DB_PASSWORD=example-credential",
                                  hosted: "sa-one", abilities: [.type], settings: SessionSettings(mode: .default))]

        var broker: MCPBroker {
            let host = MCPHost(projects: {
                self.onRead()
                return [RemoteProject(path: "/work/site", name: "site")]
            }, sessions: {
                self.onRead()
                return SideAProtocol.SessionList(sessions: self.rows, finished: self.finished, seq: 0)
            }, start: { start, _ in
                self.starts.append(start)
                if self.uncertain { throw URLError(.timedOut) }
                return "sa-one"
            }, send: { id, reply, _ in
                self.messages.append(reply)
                return ReplyResult(delivery: .typed, sessionID: id)
            })
            return MCPBroker { [.init(id: "box", name: "VPS", key: self.linkKey, access: self.access, host: host)] }
        }
    }

    private let start = ["tool": "sidea_start", "computer": "box", "project": "/work/site", "prompt": "Check this",
                         "agent": "claude", "requestId": UUID().uuidString]
    private let send = ["tool": "sidea_send", "computer": "box", "thread": "sa-one", "sessionId": "current",
                        "text": "Add tests", "requestId": UUID().uuidString]

    private func line(_ args: [String: String]) throws -> String {
        String(decoding: try JSONEncoder().encode(args), as: UTF8.self)
    }

    @Test func offAndReadOnlyApplyEvenWithoutTheCLI() async throws {
        let fixture = Fixture()
        let broker = fixture.broker
        fixture.access = .off
        #expect(await broker.answer(#"{"tool":"sidea_computers"}"#).contains("error"))
        fixture.access = .read
        #expect(await broker.answer(#"{"tool":"sidea_computers"}"#).contains("VPS"))
        for command in [start, send] {
            let request = try line(command)
            #expect(await broker.answer(request).contains("error"))
        }
        let status = await broker.answer(#"{"tool":"sidea_status","computer":"box","thread":"sa-one"}"#)
        #expect(status.contains("working"))
        #expect(status.contains("[redacted]"))
        #expect(!status.contains("private"))
        #expect(!status.contains("example-credential"))
        #expect(fixture.starts.isEmpty && fixture.messages.isEmpty)
    }

    @Test func startThenSteerAndRetry() async throws {
        let fixture = Fixture()
        let broker = fixture.broker
        let launch = try line(start)
        let response = await broker.answer(launch)
        #expect(response.contains("sa-one"))
        #expect(await broker.answer(launch) == response)
        #expect(fixture.starts == [StartHosted(cwd: "/work/site", agent: .claude, prompt: "Check this", permissionMode: .default)])
        let followUp = try line(send)
        for _ in 0..<2 { #expect(await broker.answer(followUp).contains("typed")) }
        #expect(fixture.messages == [RemoteReply(text: "Add tests", submit: .steer)])
        let conflict = try line(send.merging(["text": "Different request"]) { _, new in new })
        #expect(await broker.answer(conflict).contains("error"))
        #expect(fixture.messages.count == 1)
    }

    @Test func finishedTurnUsesTheStopHookIdentifier() async throws {
        let fixture = Fixture()
        fixture.rows[0].status = .finished
        fixture.rows[0].agent = .claude
        fixture.rows[0].turnID = "transcript"
        fixture.finished = [FinishedSession(sessionID: "current", turnID: "stop", title: "", summary: "", at: 1, canFollowUp: true)]
        let command = try line(send)
        #expect(await fixture.broker.answer(command).contains("typed"))
        #expect(fixture.messages.first?.turnID == "stop")
    }

    @Test func automatedRunsAreMarkedByTheMac() {
        let store = AccountStore.forTest()
        var live = SessionStore.demoLive[0]
        live.kind = "sdk"
        #expect(WireBuilders.session(live, store: store, finished: []).headless)
    }

    @Test func uncertainDeliveryDoesNotRunAgain() async throws {
        let fixture = Fixture()
        fixture.uncertain = true
        let broker = fixture.broker
        let request = try line(start)
        for _ in 0..<2 { #expect(await broker.answer(request).contains("error")) }
        #expect(fixture.starts.count == 1)
    }

    @Test func grantsAreRecheckedAfterReading() async throws {
        let fixture = Fixture()
        let broker = fixture.broker
        fixture.onRead = { [weak fixture] in fixture?.access = .read }
        let launch = try line(start)
        #expect(await broker.answer(launch).contains("error"))
        fixture.access = .control
        fixture.onRead = { [weak fixture] in fixture?.linkKey = "relinked" }
        let followUp = try line(send)
        #expect(await broker.answer(followUp).contains("error"))
        #expect(fixture.starts.isEmpty && fixture.messages.isEmpty)
    }

    @Test func rejectsUnlistedProjectsCommandsAndUnexpectedFields() async throws {
        let fixture = Fixture()
        let broker = fixture.broker
        for change in [["project": "/work/site/.."], ["agent": "custom"], ["prompt": "--option"], ["prompt": " \u{feff}!run"],
                       ["prompt": "/clear"], ["prompt": "hello\u{1b}"], ["mode": "never"], ["computer": "VPS"], ["requestId": "invalid"]] {
            let request = try line(start.merging(change) { _, new in new })
            #expect(await broker.answer(request).contains("error"))
        }
        #expect(fixture.starts.isEmpty)
    }

    @Test func rejectsStaleAmbiguousWaitingAndPermissiveTargets() async throws {
        let fixture = Fixture()
        let broker = fixture.broker
        let command = try line(send)
        let original = fixture.rows[0]
        for mutate: (inout RemoteSession) -> Void in [
            { $0.hosted = nil }, { $0.headless = true }, { $0.status = .waiting }, { $0.openRequests = ["open"] },
            { $0.status = .unknown }, { $0.settings = nil }, { $0.settings = SessionSettings(mode: .dangerFullAccess) },
            { $0.abilities = [] }, { $0.agent = .unknown }
        ] {
            fixture.rows = [original]
            mutate(&fixture.rows[0])
            #expect(await broker.answer(command).contains("error"))
        }
        fixture.rows = [original, original]
        fixture.rows[1].hosted = nil
        #expect(await broker.answer(command).contains("error"))
        fixture.rows = [original]
        let stale = try line(send.merging(["sessionId": "previous"]) { _, new in new })
        #expect(await broker.answer(stale).contains("error"))
        #expect(fixture.messages.isEmpty)
    }

    /// Exercise the real Python stdio entry point, line framing and app socket with only a fake computer behind them.
    @Test func stdioToAppSocket() async throws {
        let fixture = Fixture()
        let root = URL(fileURLWithPath: "/tmp/sidea-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let control = ShellControl(root: root, computers: { [] }, peer: { _ in nil })
        control.mcp = fixture.broker
        try control.start()
        defer { control.stop() }
        var longStart = start
        longStart["prompt"] = String(repeating: "inspect\n", count: 512)
        let commands = [["tool": "sidea_computers"], ["tool": "sidea_projects", "computer": "box"], longStart,
                        ["tool": "sidea_sessions", "computer": "box"], ["tool": "sidea_status", "computer": "box", "thread": "sa-one"], send]
        let cli = TranscriptFixture.bridge.deletingLastPathComponent().appendingPathComponent("sidea_cli.py")
        let data = try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", cli.path, "mcp", "--allow-control", "--root", root.path]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            for (index, var command) in commands.enumerated() {
                let params: [String: Any] = ["name": command.removeValue(forKey: "tool") ?? "", "arguments": command]
                let request: [String: Any] = ["jsonrpc": "2.0", "id": index, "method": "tools/call", "params": params]
                input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: request) + Data([10]))
            }
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return data
        }.value
        let replies = String(decoding: data, as: UTF8.self).split(separator: "\n")
        #expect(replies.count == commands.count)
        #expect(replies.allSatisfy { $0.contains("structuredContent") })
        #expect(fixture.starts.first?.prompt == longStart["prompt"])
        #expect(fixture.messages.count == 1)
    }
}
