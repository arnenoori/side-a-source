import Foundation

/// What Mad Max still stops. Each starts on, one a later version adds included.
public enum MadMaxGuard: String, Codable, CaseIterable, Sendable {
    case deleting, history, system, credentials, agentSettings, unreadable

    public var title: String {
        switch self {
        case .deleting: "Deleting folders (rm -rf)"
        case .history: "Rewriting git history or discarding work"
        case .system: "Disks, sudo and shutting down"
        case .credentials: "Credentials files"
        case .agentSettings: "Agent settings and things that run later"
        case .unreadable: "Commands Side A can't read"
        }
    }

    /// For the agent: what was refused, after "Side A blocked this because it".
    var refusal: String {
        switch self {
        case .deleting: "deletes files or folders in bulk"
        case .history: "rewrites git history or throws work away"
        case .system: "changes disks, runs as administrator or stops the system"
        case .credentials: "touches a credentials file"
        case .agentSettings: "changes agent settings or something that runs by itself later"
        case .unreadable: "hides what it runs"
        }
    }

    static let stopsServices = "Stops the system or its services"

    /// The guard for one of `IslandRisk`'s reasons. Nil for what no guard covers: one deleted file, a publish, a database.
    init?(reason: String) {
        switch reason {
        case "Deletes files and folders", "Deletes many files at once", "Deletes files as it copies", "Deletes files from inline code": self = .deleting
        case "Force-pushes over remote history", "Throws away uncommitted work": self = .history
        case "Runs as administrator", "Writes to a disk", Self.stopsServices: self = .system
        case "Reads or removes system secrets": self = .credentials
        case "Schedules something to run later": self = .agentSettings
        case "Runs a script straight from the internet": self = .unreadable
        default: return nil
        }
    }

    /// Agent settings, what runs later, and Side A's own files, where Mad Max and its guards are kept.
    static func settings(_ path: String) -> Bool {
        let kinds = IslandRisk.kinds(of: path)
        return path.hasSuffix("/.gitconfig") || path == ".mcp.json" || path.hasSuffix("/.mcp.json") || kinds.contains(.agentSettings) || kinds.contains(.runsLater) || path.contains("/Application Support/SideA/") || path.hasSuffix("/Application Support/SideA")
    }

    /// A folder that settings or hooks are copied into, or moved away with.
    static func settingsFolder(_ path: String) -> Bool {
        path.range(of: #"(^|/)\.(claude|codex|gemini)(/hooks)?/?$"#, options: .regularExpression) != nil
    }
}

/// What stopped a call: a guard, or a line of the user's own.
public enum MadMaxHit: Equatable, Sendable {
    case guarded(MadMaxGuard), pattern(String)

    public var title: String {
        switch self {
        case .guarded(let kind): kind.title
        case .pattern(let line): line
        }
    }

    /// Why, for the CLI's own prompt.
    public var reason: String {
        switch self {
        case .guarded(let kind): "Side A's Mad Max guard: this \(kind.refusal)."
        case .pattern(let line): "Side A's Mad Max guard: this matches \"\(line)\"."
        }
    }

    /// The denial the agent reads. It has to be enough to go on with, since nobody is there to ask.
    public var message: String {
        let why = switch self {
        case .guarded(let kind): kind.refusal
        case .pattern(let line): "matches \"\(line)\", which the user doesn't allow"
        }
        let next = self == .guarded(.unreadable) ? "Write out the commands it would run and run those instead."
            : "Don't try the same thing another way. Do the work without it, or tell the user what you need and why."
        return "Side A blocked this because it \(why). \(next)"
    }
}

/// Mad Max: every permission request is accepted at once, except what a guard stops. A guard reads the call before it
/// runs and is a seat belt, not a sandbox: a script the agent writes and then runs is not read.
public struct MadMax: Codable, Equatable, Sendable {
    public enum Guarded: String, Codable, Sendable { case block, ask }

    public enum Verdict: Equatable, Sendable {
        case accept
        /// A question or a plan: the user's to answer.
        case theirs
        case block(MadMaxHit)
        /// Shown as any request is.
        case ask(MadMaxHit)
    }

    /// Never saved: Side A opens with Mad Max off, so no file can turn it on, and a restart always turns it off.
    public var on = false
    /// The guards the user turned off, so one added later starts on.
    public var off: Set<MadMaxGuard> = []
    /// The user's own lines, as typed.
    public var patterns = ""
    public var guarded: Guarded = .block

    public init(on: Bool = false, off: Set<MadMaxGuard> = [], patterns: String = "", guarded: Guarded = .block) {
        self.on = on; self.off = off; self.patterns = patterns; self.guarded = guarded
    }

    private enum CodingKeys: String, CodingKey { case off, patterns, guarded }

    /// Whatever can't be read is as it starts: a file from another version never turns a guard off by accident.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        off = Set(((try? values.decode([String].self, forKey: .off)) ?? []).compactMap(MadMaxGuard.init(rawValue:)))
        patterns = (try? values.decode(String.self, forKey: .patterns)) ?? ""
        guarded = (try? values.decode(String.self, forKey: .guarded)).flatMap(Guarded.init(rawValue:)) ?? .block
    }

    public subscript(_ kind: MadMaxGuard) -> Bool {
        get { !off.contains(kind) }
        set { if newValue { off.remove(kind) } else { off.insert(kind) } }
    }

    /// What becomes of a request while Mad Max is on.
    public func verdict(for request: IslandRequest) -> Verdict {
        switch request.action {
        case .question, .plan: return .theirs
        // A change that came without its files, as Codex's daemon can send it: nobody can say what it touches.
        case .patch(let files, _) where files.isEmpty: return .theirs
        default: break
        }
        guard let hit = hit(for: request) else { return .accept }
        // Only Claude Code can be made to ask. Codex may never raise a request for the call, and Antigravity gives up on one
        // after 30 seconds and runs it.
        return guarded == .ask && request.agent == .claude ? .ask(hit) : .block(hit)
    }

    /// What Mad Max answers a request with, and what stopped it; nil while it is off and for what is shown as ever. Only a
    /// plain allow or a deny: never a rule kept for next time, nor a change of the session's mode. `IslandRequest.accepts`
    /// is about the user's own answers and stays as it is.
    public func answer(to request: IslandRequest) -> (IslandAnswer, MadMaxHit?)? {
        guard on else { return nil }
        // Codex asks to reach the network with a request that names no command.
        if request.agent == .codex, case .command(let command) = request.action, command.isEmpty { return nil }
        return switch verdict(for: request) {
        case .accept: (.allow, nil)
        case .block(let hit): (.deny(hit.message), hit)
        case .ask, .theirs: nil
        }
    }

    func hit(for request: IslandRequest) -> MadMaxHit? {
        let (guards, texts) = Self.read(request)
        if let kind = MadMaxGuard.allCases.first(where: { self[$0] && guards.contains($0) }) { return .guarded(kind) }
        return patternLines.first { line in Self.matcher(line).map { matcher in texts.contains { matcher.matches($0) } } ?? false }.map(MadMaxHit.pattern)
    }

    // MARK: - Reading a request

    /// The guards a request is under, and the texts a pattern is matched against.
    private static func read(_ request: IslandRequest) -> (Set<MadMaxGuard>, [String]) {
        var guards: Set<MadMaxGuard> = []
        var texts = [request.tool]
        func file(_ path: String, written: Bool) {
            texts.append(path)
            for place in [path, IslandRisk.destination(path, cwd: request.cwd)] {
                if IslandRisk.kinds(of: place).contains(.credentials) { guards.insert(.credentials) }
                if written, MadMaxGuard.settings(place) { guards.insert(.agentSettings) }
            }
        }
        switch request.action {
        case .edit(let path, _, _) where !path.isEmpty, .write(let path, _) where !path.isEmpty: file(path, written: true)
        case .patch(let files, _): for path in files { file(path, written: true) }
        case .read(let path) where !path.isEmpty: file(path, written: false)
        // A file tool whose path goes by a name of its own: any of its texts may be it.
        case .edit, .write: for text in strings(input(request)) where isPath(text) { file(text, written: true) }
        case .read: for text in strings(input(request)) where isPath(text) { file(text, written: false) }
        case .search(let text):
            texts.append(text)
            if request.risk == .destructive { guards.insert(.credentials) }
        case .fetch(let url): texts.append(url)
        case .mcp, .other:
            let given = strings(input(request))
            if case .mcp(let server, let tool, _) = request.action { texts.append("\(server) \(tool)") }
            texts += given
            if !Self.namesNoFiles.contains(request.tool) { for text in given where isPath(text) { file(text, written: !onlyReads(request)) } }
        case .command, .question, .plan: break
        }
        for command in commands(request) {
            let judged = GuardedCommand(command, cwd: request.cwd)
            guards.formUnion(judged.guards)
            texts += [command] + judged.texts
        }
        return (guards, texts)
    }

    /// The shell commands a request runs: its own, or what a tool without a card of its own (Monitor, PowerShell, an MCP
    /// server's shell) takes as its command.
    private static func commands(_ request: IslandRequest) -> [String] {
        switch request.action {
        case .command(let command) where !command.isEmpty: return [command]
        case .command, .mcp, .other: break
        default: return []
        }
        let input = input(request)
        var found = ["command", "cmd", "script", "shell_command", "shellCommand", "commandLine", "CommandLine"].compactMap { key -> String? in
            (input[key] as? [String])?.joined(separator: " ") ?? input[key] as? String
        }
        found += input["commands"] as? [String] ?? []
        // `{"command": "rm", "args": ["-rf", "x"]}`: the words are already apart, so each stays one.
        if let first = found.first, let args = (input["args"] ?? input["arguments"]) as? [String] {
            found.append(([first] + args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }).joined(separator: " "))
        }
        // A shell call with nothing to read is judged as one that can't be read.
        if found.isEmpty, case .command = request.action { return ["$"] }
        return found
    }

    /// Their texts are prose for another agent or a search, not files.
    private static let namesNoFiles: Set<String> = ["Agent", "Task", "WebSearch", "Skill", "TodoWrite", "TaskCreate", "TaskUpdate", "SendMessage"]

    /// Whether a tool this knows only by name just looks at what it is given. `read_file` does; `readAndReplace` doesn't.
    private static func onlyReads(_ request: IslandRequest) -> Bool {
        var name = request.tool
        if case .mcp(_, let tool, _) = request.action { name = tool }
        let words = Set(name.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1_$2", options: .regularExpression).lowercased().split { !$0.isLetter }.map(String.init))
        guard words.isDisjoint(with: ["write", "edit", "create", "delete", "remove", "move", "rename", "update", "replace", "append", "patch", "put", "set", "save", "copy", "insert"]) else { return false }
        return !words.isDisjoint(with: ["read", "get", "list", "search", "find", "view", "stat", "info", "fetch", "grep", "glob", "show", "describe", "query", "cat", "open", "tree", "directory"])
    }

    private static func input(_ request: IslandRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: request.input)) as? [String: Any] ?? [:]
    }

    /// Every text in a tool's arguments, however deep.
    private static func strings(_ value: Any) -> [String] {
        switch value {
        case let text as String: [text]
        case let list as [Any]: list.flatMap(strings)
        case let object as [String: Any]: object.values.flatMap(strings)
        default: []
        }
    }

    private static func isPath(_ text: String) -> Bool { text.utf8.count < 1024 && !text.contains(where: \.isNewline) }

    // MARK: - The user's own lines

    public static let patternLimit = 100

    public var patternLines: [String] { Array(typedLines.filter(Self.usable).prefix(Self.patternLimit)) }

    /// The first line that guards nothing: too long, past the last one read, or nothing but stars. Settings says so.
    public var unusedPattern: String? { typedLines.first { !Self.usable($0) } ?? typedLines.dropFirst(Self.patternLimit).first }

    private var typedLines: [String] {
        patterns.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func usable(_ line: String) -> Bool { line.count <= 200 && line.contains { $0 != "*" && !$0.isWhitespace } }

    /// A line's parts between its stars, each found after the one before it. One expression for them all would try every
    /// place on a long line for every star.
    struct Matcher {
        let parts: [NSRegularExpression]

        func matches(_ text: String) -> Bool {
            let whole = text as NSString
            func find(_ part: NSRegularExpression, _ from: Int, _ to: Int) -> NSRange? {
                part.firstMatch(in: text, options: .withTransparentBounds, range: NSRange(location: from, length: to - from))?.range
            }
            var from = 0
            while from <= whole.length, let first = find(parts[0], from, whole.length) {
                var at = NSMaxRange(first)
                let newline = whole.range(of: "\n", options: .literal, range: NSRange(location: at, length: whole.length - at))
                let end = newline.location == NSNotFound ? whole.length : newline.location
                let all = parts.dropFirst().allSatisfy { part in
                    guard let next = find(part, at, end) else { return false }
                    at = NSMaxRange(next)
                    return true
                }
                if all { return true }
                from = end + 1
            }
            return false
        }
    }

    /// `*` stands for anything on the line, a space for any run of spaces, and letters match whole words in either case,
    /// so `rm` is not found in `npm run format`.
    static func matcher(_ line: String) -> Matcher? {
        guard line.contains(where: { $0 != "*" && !$0.isWhitespace }) else { return nil }
        let pieces = line.split(separator: "*")
        let word = { (character: Character?) in character.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false }
        let parts = pieces.indices.compactMap { index -> NSRegularExpression? in
            let text = NSRegularExpression.escapedPattern(for: String(pieces[index])).replacingOccurrences(of: #"\s+"#, with: #"\\s+"#, options: .regularExpression)
            let starts = index == pieces.startIndex && word(line.first), ends = index == pieces.endIndex - 1 && word(line.last)
            return try? NSRegularExpression(pattern: (starts ? #"(?<![\w])"# : "") + text + (ends ? #"(?![\w])"# : ""), options: .caseInsensitive)
        }
        return parts.count == pieces.count ? Matcher(parts: parts) : nil
    }
}

/// The hook's question before every tool call while Mad Max is on: is this one guarded? In a session that skips
/// permissions no request may ever come. It is answered at once and never makes a card.
public struct MadMaxCheck: Sendable {
    public let request: IslandRequest

    public init?(message data: Data) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], message["check"] as? Bool == true,
              let request = IslandRequest(message: data) else { return nil }
        self.request = request
    }

    /// `pass` says nothing about the call: the CLI's own rules decide it, and a request it raises is accepted then.
    public static func line(_ verdict: MadMax.Verdict) -> Data {
        let object: [String: Any] = switch verdict {
        case .accept, .theirs: ["behavior": "pass"]
        case .block(let hit): ["behavior": "deny", "message": hit.message]
        case .ask(let hit): ["behavior": "ask", "message": hit.reason]
        }
        return ((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)) + Data("\n".utf8)
    }
}

/// What Mad Max answered lately, newest first. Kept in memory only, with anything shaped like a secret taken out.
public struct MadMaxLog: Sendable, Equatable {
    public struct Entry: Sendable, Equatable, Identifiable {
        public let id = UUID()
        public let at: Date
        public let session: String
        public let text: String
        /// What stopped it; nil when it was accepted.
        public let blocked: String?

        public static func == (one: Entry, other: Entry) -> Bool { one.id == other.id }
    }

    public static let limit = 50
    public private(set) var entries: [Entry] = []

    public init() {}

    public mutating func add(_ request: IslandRequest, session: String, blocked hit: MadMaxHit? = nil, at: Date = Date()) {
        let detail = String(request.detail.prefix(4000)), what = detail.isEmpty ? request.headline : detail
        let text = Redact.secrets(what).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // A session's title can be its first prompt, and a line of the user's own can hold anything.
        entries.insert(Entry(at: at, session: Redact.secrets(session), text: String(text.prefix(200)), blocked: hit.map { Redact.secrets($0.title) }), at: 0)
        entries.removeLast(max(0, entries.count - Self.limit))
    }
}

/// Where Mad Max is kept: its settings, and the file whose being there has the hooks check each call.
public struct MadMaxFiles: Sendable {
    public let settings: URL, gate: URL

    public init(root: URL) {
        settings = root.appendingPathComponent("mad-max.json")
        // `mad_max_gate` in the bridge, `MAD_MAX` in the hook.
        gate = root.appendingPathComponent("runtime/mad-max")
    }

    /// As it starts when there is no file, or none that can be read.
    public func read() -> MadMax { (try? PrivateFile.read(MadMax.self, from: settings)) ?? MadMax() }

    public func save(_ mode: MadMax) throws { try PrivateFile.write(mode, to: settings) }

    /// Only while Side A listens: the hooks take a file nobody answers for as left by a crash. It holds the pid of the Side A that wrote it.
    public func open(pid: Int32 = ProcessInfo.processInfo.processIdentifier) throws {
        try PrivateFile.write(data: Data("\(pid)".utf8), to: gate)
    }

    /// Off, or on quit. Another copy of Side A that still runs keeps the file it wrote; one that crashed doesn't.
    public func close(pid: Int32 = ProcessInfo.processInfo.processIdentifier) {
        if let owner = (try? String(contentsOf: gate, encoding: .utf8)).flatMap({ Int32($0) }), owner > 1, owner != pid,
           kill(owner, 0) == 0 || errno == EPERM { return }
        try? FileManager.default.removeItem(at: gate)
    }
}
