import CryptoKit
import Foundation
import SideACore
import SideAProtocol
import SideARemoteKit

/// Per computer, local to this installation. Linking the same computer again starts with access off.
enum MCPAccess: String {
    case off, read, control

    static let localKey = "mcp.local"
    static func key(_ link: LinkedComputer) -> String { "mcp.link.\(link.id).\(link.linked.bitPattern)" }
    static func read(_ key: String, defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: key) ?? "") ?? .off
    }
}

/// The socket is available to other processes running as the user. Enforce the grant and the entire tool
/// contract here too, independently of what a stdio client chose to advertise.
@MainActor final class MCPBroker {
    struct Computer {
        let id: String
        let name: String
        let key: String
        let access: MCPAccess
        let host: MCPHost
    }

    let computers: () -> [Computer]
    init(computers: @escaping () -> [Computer]) { self.computers = computers }

    static func forApp(_ store: AccountStore) -> MCPBroker {
        MCPBroker { [weak store] in
            guard let store, !store.isDemo else { return [] }
            var hosts: [Computer] = []
            let access = MCPAccess.read(MCPAccess.localKey)
            if access != .off {
                hosts.append(Computer(id: "local", name: "This Mac", key: MCPAccess.localKey, access: access, host: .local(store)))
            }
            for link in store.remote.computers.all where link.id != "local" {
                let key = MCPAccess.key(link)
                let access = MCPAccess.read(key)
                guard access != .off, let peer = store.remote.computers.peer(link.id, me: store.remote.mac) else { continue }
                // An external grant names this particular link. Linking the same computer again must never restore it.
                hosts.append(Computer(id: "link-" + IDs.hashed(key), name: link.name, key: key, access: access, host: .linked(peer)))
            }
            return hosts
        }
    }

    private static let fields: [String: Set<String>] = [
        "sidea_computers": ["tool"],
        "sidea_projects": ["tool", "computer"],
        "sidea_sessions": ["tool", "computer"],
        "sidea_status": ["tool", "computer", "thread"],
        "sidea_start": ["tool", "computer", "project", "agent", "prompt", "requestId"],
        "sidea_send": ["tool", "computer", "thread", "sessionId", "text", "requestId"]
    ]
    private static let denied = ShellRefusal("Check MCP access for this computer in Side A Settings > Sessions.")
    private static let invalid = ShellRefusal("Check the tool name and its arguments.")

    func answer(_ line: String) async -> String {
        do {
            guard let args = try? JSONDecoder().decode([String: String].self, from: Data(line.utf8)),
                  let tool = args["tool"], Self.fields[tool] == Set(args.keys),
                  args.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else { throw Self.invalid }
            return try await call(tool, args)
        } catch let refusal as ShellRefusal {
            return Self.json(["error": refusal.sentence])
        } catch {
            return Self.json(["error": "Side A couldn't reach that computer. Check the connection and session status."])
        }
    }

    private static func json(_ result: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]),
              data.count < 1_000_000 else { return #"{"error":"Side A could not return that result."}"# }
        return String(decoding: data, as: UTF8.self)
    }

    private func allowed(_ id: String, write: Bool, key: String? = nil) throws -> Computer {
        let matches = computers().filter { $0.id == id }
        guard matches.count == 1, let computer = matches.first, computer.access != .off,
              !write || computer.access == .control, key == nil || computer.key == key else { throw Self.denied }
        return computer
    }

    private func call(_ tool: String, _ args: [String: String]) async throws -> String {
        guard let id = args["computer"] else {
            let list = computers().filter { $0.access != .off }.map { ["computer": $0.id, "name": $0.name, "access": $0.access.rawValue] }
            guard !list.isEmpty else { throw Self.denied }
            return Self.json(["result": ["computers": list]])
        }
        let computer = try allowed(id, write: args["requestId"] != nil)
        if let request = args["requestId"] {
            guard let uuid = UUID(uuidString: request) else { throw Self.invalid }
            return try await write(computer, args, uuid.uuidString.lowercased())
        }
        let result: [String: Any]
        if tool == "sidea_projects" {
            let projects = try await computer.host.projects()
            result = ["projects": projects.map { ["project": $0.path, "name": $0.name] }]
        } else {
            let rows = try await computer.host.sessions().sessions
            if let thread = args["thread"] {
                result = Self.progress(try Self.find(thread, in: rows))
            } else {
                result = ["sessions": rows.filter { Self.visible($0) }.map { Self.progress($0) }]
            }
        }
        _ = try allowed(id, write: false, key: computer.key)
        return Self.json(["result": result])
    }

    private static func visible(_ row: RemoteSession) -> Bool {
        row.hosted != nil && !row.headless && (row.agent == .claude || row.agent == .codex)
    }

    private static func find(_ thread: String, in rows: [RemoteSession]) throws -> RemoteSession {
        let matches = rows.filter { $0.hosted == thread }
        guard matches.count == 1, let row = matches.first, visible(row) else {
            throw ShellRefusal("No unique live thread yet. Check sidea_sessions before retrying.")
        }
        return row
    }

    private static func progress(_ row: RemoteSession) -> [String: Any] {
        var info: [String: Any] = ["sessionId": row.id, "agent": row.agent.rawValue, "status": row.status.rawValue,
                                   "openRequests": row.openRequests.count, "project": row.project]
        info["thread"] = row.hosted
        info["mode"] = row.settings?.mode?.rawValue
        info["step"] = row.step.map { String(Redact.secrets($0).prefix(320)) }
        info["checkpoint"] = row.checkpoint.map { String(Redact.secrets($0).prefix(160)) }
        return info
    }

    // Remember results across stdio reconnects, including uncertain deliveries. Never retain the prompt.
    private struct Receipt {
        let digest: SHA256.Digest
        var answer: String?
    }
    private var receipts: [String: Receipt] = [:]
    private var completed: [String] = []

    private func write(_ computer: Computer, _ args: [String: String], _ key: String) async throws -> String {
        let digest = SHA256.hash(data: try JSONSerialization.data(withJSONObject: [computer.key, args], options: [.sortedKeys]))
        if let prior = receipts[key] {
            guard prior.digest == digest else { throw ShellRefusal("That requestId was used for different work.") }
            guard let answer = prior.answer else { throw ShellRefusal("Still in progress. Check again with the same requestId.") }
            return answer
        }
        guard receipts.count - completed.count < 8 else { throw ShellRefusal("Side A is busy. Try again shortly.") }
        receipts[key] = Receipt(digest: digest)
        let answer: String
        do {
            let result = try await dispatch(computer, args, key)
            answer = Self.json(["result": result])
        } catch let refusal as ShellRefusal {
            receipts[key] = nil
            throw refusal
        } catch {
            answer = Self.json(["error": "Side A couldn't confirm delivery. Check sidea_sessions and the session before starting new work."])
        }
        receipts[key]?.answer = answer
        completed.append(key)
        if completed.count > 512 { receipts[completed.removeFirst()] = nil }
        return answer
    }

    private func dispatch(_ computer: Computer, _ args: [String: String], _ key: String) async throws -> [String: String] {
        guard let text = args["prompt"] ?? args["text"], text.count <= SessionCommands.maxReply,
              Hosting.clean(text) == text, let lead = ConfirmPolicy.lead(text), lead != "!", lead != "/" else {
            throw ShellRefusal("Send plain text without shell escapes, slash commands or control characters.")
        }
        if let project = args["project"] {
            guard let agent = args["agent"].flatMap(AgentProvider.init(rawValue:)), agent == .claude || agent == .codex,
                  lead != "-", Hosting.promptRefusal(text) == nil else { throw Self.invalid }
            let start = StartHosted(cwd: project, agent: agent, prompt: text, permissionMode: .default)
            guard ConfirmPolicy.start(start) == .unlock,
                  try await computer.host.projects().contains(where: { $0.path.utf8.elementsEqual(project.utf8) }) else {
                throw ShellRefusal("Choose an exact project path from sidea_projects.")
            }
            let current = try allowed(computer.id, write: true, key: computer.key)
            let name = try await current.host.start(start, key)
            return ["thread": name, "computer": computer.id]
        }
        guard let thread = args["thread"], let id = args["sessionId"], IDs.safe(id) else { throw Self.invalid }
        let list = try await computer.host.sessions()
        let rows = list.sessions
        let row = try Self.find(thread, in: rows)
        let finished = list.finished.first { $0.sessionID == id }
        let reply = RemoteReply(text: text, turnID: finished?.turnID, submit: .steer)
        guard row.id == id, rows.filter({ $0.id == id || $0.conversationID == id }).count == 1,
              row.abilities.contains(.type), row.openRequests.isEmpty, row.waitingFor == nil,
              [.working, .idle, .finished].contains(row.status), ConfirmPolicy.reply(reply, sessionMode: row.settings?.mode) == .unlock else {
            throw ShellRefusal("Check the current session ID, permission mode and pending requests in Side A before sending.")
        }
        let current = try allowed(computer.id, write: true, key: computer.key)
        let result = try await current.host.send(id, reply, key)
        return ["thread": thread, "sessionId": result.sessionID, "delivery": result.delivery.rawValue]
    }
}
