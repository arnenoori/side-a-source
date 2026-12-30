import Foundation

/// What a command would do that a Mad Max guard covers, read with the rules and the parser the request card uses
/// (`IslandRisk`, `ShellWords`). The card's risk reads the raw text, where a false alarm costs a click. Here one stops
/// an agent nobody is watching, so a word only counts where the shell would act on it: `git commit -m "drop rm -rf"`
/// is a message. Text a shell or an interpreter would run unseen is read raw again.
struct GuardedCommand {
    private(set) var guards: Set<MadMaxGuard> = []
    /// Each command it runs, as words with their quotes gone, for the user's own patterns.
    private(set) var texts: [String] = []

    private static let deepest = 5
    /// These run a command they are given as one quoted word.
    private static let takesScripts: Set<String> = ["ssh", "su", "watch", "parallel", "flock", "trap", "runuser", "tmux", "screen", "script", "entr", "nsenter", "pwsh", "powershell"]
    private static let runners: Set<String> = ["npx", "bunx", "pnpx"]
    private static let packageManagers: Set<String> = ["npm", "pnpm", "yarn", "bun"]
    private static let diskTools: Set<String> = ["wipefs", "mke2fs", "blkdiscard", "fdisk", "sfdisk", "cfdisk", "parted", "sgdisk", "gdisk", "poweroff"]
    /// Whole trees removed by a library's name for it, which the card's rules know only in part.
    private static let removesTrees = #"\b(rmtree|remove_tree)\b|\brm(dir)?Sync\s*\(|\bremove_(dir|entry(_secure)?)\b|\bremoveItemAt(Path|URL)|\bDeno\.remove(Sync)?\s*\("#
    /// Side A looked up by name, for a `kill` anywhere in the same script.
    private static let findsSideA = #"(?i)\b(pgrep|pidof|ps)\b[^\n]*\bside\\? ?a\b"#
    /// `rm` handed to an interpreter as words of their own: `run(["rm", "-rf", x])`. And a folder removed by Node's promises.
    private static let removesTreesByWords = #"['"]rm['"]\s*,\s*\[?\s*['"]-[a-zA-Z]*[rR]|\brm\s*\([^)]*\brecursive\b"#
    /// Code that writes, for a settings file it names. One that only names it reads it.
    private static let writes = #"(?i)write|dump|append|unlink|rename|replace|copy|move|remove|truncate|\bopen\s*\([^)]*,\s*['"][wax+r]*[wax+]"#
    private static let harmlessDevices: Set<String> = ["/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty"]

    init(_ command: String, cwd: String?) { judge(command, depth: 0, cwd: cwd) }

    private struct Place {
        let script: String, depth: Int
        var cwd: String?
        var inCase = false
        var producer: ShellWords.Segment?
        /// How many commands stand around the one being read.
        var wraps = 0
        let bodies: [String]
    }

    private mutating func judge(_ script: String, depth: Int, cwd: String?) {
        guard depth < Self.deepest else { return unreadable(script) }
        let parsed = ShellWords.parse(script)
        if parsed.unreadable { unreadable(script) }
        var place = Place(script: script, depth: depth, cwd: cwd, bodies: parsed.bodies)
        for segment in parsed.segments where !segment.array {
            run(segment, &place)
            place.producer = segment
        }
    }

    /// Nobody can say what this runs. Whatever it mentions still counts, so turning that guard off leaves the others.
    private mutating func unreadable(_ text: String) {
        guards.insert(.unreadable)
        guards.formUnion(IslandRisk.reasons(text).compactMap(MadMaxGuard.init(reason:)))
    }

    /// Code for an interpreter. `server.shutdown()` in it is no more than a name.
    private mutating func code(_ text: String) {
        for pattern in [Self.removesTrees, Self.removesTreesByWords] where text.range(of: pattern, options: .regularExpression) != nil { guards.insert(.deleting) }
        let written = text.range(of: Self.writes, options: .regularExpression) != nil
        for piece in text.split(whereSeparator: { "'\"`".contains($0) }) where piece.utf8.count < 1024 && !piece.contains(where: \.isNewline) {
            let path = String(piece)
            if IslandRisk.kinds(of: path).contains(.credentials) { guards.insert(.credentials) }
            if written, MadMaxGuard.settings(path) { guards.insert(.agentSettings) }
        }
        guards.formUnion(IslandRisk.reasons(text).filter { $0 != MadMaxGuard.stopsServices }.compactMap(MadMaxGuard.init(reason:)))
    }

    /// A substitution leaves only its `$` behind in a word: the code is whatever that prints.
    private mutating func made(_ segment: ShellWords.Segment) {
        if zip(segment.words, segment.dynamic).contains(where: { $1 && $0.split(separator: " ").contains("$") }) { guards.insert(.unreadable) }
    }

    private mutating func run(_ segment: ShellWords.Segment, _ place: inout Place) {
        if segment.writes.contains(where: { $0.hasPrefix("/dev/") && !$0.hasPrefix("/dev/fd/") && !Self.harmlessDevices.contains($0) }) { guards.insert(.system) }
        let (words, dynamic) = ShellWords.command(segment)
        paths(words, writes: segment.writes, cwd: place.cwd)
        if !segment.words.isEmpty { texts.append(segment.words.joined(separator: " ")) }
        // `env -S "…"` splits a word into the command it runs.
        if segment.words.contains(where: { Self.base($0).lowercased() == "env" }), let flag = segment.words.firstIndex(where: { $0.hasPrefix("-S") || $0.hasPrefix("--split-string") }) {
            let word = segment.words[flag], joined = word.hasPrefix("--split-string=") ? String(word.dropFirst(15)) : word.hasPrefix("--") ? "" : String(word.dropFirst(2))
            scripts(joined.isEmpty ? segment.words.dropFirst(flag + 1).prefix(1) : [joined], place)
        }
        // `GIT_EDITOR='…' git commit` runs its value.
        for word in segment.words.prefix(while: { $0 == "env" || $0 == "export" || $0.contains("=") }) where word.range(of: #"^(GIT_(SSH|SSH_COMMAND|EDITOR|PAGER|SEQUENCE_EDITOR|EXTERNAL_DIFF|ASKPASS|PROXY_COMMAND)|PAGER|EDITOR|VISUAL)=[^$`]"#, options: .regularExpression) != nil {
            scripts([String(word[word.index(after: word.firstIndex(of: "=") ?? word.startIndex)...])], place)
        }
        guard let first = words.first else { return }
        // `"$ROOT/scripts/x.sh"` names a script as plainly as `./x.sh`; `$RUNNER` and `$(…)` name nothing.
        let name = first.contains("/") ? String(first[first.index(after: first.lastIndex(of: "/") ?? first.startIndex)...]) : first
        if dynamic, name.isEmpty || name.contains(where: { "$`".contains($0) }) { return unreadable(segment.words.joined(separator: " ")) }
        if name == "case" { place.inCase = true } else if name == "esac" { place.inCase = false }
        if !place.inCase, ShellWords.expands(name) { return unreadable(segment.words.joined(separator: " ")) }
        let bare = [name] + words.dropFirst()
        if let inside = GuardedWrapper.inside(bare) { return hand(inside, &place, from: segment) }
        named(name, bare, segment, &place)
    }

    /// A command given to another one: `sudo x`, `npx x`, `find -exec x`.
    private mutating func hand(_ words: some Collection<String>, _ place: inout Place, from outer: ShellWords.Segment? = nil) {
        guard !words.isEmpty else { return }
        guard place.wraps < 32 else { return unreadable(words.joined(separator: " ")) }
        place.wraps += 1
        defer { place.wraps -= 1 }
        var segment = ShellWords.Segment(words: Array(words), dynamic: words.map { $0.contains("$") || $0.contains("`") })
        // What feeds the wrapper feeds what it runs.
        if let outer { segment.piped = outer.piped; segment.hereInput = outer.hereInput; segment.bodies = outer.bodies }
        run(segment, &place)
    }

    private mutating func scripts(_ texts: some Sequence<String>, _ place: Place) {
        for text in texts { judge(text, depth: place.depth + 1, cwd: place.cwd) }
    }

    private mutating func named(_ name: String, _ words: [String], _ segment: ShellWords.Segment, _ place: inout Place) {
        let args = Array(words.dropFirst())
        let bodies = segment.bodies.compactMap { place.bodies.indices.contains($0) ? place.bodies[$0] : nil }
        deletes(name, words, segment)
        outside(name, args)
        // `kill -9 -1` ends everything the user runs, Side A too.
        if name == "kill", args.count > 1, args.last == "-1" { guards.insert(.agentSettings) }
        if name == "kill", place.script.range(of: Self.findsSideA, options: .regularExpression) != nil { guards.insert(.agentSettings) }
        switch name {
        case "git": return git(words, &place)
        case "cd", "pushd":
            let target = words.map { $0 == "$HOME" || $0.hasPrefix("$HOME/") ? "~" + $0.dropFirst(5) : $0.hasPrefix("${HOME}") ? "~" + $0.dropFirst(7) : $0 }
            place.cwd = ShellWords.entered(target, from: place.cwd)
        case "sudo", "doas":
            guards.insert(.system)
            hand(Self.afterOptions(args, taking: ["-u", "-g", "-h", "-p", "-C", "-r", "-t", "-U", "-D", "-R", "-T"]), &place)
        case "eval": scripts([args.joined(separator: " ")], place)
        case "alias": scripts(args.compactMap { word in word.firstIndex(of: "=").map { String(word[word.index(after: $0)...]) } }, place)
        case "make", "gmake": if !Set(args).isDisjoint(with: ["-", "-f-", "--file=-", "--makefile=-", "/dev/stdin"]) { fed(args, segment, bodies, place) }
        case "source", ".":
            if args.first == "/dev/stdin" { shell(["sh"] + args, segment, bodies, place) }
            if args.isEmpty, place.script.contains("<(") { unreadable(place.script) }
        case "osascript":
            let text = (args + bodies).joined(separator: "\n")
            made(segment)
            code(text)
            if segment.piped, args.isEmpty || args == ["-"] { fed(args, segment, bodies, place) }
            if text.range(of: #"(?i)\bquit\b[^\n]*side ?a\b|side ?a\b[^\n]*\bquit\b"#, options: .regularExpression) != nil { guards.insert(.agentSettings) }
            if text.range(of: #"administrator privileges|\b(shut down|restart)\b"#, options: .regularExpression) != nil { guards.insert(.system) }
        case _ where Self.runners.contains(name): hand(Self.afterOptions(args, taking: ["-p", "--package"]), &place)
        case _ where Self.packageManagers.contains(name):
            if let sub = args.first, ["exec", "x", "dlx"].contains(sub) { hand(Self.afterOptions(args.dropFirst(), taking: ["-p", "--package"]), &place) }
        case _ where Self.takesScripts.contains(name):
            scripts(args.filter { $0.contains(where: \.isWhitespace) } + (name == "ssh" ? bodies : []), place)
            // `parallel git reset --hard ::: 1`: the words may be the command themselves.
            let given = Self.afterOptions(args, taking: ["-n", "-j"])
            if ["parallel", "watch", "entr"].contains(name), given.first?.contains(where: \.isWhitespace) == false { hand(given, &place) }
        case _ where ShellWords.shells.contains(name): shell(words, segment, bodies, place)
        default: interpreter(name, words, segment, bodies, place)
        }
        if let found = ShellWords.findCommand(words) { hand(found, &place) }
        guard !["echo", "printf"].contains(name) else { return }
        // `docker exec web sh -c "…"`, `env -S "…"`: a shell further on in the words.
        for (index, word) in args.enumerated() where ShellWords.shells.contains(Self.base(word)) {
            if let script = ShellWords.inlineScript([Self.base(word)] + args.dropFirst(index + 1)) { scripts([script], place) } else { scripts(bodies, place) }
            break
        }
    }

    /// Files and folders by the many: `rm -r`, `find -delete`, `xargs rm`, `rimraf`.
    private mutating func deletes(_ name: String, _ words: [String], _ segment: ShellWords.Segment) {
        if name == "Remove-Item", words.contains(where: { $0.lowercased().hasPrefix("-r") }) { guards.insert(.deleting) }
        if name == "shred" || name == "rimraf" || (Self.packageManagers.contains(name) && words.dropFirst().first == "rimraf") { guards.insert(.deleting) }
        if let xargs = segment.words.firstIndex(where: { Self.base($0) == "xargs" }), segment.words[xargs...].contains(where: { ["rm", "unlink"].contains(Self.base($0)) }) { guards.insert(.deleting) }
        if name == "rm", words.dropFirst().contains(where: { $0 == "*" || $0.hasSuffix("/*") }) { guards.insert(.deleting) }
        if name == "fd", let run = words.firstIndex(where: { ["-x", "-X", "--exec", "--exec-batch"].contains($0) }), words.dropFirst(run + 1).first.map(Self.base) == "rm" { guards.insert(.deleting) }
        if name == "rsync", words.contains("--del") { guards.insert(.deleting) }
        // Wherever `rm` stands as a word of its own, so a wrapper nobody listed doesn't hide it. `git rm` keeps history.
        guard !["echo", "printf", "git"].contains(name), !(Self.packageManagers.contains(name) && words.dropFirst().first == "rm") else { return }
        for (index, word) in words.enumerated() where ["rm", "srm"].contains(Self.base(word)) && Self.recursive(words.dropFirst(index + 1)) { guards.insert(.deleting) }
    }

    /// What reaches past the project: the rules for the system, disks, secrets and schedules, where they name the command.
    private mutating func outside(_ name: String, _ args: [String]) {
        if Self.diskTools.contains(name) || name.hasPrefix("newfs") { guards.insert(.system) }
        if disks(name, args) || later(name, args) || secrets(name, args) { return }
        if name == "systemctl", args.contains(where: ["poweroff", "reboot", "halt"].contains) { guards.insert(.system) }
        if ["killall", "pkill"].contains(name) {
            // Side A closed is every guard gone.
            if args.contains(where: { $0.range(of: #"side ?a"#, options: [.regularExpression, .caseInsensitive]) != nil }) { guards.insert(.agentSettings) }
            return
        }
        if name == "defaults", ["write", "delete", "import"].contains(args.first ?? ""), args.contains(where: { $0.hasPrefix("com.arnenoori.sidea") }) { guards.insert(.agentSettings) }
        if name == "git" || name == "defaults" || (name == "crontab" && args == ["-l"]) { return }
        guards.formUnion(IslandRisk.reasons(([name] + args).joined(separator: " "), atStart: true).compactMap(MadMaxGuard.init(reason:)))
    }

    /// Disks named by a tool of their own. True when that is all there is to say of the command.
    private mutating func disks(_ name: String, _ args: [String]) -> Bool {
        let verbs = args.map { $0.lowercased() }
        switch name {
        case "dd":
            if args.contains(where: { $0.hasPrefix("of=/dev/") && !Self.harmlessDevices.contains(String($0.dropFirst(3))) }) { guards.insert(.system) }
            return true
        case "diskutil": if verbs.contains(where: { verb in ["erase", "delete", "partition", "zero", "secureerase", "reformat", "randomdisk"].contains { verb.hasPrefix($0) } }) { guards.insert(.system) }
        case "asr": if args.contains("--erase") || args.first == "restore" { guards.insert(.system) }
        case "zpool", "zfs": if args.first == "destroy" { guards.insert(.system) }
        case "tee", "cp": if args.contains(where: { $0.range(of: #"^/dev/(r?disk|sd|hd|vd|nvme|mmcblk)"#, options: .regularExpression) != nil }) { guards.insert(.system) }
        default: break
        }
        return false
    }

    /// What runs by itself afterwards, and the tools an agent is given.
    private mutating func later(_ name: String, _ args: [String]) -> Bool {
        if ["at", "batch"].contains(name), args != ["-l"] { guards.insert(.agentSettings) }
        if name == "systemctl", args.contains("enable") { guards.insert(.agentSettings) }
        if ["claude", "codex", "gemini"].contains(name), args.first == "mcp", args.dropFirst().first.map({ $0.hasPrefix("add") || $0 == "remove" }) == true { guards.insert(.agentSettings) }
        return false
    }

    private mutating func secrets(_ name: String, _ args: [String]) -> Bool {
        if name == "gh", args.first == "auth", args.contains("token") || args.contains("--show-token") { guards.insert(.credentials) }
        guard name == "security" else { return false }
        if args.contains(where: { $0.range(of: "^(find-(generic|internet)-password|delete-|dump-|export)", options: .regularExpression) != nil }) { guards.insert(.credentials) }
        return true
    }

    private mutating func git(_ words: [String], _ place: inout Place) {
        let git = ShellWords.gitParts(words)
        // `-c alias.x='!rm -rf ~'` and `-c core.pager=…` run their value. `core.pager=cat` is a harmless one.
        scripts(git.config.filter(ShellWords.riskyKey).compactMap { setting in
            setting.firstIndex(of: "=").map { String(setting[setting.index(after: $0)...].drop { $0 == "!" }) }
        }, place)
        guard let subcommand = git.rest.first else { return }
        let args = Array(git.rest.dropFirst())
        if GuardedGit.loses(subcommand, args, cwd: place.cwd) { guards.insert(subcommand == "clean" ? .deleting : .history) }
        switch subcommand {
        // The reflog is what brings lost commits back.
        case "reflog": if ["expire", "delete"].contains(args.first ?? "") { guards.insert(.history) }
        case "worktree":
            if args.first == "remove", args.contains(where: { $0 == "--force" || $0.range(of: "^-f+$", options: .regularExpression) != nil }) { guards.insert(.history) }
        case "config":
            let reads = ["--get", "--get-all", "--get-regexp", "--list", "-l", "get", "list", "--unset", "unset"]
            if args.contains(where: ShellWords.riskyKey), args.filter({ !$0.hasPrefix("-") }).count > 1, !args.contains(where: reads.contains) { guards.insert(.agentSettings) }
        case "rebase":
            for (index, arg) in args.enumerated() {
                if arg == "-x" || arg == "--exec" { scripts(args.dropFirst(index + 1).prefix(1), place) }
                if arg.hasPrefix("--exec=") { scripts([String(arg.dropFirst(7))], place) }
            }
        case "bisect": if args.first == "run" { hand(args.dropFirst(), &place) }
        case "submodule":
            if let each = args.firstIndex(of: "foreach") { scripts([Self.afterOptions(args[(each + 1)...], taking: []).joined(separator: " ")], place) }
        default: break
        }
    }

    private mutating func shell(_ words: [String], _ segment: ShellWords.Segment, _ bodies: [String], _ place: Place) {
        if let script = ShellWords.inlineScript(words) { return scripts([script], place) }
        // `curl … | bash /dev/stdin x` runs what arrives, as `bash -s x` does.
        let given = words.dropFirst().filter { !$0.hasPrefix("-") }, fromInput = given.first == "/dev/stdin"
        let args = fromInput ? Array(given.dropFirst()) : given
        if segment.hereInput { return scripts(bodies.isEmpty ? args : bodies, place) }
        guard args.isEmpty || words.contains("-s") || fromInput else { return }
        if segment.piped { return piped(place) { guarded, text in guarded.scripts([text], place) } }
        if place.script.contains("<(") { unreadable(place.script) }
    }

    /// What `echo …` or a heredoc feeds the next command can be read; anything else can't.
    private mutating func piped(_ place: Place, read: (inout GuardedCommand, String) -> Void) {
        guard let producer = place.producer else { return unreadable(place.script) }
        let fed = producer.bodies.compactMap { place.bodies.indices.contains($0) ? place.bodies[$0] : nil }
        if !fed.isEmpty { for text in fed { read(&self, text) } }
        else if ["echo", "printf"].contains(producer.words.first ?? ""), !producer.dynamic.contains(true) {
            read(&self, producer.words.dropFirst().filter { !$0.hasPrefix("-") }.joined(separator: " "))
        } else { unreadable(place.script) }
    }

    private mutating func interpreter(_ name: String, _ words: [String], _ segment: ShellWords.Segment, _ bodies: [String], _ place: Place) {
        if let inline = ShellWords.inlineCode(words) {
            made(segment)
            return code(inline)
        }
        guard ShellWords.interpreter(name) else { return }
        // `curl … | python3` runs what arrives; `… | python3 -m json.tool` and `… | node x.js` only read it.
        if segment.hereInput || words.dropFirst().allSatisfy({ $0 == "-" || $0 == "run" }) { fed(Array(words.dropFirst()), segment, bodies, place) }
    }

    /// Code that arrives on standard input.
    private mutating func fed(_ args: [String], _ segment: ShellWords.Segment, _ bodies: [String], _ place: Place) {
        if segment.hereInput {
            made(segment)
            return code((bodies.isEmpty ? args : bodies).joined(separator: "\n"))
        }
        if segment.piped { piped(place) { guarded, text in guarded.code(text) } }
    }

    private mutating func paths(_ words: [String], writes: [String], cwd: String?) {
        // `main:.env`, `host:.ssh`.
        func places(_ words: [String]) -> [String] {
            words.flatMap(ShellWords.pathForms).flatMap { form in [form] + (form.lastIndex(of: ":").map { [String(form[form.index(after: $0)...])] } ?? []) }
                .flatMap { ShellWords.placed($0, in: cwd) }
        }
        let name = words.first.map(Self.base) ?? ""
        // `$(<.env)` prints the file: with nothing else in it, the file is all the words there are.
        let named = words.count == 1 ? words : ShellWords.pathWords(words)
        let shown = GuardedPaths.looksOnly(words) ? [] : GuardedPaths.withoutKeys(name, named)
        if places(shown + writes).contains(where: { IslandRisk.kinds(of: $0).contains(.credentials) }) { guards.insert(.credentials) }
        let written = places(GuardedPaths.written(name, words, named) + writes)
        if written.contains(where: MadMaxGuard.settings) { guards.insert(.agentSettings) }
        if ["cp", "mv", "rsync", "ln", "install", "ditto"].contains(name), written.contains(where: MadMaxGuard.settingsFolder) { guards.insert(.agentSettings) }
        if name == "mv", places(named).contains(where: { Self.base($0).lowercased() == ".git" }) { guards.insert(.history) }
    }

    static func base(_ word: String) -> String { word.split(separator: "/").last.map(String.init) ?? word }

    private static func recursive(_ args: some Sequence<String>) -> Bool {
        for arg in args {
            if arg == "--" { return false }
            if arg.count > 2, "--recursive".hasPrefix(arg) { return true }
            if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.contains(where: { $0 == "r" || $0 == "R" }) { return true }
        }
        return false
    }

    static func afterOptions(_ words: some Sequence<String>, taking: Set<String>) -> [String] {
        var rest = Array(words)
        while let first = rest.first, first.hasPrefix("-") || first.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil {
            rest.removeFirst(min(taking.contains(first) ? 2 : 1, rest.count))
            if first == "--" { break }
        }
        return rest
    }
}
