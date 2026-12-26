import Foundation
@testable import SideACore
import SideAProtocol
import Testing

/// Repositories as git lays them out, made by hand in a temporary folder that goes with the value.
final class RepositoryLayout {
    let root: URL
    init() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("project-accounts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: realpath(folder.path, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) } ?? folder.path)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    func path(_ name: String) -> String { root.appendingPathComponent(name).path }
    @discardableResult func folder(_ name: String) throws -> String {
        try FileManager.default.createDirectory(atPath: path(name), withIntermediateDirectories: true)
        return path(name)
    }
    func write(_ text: String, _ name: String) throws {
        try folder((name as NSString).deletingLastPathComponent)
        try text.write(toFile: path(name), atomically: true, encoding: .utf8)
    }
    /// A repository at `name`; returns its folder.
    @discardableResult func repository(_ name: String) throws -> String {
        try write("ref: refs/heads/main\n", "\(name)/.git/HEAD")
        return path(name)
    }
    /// A worktree of `repository` at `name`, anywhere.
    @discardableResult func worktree(_ name: String, of repository: String, id: String) throws -> String {
        try write("ref: refs/heads/\(id)\n", "\(repository)/.git/worktrees/\(id)/HEAD")
        try write("../..\n", "\(repository)/.git/worktrees/\(id)/commondir")
        try write("gitdir: \(path(repository))/.git/worktrees/\(id)\n", "\(name)/.git")
        return path(name)
    }
}

private let work = Account(id: "w", name: "Work", email: "you@work.example", ready: true, allowAuto: true)
private let personal = Account(id: "p", name: "Personal", email: "you@example.com", ready: true, allowAuto: true)

private func choosing(_ id: String?, _ folder: String, _ choices: ProjectAccounts.Choices? = nil) throws -> ProjectAccounts.Choices? {
    let repository = try #require(ProjectAccounts.repository(of: folder))
    return ProjectAccounts.choosing(id, for: repository, in: choices)
}

@Test func everyFolderAndWorktreeOfARepositoryIsOneProject() throws {
    let disk = try RepositoryLayout()
    let app = try disk.repository("code/app")
    let choices = try choosing("w", app)
    let folders = [app, app + "/", try disk.folder("code/app/apps/web"),
                   try disk.worktree("code/app/.sidea-worktrees/sa-app-1a2b", of: "code/app", id: "sa-app-1a2b"),
                   try disk.folder("code/app/.sidea-worktrees/sa-app-1a2b/apps/web"),
                   try disk.worktree("elsewhere/review", of: "code/app", id: "review"),
                   // Removed with its session, which can still be listed or resumed from the repository.
                   app + "/.sidea-worktrees/sa-app-gone/apps/web"]
    for folder in folders {
        #expect(ProjectAccounts.account(for: folder, choices: choices, accounts: [personal, work])?.id == "w", "\(folder)")
    }
    #expect(ProjectAccounts.name(of: try #require(ProjectAccounts.repository(of: folders[4]))) == "app")
    for folder in [try disk.folder("code"), try disk.repository("code/other"), try disk.repository("code/app-two"), "", "code/app", "/"] {
        #expect(ProjectAccounts.account(for: folder, choices: choices, accounts: [personal, work]) == nil, "\(folder)")
    }
    #expect(ProjectAccounts.account(for: nil, choices: choices, accounts: [work]) == nil)
    #expect(ProjectAccounts.account(for: app, choices: nil, accounts: [work]) == nil)
}

@Test func aRepositoryInsideAnotherIsItsOwnProject() throws {
    let disk = try RepositoryLayout()
    let outer = try disk.repository("outer"), inner = try disk.repository("outer/vendor/inner")
    try disk.write("ref: refs/heads/main\n", "outer/.git/modules/lib/HEAD")
    try disk.write("gitdir: ../.git/modules/lib\n", "outer/lib/.git")
    // An empty .git folder isn't a repository, and git looks past it.
    try disk.folder("outer/docs/.git")
    let library = [personal, work]
    var choices = try choosing("w", outer)
    let account = { (folder: String) in ProjectAccounts.account(for: folder, choices: choices, accounts: library)?.id }
    #expect(account(outer) == "w" && account(outer + "/docs") == "w")
    #expect(account(inner) == nil && account(disk.path("outer/lib")) == nil)
    choices = try choosing("p", inner, choices)
    #expect(account(outer) == "w" && account(inner) == "p" && account(disk.path("outer/lib")) == nil)
    choices = try choosing(nil, outer, choices)
    #expect(account(outer) == nil && account(inner) == "p")
    #expect(try choosing(nil, inner, choices) == nil)
}

@Test func aLinkToAProjectIsTheProject() throws {
    let disk = try RepositoryLayout()
    let app = try disk.repository("volumes/data/app")
    try disk.folder("volumes/data/app/src")
    try FileManager.default.createSymbolicLink(atPath: disk.path("app"), withDestinationPath: app)
    try FileManager.default.createSymbolicLink(atPath: disk.path("src"), withDestinationPath: app + "/src")
    for choices in [try choosing("w", app), try choosing("w", disk.path("app")), [disk.path("app") + "/.git": "w"]] {
        for folder in [app, disk.path("app"), disk.path("app/src"), disk.path("src")] {
            #expect(ProjectAccounts.account(for: folder, choices: choices, accounts: [work])?.id == "w", "\(folder)")
        }
        // The same project under two spellings is still one choice.
        #expect(try choosing("p", app, choices) == [app + "/.git": "p"])
    }
}

@Test func otherLayoutsOfAGitFolder() throws {
    let disk = try RepositoryLayout()
    // A bare repository beside its worktrees, with relative paths as git 2.48 can write them.
    try disk.write("ref: refs/heads/main\n", "bare/.bare/HEAD")
    try disk.write("gitdir: ./.bare\n", "bare/.git")
    try disk.write("../..\n", "bare/.bare/worktrees/main/commondir")
    try disk.write("gitdir: ../.bare/worktrees/main\n", "bare/main/.git")
    let repository = try #require(ProjectAccounts.repository(of: disk.path("bare/main")))
    #expect(repository == disk.path("bare/.bare") && repository == ProjectAccounts.repository(of: disk.path("bare")))
    #expect(ProjectAccounts.name(of: repository) == "bare")
    // git pruned the worktree's record; its folder is still the repository's.
    let app = try disk.repository("app")
    try disk.write("gitdir: \(app)/.git/worktrees/old\n", "old/.git")
    #expect(ProjectAccounts.repository(of: disk.path("old")) == app + "/.git")
    for junk in ["", "\n", "gitdir: ", "gitdir: /nowhere/.git\n", String(repeating: "x", count: 100_000)] {
        try disk.write(junk, "junk/.git")
        let found = ProjectAccounts.repository(of: disk.path("junk"))
        #expect(found == nil || found == disk.path("junk"), "\(junk.prefix(30))")
    }
}

@Test func theChoiceNamesAnAccountByItsID() throws {
    let disk = try RepositoryLayout()
    let app = try disk.repository("app")
    let choices = try choosing("w", app)
    let wanted = { (accounts: [Account]) in ProjectAccounts.account(for: app, choices: choices, accounts: accounts) }
    var renamed = work
    renamed.name = "Acme"
    #expect(wanted([personal, renamed])?.name == "Acme")
    // Another account taking the old name, or signed in with the same email, isn't it.
    var namesake = personal
    namesake.name = "Work"
    let twin = Account(id: "t", name: "Work too", email: work.email, ready: true, allowAuto: true)
    #expect(wanted([namesake, twin, renamed])?.id == "w")
    #expect(wanted([namesake, twin]) == nil)
    // Codex can hold the same email; the choice is a Claude account's.
    #expect(wanted([Account(id: "w", name: "Work", email: work.email, ready: true, provider: .codex)]) == nil)
    // Signed out, it is still the project's account: nothing else is.
    var out = work
    out.ready = false
    #expect(wanted([personal, out]) == out)
    #expect(ProjectAccounts.forgetting("w", in: choices) == nil && ProjectAccounts.forgetting("p", in: choices) == choices)
}

@Test func aLibraryKeepsItsProjectsAccounts() throws {
    var config = Configuration()
    config.accounts = [Account(name: "Work")]
    let plain = try JSONEncoder().encode(config)
    #expect(!String(decoding: plain, as: UTF8.self).contains("projectAccounts"))
    #expect(try JSONDecoder().decode(Configuration.self, from: plain).projectAccounts == nil)
    config.projectAccounts = ["/code/app/.git": config.accounts[0].id]
    #expect(try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(config)).validated().projectAccounts == config.projectAccounts)
}

@Test func onlyALoginAProjectsSessionsUseIsKept() throws {
    let disk = try RepositoryLayout()
    let app = try disk.repository("app"), other = try disk.repository("other")
    let tree = try disk.worktree("app/.sidea-worktrees/one", of: "app", id: "one")
    let slots = ["mac": "w", "b": "p"], accounts = [personal, work]
    let kept = { (folders: [String: [String]]) in
        ProjectAccounts.kept(slots: slots, folders: folders, choices: try? choosing("w", app), accounts: accounts)
    }
    #expect(kept(["mac": [other, app, tree], "b": [other]]) == ["mac": ["app"]])
    // Started there on another account: Autopilot treats it as any other.
    #expect(kept(["mac": [other], "b": [app]]).isEmpty)
    // A worktree elsewhere that was deleted: the app hands on the repository it was in.
    #expect(kept(["mac": [try #require(ProjectAccounts.repository(of: tree))]]) == ["mac": ["app"]])
    #expect(kept([:]).isEmpty)
    #expect(ProjectAccounts.kept(slots: slots, folders: ["mac": [app]], choices: nil, accounts: accounts).isEmpty)
    #expect(ProjectAccounts.kept(slots: slots, folders: ["mac": [app]], choices: try choosing("gone", app), accounts: accounts).isEmpty)
}
