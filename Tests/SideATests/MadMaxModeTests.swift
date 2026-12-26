import AppKit
import Foundation
@testable import SideA
import SideACore
import Testing

/// Mad Max in the app: off until its own switch is clicked, and nothing of it left behind when it is off or Side A quits.
/// Each test has a folder of its own, so no hook or settings file of the person running it is read or written.
@MainActor struct MadMaxModeTests {
    private let request = IslandRequest(agent: .claude, cwd: "/Users/you/studio", tool: "Bash", action: .command("npm test"))

    private func gate(_ root: URL) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent("runtime/mad-max").path) }

    private func started(_ root: URL, quits: NotificationCenter = NotificationCenter()) -> MadMaxMode {
        let mode = MadMaxMode(root: root) { Issue.record("\($0)") }
        mode.start(quits: quits)
        return mode
    }

    @Test func aNewUserHasItOffAndEveryRequestIsShown() {
        let root = TestRoots.make(), mode = started(root)
        #expect(!mode.settings.on && !gate(root))
        #expect(mode.answer(request, session: "Studio") == nil)
    }

    /// Whatever an update finds, or a program wrote: the file never turns it on.
    @Test(arguments: [#"{"on": true}"#, #"{"on": true, "off": ["deleting"], "patterns": "npm publish", "guarded": "ask"}"#, "true", "not json"])
    func noFileTurnsItOn(_ saved: String) throws {
        let root = TestRoots.make(), runtime = root.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        try Data(saved.utf8).write(to: root.appendingPathComponent("mad-max.json"))
        // As a crash leaves it: the Side A that wrote it is gone.
        try Data("999999999".utf8).write(to: runtime.appendingPathComponent("mad-max"))
        let mode = started(root)
        #expect(!mode.settings.on && !gate(root))
        #expect(mode.answer(request, session: "Studio") == nil)
    }

    @Test func onlyWhileItIsOnAreRequestsAccepted() {
        let root = TestRoots.make(), mode = started(root)
        mode.update { $0[.deleting] = false }
        #expect(!mode.settings.on && !gate(root), "changing a guard doesn't turn it on")

        mode.update { $0.on = true }
        #expect(gate(root) && mode.answer(request, session: "Studio") == .allow)

        mode.update { $0.on = false }
        #expect(!gate(root) && mode.answer(request, session: "Studio") == nil)
    }

    @Test func quittingLeavesNothingAndTheNextStartIsOff() throws {
        let root = TestRoots.make(), quits = NotificationCenter(), mode = started(root, quits: quits)
        mode.update { $0.on = true }
        mode.update { $0.patterns = "npm publish" }
        #expect(gate(root))
        quits.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(!gate(root))
        let saved = try String(contentsOf: root.appendingPathComponent("mad-max.json"), encoding: .utf8)
        #expect(!saved.contains(#""on""#))

        let next = started(root)
        #expect(!next.settings.on && next.settings.patterns == "npm publish" && !gate(root))
    }
}
