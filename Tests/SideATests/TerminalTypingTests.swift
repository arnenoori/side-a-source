import Foundation
@testable import SideA
import SideACore
import Testing

private final class OwnTmux {
    let base = URL(fileURLWithPath: "/tmp").appendingPathComponent("sa-type-\(UUID().uuidString.prefix(8))")
    let socket = "/private/tmp/tmux-\(getuid())/sidea-type-\(UUID().uuidString.prefix(8))"
    let tmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? ""
    var submitted: URL { base.appendingPathComponent("submitted") }

    func start(_ arguments: String = "") async throws -> Int {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let fake = base.appendingPathComponent("claude")
        try fakeClaude.replacingOccurrences(of: "sys.argv[1]", with: "'\(submitted.path)'").write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let started = await HostedSessions.process(tmux, ["-u", "-S", socket, "new-session", "-d", "-x", "100", "-y", "30", "exec \(fake.path) \(arguments)"], timeout: 10)
        try #require(started.status == 0, "tmux: \(started.errors)")
        var pid: Int?
        await eventually {
            pid = (try? String(contentsOf: URL(fileURLWithPath: submitted.path + ".pid"), encoding: .utf8)).flatMap { Int($0) }
            guard pid != nil else { return false }
            return await drawn(screen())
        }
        guard let pid else { throw TerminalTyping.Failure(message: "the fake never drew its screen") }
        return pid
    }

    private func drawn(_ screen: String) -> Bool { Hosting.ready(.claude, screen: screen) || Hosting.dialog(.claude, screen: screen) }

    func screen() async -> String { await HostedSessions.process(tmux, ["-u", "-S", socket, "capture-pane", "-p", "-e", "-J"], timeout: 5).output }
    func keys(_ text: String) async { _ = await HostedSessions.process(tmux, ["-u", "-S", socket, "send-keys", "-l", text], timeout: 5) }
    func press(_ key: String) async { _ = await HostedSessions.process(tmux, ["-u", "-S", socket, "send-keys", key], timeout: 5) }
    func lines() -> [String] { ((try? String(contentsOf: submitted, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

    func stop() async {
        _ = await HostedSessions.process(tmux, ["-S", socket, "kill-server"], timeout: 5)
        try? FileManager.default.removeItem(at: base)
        try? FileManager.default.removeItem(atPath: socket)
    }
}

@Test func aMessageIsTypedIntoASessionsOwnTmuxPane() async throws {
    let pane = OwnTmux()
    guard !pane.tmux.isEmpty else { return }
    do {
        let pid = try await pane.start()
        #expect(TerminalTyping.reach(pid: pid) == .tmux && TerminalTyping.inFront(pid))
        try await TerminalTyping.type("Please continue", into: pid, agent: .claude)
        #expect(pane.lines() == ["'Please continue'"])

        await pane.keys("half a thought")
        await eventually { Hosting.composer(.claude, screen: await pane.screen()) == .text("half a thought") }
        try await TerminalTyping.type("And then stop", into: pid, agent: .claude)
        #expect(pane.lines() == ["'Please continue'", "'And then stop'"])
        #expect(Hosting.composer(.claude, screen: await pane.screen()) == .text("half a thought"))
    } catch {
        await pane.stop()
        throw error
    }
    await pane.stop()

    let plain = OwnTmux()
    do {
        let pid = try await plain.start("plain")
        try await TerminalTyping.type("Please continue", into: pid, agent: .claude)
        #expect(plain.lines() == ["'Please continue'"])
    } catch {
        await plain.stop()
        throw error
    }
    await plain.stop()

    let asking = OwnTmux()
    do {
        let pid = try await asking.start("untrusted")
        await #expect(throws: TerminalTyping.Failure.asking) {
            try await TerminalTyping.type("Please continue", into: pid, agent: .claude)
        }
        #expect(asking.lines().isEmpty)
    } catch {
        await asking.stop()
        throw error
    }
    await asking.stop()
}

@Test func aMessageLeftTypedInASessionsPaneIsSentByTheSameMessageAgain() async throws {
    let pane = OwnTmux()
    guard !pane.tmux.isEmpty else { return }
    do {
        let pid = try await pane.start()
        await pane.keys("Please continue")
        await eventually { Hosting.composer(.claude, screen: await pane.screen()) == .text("Please continue") }
        try await TerminalTyping.type("Please continue", into: pid, agent: .claude)
        #expect(pane.lines() == ["'Please continue'"])
    } catch {
        await pane.stop()
        throw error
    }
    await pane.stop()
}

@Test func aDraftStaysWhereClaudesStashAlreadyHoldsOne() async throws {
    let pane = OwnTmux()
    guard !pane.tmux.isEmpty else { return }
    do {
        let pid = try await pane.start()
        let composer = { Hosting.composer(.claude, screen: await pane.screen()) }
        // A draft stashed earlier and nothing typed: the message goes, and the stashed one comes back after it.
        await pane.keys("older draft")
        await eventually { await composer() == .text("older draft") }
        await pane.press("C-s")
        await eventually { Hosting.stashed(screen: await pane.screen()) }
        try await TerminalTyping.type("Please continue", into: pid, agent: .claude)
        #expect(pane.lines() == ["'Please continue'"])
        #expect(await composer() == .text("older draft"))

        // A draft over a stashed one: Ctrl+S would put it in the older one's place, so nothing is typed.
        await pane.press("C-s")
        await eventually { Hosting.stashed(screen: await pane.screen()) }
        await pane.keys("newer draft")
        await eventually { await composer() == .text("newer draft") }
        await #expect(throws: TerminalTyping.Failure.held) { try await TerminalTyping.type("And then stop", into: pid, agent: .claude) }
        #expect(await composer() == .text("newer draft"))
        await pane.press("C-u")
        await pane.press("C-s")
        #expect(await eventually { await composer() == .text("older draft") })
        #expect(pane.lines() == ["'Please continue'"])
    } catch {
        await pane.stop()
        throw error
    }
    await pane.stop()
}

@Test func aDraftClaudesStashDoesntTakeIsNeverTypedAfter() async throws {
    let pane = OwnTmux()
    guard !pane.tmux.isEmpty else { return }
    do {
        let pid = try await pane.start("nostash")
        await pane.keys("half a thought")
        await eventually { Hosting.composer(.claude, screen: await pane.screen()) == .text("half a thought") }
        await #expect(throws: TerminalTyping.Failure.held) {
            try await TerminalTyping.type("wait, just make it a script of its own", into: pid, agent: .claude)
        }
        #expect(Hosting.composer(.claude, screen: await pane.screen()) == .text("half a thought"))
        #expect(pane.lines().isEmpty)
    } catch {
        await pane.stop()
        throw error
    }
    await pane.stop()
}

@MainActor @Test func settingsChangeInASessionsOwnTmuxPaneThroughClaudesPickers() async throws {
    let own = OwnTmux()
    guard !own.tmux.isEmpty else { return }
    let hosted = HostedSessions(root: own.base, bridge: { _ in Data() })
    do {
        let pid = try await own.start()
        let pane = try #require(await TerminalFocus.tmuxPane(of: pid))
        await TerminalTyping.lock(pane)
        var done = try await hosted.change(own: pane, model: "claude-sonnet-5-5", effort: "high", mode: nil)
        #expect(done == .init(model: "claude-sonnet-5-5", effort: "high"))
        #expect(own.lines() == ["MODEL Sonnet 5.5 high"])
        done = try await hosted.change(own: pane, model: nil, effort: nil, mode: "plan")
        let footer = await own.screen()
        #expect(done.mode == "plan" && Hosting.claudeMode(screen: footer) == "plan")
        TerminalTyping.unlock(pane)

        await TerminalTyping.lock(pane)
        let reply = Task { try await TerminalTyping.type("Please continue", into: pid, agent: .claude) }
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- proving nothing is typed while the lock is held
        try await Task.sleep(for: .milliseconds(500))
        #expect(!own.lines().contains("'Please continue'"), "\(own.lines())")
        TerminalTyping.unlock(pane)
        try await reply.value
        #expect(own.lines().last == "'Please continue'")
    } catch {
        await own.stop()
        throw error
    }
    await own.stop()
}
