import Foundation

/// Commands that only run another one, however they are named or set up: `/usr/bin/env python3 -c …`, `uv run python …`.
enum GuardedWrapper {
    /// What a wrapper runs, as words. Nil for anything else.
    static func inside(_ words: [String]) -> [String]? {
        guard let name = words.first else { return nil }
        let args = Array(words.dropFirst())
        func after(_ taking: Set<String> = [], skipping: Int = 0) -> [String] { Array(GuardedCommand.afterOptions(args, taking: taking).dropFirst(skipping)) }
        // `time -p x`, `timeout -s KILL 5 x`: the wrapper's name is gone by now, and what it was given stands in front.
        if name.hasPrefix("-"), name.count > 1 { return GuardedCommand.afterOptions(words, taking: ["-s", "--signal", "-k", "--kill-after", "-t", "-w", "-f", "-o"]) }
        if name.range(of: #"^\.?[0-9][0-9.]*[smhd]?$"#, options: .regularExpression) != nil { return args }
        switch name {
        // `env -S "…"` is read where it stands.
        case "env": return args.contains("-S") ? nil : after(["-u", "-C", "--unset", "--chdir"])
        case "time", "gtime": return after(["-f", "-o"])
        case "nohup", "command", "builtin", "setsid", "chronic", "unbuffer": return after()
        case "nice", "ionice": return after(["-n", "-c", "-p"])
        case "caffeinate": return after(["-t", "-w"])
        case "timeout", "gtimeout": return after(["-k", "-s", "--signal", "--kill-after"], skipping: 1)
        case "xcrun": return after(["--sdk", "-sdk", "--toolchain", "-toolchain"])
        case "uv", "poetry", "pipenv", "pdm", "hatch", "rye":
            guard args.first == "run" else { return nil }
            // A lone `-` is a script from standard input.
            if args.dropFirst().first == "-" { return ["python3", "-"] }
            return GuardedCommand.afterOptions(args.dropFirst(), taking: ["--with", "-p", "--python", "--extra", "--group", "--project", "--directory", "--env-file"])
        case "bundle": return args.first == "exec" ? GuardedCommand.afterOptions(args.dropFirst(), taking: []) : nil
        case "mise", "op", "dotenv", "doppler", "direnv": return args.firstIndex(of: "--").map { Array(args[($0 + 1)...]) }
        // The coreutils' and findutils' names from Homebrew.
        case "grm", "gfind", "gxargs", "gcp", "gmv", "gdd", "gshred": return [String(name.dropFirst())] + args
        case "tsx", "ts-node", "bunx-node": return ["node"] + args
        case "flock":
            let rest = after(["-w", "-E", "--timeout"], skipping: 1)
            return rest.first == "-c" ? nil : rest
        // One quoted word is a script, read as one elsewhere.
        case "ssh":
            let rest = after(["-p", "-i", "-l", "-o", "-F", "-J", "-L", "-R", "-D", "-W", "-b", "-c", "-E", "-m", "-O", "-Q", "-S", "-w", "-B", "-I"], skipping: 1)
            return rest.count > 1 ? rest : nil
        case "docker", "podman", "kubectl", "nerdctl":
            guard let run = args.firstIndex(of: "exec") else { return nil }
            let rest = GuardedCommand.afterOptions(args[(run + 1)...], taking: ["-e", "--env", "-u", "--user", "-w", "--workdir", "--env-file", "-n", "--namespace", "-c", "--container"]).dropFirst()
            return Array(rest.first == "--" ? rest.dropFirst() : rest)
        default: return nil
        }
    }
}

/// What a git command throws away, for an agent nobody is watching. Wider than the request card's `ShellWords.gitLoss`,
/// and it knows the forms that keep everything: `git restore --staged x`, `git clean -n`.
enum GuardedGit {
    static func loses(_ subcommand: String, _ args: [String], cwd: String?) -> Bool {
        let options = args.prefix { $0 != "--" }
        let short = { (letters: String) in options.contains { arg in arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.contains { letters.contains($0) } } }
        // Git takes any beginning of a long option that is its only one.
        let long = { (name: String, least: Int) in options.contains { $0.count >= least && name.hasPrefix($0.prefix { $0 != "=" }) } }
        let words = args.filter { !$0.hasPrefix("-") }
        switch subcommand {
        case "restore":
            let index = short("S") || long("--staged", 5)
            return !args.isEmpty && (!index || short("W") || long("--worktree", 3))
        case "checkout":
            if short("fB") || long("--force", 3) || args.contains("--") || long("--pathspec-from-file", 4) { return true }
            if short("bt") || long("--orphan", 4) || long("--track", 3) || long("--detach", 3) { return false }
            return words.count > 1 || words.contains { isPath($0, cwd: cwd) }
        case "switch": return short("fC") || long("--force", 3) || long("--discard-changes", 4)
        case "reset": return long("--hard", 3) || long("--merge", 4) || long("--keep", 3)
        case "clean": return !(short("n") || long("--dry-run", 3))
        case "branch": return short("DMCf") || long("--force", 4)
        case "update-ref": return true
        case "rm": return (short("f") || long("--force", 3)) && !long("--cached", 3)
        default: return ShellWords.gitLoss(subcommand, args) != nil
        }
    }

    /// `git checkout x` puts the file x back when there is one, and is a branch otherwise.
    private static func isPath(_ word: String, cwd: String?) -> Bool {
        if word == "." || word == ".." || word.hasSuffix("/") || word.contains("*") || [":", "./", "../", "/"].contains(where: word.hasPrefix) { return true }
        // A name with an ending, in a folder: branches are seldom written so, and files nearly always.
        if word.range(of: #"\.[A-Za-z][A-Za-z0-9]{0,9}$"#, options: .regularExpression) != nil { return true }
        guard let cwd, cwd.hasPrefix("/") else { return false }
        return FileManager.default.fileExists(atPath: cwd + "/" + word)
    }
}

/// Which of a command's words are files it shows or changes.
enum GuardedPaths {
    /// These tell that a file is there, not what is in it.
    static func looksOnly(_ words: [String]) -> Bool {
        guard let name = words.first.map(GuardedCommand.base) else { return true }
        if ["test", "[", "[[", "ls", "stat", "touch", "chmod", "basename", "dirname", "realpath", "readlink"].contains(name) { return true }
        return name == "git" && ["check-ignore", "ls-files", "status", "rm"].contains(ShellWords.gitParts(words).rest.first ?? "")
    }

    /// Without the key a login names (`ssh -i ~/.ssh/work host`), the settings Compose reads, and what `tar` leaves out.
    static func withoutKeys(_ name: String, _ words: [String]) -> [String] {
        let taking: Set<String> = switch name {
        case "ssh", "scp", "sftp", "ssh-add", "ssh-copy-id": ["-i", "-F"]
        case "docker", "docker-compose", "podman", "node", "uv": ["--env-file"]
        case "tar", "rsync", "zip", "du", "tree": ["--exclude", "-x"]
        default: []
        }
        var kept: [String] = [], skip = false
        for word in words {
            if skip { skip = false; continue }
            if taking.contains(word) { skip = true; continue }
            if taking.contains(String(word.prefix { $0 != "=" })) { continue }
            kept.append(word)
        }
        return kept
    }

    /// The words that may name a file the command writes.
    static func written(_ name: String, _ words: [String], _ named: [String]) -> [String] {
        if ShellWords.onlyReads([name] + words.dropFirst()) || ["jq", "shellcheck"].contains(name) || ShellWords.shells.contains(name) { return [] }
        if ShellWords.interpreter(name) {
            // A script that is run is not changed, and what it does with a file it is given nobody reads.
            if words.dropFirst().first?.hasPrefix("-") == false { return [] }
            // It writes only the second file it is given.
            if words.dropFirst().starts(with: ["-m", "json.tool"]) { return Array(words.dropFirst(4)) }
        }
        if ["sed", "perl", "awk", "gawk"].contains(name) { return words.contains { $0.range(of: #"^(-[a-zA-Z]*i|--in-place|inplace)"#, options: .regularExpression) != nil } ? named : [] }
        if name == "cp" || name == "rsync" || name == "ditto" { return words.contains("-t") || words.contains(where: { $0.hasPrefix("--target") }) ? named : Array(named.suffix(1)) }
        if name == "git" { return ["mv", "apply", "checkout", "restore"].contains(ShellWords.gitParts(words).rest.first ?? "") ? named : [] }
        return named
    }
}
