import Foundation
@testable import SideA
import SideACore
import Testing

@MainActor @Test func aProjectsAccountIsKeptWithoutTheShellLineWhichIsAskedForFirst() async throws {
    let store = AccountStore.forTest()
    var calls: [[String]] = [], asked: [String] = []
    store.testBridge = { calls.append($0); return Data(#"{"installed":true}"#.utf8) }
    store.shellSwitching = false
    let git = store.root.appendingPathComponent("harbor/.git")
    try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
    try Data("ref: refs/heads/main\n".utf8).write(to: git.appendingPathComponent("HEAD"))
    let folder = git.deletingLastPathComponent().path
    let repository = try #require(ProjectAccounts.repository(of: folder))
    let studio = Account(name: "Studio", email: "studio@example.com", ready: true)
    var config = Configuration()
    config.accounts = [Account(name: "Personal", email: "you@example.com", ready: true), studio]
    store.config = config

    store.testShellLineAnswer = { asked.append($0); return false }
    await store.setProjectAccount(studio.id, for: repository)
    #expect(asked == ["To also run claude typed in harbor as Studio, Side A adds a line to ~/.zshrc. Turning off Switch in Terminal in Settings takes it out again."])
    #expect(!calls.contains { $0.first == "shell" }, "no line without a yes")
    #expect(store.projectAccount(folder)?.id == studio.id, "sessions Side A starts there still use it")

    await store.setProjectAccount(nil, for: repository)
    #expect(asked.count == 1 && store.projectAccount(folder) == nil)

    store.testShellLineAnswer = { asked.append($0); return true }
    await store.setProjectAccount(studio.id, for: repository)
    #expect(calls.contains(["shell", "on"]))
}
