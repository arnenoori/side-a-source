import Foundation
import SideACore
import Testing

private let fakeACP = #"""
import json, os, sys

def send(value):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", **value}) + "\n")
    sys.stdout.flush()

def update(sid, kind, **values):
    send({"method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": kind, **values}}})

def chunk(sid, kind, text):
    update(sid, kind, content={"type": "text", "text": text})

def response(msg, result=None):
    send({"id": msg["id"], "result": result})

modes = {"currentModeId": "ask", "availableModes": [{"id": "ask", "name": "Ask"}, {"id": "plan", "name": "Plan"}]}
models = {"currentModelId": "one", "availableModels": [{"modelId": "one", "name": "One"}, {"modelId": "two", "name": "Two"}]}
pending = None
authenticated = False
cancelled = False
setting_replies = []

for line in sys.stdin:
    msg = json.loads(line)
    assert msg["jsonrpc"] == "2.0"
    if "method" not in msg:
        assert msg["id"] == "permission-1" and pending is not None
        outcome = msg["result"]["outcome"]
        if outcome["outcome"] == "selected":
            assert outcome["optionId"] == "approve"
            update("test-session", "tool_call_update", toolCallId="tool-1", status="completed")
            chunk("test-session", "agent_message_chunk", "Hello ")
            chunk("test-session", "agent_message_chunk", "world")
            response(pending, {"stopReason": "end_turn"})
        else:
            assert outcome == {"outcome": "cancelled"}
            response(pending, {"stopReason": "cancelled" if cancelled else "refusal"})
        pending = None
        cancelled = False
        continue

    method = msg["method"]
    args = msg["params"]
    if method == "initialize":
        assert args == {"protocolVersion": 1, "clientCapabilities": {}}
        sys.stdout.write("bad json line\n")
        response(msg, {"protocolVersion": 1, "agentInfo": {"name": "fake", "version": "1.0.0"},
                       "agentCapabilities": {"loadSession": True}, "authMethods": [{"id": "fake-login", "name": "Test"}]})
    elif method == "authenticate":
        assert args["methodId"] == "fake-login"
        authenticated = True
        response(msg)
    elif method == "session/new":
        assert authenticated
        assert os.path.realpath(os.getcwd()) == os.path.realpath(sys.argv[1]) == os.path.realpath(args["cwd"])
        assert args["mcpServers"] == []
        response(msg, {"sessionId": "test-session", "models": models, "modes": modes})
    elif method == "session/load":
        assert args["sessionId"] == "test-session" and args["mcpServers"] == []
        chunk("test-session", "user_message_chunk", "replayed prompt")
        chunk("test-session", "agent_message_chunk", "replayed reply")
        response(msg, {"modes": modes})
    elif method == "session/set_model":
        assert args["modelId"] == "two"
        setting_replies.append(msg)
    elif method == "session/set_mode":
        assert args["modeId"] == "plan"
        update("test-session", "current_mode_update", currentModeId="plan")
        setting_replies.append(msg)
    elif method == "session/prompt":
        text = args["prompt"][0]["text"]
        assert args["sessionId"] == "test-session"
        if text == "exit":
            sys.stderr.write("fake child diagnostic\n" * 2048)
            sys.stderr.flush()
            sys.exit(9)
        chunk("test-session", "agent_thought_chunk", "Thinking")
        update("test-session", "plan", entries=[{"content": "Read", "priority": "medium", "status": "in_progress"}])
        update("test-session", "available_commands_update", availableCommands=[{"name": "help", "description": "Help"}])
        update("test-session", "tool_call", toolCallId="tool-1", title="Read example", status="pending")
        send({"id": "permission-1", "method": "session/request_permission", "params": {
            "sessionId": "test-session", "toolCall": {"toolCallId": "tool-1", "title": "Read example"},
            "options": [{"optionId": "approve", "name": "Approve", "kind": "allow_once"}]}})
        pending = msg
        if text == "exit-with-permission":
            sys.exit(10)
    elif method == "session/cancel":
        assert "id" not in msg and args == {"sessionId": "test-session"}
        cancelled = True
    else:
        sys.exit(6)
    if len(setting_replies) == 2:
        for setting in reversed(setting_replies):
            response(setting)
        setting_replies.clear()
"""#

@Suite(.timeLimit(.minutes(1)),
       .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3"), "Requires Python 3 for the fake stdio process"))
struct ACPRuntimeTests {
    @Test func initializesAuthenticatesStreamsAndCorrelatesOutOfOrderReplies() async throws {
        let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-acp-")
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try makeClient(root)
        let initialized = try await client.initialize()
        #expect(initialized.protocolVersion == 1 && initialized.agentInfo?.name == "fake")
        #expect(initialized.authMethods?.map(\.id) == ["fake-login"])
        try await client.authenticate(methodId: "fake-login")
        let session = try await client.newSession(cwd: root.path)
        #expect(session.sessionId == "test-session")
        #expect(session.models?.availableModels.map(\.modelId) == ["one", "two"])

        var events = client.events.makeAsyncIterator()
        let prompt = Task { try await client.prompt(sessionId: session.sessionId, text: "Read the example") }
        if case .malformedMessage? = await events.next() {} else { Issue.record("Expected malformed-line event") }
        let request = try await permission(&events)
        await #expect(throws: ACPLifecycleError.invalidPermissionOption) { try await request.reply(.selected(optionId: "unknown")) }
        try await request.reply(.selected(optionId: "approve"))
        await #expect(throws: ACPLifecycleError.permissionUnavailable) { try await request.reply(.cancelled) }
        #expect(try await prompt.value.stopReason == "end_turn")
        var chunks: [String] = []
        for _ in 0..<6 {
            guard let event = await events.next() else { break }
            if case .update(let update) = event, update.kind == .agentMessageChunk, let text = update.text { chunks.append(text) }
            if chunks.count == 2 { break }
        }
        #expect(chunks.joined() == "Hello world")

        async let model: Void = client.setModel(sessionId: session.sessionId, modelId: "two")
        async let mode: Void = client.setMode(sessionId: session.sessionId, modeId: "plan")
        _ = try await (model, mode)
        await client.close()
    }

    @Test func probeClosesAndCancellationResolvesPendingPermission() async throws {
        let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-acp-")
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = try makeClient(root)
        #expect(try await probe.probe().agentCapabilities?.loadSession == true)
        await #expect(throws: ACPLifecycleError.closed) { try await probe.initialize() }

        let client = try makeClient(root)
        let session = try await client.loadSession(id: "test-session", cwd: root.path)
        #expect(session.modes?.currentModeId == "ask")
        var events = client.events.makeAsyncIterator()
        let prompt = Task { try await client.prompt(sessionId: "test-session", text: "wait for cancel") }
        let pending = try await permission(&events)
        try await client.cancel(sessionId: "test-session")
        #expect(try await prompt.value.stopReason == "cancelled")
        await #expect(throws: ACPLifecycleError.permissionUnavailable) { try await pending.reply(.selected(optionId: "approve")) }
        await client.close()
    }

    @Test func permissionTimesOutWithoutApprovalAndTaskCancellationNotifiesAgent() async throws {
        let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-acp-")
        defer { try? FileManager.default.removeItem(at: root) }
        let timed = try makeClient(root, permissionTimeout: .zero)
        #expect(try await timed.prompt(sessionId: "test-session", text: "timeout").stopReason == "refusal")
        await timed.close()

        let client = try makeClient(root)
        var events = client.events.makeAsyncIterator()
        let prompt = Task { try await client.prompt(sessionId: "test-session", text: "cancel task") }
        let first = try await permission(&events)
        prompt.cancel()
        await #expect(throws: CancellationError.self) { try await prompt.value }
        await #expect(throws: ACPLifecycleError.permissionUnavailable) { try await first.reply(.selected(optionId: "approve")) }
        await client.close()
    }

    @Test func hostOwnsSessionsTranscriptsApprovalsAndExitState() async throws {
        let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-acp-")
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try makeClient(root)
        try await client.authenticate(methodId: "fake-login")
        let host = ACPSessionHost()
        let session = try await host.open(providerID: "demo", cwd: root.path, client: client)
        #expect(session.id == "acp-demo-test-session")
        #expect(session.abilities == [.transcript, .followUp, .interrupt, .settingsModel, .settingsMode])
        await #expect(throws: ACPLifecycleError.connectionInUse) { try await host.open(providerID: "other", cwd: root.path, client: client) }
        var events = host.events.makeAsyncIterator()
        let prompt = Task { try await host.prompt(session.id, text: "Read the example") }
        let approval = try await hostPermission(&events)
        let pending = await host.pendingPermissions(for: session.id)
        #expect(pending == [approval])
        try await host.resolvePermission(approval.id, outcome: .selected(optionId: "approve"))
        #expect(try await prompt.value.stopReason == "end_turn")
        await #expect(throws: ACPLifecycleError.disconnected(ACPDisconnect(exitStatus: 9, stderrBytes: 45_056, stderrTruncated: true))) {
            try await host.prompt(session.id, text: "exit")
        }
        try await waitForEnd(host, session.id, events: &events)
        let items = await host.transcript(for: session.id)
        #expect(items.map(\.kind) == [.user, .thought, .tool, .assistant, .user])
        #expect(items.map(\.text) == ["Read the example", "Thinking", "Read example", "Hello world", "exit"])
        #expect(items.first { $0.kind == .tool }?.tool?["status"]?.string == "completed")
        let ended = await host.session(session.id)
        #expect(ended?.abilities == [.transcript])
        #expect(ended?.state == .failed(ACPDisconnect(exitStatus: 9, stderrBytes: 45_056, stderrTruncated: true)))
        #expect(ended?.availableCommands.first?["name"]?.string == "help")
        #expect(ended?.plan.first?["content"]?.string == "Read")
        #expect(await host.pendingPermissions().isEmpty)

        let resumed = try makeClient(root)
        let loaded = try await host.load(session.reference, client: resumed)
        #expect(loaded.id == session.id && loaded.abilities == [.transcript, .followUp, .interrupt, .settingsMode])
        await host.end(session.id)
        #expect(await host.transcript(for: session.id).map(\.text) == ["replayed prompt", "replayed reply"])
        guard case .ended? = await host.session(session.id)?.state else { Issue.record("Expected an ended session"); return }
    }

    @Test func disconnectDropsUnansweredApprovalsAndFailsWaitingPrompt() async throws {
        let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-acp-")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = ACPSessionHost()
        let client = try makeClient(root)
        let reference = ACPSessionReference(providerID: "demo", cwd: root.path, remoteSessionID: "test-session")
        let session = try await host.load(reference, client: client)
        var events = host.events.makeAsyncIterator()
        let prompt = Task { try await host.prompt(session.id, text: "exit-with-permission") }
        let pending = try await hostPermission(&events)
        await #expect(throws: ACPLifecycleError.disconnected(ACPDisconnect(exitStatus: 10))) { try await prompt.value }
        try await waitForEnd(host, session.id, events: &events)
        #expect(await host.pendingPermissions().isEmpty)
        await #expect(throws: ACPLifecycleError.permissionUnavailable) {
            try await host.resolvePermission(pending.id, outcome: .selected(optionId: "approve"))
        }
    }

    private func makeClient(_ root: URL, permissionTimeout: Duration = .seconds(10)) throws -> ACPSessionClient {
        let work = root.resolvingSymlinksInPath()
        let config = ACPProcessLaunchConfig(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-u", "-c", fakeACP, work.path],
                                            environment: ["PATH": "/usr/bin:/bin"], workingDirectory: work)
        return ACPSessionClient(transport: try ProcessACPTransport(config: config), requestTimeout: .seconds(5), permissionTimeout: permissionTimeout)
    }

    private func permission(_ iterator: inout AsyncStream<ACPEvent>.Iterator) async throws -> ACPPermissionRequest {
        for _ in 0..<32 {
            guard let event = await iterator.next() else { break }
            if case .permissionRequest(let request) = event { return request }
        }
        throw ACPLifecycleError.permissionUnavailable
    }

    private func hostPermission(_ iterator: inout AsyncStream<ACPHostEvent>.Iterator) async throws -> ACPPendingPermission {
        for _ in 0..<32 {
            guard let event = await iterator.next() else { break }
            if case .permissionRequested(let request) = event { return request }
        }
        throw ACPLifecycleError.permissionUnavailable
    }

    private func waitForEnd(_ host: ACPSessionHost, _ key: SessionKey, events: inout AsyncStream<ACPHostEvent>.Iterator) async throws {
        for _ in 0..<32 {
            if let session = await host.session(key), session.state != .active { return }
            guard await events.next() != nil else { break }
        }
        throw ACPLifecycleError.timeout(method: "host exit")
    }
}
