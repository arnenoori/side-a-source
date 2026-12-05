import SideAProtocol
import SideARemoteKit
import SwiftUI
import XCTest
@testable import SideARemote

@MainActor
final class ProviderCompatibilityTests: XCTestCase {
    func testProviderInventoryAndLookupsUseTheInstanceOnTheSelectedHost() throws {
        let tools = MacTools()
        let standard = ModelOption(id: "gemini", title: "Gemini", agent: .antigravity)
        let work = ModelOption(id: "work-model", title: "Work Model", agent: .custom)
        let personal = ModelOption(id: "personal-model", title: "Personal Model", agent: .custom)
        tools.options = OptionsList(agents: [
            .init(agent: .custom, installed: true, models: [personal], providerID: "personal"),
            .init(agent: .antigravity, installed: true, models: [standard]),
            .init(agent: .custom, installed: true, models: [work], providerID: "work"),
        ], providers: [
            .init(id: "work", driver: "acp", name: "Work Agent", installed: true, supportsACP: true),
            .init(id: "personal", driver: "acp-registry", name: "Personal Agent", installed: true, supportsACP: true),
        ])

        let agy = RemoteProvider(.antigravity), selected = RemoteProvider(.custom, "work")
        XCTAssertTrue(tools.launchProviders.contains { $0.id == agy && $0.installed })
        XCTAssertFalse(tools.launchProviders.contains { $0.id.agent == .custom })
        XCTAssertNil(try tools.launchRequest(StartHosted(cwd: "/app", agent: .antigravity, providerID: agy.id)).providerID)
        XCTAssertThrowsError(try tools.launchRequest(StartHosted(cwd: "/app", agent: .custom, providerID: selected.id)))

        tools.take([.providers, .hosted])
        XCTAssertEqual(tools.providerName(selected), "Work Agent")
        XCTAssertTrue(tools.launchProviders.contains { $0.id == selected && $0.installed })
        XCTAssertEqual(tools.models(for: .custom, providerID: selected.id), [work])
        XCTAssertEqual(tools.models(for: .custom, providerID: "personal"), [personal])
        XCTAssertTrue(tools.models(for: .custom).isEmpty)
        XCTAssertTrue(tools.models(for: .antigravity, providerID: "work").isEmpty)
        XCTAssertEqual(tools.models(for: .antigravity, providerID: agy.id), [standard])

        let accounts = [
            RemoteAccount(id: "wrong-agent", name: "Claude", provider: .claude, ready: true, providerID: selected.id),
            RemoteAccount(id: "wrong-instance", name: "Personal", provider: .custom, ready: true, providerID: "personal"),
            RemoteAccount(id: "right", name: "Work", provider: .custom, ready: true, providerID: selected.id),
        ]
        XCTAssertEqual(selected.accounts(in: accounts).map(\.id), ["right"])
        var choices = NewSessionChoices()
        choices.provider = selected
        choices.current.modelID = work.id
        choices.current.accountID = "right"
        choices.provider = RemoteProvider(.custom, "personal")
        XCTAssertNil(choices.current.modelID)
        XCTAssertNil(choices.current.accountID)
        choices.provider = selected
        let request = NewSessionStart.request(project: RemoteProject(path: "/app", name: "App"), choices: choices, models: [work], accounts: ["right"],
                                              prompt: "Hello", photos: [], opensTab: false, canOpenTab: false)
        let wire = try tools.launchRequest(request)
        XCTAssertEqual(wire.providerID, selected.id)
        XCTAssertEqual(wire.model, work.id)
        XCTAssertEqual(wire.accountID, "right")
        choices.provider = RemoteProvider(.custom, "custom")
        let namedCustom = NewSessionStart.request(project: RemoteProject(path: "/app", name: "App"), choices: choices, models: [], accounts: [],
                                                  prompt: "Hello", photos: [], opensTab: false, canOpenTab: false)
        XCTAssertEqual(try tools.launchRequest(namedCustom).providerID, "custom")

        var saved = NewSessionPrefs()
        saved.record(agent: .custom, modelID: work.id, effort: nil, worktree: false, providerID: selected.id)
        let decoded = try JSONDecoder().decode(NewSessionPrefs.self, from: JSONEncoder().encode(saved))
        let restored = NewSessionChoices.seeded(decoded, opening: true, agent: .claude, agents: [])
        XCTAssertEqual(restored.provider, selected)
        XCTAssertEqual(restored.current.modelID, work.id)
        XCTAssertNil(restored.current.accountID)
    }

    func testMarksAndPermissionModes() {
        let light = AgentMark.art(.antigravity, scheme: .light)?.drawing
        let dark = AgentMark.art(.antigravity, scheme: .dark)?.drawing
        XCTAssertEqual(light?.red, 0)
        XCTAssertEqual(dark?.red, 1)
        XCTAssertEqual(light?.path, dark?.path)
        XCTAssertFalse(light?.path.isEmpty ?? true)
        XCTAssertEqual(AgentMark.art(.antigravity, scheme: .light, filled: true), .antigravityDark)
        XCTAssertNil(AgentMark.art(.custom, scheme: .light))
        XCTAssertNil(AgentMark.art(.unknown, scheme: .dark))
        XCTAssertEqual(PermissionMode.offered(.antigravity, current: nil), [.default, .acceptEdits, .plan, .auto, .bypassPermissions])
        XCTAssertEqual(PermissionMode.offered(.custom, current: nil), [])
    }

    func testUnsupportedActionsAreHiddenAndRefusedBeforeSending() async {
        let tools = MacTools()
        tools.take([.providers, .hosted, .moves, .uploads, .restartAgent, .rotation])
        for agent in [AgentProvider.antigravity, .custom] {
            let session = RemoteSession(id: "live", conversationID: "conversation", agent: agent, title: "Test", cwd: "/app", project: "App", status: .idle, abilities: [.move])
            XCTAssertNil(tools.otherAgent(for: session))
            XCTAssertFalse(SessionActions.canFork(session, tools: tools))
            XCTAssertFalse(MoveButton.shows(session, tools: tools))
            XCTAssertFalse(tools.canAttach(to: agent))

            await expectRefusal("forking") { _ = try await tools.fork(session) }
            await expectRefusal("Handoff") { _ = try await tools.handOff(session, draft: HandoffDraft(agent: .claude), message: "Hello", key: "test") }
            await expectRefusal("Moving") { _ = try await tools.move(session, to: RemoteComputer(id: "peer", name: "Peer"), key: "test") }
            let account = RemoteAccount(id: "work", name: "Work", provider: agent, ready: true)
            await expectRefusal("Account switching") { try await tools.setAuto(account, true) }
            XCTAssertThrowsError(try tools.launchRequest(StartHosted(cwd: "/app", agent: agent, attachments: ["image"]))) {
                XCTAssertEqual(MacTools.message($0), agent.photosUnavailable)
            }
        }
    }

    private func expectRefusal(_ message: String, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("An unsupported action was accepted.")
        } catch {
            XCTAssertTrue(MacTools.message(error).contains(message), MacTools.message(error))
        }
    }
}
