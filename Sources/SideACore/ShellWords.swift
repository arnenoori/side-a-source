import Foundation

/// What a shell would make of a command, closely enough for the destructive rules: words with their quotes gone, split
/// at the shell's own metacharacters, with redirection targets and substitutions pulled out. It runs nothing and
/// expands nothing. Anything it can't follow says so, and the caller holds that to more, not less.
enum ShellWords {
    struct Segment: Equatable {
        var words: [String] = []
        /// Which words hold a substitution or a variable.
        var dynamic: [Bool] = []
        /// Files `>` and `>>` write.
        var writes: [String] = []
        /// What it reads on stdin comes from the command before it.
        var piped = false
        /// A heredoc or here-string is its stdin.
        var hereInput = false
        /// Which of `Parsed.bodies` it reads.
        var bodies: [Int] = []
        /// The elements of `name=(…)`: data, though they look like a command.
        var array = false
    }

    struct Parsed: Equatable {
        var segments: [Segment] = []
        var unreadable = false
        /// What each heredoc holds, in the order they are named.
        var bodies: [String] = []
    }

    static func parse(_ command: String) -> Parsed {
        var parsed = Parsed()
        let scalars = Array(command.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars)
        scan(scalars, into: &parsed, depth: 0)
        return parsed
    }

    private static func scan(_ text: [Unicode.Scalar], into parsed: inout Parsed, depth: Int) {
        guard depth < 8 else { parsed.unreadable = true; return }
        var segment = Segment()
        var word = String.UnicodeScalarView()
        var inWord = false, dynamic = false, redirect = false, hereDelimiter = false, quoted = false, inArray = false
        var heredocs: [Heredoc] = []
        var i = 0, tries = 64

        func inner(_ body: [Unicode.Scalar], _ parsed: inout Parsed) { scan(body, into: &parsed, depth: depth + 1) }

        func endWord(_ parsed: inout Parsed, redirecting: Bool = false) {
            // `2>&1`: the digit in front names a descriptor and is no word of the command.
            if redirecting, !quoted, !redirect, !hereDelimiter, digits(word) { word = String.UnicodeScalarView(); inWord = false }
            guard inWord else { return }
            let text = String(word)
            if hereDelimiter {
                segment.bodies.append(parsed.bodies.count)
                heredocs.append(Heredoc(delimiter: text, quoted: quoted, slot: parsed.bodies.count))
                parsed.bodies.append("")
                hereDelimiter = false
            } else if redirect { segment.writes.append(text); redirect = false }
            else { segment.words.append(text); segment.dynamic.append(dynamic) }
            word = String.UnicodeScalarView(); inWord = false; dynamic = false; quoted = false
        }
        func endSegment(_ parsed: inout Parsed) {
            endWord(&parsed)
            redirect = false
            segment.array = inArray
            let empty = segment.words.isEmpty && segment.writes.isEmpty
            if !empty { parsed.segments.append(segment) }
            // `a | (sh)`: the pipe still feeds what comes next.
            segment = Segment(piped: empty && segment.piped)
        }
        /// At `$(` or a backtick: parses what's inside as commands of their own; true when it could.
        func substitution(_ parsed: inout Parsed) -> Bool {
            if text[i] == "`" {
                var j = i + 1
                while j < text.count, text[j] != "`" { j += text[j] == "\\" ? 2 : 1 }
                guard j < text.count else { return false }
                inner(Array(text[(i + 1)..<j]), &parsed)
                word.append("`"); inWord = true; dynamic = true
                i = j + 1
                return true
            }
            // `$((a + b))` is a number, though a substitution in it still runs.
            if let end = pastArithmetic(text, at: i + 1, &tries, into: &parsed, depth: depth) { word.append("$"); inWord = true; dynamic = true; i = end; return true }
            guard let end = closing(text, from: i + 2) else { return false }
            inner(Array(text[(i + 2)..<end]), &parsed)
            word.append("$"); inWord = true; dynamic = true
            i = end + 1
            return true
        }

        while i < text.count {
            let c = text[i]
            switch c {
            case "\\":
                if i + 1 < text.count {
                    if text[i + 1] != "\n" { word.append(text[i + 1]); inWord = true; quoted = true }
                    i += 2
                } else { parsed.unreadable = true; i += 1 }
            case "'":
                guard let end = text[(i + 1)...].firstIndex(of: "'") else { parsed.unreadable = true; endSegment(&parsed); return }
                word.append(contentsOf: text[(i + 1)..<end]); inWord = true; quoted = true
                i = end + 1
            case "\"":
                inWord = true; quoted = true
                i += 1
                var closed = false
                while i < text.count {
                    let d = text[i]
                    if d == "\"" { closed = true; i += 1; break }
                    if d == "\\", i + 1 < text.count { word.append(text[i + 1]); i += 2; continue }
                    if d == "`" || (d == "$" && i + 1 < text.count && text[i + 1] == "(") {
                        guard substitution(&parsed) else { parsed.unreadable = true; endSegment(&parsed); return }
                        continue
                    }
                    if d == "$" { dynamic = true }
                    word.append(d); i += 1
                }
                guard closed else { parsed.unreadable = true; endSegment(&parsed); return }
            case "`":
                guard substitution(&parsed) else { parsed.unreadable = true; endSegment(&parsed); return }
            case "$":
                if i + 1 < text.count, text[i + 1] == "(" {
                    guard substitution(&parsed) else { parsed.unreadable = true; endSegment(&parsed); return }
                } else {
                    word.append(c); inWord = true; dynamic = true; i += 1
                }
            case " ", "\t":
                endWord(&parsed); i += 1
            case "\n":
                endSegment(&parsed); i += 1
                read(heredocs, text, from: &i, into: &parsed, depth: depth)
                heredocs = []
            case "(" where inWord && !quoted && assigns(word):
                endSegment(&parsed); inArray = true; i += 1
            case ";", "(", ")":
                if c == "(", !inWord, segment.words.allSatisfy(beforeCommand.contains), let end = pastArithmetic(text, at: i, &tries, into: &parsed, depth: depth) { i = end; continue }
                endSegment(&parsed); i += 1
                if c == ")" { inArray = false }
            case "|":
                endSegment(&parsed)
                let next = i + 1 < text.count ? text[i + 1] : nil
                segment.piped = next != "|"
                i += next == "|" || next == "&" ? 2 : 1
            case "&":
                // `2>&1` and `>&2` duplicate a descriptor; anything else ends the command.
                if i > 0, text[i - 1] == ">" || text[i - 1] == "<" { i += 1; while i < text.count, text[i].properties.numericType != nil || text[i] == "-" { i += 1 } }
                else { endSegment(&parsed); i += 1 }
            case ">":
                endWord(&parsed, redirecting: true); redirect = true; i += 1
                if i < text.count, text[i] == ">" || text[i] == "|" { i += 1 }
            case "<":
                endWord(&parsed, redirecting: true); i += 1
                if i < text.count, text[i] == "<" {
                    segment.hereInput = true
                    i += 1
                    hereDelimiter = i >= text.count || text[i] != "<"
                    if i < text.count, text[i] == "<" || text[i] == "-" { i += 1 }
                }
            case "#" where !inWord:
                while i < text.count, text[i] != "\n" { i += 1 }
            default:
                word.append(c); inWord = true; i += 1
            }
        }
        endSegment(&parsed)
    }

    private static let beforeCommand: Set<String> = ["if", "elif", "while", "until", "for", "then", "else", "do", "!", "{"]

    private struct Heredoc { let delimiter: String, quoted: Bool, slot: Int }

    private static func assigns(_ word: String.UnicodeScalarView) -> Bool {
        String(word).range(of: #"^[A-Za-z_][A-Za-z0-9_]*\+?=$"#, options: .regularExpression) != nil
    }

    /// The bodies of the heredocs a line names, from the line after it. A body is data, but unless its delimiter is quoted
    /// the shell runs the substitutions in it.
    private static func read(_ heredocs: [Heredoc], _ text: [Unicode.Scalar], from i: inout Int, into parsed: inout Parsed, depth: Int) {
        for heredoc in heredocs {
            let body = heredocBody(text, from: &i, until: heredoc.delimiter)
            parsed.bodies[heredoc.slot] = String(String.UnicodeScalarView(body))
            if !heredoc.quoted { substitutions(body, into: &parsed, depth: depth + 1) }
        }
    }

    /// A heredoc's lines from `i`, which ends past the line holding only its delimiter.
    private static func heredocBody(_ text: [Unicode.Scalar], from i: inout Int, until delimiter: String) -> [Unicode.Scalar] {
        let start = i
        while i < text.count {
            let lineStart = i
            while i < text.count, text[i] != "\n" { i += 1 }
            let line = String(String.UnicodeScalarView(text[lineStart..<i]))
            if i < text.count { i += 1 }
            if line.trimmingCharacters(in: CharacterSet(charactersIn: "\t")) == delimiter { return Array(text[start..<lineStart]) }
        }
        return Array(text[start..<i])
    }

    /// What `$(…)` and backticks in an unquoted heredoc run. Quotes mean nothing there; a backslash still escapes.
    private static func substitutions(_ body: [Unicode.Scalar], into parsed: inout Parsed, depth: Int) {
        var i = 0
        while i < body.count {
            let c = body[i]
            if c == "\\" { i += 2; continue }
            var end: Int?
            var start = i + 1
            if c == "`" {
                end = body[start...].firstIndex(of: "`")
            } else if c == "$", start < body.count, body[start] == "(" {
                start += 1
                end = closing(body, from: start)
            } else { i += 1; continue }
            guard let end else { parsed.unreadable = true; return }
            scan(Array(body[start..<end]), into: &parsed, depth: depth)
            i = end + 1
        }
    }

    /// Past an `((…))` at `i`: `((n = 1 << 3))` is no command and no heredoc, though a substitution in it still runs. Nil for
    /// anything else, such as a subshell in a subshell. Each try reads on to where it closes, so text full of `((` gets only
    /// so many.
    private static func pastArithmetic(_ text: [Unicode.Scalar], at i: Int, _ tries: inout Int, into parsed: inout Parsed, depth: Int) -> Int? {
        guard tries > 0, i + 2 < text.count, text[i] == "(", text[i + 1] == "(" else { return nil }
        tries -= 1
        guard let end = closing(text, from: i + 2, arithmetic: 0), end + 1 < text.count, text[end + 1] == ")" else { return nil }
        substitutions(Array(text[(i + 2)..<end]), into: &parsed, depth: depth + 1)
        return end + 2
    }

    private static func digits(_ word: String.UnicodeScalarView) -> Bool { word.allSatisfy { ("0"..."9").contains($0) } }

    /// `$(…)`'s end, with quotes and the heredocs inside it respected: a commit message in one may hold a lone `'`. Nil
    /// when it never closes.
    private static func closing(_ text: [Unicode.Scalar], from start: Int, arithmetic outer: Int? = nil) -> Int? {
        var depth = 1, j = start, quote: Unicode.Scalar?
        var heredocs: [String] = [], arithmetic = outer
        while j < text.count {
            let c = text[j]
            if let open = quote {
                if c == "\\", open == "\"" { j += 1 } else if c == open { quote = nil }
            } else if c == "'" || c == "\"" { quote = c }
            else if c == "\\" { j += 1 }
            else if c == "(" {
                // `$((1 << 3))`: a shift, not a heredoc.
                if arithmetic == nil, j == start || (j + 1 < text.count && text[j + 1] == "(") { arithmetic = depth }
                depth += 1
            } else if c == ")" {
                depth -= 1
                if depth == 0 { return j }
                if depth == arithmetic { arithmetic = nil }
            } else if c == "<", arithmetic == nil, j + 1 < text.count, text[j + 1] == "<" {
                if j + 2 < text.count, text[j + 2] == "<" { j += 3; continue }
                heredocs.append(delimiter(text, from: &j))
                continue
            } else if c == "\n", !heredocs.isEmpty {
                j += 1
                for delimiter in heredocs { _ = heredocBody(text, from: &j, until: delimiter) }
                heredocs = []
                continue
            }
            j += 1
        }
        return nil
    }

    /// At `<<`: the word that ends its heredoc, quotes gone, leaving `j` past it.
    private static func delimiter(_ text: [Unicode.Scalar], from j: inout Int) -> String {
        j += 2
        if j < text.count, text[j] == "-" { j += 1 }
        while j < text.count, text[j] == " " || text[j] == "\t" { j += 1 }
        var word = String.UnicodeScalarView(), quote: Unicode.Scalar?
        while j < text.count, text[j] != "\n", quote != nil || !" \t;&|()<>".unicodeScalars.contains(text[j]) {
            if text[j] == quote { quote = nil }
            else if quote == nil, text[j] == "'" || text[j] == "\"" { quote = text[j] }
            else if quote != nil || text[j] != "\\" { word.append(text[j]) }
            j += 1
        }
        return String(word)
    }

    /// A command with the words in front of it gone (assignments, `then`, `command`, `env`, `nice` …) and its name without
    /// a folder. `dynamic` when what runs comes from a variable or a substitution.
    static func command(_ segment: Segment) -> (words: [String], dynamic: Bool) {
        var words = segment.words, flags = segment.dynamic
        func drop(_ count: Int) { words.removeFirst(min(count, words.count)); flags.removeFirst(min(count, flags.count)) }
        func dropOptions(_ taking: Set<String>) {
            while let first = words.first, first.hasPrefix("-"), first.count > 1 { drop(taking.contains(first) ? 2 : 1) }
        }
        while let word = words.first {
            let first = program(word)
            words[0] = first
            if first.range(of: #"^[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?\+?="#, options: .regularExpression) != nil { drop(1); continue }
            switch first {
            case "if", "then", "elif", "else", "do", "while", "until", "!", "{", "}", "builtin": drop(1); continue
            case "command":
                drop(1)
                if let flag = words.first, flag == "-v" || flag == "-V" { return ([], false) }
                dropOptions([])
                continue
            case "exec": drop(1); dropOptions(["-a"]); continue
            default: break
            }
            switch wrapper(first) {
            case "time", "nohup", "busybox": drop(1)
            case "caffeinate": drop(1); dropOptions(["-t", "-w"])
            case "nice": drop(1); dropOptions(["-n"])
            case "env": drop(1); dropOptions(["-u", "-C", "-S"])
            case "timeout", "gtimeout": drop(1); dropOptions(["-k", "-s"]); drop(1)
            case "stdbuf": drop(1); dropOptions(["-i", "-o", "-e"])
            case "arch": drop(1); dropOptions(["-arch", "-e", "-d"])
            case "xargs": drop(1); dropOptions(["-I", "-J", "-L", "-n", "-P", "-R", "-S", "-s", "-E", "-d"])
            case "setsid", "unbuffer", "chronic": drop(1); dropOptions([])
            default:
                if flags.first == true, !plainBase(first) { return (words, true) }
                if first.contains("/") { words[0] = URL(fileURLWithPath: first).lastPathComponent }
                return (words, false)
            }
        }
        return ([], false)
    }

    private static let systemFolders: Set<String> = ["/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]

    private static func wrapper(_ word: String) -> String {
        guard let slash = word.lastIndex(of: "/") else { return word }
        return systemFolders.contains(String(word[..<slash])) ? String(word[word.index(after: slash)...]) : word
    }

    /// The programs the rules know by name. A Mac's disk finds `/bin/RM` and `Sudo` as it finds `rm` and `sudo`.
    private static let programs: Set<String> = [
        "rm", "srm", "unlink", "shred", "truncate", "sudo", "doas", "su", "env", "nice", "nohup", "timeout", "gtimeout", "caffeinate", "xargs", "stdbuf", "arch", "setsid",
        "unbuffer", "chronic", "busybox", "time", "find", "fd", "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "pwsh", "powershell", "git", "gh", "curl", "wget", "ssh",
        "scp", "rsync", "cp", "mv", "ln", "install", "ditto", "tar", "tee", "dd", "cat", "sed", "awk", "chmod", "chown", "diskutil", "security", "defaults", "osascript",
        "launchctl", "crontab", "kill", "killall", "pkill", "shutdown", "reboot", "halt", "python", "python3", "perl", "ruby", "node", "npm", "npx", "pnpm", "yarn", "bun",
        "deno", "docker", "claude",
    ]

    private static func program(_ word: String) -> String {
        let name = word.split(separator: "/").last.map(String.init) ?? word, plain = name.lowercased()
        return name != plain && programs.contains(plain) && word.hasSuffix(name) ? word.dropLast(name.count) + plain : word
    }

    /// `$HOME/bin/x` names a fixed place; `$RUNNER` doesn't.
    private static func plainBase(_ word: String) -> Bool {
        word.range(of: #"^(\$HOME|\$\{HOME\}|\$PWD|\$\{PWD\})/[^$`]+$"#, options: .regularExpression) != nil
    }

    /// The words that may name a file: not the command, flags alone, what `echo` prints, or the pattern `grep` looks for.
    static func pathWords(_ words: [String]) -> [String] {
        let args = Array(words.dropFirst())
        switch words.first {
        case "echo", "printf": return []
        case "grep", "egrep", "fgrep", "rg", "ag", "ack":
            var seen = false
            return args.filter { word in
                if word.hasPrefix("-") { return false }
                defer { seen = true }
                return seen
            }
        default: return args
        }
    }

    /// A word as paths: itself, after `name=`, after a short option (`-oFILE`), after `@` (curl's `-d @file`), and after a URL scheme for files.
    static func pathForms(_ word: String) -> [String] {
        var forms = [word]
        if word.hasPrefix("-"), !word.hasPrefix("--"), word.count > 2 { forms.append(String(word.dropFirst(2))) }
        if let equals = word.firstIndex(of: "=") { forms.append(String(word[word.index(after: equals)...])) }
        for form in forms where form.hasPrefix("@") { forms.append(String(form.dropFirst())) }
        for form in forms where form.hasPrefix("file://") { forms.append(String(form.dropFirst(7))) }
        return forms
    }

    /// Commands that only look at what they name. Anything else may write to any path it is given: `cp -t`, `curl -o`, `patch`.
    static func onlyReads(_ words: [String]) -> Bool {
        guard let name = words.first else { return true }
        if name == "find" { return !words.contains { findWrites.contains($0) || findRuns.contains($0) } }
        return ["ls", "cat", "head", "tail", "less", "more", "stat", "file", "wc", "diff", "cmp", "bat", "grep", "egrep", "fgrep", "rg", "ag", "ack", "echo", "printf",
                "test", "[", "[[", "du", "readlink", "realpath", "basename", "dirname", "md5", "shasum", "sha256sum", "xxd", "hexdump", "strings", "tree", "cd", "pushd",
                "source", ".", "which", "type"].contains(name)
    }

    private static let findRuns: Set<String> = ["-exec", "-execdir", "-ok", "-okdir"]
    private static let findWrites: Set<String> = ["-delete", "-fprint", "-fprint0", "-fprintf", "-fls"]

    static func findCommand(_ words: [String]) -> [String]? {
        guard words.first == "find", let flag = words.firstIndex(where: findRuns.contains) else { return nil }
        return Array(words[(flag + 1)...].prefix { $0 != ";" && $0 != "+" })
    }

    /// `{rm,-rf,x}` or `r[m]`: the shell makes the command's name up as it runs. `[` and `[[` are commands themselves.
    static func expands(_ name: String) -> Bool {
        !["[", "[["].contains(name) && name.contains { "*?[{".contains($0) }
    }

    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "ash", "csh", "tcsh"]

    static func interpreter(_ name: String) -> Bool {
        name.range(of: #"^(python[0-9.]*|perl|ruby|node|deno|bun|php|lua)$"#, options: .regularExpression) != nil
    }

    /// The text of the code given on the command line: awk's program, or what `python3 -c` and the like take.
    static func inlineCode(_ words: [String]) -> String? {
        guard let name = words.first else { return nil }
        let args = words.dropFirst()
        if ["awk", "gawk", "mawk", "nawk"].contains(name) { return args.joined(separator: " ") }
        guard interpreter(name), args.contains(where: { ["--eval", "--print"].contains(String($0.prefix { $0 != "=" })) || $0 == "eval" || $0.range(of: #"^-[a-zA-Z]*[cepr]$"#, options: .regularExpression) != nil || (name == "perl" && $0 == "-E") }) else { return nil }
        return args.joined(separator: " ")
    }

    /// Where `cd` leaves things, nil once it can't be told.
    static func entered(_ words: [String], from cwd: String?) -> String? {
        guard let target = words.dropFirst().first(where: { !$0.hasPrefix("-") }), !target.contains("$"), !target.contains("`") else { return nil }
        return normalized(target.hasPrefix("/") || target.hasPrefix("~") ? target : (cwd.map { $0 + "/" } ?? "") + target)
    }

    /// A word as written, with its `..` gone, and as it reads from where `cd` left things.
    static func placed(_ word: String, in cwd: String?) -> [String] {
        var places = [word, normalized(word)]
        if let cwd, !word.hasPrefix("/"), !word.hasPrefix("~") { places.append(normalized(cwd + "/" + word)) }
        return places
    }

    private static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == "..", let last = parts.last, last != "..", last != "~" { parts.removeLast() } else { parts.append(part) }
        }
        return (path.hasPrefix("/") ? "/" : "") + parts.joined(separator: "/")
    }

    /// The script in `bash -c '…'` or `eval …`, judged like any other command.
    static func inlineScript(_ words: [String]) -> String? {
        guard let name = words.first else { return nil }
        if name == "eval" { return words.dropFirst().joined(separator: " ") }
        guard shells.contains(name) else { return nil }
        // Only what stands before a script's name is the shell's: `bash build.sh -scheme x` runs a file.
        var i = 1
        while i < words.count, words[i].hasPrefix("-") || words[i].hasPrefix("+"), words[i] != "--" {
            let option = words[i], long = option.hasPrefix("--")
            // `-o pipefail`, also at the end of a bundle.
            let takes = long ? ["--rcfile", "--init-file"].contains(option) : option.hasSuffix("o") || option.hasSuffix("O")
            i += takes ? 2 : 1
            guard !long, option.hasPrefix("-"), option.contains("c") else { continue }
            if i < words.count, words[i] == "--" { i += 1 }
            return i < words.count ? words[i] : nil
        }
        return nil
    }

    private static let riskyGitKey = #"^(alias\.|core\.(sshcommand|hookspath|fsmonitor|pager|editor|gitproxy|askpass|attributesfile)|credential\.|diff\.(external|.*\.(textconv|command))|merge\..*\.driver|filter\.|protocol\.ext|include\.|includeif\.|gpg\.|pager\.|sequence\.editor|interactive\.difffilter|web\.browser|browser\.|man\.|remote\..*\.(uploadpack|receivepack|vcs|proxy)|uploadpack\.packobjectshook)"#
    private static let ranThroughGit = "Runs code through git's settings"

    static func riskyKey(_ word: String) -> Bool { word.lowercased().range(of: riskyGitKey, options: .regularExpression) != nil }

    /// `GIT_SSH_COMMAND=x git fetch` runs x as surely as `core.sshCommand` does.
    static func riskyGitEnvironment(_ word: String) -> Bool {
        word.range(of: #"^GIT_(SSH|SSH_COMMAND|EXEC_PATH|CONFIG[A-Z_]*|ASKPASS|EDITOR|PAGER|SEQUENCE_EDITOR|EXTERNAL_DIFF|PROXY_COMMAND)="#, options: .regularExpression) != nil
    }

    /// Git's own options, which are in the way of a rule on its subcommand: `git -C . reset --hard`, `git -c a=b push --force`.
    /// `config` is what `-c` and `--config-env` set, `rest` the subcommand with what follows it.
    static func gitParts(_ words: [String]) -> (config: [String], execPath: Bool, rest: [String]) {
        var i = 1
        var config: [String] = []
        while i < words.count, words[i].hasPrefix("-") {
            let option = words[i]
            if option.hasPrefix("--exec-path=") { return (config, true, []) }
            if option.hasPrefix("--config-env=") { config.append(String(option.dropFirst(13))); i += 1 }
            else if option.hasPrefix("-c"), !option.hasPrefix("--"), option.count > 2 { config.append(String(option.dropFirst(2))); i += 1 }
            else if ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env"].contains(option) {
                if option == "-c" || option == "--config-env", i + 1 < words.count { config.append(words[i + 1]) }
                i += 2
            } else { i += 1 }
        }
        return (config, false, i < words.count ? Array(words[i...]) : [])
    }

    static func gitRisk(_ words: [String]) -> String? {
        let git = gitParts(words)
        if git.execPath || git.config.contains(where: riskyKey) { return ranThroughGit }
        guard let subcommand = git.rest.first else { return nil }
        let args = Array(git.rest.dropFirst())
        let runs = ["--upload-pack", "--receive-pack", "--exec", "--extcmd"]
        if args.contains(where: { arg in runs.contains { arg == $0 || arg.hasPrefix($0 + "=") } }) { return ranThroughGit }
        switch subcommand {
        case "rebase": return shortFlag("x", in: args) ? ranThroughGit : nil
        case "bisect": return args.first == "run" ? ranThroughGit : nil
        case "submodule": return args.contains("foreach") ? ranThroughGit : nil
        case "config": return args.contains(where: riskyKey) ? ranThroughGit : nil
        default: return gitLoss(subcommand, args)
        }
    }

    private static func shortFlag(_ letter: Character, in args: [String]) -> Bool {
        args.contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains(letter) }
    }

    /// Why a git subcommand loses work or history, or nil.
    static func gitLoss(_ subcommand: String, _ args: [String]) -> String? {
        let has = { (letter: Character) in shortFlag(letter, in: args) }
        let thrownAway = "Throws away uncommitted work"
        switch subcommand {
        case "push":
            let over = args.contains { $0 == "--force" || $0.hasPrefix("--force-") || $0 == "--mirror" || $0 == "--delete" || $0 == "--prune" || $0.hasPrefix("+") || $0.hasPrefix(":") }
            return over || has("f") || has("d") ? "Force-pushes over remote history" : nil
        case "reset": return args.contains("--hard") || args.contains("--merge") ? thrownAway : nil
        case "clean": return has("f") || args.contains("--force") ? thrownAway : nil
        case "checkout": return args.contains("--") || has("f") || args.contains("--force") ? thrownAway : nil
        case "switch": return has("f") || args.contains("--force") || args.contains("--discard-changes") ? thrownAway : nil
        case "restore": return args.contains(".") || args.contains("--") || args.contains(":/") ? thrownAway : nil
        case "branch": return args.contains("-D") || (args.contains("--delete") && args.contains("--force")) ? thrownAway : nil
        case "stash": return args.first == "drop" || args.first == "clear" ? thrownAway : nil
        case "update-ref": return has("d") ? thrownAway : nil
        case "filter-branch", "filter-repo": return "Force-pushes over remote history"
        default: return nil
        }
    }
}

/// A Codex patch's headers as Codex reads them: it trims each line, so an indented header counts.
public enum Patch {
    static let headers = ["*** Update File: ", "*** Add File: ", "*** Delete File: ", "*** Move to: "]

    /// A move's destination is a file it writes, judged like any other: a rename into .git/hooks runs.
    public static func files(_ patch: String) -> [String] {
        patch.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let line = line.trimmingCharacters(in: .whitespaces)
            for prefix in headers where line.hasPrefix(prefix) { return String(line.dropFirst(prefix.count)) }
            return nil
        }
    }
}
