import Foundation
@testable import SideACore
import SideAProtocol
import SideAProtocolFixtures
import Testing

private typealias JSON = CodexAppServer.JSON

/// A thread's settings as Codex 0.169.1's app server reports them, both in `thread/resume` and in
/// `thread/settings/updated` (probed with an empty CODEX_HOME, no sign-in and no turn). Nil leaves a field out.
private struct Row {
    var approval: String? = #""on-request""#
    var reviewer: String? = #""user""#
    var sandbox: String? = workspace()
    var profile: String? = "null"
    var mode: String? = #""default""#
    /// The whole collaboration mode, in place of the one `mode` makes.
    var collaboration: String?
    let shown: PermissionMode?

    func settings(updated: Bool) throws -> CodexAppServer.Settings? {
        let fields: [(String, String?)] = [
            ("model", #""gpt-5.5""#), (updated ? "effort" : "reasoningEffort", #""high""#), ("approvalPolicy", approval),
            ("approvalsReviewer", reviewer), (updated ? "sandboxPolicy" : "sandbox", sandbox), ("activePermissionProfile", profile),
            ("collaborationMode", collaboration ?? mode.map { #"{"mode":\#($0),"settings":{"model":"gpt-5.5","reasoning_effort":"high","developer_instructions":null}}"# }),
        ]
        let text = "{" + fields.compactMap { key, value in value.map { "\"\(key)\":\($0)" } }.joined(separator: ",") + "}"
        let json = try JSONDecoder().decode(JSON.self, from: Data(text.utf8))
        return updated ? CodexAppServer.Settings(updated: json) : CodexAppServer.Settings(resumed: json)
    }
}

private func workspace(network: String = "false", roots: String = "[]") -> String {
    #"{"type":"workspaceWrite","writableRoots":\#(roots),"networkAccess":\#(network),"excludeTmpdirEnvVar":false,"excludeSlashTmp":false}"#
}

private let readOnly = #"{"type":"readOnly","networkAccess":false}"#
private let full = #"{"type":"dangerFullAccess"}"#
private let external = #"{"type":"externalSandbox","networkAccess":"restricted"}"#
private let theirs = #"{"id":"wide","extends":":workspace"}"#

private let table: [(String, Row)] = [
    // Codex's /permissions presets.
    ("Read Only", Row(sandbox: readOnly, profile: #"{"id":":read-only","extends":null}"#, shown: .default)),
    ("Ask for approval", Row(shown: .default)),
    ("Approve for me", Row(reviewer: #""auto_review""#, shown: .auto)),
    ("Full Access", Row(approval: #""never""#, sandbox: full, shown: .dangerFullAccess)),
    // Plan only when nothing lets the thread act unasked.
    ("plan, asking", Row(mode: #""plan""#, shown: .plan)),
    ("plan, read only", Row(sandbox: readOnly, mode: #""plan""#, shown: .plan)),
    ("plan, full access", Row(approval: #""never""#, sandbox: full, mode: #""plan""#, shown: .dangerFullAccess)),
    ("plan, never asking", Row(approval: #""never""#, mode: #""plan""#, shown: .never)),
    ("plan, approve for me", Row(reviewer: #""auto_review""#, mode: #""plan""#, shown: .auto)),
    // A raise, whatever else is set.
    ("never asking, in the workspace", Row(approval: #""never""#, shown: .never)),
    ("never asking, read only", Row(approval: #""never""#, sandbox: readOnly, shown: .never)),
    ("full access, asking", Row(sandbox: full, shown: .dangerFullAccess)),
    ("full access, approve for me", Row(reviewer: #""auto_review""#, sandbox: full, shown: .dangerFullAccess)),
    ("never asking, approve for me", Row(approval: #""never""#, reviewer: #""auto_review""#, shown: .never)),
    ("never asking, an external sandbox", Row(approval: #""never""#, sandbox: external, shown: .never)),
    ("the reviewer's old name", Row(reviewer: #""guardian_subagent""#, shown: .auto)),
    ("approve for me, the user's own profile", Row(reviewer: #""auto_review""#, profile: theirs, shown: .auto)),
    ("approve for me, no approval policy", Row(approval: nil, reviewer: #""auto_review""#, shown: .auto)),
    // Asking the user, kept to the thread's folder.
    ("untrusted commands", Row(approval: #""untrusted""#, shown: .default)),
    ("on failure, from an older Codex", Row(approval: #""on-failure""#, shown: .default)),
    ("Codex's workspace profile", Row(profile: #"{"id":":workspace","extends":null}"#, shown: .default)),
    ("no profile from an older daemon", Row(profile: nil, shown: .default)),
    ("read only, listing no other folder", Row(sandbox: #"{"type":"readOnly","writableRoots":[],"networkAccess":false}"#, shown: .default)),
    ("no collaboration mode from an older daemon", Row(mode: nil, shown: .default)),
    ("a null collaboration mode", Row(collaboration: "null", shown: .default)),
    // Anything else is unknown, which keeps Face ID.
    ("granular approvals", Row(approval: #"{"granular":{"sandbox_approval":true,"rules":true,"mcp_elicitations":false}}"#, shown: nil)),
    ("no approval policy", Row(approval: nil, shown: nil)),
    ("an approval policy Side A doesn't know", Row(approval: #""sometimes""#, shown: nil)),
    ("no reviewer", Row(reviewer: nil, shown: nil)),
    ("a reviewer Side A doesn't know", Row(reviewer: #""team_lead""#, shown: nil)),
    ("no sandbox", Row(sandbox: nil, shown: nil)),
    ("an external sandbox", Row(sandbox: external, shown: nil)),
    ("a sandbox Side A doesn't know", Row(sandbox: #"{"type":"container"}"#, shown: nil)),
    ("the network, in the workspace", Row(sandbox: workspace(network: "true"), shown: nil)),
    ("the network, read only", Row(sandbox: #"{"type":"readOnly","networkAccess":true}"#, shown: nil)),
    ("the network, said another way", Row(sandbox: #"{"type":"readOnly","networkAccess":"enabled"}"#, shown: nil)),
    ("the whole disk writable", Row(sandbox: workspace(roots: #"["/"]"#), shown: nil)),
    ("another writable folder", Row(sandbox: workspace(roots: #"["/srv/notes"]"#), shown: nil)),
    ("another writable folder, read only", Row(sandbox: #"{"type":"readOnly","writableRoots":["/srv/notes"],"networkAccess":false}"#,
                                               profile: #"{"id":":read-only","extends":null}"#, shown: nil)),
    ("the whole disk writable, read only", Row(sandbox: #"{"type":"readOnly","writableRoots":["/"],"networkAccess":false}"#, shown: nil)),
    ("the user's own profile", Row(profile: theirs, shown: nil)),
    ("the user's own profile, read only", Row(sandbox: readOnly, profile: #"{"id":"odd","extends":":read-only"}"#, shown: nil)),
    ("a collaboration mode Side A doesn't know", Row(mode: #""pair""#, shown: nil)),
    // A collaboration mode Side A can't read names no mode, so it can't be taken for default.
    ("a collaboration mode with no mode", Row(collaboration: #"{"settings":{"model":"gpt-5.5","reasoning_effort":"high","developer_instructions":null}}"#, shown: nil)),
    ("a null mode", Row(mode: "null", shown: nil)),
    ("a mode that isn't a word", Row(mode: "1", shown: nil)),
    ("a collaboration mode as a bare word", Row(collaboration: #""default""#, shown: nil)),
    ("a collaboration mode as a list", Row(collaboration: #"["plan"]"#, shown: nil)),
]

@Test func aCodexThreadNamesWhatItMayDoUnaskedAndNeverASaferMode() throws {
    for (name, row) in table {
        for updated in [false, true] {
            let settings = try #require(try row.settings(updated: updated), "\(name)")
            #expect(settings.shown == row.shown, "\(name), \(updated ? "updated" : "resumed")")
        }
    }
}

@Test func aReplyToACodexThreadThatApprovesForItselfTakesFaceID() throws {
    let reply = RemoteReply(text: "Go on.")
    for (name, row) in table {
        let mode = try #require(try row.settings(updated: false), "\(name)").shown
        let unlock = row.shown == .default || row.shown == .plan
        #expect(ConfirmPolicy.reply(reply, sessionMode: mode) == (unlock ? .unlock : .biometric), "\(name)")
    }
}

@Test func switchingACodexThreadToDefaultTakesItsApprovalsBackFromTheReviewer() throws {
    let approving = try #require(try Row(reviewer: #""auto_review""#, shown: .auto).settings(updated: false))
    #expect(approving.askingUser(thread: "t") == .object(["threadId": .string("t"), "approvalsReviewer": .string("user")]))
    #expect(try #require(try Row(shown: .default).settings(updated: true)).askingUser(thread: "t") == nil)
    // An older daemon doesn't name a reviewer, and may not take one.
    #expect(try #require(try Row(reviewer: nil, shown: nil).settings(updated: false)).askingUser(thread: "t") == nil)
}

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
