import SideAProtocol
import SwiftUI
import XCTest
@testable import SideARemote

/// A newer Mac's agent this build doesn't know is a plain row: it gets nothing that is Claude's or Codex's, and is never
/// sent back to be started.
@MainActor
final class UnknownAgentTests: XCTestCase {
    private func session(_ agent: AgentProvider) -> RemoteSession {
        RemoteSession(id: "s-\(agent.rawValue)", conversationID: "c-\(agent.rawValue)", agent: agent, title: "Fix the build", cwd: "/Users/you/app",
                      project: "app", status: .idle)
    }

    func testAnAgentThisBuildDoesNotKnowGetsNothingClaudesOrCodexs() async throws {
        XCTAssertEqual(PermissionMode.offered(.unknown, current: nil), [])
        XCTAssertEqual(PermissionMode.offered(.unknown, current: .default), [.default], "its own mode shows, and nothing to switch to")
        for scheme in [ColorScheme.light, .dark] {
            XCTAssertNil(AgentMark.art(.unknown, scheme: scheme), "no mark of Claude's or Codex's")
            XCTAssertNotNil(AgentMark.art(.claude, scheme: scheme))
            XCTAssertNotNil(AgentMark.art(.codex, scheme: scheme))
        }

        let tools = AppModel.demo().tools
        XCTAssertNotNil(tools.otherAgent(for: session(.claude)), "Claude's session can go to Codex")
        XCTAssertNil(tools.otherAgent(for: session(.unknown)), "an unknown agent has no other")
        do {
            _ = try await tools.start(StartHosted(cwd: "/Users/you/app", agent: .unknown), key: "k")
            XCTFail("started an agent the phone doesn't know")
        } catch ToolError.unknownAgent {
            XCTAssertEqual(MacTools.message(ToolError.unknownAgent), "Update Side A Remote to start this agent.")
        }
    }
}
