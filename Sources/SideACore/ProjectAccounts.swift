import Foundation

/// The Claude account a project's sessions run on, when the user chose one: `Configuration.projectAccounts` maps a git
/// repository to an account's id. A repository is named by its common git folder, which its worktrees share, so all of
/// them are one project; a repository inside another, or a submodule, is a project of its own. The shell line reads the
/// same choices (`_side_a_project` in bridge/sidea_bridge.py) and walks folders the same way.
public enum ProjectAccounts {
    public typealias Choices = [String: String]

    /// The common git folder of the repository `folder` is in, links resolved; nil outside one. A worktree that is gone
    /// still counts as its repository's while the folder it was in does, as those in `.sidea-worktrees` do.
    public static func repository(of folder: String?) -> String? {
        guard let folder, folder.hasPrefix("/"), var here = existing(folder) else { return nil }
        while true {
            let link = here.appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: link.appendingPathComponent("HEAD").path) { return real(link.path) }
            if let git = line(of: link)?.dropPrefix("gitdir: ") { return common(URL(fileURLWithPath: git, relativeTo: folderURL(here.path))) }
            guard here.path != "/" else { return nil }
            here.deleteLastPathComponent()
        }
    }

    /// What to call a repository: its folder's name.
    public static func name(of repository: String) -> String {
        let url = URL(fileURLWithPath: repository)
        return (url.lastPathComponent.hasPrefix(".") ? url.deletingLastPathComponent() : url).lastPathComponent
    }

    /// The account sessions in `folder` run on, or nil for Automatic. It may be signed out: its sessions then wait for a
    /// sign-in instead of running on another. One removed from the library leaves its projects on Automatic.
    public static func account(for folder: String?, choices: Choices?, accounts: [Account]) -> Account? {
        guard let choices, !choices.isEmpty, let repository = repository(of: folder), let key = key(of: repository, in: choices) else { return nil }
        return accounts.first { $0.id == choices[key] && $0.provider == .claude }
    }

    /// The choices with `repository` on `account`, or back on Automatic for nil.
    public static func choosing(_ account: String?, for repository: String, in choices: Choices?) -> Choices? {
        var next = choices ?? [:]
        while let key = key(of: repository, in: next) { next[key] = nil }
        next[repository] = account
        return next.isEmpty ? nil : next
    }

    public static func forgetting(_ account: String, in choices: Choices?) -> Choices? {
        guard let next = choices?.filter({ $0.value != account }), !next.isEmpty else { return nil }
        return next
    }

    /// The logins Autopilot leaves where they are, by slot, each with the projects that keep it: a session there runs in a
    /// project that chose the account it is on. One on another account (it started before the choice, or under `sidea use`)
    /// keeps nothing.
    public static func kept(slots: [String: String], folders: [String: [String]], choices: Choices?, accounts: [Account]) -> [String: [String]] {
        guard choices?.isEmpty == false else { return [:] }
        return slots.reduce(into: [:]) { kept, slot in
            let mine = (folders[slot.key] ?? []).filter { account(for: $0, choices: choices, accounts: accounts)?.id == slot.value }
            let names = Set(mine.compactMap(repository(of:)).map(name(of:)))
            if !names.isEmpty { kept[slot.key] = names.sorted() }
        }
    }

    /// The stored name of `repository`. A path kept through a link, or spelled in another case, is the same folder.
    private static func key(of repository: String, in choices: Choices) -> String? {
        if choices[repository] != nil { return repository }
        guard let mine = identity(repository) else { return nil }
        return choices.keys.sorted().first { identity($0) == mine }
    }

    private static func identity(_ path: String) -> [Int]? {
        guard let found = try? FileManager.default.attributesOfItem(atPath: real(path) ?? path),
              let device = found[.systemNumber] as? Int, let file = found[.systemFileNumber] as? Int else { return nil }
        return [device, file]
    }

    /// A worktree's git folder says in `commondir` where its repository's is. One git has pruned is still named by its path.
    private static func common(_ git: URL) -> String? {
        if let shared = line(of: git.appendingPathComponent("commondir")) {
            return real(URL(fileURLWithPath: shared, relativeTo: folderURL(git.path)).path)
        }
        let parent = git.deletingLastPathComponent()
        return real((parent.lastPathComponent == "worktrees" ? parent.deletingLastPathComponent() : git).path)
    }

    /// The first line of a small file. A repository can hold anything under these names, so only a plain file is opened
    /// and only its start is read.
    private static func line(of url: URL) -> String? {
        guard let path = real(url.path), (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeRegular,
              let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 4096), let text = String(data: data, encoding: .utf8) else { return nil }
        return text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `folder` with its links resolved, or the nearest folder above it that is still there.
    private static func existing(_ folder: String) -> URL? {
        var url = URL(fileURLWithPath: folder).standardizedFileURL
        while true {
            if let path = real(url.path) { return folderURL(path) }
            guard url.path != "/" else { return nil }
            url.deleteLastPathComponent()
        }
    }

    private static func folderURL(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    private static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil }
}
