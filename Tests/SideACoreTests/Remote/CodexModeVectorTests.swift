import Foundation
@testable import SideACore
import SideAProtocol
import SideAProtocolFixtures
import Testing

/// The shared cases of a Codex thread's permission mode (`CodexModeVector.*` in SideAProtocolFixtures): each thread's
/// settings as the app server reports them (`thread/resume`) and as its rollout records them (a `turn_context` line),
/// with the mode both name and whether a reply then takes Face ID. This reads the first shape as Side A does
/// (`CodexAppServer+Mode.swift`); `bridge/tests/test_remote.py` reads the second with the bridge's `codex_mode`, so the
/// two can't drift. A new case goes in a new `CodexModeVector.<name>` file, which both sides then read.
private struct CodexModeVector: Decodable {
    struct Case: Decodable {
        let name: String
        let appServer: CodexAppServer.JSON
        let mode: PermissionMode?
        let faceID: Bool
    }

    let cases: [Case]
}

private let vectors = Fixtures.names().filter { $0.hasPrefix("CodexModeVector.") }

@Test func everyCodexModeVectorFileIsRead() {
    #expect(vectors == ["CodexModeVector.cases", "CodexModeVector.edges"])
}

@Test(arguments: vectors)
func theAppServersSettingsNameTheSharedCasesMode(_ name: String) throws {
    let vector = try JSONDecoder().decode(CodexModeVector.self, from: Fixtures.data(name))
    #expect(!vector.cases.isEmpty)
    for item in vector.cases {
        let settings = try #require(CodexAppServer.Settings(resumed: item.appServer), "\(item.name)")
        #expect(settings.shown == item.mode, "\(item.name)")
        #expect((ConfirmPolicy.reply(RemoteReply(text: "Go on."), sessionMode: settings.shown) == .biometric) == item.faceID, "\(item.name)")
    }
}
