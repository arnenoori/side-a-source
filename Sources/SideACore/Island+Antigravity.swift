import Foundation

extension IslandRequest {
    static func antigravityAction(_ tool: String, _ input: [String: Any], mcp: [String: Any]?) -> IslandAction? {
        func text(_ keys: String...) -> String { keys.lazy.compactMap { input[$0] as? String }.first ?? "" }
        let path = text("path", "file_path", "FilePath", "TargetFile")
        switch tool {
        case "run_command": return .command(IslandInput(tool: tool, given: input).shell)
        case "write_file", "write_to_file": return .write(path: path, content: text("content", "CodeContent"))
        case "edit_file": return .edit(path: path, removed: text("old_string", "oldText"), added: text("new_string", "newText"))
        case "read_file": return .read(path: path)
        case "call_mcp_tool":
            let server = mcp?["name"] as? String ?? text("server", "server_name", "ServerName")
            let name = text("tool", "tool_name", "ToolName")
            let args = (input["arguments"] ?? input["Arguments"]) as? [String: Any] ?? input
            return .mcp(server: server.isEmpty ? "MCP" : server, tool: name.isEmpty ? tool : name, arguments: compact(args))
        case "browser_navigate": return .fetch(text("url", "Url"))
        case _ where tool.hasPrefix("browser_"): return .mcp(server: "Browser", tool: tool, arguments: compact(input))
        default: return nil
        }
    }
}
