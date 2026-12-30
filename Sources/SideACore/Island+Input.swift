import Foundation

/// A tool's input as it arrived, read for what its card has to say and what it could reach.
struct IslandInput {
    let tool: String
    let given: [String: Any]

    static let leavesSandbox = "Runs outside the sandbox"
    static let unreadable = "Side A can't read this command"

    /// The names tools have for the same thing, best first.
    static let commandKeys = ["command", "cmd", "CommandLine", "commandLine", "shell_command", "shellCommand"]
    static let pathKeys = ["file_path", "notebook_path", "path", "FilePath", "TargetFile"]
    private static let folderKeys = ["workdir", "Cwd", "cwd"]

    var leavesSandbox: Bool { given["dangerouslyDisableSandbox"].map(Self.on) ?? false }

    /// Where its command runs, when it says so itself.
    var folder: String? { Self.folderKeys.lazy.compactMap { given[$0] as? String }.first { !$0.isEmpty } }

    private static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    }

    /// Whatever isn't plainly off counts as on.
    private static func on(_ value: Any) -> Bool { !["false", "null", "0", #""""#, #""false""#, #""0""#, "[]", "{}"].contains(json(value).lowercased()) }

    // MARK: - Commands

    /// A command as it will run. Codex hands over argv, usually ["bash", "-lc", "<script>"]: the script is the command only
    /// when the program is a shell, by its bare name or from a system folder.
    static func command(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        guard let words = value as? [String], let program = words.first else { return nil }
        let folder = (program as NSString).deletingLastPathComponent
        if words.count == 3, ShellWords.shells.contains((program as NSString).lastPathComponent),
           ["", "/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"].contains(folder),
           words[1].range(of: "^-[a-z]*c$", options: .regularExpression) != nil { return words[2] }
        return words.map(quoted).joined(separator: " ")
    }

    /// A word of argv as a shell would take it, so two words never read as three.
    static func quoted(_ word: String) -> String {
        guard word.isEmpty || word.range(of: "[^A-Za-z0-9_@%+=:,./~^-]", options: .regularExpression) != nil else { return word }
        return "'" + word.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Every command it names, once each.
    private var named: [String] {
        Self.commandKeys.compactMap { Self.command(given[$0]) }.reduce(into: []) { if !$1.isEmpty, !$0.contains($1) { $0.append($1) } }
    }

    /// It names no command at all, as against one that can't be read: `{"command": ["rm", 5]}`.
    var nothingToRun: Bool { !Self.commandKeys.contains { given[$0].map(Self.on) ?? false } }

    /// A shell tool's command, whichever name it came by.
    var shell: String { named.joined(separator: "\n") }

    /// What a tool without a card of its own runs: Monitor, PowerShell, an MCP server's shell.
    var commands: [String] {
        var found = named + (given["commands"] as? [String] ?? [])
        // `{"command": "rm", "args": ["-rf", "x"]}`: the words are already apart, so each stays one.
        if let first = found.first, let args = (given["args"] ?? given["arguments"]) as? [String] { found.append(([first] + args.map(Self.quoted)).joined(separator: " ")) }
        return found
    }

    /// A script in a language its key doesn't name.
    var script: String? { given["script"] as? String }
    var code: String? { given["code"] as? String }

    // MARK: - Files

    /// Their texts are prose for another agent or a search, not files.
    static let namesNoFiles: Set<String> = ["Agent", "Task", "WebSearch", "Skill", "TodoWrite", "TaskCreate", "TaskUpdate", "SendMessage"]

    /// Every path a file tool's input gives it, not only the one its card shows.
    var filePaths: [String] { Self.pathKeys.compactMap { given[$0] as? String }.filter { !$0.isEmpty } }

    /// The files and folders a tool without a card of its own is pointed at, going by what their keys are called.
    var paths: [String] {
        guard !Self.namesNoFiles.contains(tool) else { return [] }
        func names(_ key: String) -> Bool {
            let key = key.lowercased().replacingOccurrences(of: "profile", with: "")
            return ["path", "file", "dir", "folder", "source", "destination", "target"].contains(where: key.contains)
        }
        func found(_ value: Any, _ named: Bool) -> [String] {
            switch value {
            case let text as String: named && text.utf8.count < 1024 && !text.contains(where: \.isNewline) ? [text] : []
            case let list as [Any]: list.flatMap { found($0, named) }
            case let object as [String: Any]: object.flatMap { found($0.value, named || names($0.key)) }
            default: []
            }
        }
        return found(given, false)
    }

    /// Whether a tool known only by name just looks at what it is given. `read_file` does; `readAndReplace` doesn't.
    static func onlyReads(_ name: String) -> Bool {
        let words = Set(name.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1_$2", options: .regularExpression).lowercased().split { !$0.isLetter }.map(String.init))
        guard words.isDisjoint(with: ["write", "edit", "create", "delete", "remove", "move", "rename", "update", "replace", "append", "patch", "put", "set", "save", "copy", "insert"]) else { return false }
        return !words.isDisjoint(with: ["read", "get", "list", "search", "find", "view", "stat", "info", "fetch", "grep", "glob", "show", "describe", "query", "cat", "open", "tree", "directory"])
    }

    // MARK: - Searches

    /// What a search looks through: a Grep's `glob` in its `path`, or the folder a Glob starts from.
    var place: String {
        let path = given["path"] as? String ?? "", glob = tool == "Grep" ? given["glob"] as? String ?? "" : ""
        return path.isEmpty || glob.isEmpty ? path + glob : path + (path.hasSuffix("/") ? "" : "/") + glob
    }

    /// Whether the names a search matches are those of secrets.
    var reach: GlobReach {
        switch tool {
        case "Grep": GlobReach(given["glob"] as? String ?? "")
        case "Glob": GlobReach(given["pattern"] as? String ?? "")
        default: .ordinary
        }
    }

    // MARK: - What the card adds

    /// Keys that change nothing a person decides on: how long to wait, how much to print, which lines to show, and the
    /// agent's own words about the call, never shown as a fact about it.
    private static let quiet: Set<String> = [
        "description", "timeout", "timeout_ms", "yield_time_ms", "max_output_tokens", "tty", "offset", "limit", "pages",
        "output_mode", "type", "multiline", "head_limit", "context", "-A", "-B", "-C", "-i", "-n", "-o", "planFilePath",
        "WaitMsBeforeAsync", "SafeToAutoRun", "StartLine", "EndLine", "toolAction", "toolSummary", "Description", "Instruction", "Complexity",
    ]

    /// A line for each thing the input asks for that the card's own text (`action`) doesn't show.
    func notes(_ action: IslandAction, cwd: String?) -> [String] {
        var rest = given.filter { !Self.quiet.contains($0.key) }, notes: [String] = []
        func take(_ keys: String...) { if let key = keys.first(where: { rest[$0] is String }) { rest[key] = nil } }
        func flag(_ key: String, _ note: String) { if let value = rest.removeValue(forKey: key), Self.on(value) { notes.append(note) } }
        switch action {
        // The whole input is on the card, or goes back with the answer.
        case .question, .other: return []
        case .mcp:
            guard tool == "call_mcp_tool", let arguments = ["arguments", "Arguments"].first(where: { given[$0] is [String: Any] }) else { return [] }
            rest[arguments] = nil
            take("server", "server_name", "ServerName")
            take("tool", "tool_name", "ToolName")
        case .command(let text):
            flag("dangerouslyDisableSandbox", Self.leavesSandbox)
            flag("run_in_background", "Keeps running in the background")
            if !text.isEmpty { for key in Self.commandKeys where Self.command(rest[key]) != nil { rest[key] = nil } }
            if let folder {
                for key in Self.folderKeys where rest[key] as? String == folder { rest[key] = nil }
                if folder != cwd { notes.append("Runs in \(folder)") }
            }
        case .edit:
            take("file_path", "notebook_path", "path", "FilePath", "TargetFile")
            for keys in [["old_string", "oldText"], ["new_string", "newText", "new_source"]] { if let key = keys.first(where: { rest[$0] is String }) { rest[key] = nil } }
            if let edits = rest["edits"] as? [[String: Any]] {
                rest["edits"] = nil
                if edits.contains(where: { $0["replace_all"].map(Self.on) ?? false }) { rest["replace_all"] = true }
            }
            flag("replace_all", "Replaces every match in the file")
            if tool == "NotebookEdit" { notes.append(cell(&rest)) }
        case .write:
            take("file_path", "path", "FilePath", "TargetFile")
            take("content", "CodeContent")
        case .patch: take("command", "patch", "input")
        case .read: take("file_path", "path", "FilePath", "TargetFile")
        case .fetch:
            take("url", "Url")
            if let asked = rest["prompt"] as? String { rest["prompt"] = nil; notes += asked.isEmpty ? [] : ["Looks for: \(asked)"] }
        case .search: for key in tool == "WebSearch" ? ["query"] : ["pattern", "path", "glob"] where rest[key] is String { rest[key] = nil }
        case .plan:
            rest["plan"] = nil
            if let prompts = rest["allowedPrompts"] as? [[String: Any]], prompts.allSatisfy({ $0["prompt"] is String }) {
                rest["allowedPrompts"] = nil
                notes += prompts.map { "Also allows \($0["tool"] as? String ?? "Bash"): \($0["prompt"] as? String ?? "")" }
            }
        }
        notes += rest.filter { Self.on($0.value) }.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value as? String ?? Self.json($0.value))" }
        return notes.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ⏎ ") }
    }

    private func cell(_ rest: inout [String: Any]) -> String {
        let mode = rest.removeValue(forKey: "edit_mode") as? String ?? "replace", kind = rest.removeValue(forKey: "cell_type") as? String ?? "code"
        let id = rest.removeValue(forKey: "cell_id").map { $0 as? String ?? Self.json($0) }
        return switch mode {
        case "delete": "Deletes cell \(id ?? "?")"
        case "insert": "Adds a \(kind) cell \(id.map { "after \($0)" } ?? "at the top")"
        default: "Replaces cell \(id ?? "?")"
        }
    }
}

/// Which files a Grep's `glob` lets it read, or a Glob lists. ripgrep reads a file its glob names even when .gitignore
/// leaves it out, so `*` reaches a `.env` too.
enum GlobReach: Comparable {
    case ordinary, everything, secrets

    private static let secretNames = [
        ".env", ".env.local", ".env.production", "config/prod.env", ".ssh/id_rsa", ".ssh/id_ed25519", ".ssh/config", ".aws/credentials", ".aws/config", ".gnupg/secring.gpg",
        ".netrc", ".npmrc", ".pypirc", ".pgpass", ".git-credentials", ".kube/config", ".docker/config.json", "credentials.json", "service-account.json", "auth.json",
        "certs/server.pem", "server.key", "server.p12", "prod.tfvars", "secrets.yml",
    ]
    private static let otherNames = [
        "index.ts", "src/main.swift", "app/main.py", "README.md", "notes/guide.md", "package.json", "app/config.json", "docker-compose.yml", "config/settings.yml",
        "styles.css", "Makefile", ".gitignore", ".eslintrc", ".github/workflows/ci.yml",
    ]

    init(_ globs: String) {
        guard !globs.isEmpty else { self = .ordinary; return }
        guard globs.utf8.count <= 300, let pieces = Self.split(globs) else { self = .everything; return }
        var reach: GlobReach = .ordinary
        for piece in pieces {
            if let expanded = Self.expand(piece) {
                for item in expanded where !item.isEmpty {
                    reach = max(reach, Self.reach(of: item))
                    if reach == .secrets { self = .secrets; return }
                }
            } else {
                let namesSecret = piece.split { "{},".contains($0) || $0.isWhitespace }.contains { IslandRisk.kinds(of: String($0)).contains(.credentials) }
                reach = max(reach, namesSecret ? .secrets : .everything)
                if reach == .secrets { self = .secrets; return }
            }
        }
        self = reach
    }

    private static func reach(of piece: String) -> GlobReach {
        if IslandRisk.kinds(of: piece).contains(.credentials) { return .secrets }
        guard let pattern = regex(piece) else { return .everything }
        func matched(_ names: [String]) -> Bool {
            names.contains { pattern.firstMatch(in: $0, range: NSRange(location: 0, length: $0.utf16.count)) != nil }
        }
        guard matched(secretNames) else { return .ordinary }
        return matched(otherNames) ? .everything : .secrets
    }

    /// `*.ts, .env` is two globs, `*.{ts,tsx}` one. One that starts with `!` only leaves files out. Nil when braces don't balance.
    private static func split(_ globs: String) -> [String]? {
        var pieces = [""], depth = 0
        for character in globs {
            if character == "{" { depth += 1 } else if character == "}" { depth -= 1; if depth < 0 { return nil } }
            if depth == 0, character == "," || character.isWhitespace { pieces.append("") } else { pieces[pieces.count - 1].append(character) }
        }
        return depth == 0 ? pieces.filter { !$0.isEmpty && !$0.hasPrefix("!") } : nil
    }

    /// Expands `{a,b}` alternatives (including nested or multiple groups), returning nil if expansion exceeds `limit`.
    private static func expand(_ glob: String, limit: Int = 64) -> [String]? {
        guard let open = glob.firstIndex(of: "{") else { return [glob] }
        var depth = 0, parts: [String] = [""], index = glob.index(after: open), close: String.Index?
        while index < glob.endIndex {
            let character = glob[index]
            if character == "{" { depth += 1; parts[parts.count - 1].append(character) }
            else if character == "}" {
                if depth == 0 { close = index; break }
                depth -= 1; parts[parts.count - 1].append(character)
            } else if character == ",", depth == 0 { parts.append("") }
            else { parts[parts.count - 1].append(character) }
            index = glob.index(after: index)
        }
        guard let close else { return nil }
        let prefix = String(glob[..<open])
        guard let tails = expand(String(glob[glob.index(after: close)...]), limit: limit) else { return nil }
        var out: [String] = []
        for part in parts {
            guard let choices = expand(part, limit: limit) else { return nil }
            for choice in choices {
                for tail in tails {
                    guard out.count < limit else { return nil }
                    out.append(prefix + choice + tail)
                }
            }
        }
        return out
    }

    private static func regex(_ glob: String) -> NSRegularExpression? {
        var out = "", rest = Substring(glob), depth = 0, stars = 0
        while rest.hasPrefix("./") || rest.hasPrefix("/") { rest = rest.dropFirst(rest.hasPrefix("/") ? 1 : 2) }
        while let character = rest.popFirst() {
            switch character {
            case "*":
                let deep = rest.hasPrefix("*")
                rest = rest.drop { $0 == "*" }
                // Each one multiplies the places the expression tries.
                stars += 1
                guard stars <= 6 else { return nil }
                if deep, rest.hasPrefix("/") { rest.removeFirst(); out += "(?:.*/)?" } else { out += deep ? ".*" : "[^/]*" }
            case "?": out += "[^/]"
            case "[":
                guard let end = rest.dropFirst().firstIndex(of: "]") else { return nil }
                let inside = rest[..<end].replacingOccurrences(of: "\\", with: "\\\\")
                out += "[" + (inside.hasPrefix("!") ? "^" + inside.dropFirst() : inside) + "]"
                rest = rest[rest.index(after: end)...]
            case "{": out += "(?:"; depth += 1
            case "}" where depth > 0: out += ")"; depth -= 1
            case "," where depth > 0: out += "|"
            case "\\": if let next = rest.popFirst() { out += NSRegularExpression.escapedPattern(for: String(next)) }
            default: out += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        return try? NSRegularExpression(pattern: "^(?:.*/)?(?:\(out))(?:/.*)?$", options: .caseInsensitive)
    }
}
