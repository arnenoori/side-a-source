import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor private func store(_ sessions: [[String: Any]]) throws -> AccountStore {
    let store = AccountStore(demo: true)
    store.island.installed[.claude] = true
    for object in sessions {
        var object = object
        object["cwd"] = "/tmp/app"; object["started"] = 1_700_000_000; object["agent"] = object["agent"] ?? "claude"
        store.sessions.live.append(try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object)))
    }
    return store
}

@MainActor private func refusal(_ commands: SessionCommands, _ id: String, _ message: SessionCommands.Message = .init(text: "hi")) async -> SessionCommands.Failure? {
    do {
        _ = try await commands.reply(id, message)
        return nil
    } catch { return error }
}

@MainActor @Test func aRefusalPointsAtContinueOnlyWhereContinueCanTakeTheSession() {
    typealias Failure = SessionCommands.Failure
    var failure = Failure.refused(.continueOnPhone, hosting: true, continueRefusal: nil)
    #expect(failure.message == "Continue this session here to reply." && failure.hint == "continueOnPhone" && failure.code == .cannotDeliver)
    #expect(failure.macMessage == "This session isn't running where Side A can reach it. Resume it to reply.")
    failure = Failure.refused(.continueOnPhone, hosting: false, continueRefusal: nil)
    #expect(failure == Failure(status: 409, code: .cannotDeliver, message: "Install tmux 3.4 or later on the Mac to reply."))
    failure = Failure.refused(.continueOnPhone, hosting: true, continueRefusal: "That's an automated run, so it can't move to the phone.")
    #expect(failure.message == "That's an automated run, so it can't move to the phone." && failure.hint == nil)
    #expect(Failure.refused(.queueFull, hosting: false, continueRefusal: nil) == .cannotDeliver(.queueFull))

    // A retry here would meet the same thing, or type the text twice.
    let stuck = [TerminalTyping.Failure.held, TerminalTyping.Failure(message: "The session's tmux pane could not be found."),
                 TerminalTyping.Failure(message: "The session isn't what its terminal shows right now."),
                 TerminalTyping.Failure(message: "It's typed in but wasn't sent."), TerminalTyping.Failure(message: "It's typed in but may not have been sent.")]
    for typing in stuck {
        failure = Failure.typing(typing, continues: true)
        #expect(failure.status == 409 && failure.code == .cannotDeliver && failure.message == typing.message && failure.hint == "continueOnPhone")
        #expect(failure.macMessage == typing.message)
        #expect(Failure.typing(typing, continues: false).hint == nil)
    }
    // Answering its question, or waiting for it to be ready, is what a retry needs.
    for typing in [TerminalTyping.Failure.asking, .notReady] {
        #expect(Failure.typing(typing, continues: true) == Failure(status: 409, code: .cannotDeliver, message: typing.message))
    }
}

@MainActor @Test func withoutTmuxAReplySaysWhatToInstallAndTypingSaysWhatWentWrong() async throws {
    let store = try store([["pid": 961, "id": "s-tmux", "status": "idle"], ["pid": 962, "id": "s-plain", "status": "idle"]])
    store.remote.typer.staged = [961: .tmux]
    store.remote.typer.refusing = .held
    let commands = SessionCommands(store: store)
    #expect(await refusal(commands, "s-tmux") == SessionCommands.Failure(status: 409, code: .cannotDeliver, message: "The session's message field already holds a draft."))
    #expect(await refusal(commands, "s-plain") == SessionCommands.Failure(status: 409, code: .cannotDeliver, message: "Install tmux 3.4 or later on the Mac to reply."))
}

@MainActor @Test func aFollowUpWhoseStopHookStoppedWaitingIsDeliveredAsToAnIdleSession() throws {
    let store = try store([["pid": 971, "id": "s-tmux", "status": "idle"], ["pid": 972, "id": "s-host", "status": "idle", "hosted": "sa-app-1"],
                           ["pid": 973, "id": "s-plain", "status": "idle"]])
    store.remote.typer.staged = [971: .tmux]
    let commands = SessionCommands(store: store)
    let message = SessionCommands.Message(text: "hi", turnID: "turn")
    // As the phone saw it: a finished turn with its Stop hook waiting, which has stopped waiting by now.
    func plan(_ id: String) throws -> SessionCommands.Plan {
        let target = try #require(SessionCommands.Target(id, store: store))
        return commands.decide(message, text: "hi", target: target, current: false, state: .finishedWaiting)
    }
    guard case .terminal = try plan("s-tmux") else { Issue.record("not typed into its terminal"); return }
    guard case .type(let name, _, let working) = try plan("s-host"), name == "sa-app-1", !working else { Issue.record("not typed into its pane"); return }
    guard case .failed(let failure) = try plan("s-plain") else { Issue.record("not refused"); return }
    #expect(failure.message == "Install tmux 3.4 or later on the Mac to reply.")
}

@MainActor
@Test(.enabled(if: ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains { FileManager.default.isExecutableFile(atPath: $0) }))
func aReplyThatCantBeTypedPointsAtContinueWhereSideACanTakeTheSession() async throws {
    let fixture = try HostedFixture()
    let store = try store([["pid": 981, "id": "s-tmux", "status": "idle"], ["pid": 982, "id": "s-plain", "status": "idle"],
                           ["pid": 983, "id": "s-sdk", "status": "idle", "kind": "sdk"]])
    store.hosted = HostedSessions(root: fixture.root, environment: fixture.environment, bridge: fixture.bridge)
    await store.hosted.install()
    do {
        try #require(store.hosted.available)
        store.remote.typer.staged = [981: .tmux]
        let commands = SessionCommands(store: store)
        store.remote.typer.refusing = .held
        var failure = await refusal(commands, "s-tmux")
        #expect(failure?.message == "The session's message field already holds a draft." && failure?.hint == "continueOnPhone")
        store.remote.typer.refusing = .asking
        failure = await refusal(commands, "s-tmux")
        #expect(failure?.message == TerminalTyping.Failure.asking.message && failure?.hint == nil)
        failure = await refusal(commands, "s-plain")
        #expect(failure?.message == "Continue this session here to reply." && failure?.hint == "continueOnPhone")
        failure = await refusal(commands, "s-sdk")
        #expect(failure?.message == HostedSessions.continueRefusal(try #require(store.sessions.live.last)) && failure?.hint == nil)
    } catch { Issue.record(error) }
    store.hosted.stop()
    await fixture.cleanUp()
}
