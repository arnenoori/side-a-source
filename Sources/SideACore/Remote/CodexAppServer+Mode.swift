import Foundation
import SideAProtocol

/// What a thread may do without asking the user, in Side A's mode names. Replies are signed by this (`ConfirmPolicy`:
/// Face ID for anything but default, plan and accept edits), so it never names a safer mode than the thread runs in.
/// What lets Codex act unasked comes first, over plan, which is only instructions to the model; settings Side A can't
/// place are nil. The bridge's `codex_mode` reads a rollout the same way. Values as Codex 0.169 sends them.
extension CodexAppServer.Settings {
    public var shown: PermissionMode? {
        if fullAccess { return .dangerFullAccess }
        if neverAsks { return .never }
        // "Approve for me": Codex's reviewer model approves what it judges safe, without the user.
        if let reviewer = reviewer?.string, Self.reviewModels.contains(reviewer) { return .auto }
        guard let approval = approval?.string, Self.asking.contains(approval), reviewer?.string == "user", confined else { return nil }
        return switch mode {
        case "plan"?: .plan
        case "default"?: .default
        default: nil
        }
    }

    /// The collaboration mode's name. A daemon too old to report one runs Codex's default; one reported in a shape
    /// other than `{"mode": …}` names none, so it can't be taken for default.
    static func mode(_ collaboration: CodexAppServer.JSON?) -> String? {
        switch collaboration {
        case nil, .null?: "default"
        case .object(let fields)?: fields["mode"]?.string
        default: nil
        }
    }

    /// Asking the user before going past the sandbox. 0.169 no longer offers `on-failure`; an older thread can still have it.
    static let asking: Set<String> = ["untrusted", "on-request", "on-failure"]
    /// `guardian_subagent` is `auto_review`'s old name, which the daemon still accepts.
    static let reviewModels: Set<String> = ["auto_review", "guardian_subagent"]
    /// Codex's own profiles, which the legacy sandbox describes in full. For a profile it can't describe there, 0.169
    /// falls back to reporting read-only.
    static let ownProfiles: Set<String> = [":read-only", ":workspace", ":danger-full-access"]

    /// Reading, or writing the thread's folder, without the network: Codex's Read Only and Ask for approval. Another
    /// writable folder (`"/" = "write"` in a profile comes out as `writableRoots: ["/"]`), even beside read-only, or the
    /// network lets it do more unasked; an external sandbox is one Side A can't see.
    var confined: Bool {
        if let id = profile?["id"]?.string, !Self.ownProfiles.contains(id) { return false }
        guard let sandbox else { return false }
        let network = sandbox["networkAccess"], roots = sandbox["writableRoots"]
        guard network == nil || network == .bool(false), roots == nil || roots == .array([]) else { return false }
        return ["readOnly", "workspaceWrite"].contains(sandbox["type"]?.string)
    }

    /// `thread/settings/update` handing the thread's approvals back to the user from Codex's reviewer, so that a switch
    /// to default asks again; nil when the user has them already, or the daemon doesn't say who does.
    public func askingUser(thread: String) -> CodexAppServer.JSON? {
        guard let reviewer = reviewer?.string, reviewer != "user" else { return nil }
        return .object(["threadId": .string(thread), "approvalsReviewer": .string("user")])
    }
}
