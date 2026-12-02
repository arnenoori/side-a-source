import Foundation
import SideAProtocol

enum ModelName {
    /// Which agent produced a model id: Claude ids name Claude or a Claude family, anything else is Codex.
    static func provider(_ id: String?) -> AgentProvider {
        let id = (id ?? "").lowercased()
        return ["claude", "opus", "sonnet", "haiku", "fable"].contains(where: id.contains) ? .claude : .codex
    }
    /// "claude-opus-5-5-20260101" reads as "Opus 5.5".
    static func short(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "Other" }
        if id.hasPrefix("gpt-") {
            // "gpt-6.1-sol" reads as "GPT-6.1 Sol".
            let parts = id.dropFirst(4).split(separator: "-").map(String.init)
            return "GPT-" + (parts.first ?? "") + parts.dropFirst().map { " " + $0.capitalized }.joined()
        }
        let parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init).filter { $0.count < 8 }
        guard let name = parts.first else { return id }
        let version = parts.dropFirst().joined(separator: ".")
        return name.capitalized + (version.isEmpty ? "" : " " + version)
    }
}
