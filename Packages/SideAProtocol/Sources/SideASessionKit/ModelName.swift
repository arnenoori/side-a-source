import Foundation
import SideAProtocol

public enum ModelName {
    public static func provider(_ id: String?) -> AgentProvider {
        let id = (id ?? "").lowercased()
        return ["claude", "opus", "sonnet", "haiku", "fable"].contains(where: id.contains) ? .claude : .codex
    }
    public static func short(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "Other" }
        if id.hasPrefix("gpt-") {
            let parts = id.dropFirst(4).split(separator: "-").map(String.init)
            return "GPT-" + (parts.first ?? "") + parts.dropFirst().map { " " + $0.capitalized }.joined()
        }
        let parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init).filter { $0.count < 8 }
        guard let name = parts.first else { return id }
        let version = parts.dropFirst().joined(separator: ".")
        return name.capitalized + (version.isEmpty ? "" : " " + version)
    }
}
