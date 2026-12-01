import AppKit
import Darwin
import SideACore

/// Types a message into a session's own terminal tab: the last way in for a session idle in a terminal Side A doesn't
/// host, with no hook waiting and no app server to reach it through. What's typed is the user's own message to the
/// agent, the same as if they had typed it there. Only where the screen can be read: typed blind, a message lands after
/// whatever is in the prompt and goes with it.
enum TerminalTyping {
    enum Reach: Equatable, Sendable {
        /// A pane on the user's own tmux server: its screen can be read, so the composer is checked first.
        case tmux
        /// Ghostty's own scripting finds the tab by its tty but can't read its screen, so nothing is typed there.
        case ghostty

        var types: Bool { self == .tmux }
    }

    struct Failure: Error, Equatable {
        let message: String
        /// Trying again here can work once the session is ready or its question is answered. Otherwise a retry meets the
        /// same thing, or would type the text a second time.
        var retries = false

        static let asking = Failure(message: "The session is asking something; answer it first.", retries: true)
        static let notReady = Failure(message: "That session isn't ready for a message yet.", retries: true)
        static let held = Failure(message: "The session's message field already holds a draft.")
    }

    /// The first Ghostty whose scripting names each terminal's tty and takes typed text.
    static let ghostty = [1, 4]

    /// How the session's terminal takes typed text, or nil when it takes none. Looks only at processes, so a listing
    /// can ask it of every session.
    static func reach(pid: Int) -> Reach? {
        if TerminalFocus.inTmux(pid) { return .tmux }
        guard let host = TerminalFocus.host(of: pid), host.bundleID == "com.mitchellh.ghostty", host.tty != nil,
              let version = NSRunningApplication(processIdentifier: host.pid)?.bundleURL.flatMap({ Bundle(url: $0) })?
                  .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        return atLeast(version, ghostty) ? .ghostty : nil
    }

    static func atLeast(_ version: String, _ floor: [Int]) -> Bool {
        let parts = version.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        for (index, wanted) in floor.enumerated() {
            let have = index < parts.count ? parts[index] : 0
            if have != wanted { return have > wanted }
        }
        return true
    }

    /// Types the text and presses Enter. Refused unless the session is what its terminal shows in front, so nothing
    /// is typed at a shell or into a program the session started.
    static func type(_ text: String, into pid: Int, agent: Hosting.Agent) async throws(Failure) {
        let text = Hosting.clean(text)
        guard !text.isEmpty else { return }
        guard reach(pid: pid)?.types == true else { throw Failure(message: "Side A can't type into this session's terminal.") }
        guard inFront(pid) else { throw Failure(message: "The session isn't what its terminal shows right now.") }
        try await tmux(text, pid: pid, agent: agent)
    }

    static func inFront(_ pid: Int) -> Bool { TerminalFocus.inFront(pid) }


    @MainActor private static var held: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// One at a time per pane, as hosted sessions' composer lock: a reply typed while a settings change walks a
    /// picker would land in the picker, and two replies would paste into each other.
    @MainActor static func lock(_ pane: TerminalFocus.TmuxPane) async {
        let key = pane.socket + " " + pane.pane
        if held[key] == nil { held[key] = []; return }
        await withCheckedContinuation { held[key, default: []].append($0) }
    }

    @MainActor static func unlock(_ pane: TerminalFocus.TmuxPane) {
        let key = pane.socket + " " + pane.pane
        guard var waiting = held[key], !waiting.isEmpty else { held[key] = nil; return }
        let next = waiting.removeFirst()
        held[key] = waiting
        next.resume()
    }

    /// As a hosted reply goes: refused over a dialog or a draft nothing can set aside, pasted, and Enter only once the
    /// composer shows what was pasted.
    @MainActor private static func tmux(_ text: String, pid: Int, agent: Hosting.Agent) async throws(Failure) {
        guard let pane = await TerminalFocus.tmuxPane(of: pid) else { throw Failure(message: "The session's tmux pane could not be found.") }
        await lock(pane)
        defer { unlock(pane) }
        let run = { (args: [String], input: Data?) in
            await HostedSessions.process(pane.tmux, ["-u", "-S", pane.socket] + args, input: input, timeout: 5)
        }
        let screen = { await run(["capture-pane", "-p", "-e", "-J", "-t", pane.pane], nil).output }
        let shown = await screen()
        let way = Hosting.way(agent, sending: text, screen: shown)
        switch way {
        case .asking: throw .asking
        case .notReady: throw .notReady
        case .held: throw .held
        case .clear, .leftover, .draft: break
        }
        let press = { (key: String) in await run(["send-keys", "-t", pane.pane, key], nil).status == 0 }
        guard let before = await ComposerWay.clear(way, shown: shown, press: press, screen: screen) else { throw .held }
        // A send that pasted and never got its Enter in: the same message again only needs the Enter.
        if way != .leftover {
            let buffer = "sidea-type-\(getpid())-\(pid)"
            let pasted = await run(HostedSessions.paste(buffer: buffer, into: pane.pane), Data(text.utf8))
            guard pasted.status == 0 else {
                _ = await run(["delete-buffer", "-b", buffer], nil)
                throw Failure(message: "The text could not be typed into that session.")
            }
        }
        // Not its own text in the composer: Enter could send someone else's words or answer a dialog that just opened.
        guard let expected = await ComposerWay.owned(text, agent: agent, pasted: way != .leftover, screen: screen) else {
            throw Failure(message: "It's typed in but wasn't sent.")
        }
        // Claude Code can swallow an Enter that comes right after a paste: pressed again only while the composer
        // still shows exactly what was pasted, and never over a dialog.
        let verdict = { Hosting.verdict(agent, expected: expected, before: before, screen: await screen()) }
        var waited = 0.0
        for at in [0.0, 0.7, 2, 5] {
            try? await Task.sleep(for: .seconds(at - waited))
            waited = at
            switch at == 0 ? .pressEnter : await verdict() {
            case .taken, .stop: return
            case .unsent: throw Failure(message: "It may not have been sent.")
            case .pressEnter:
                guard await run(["send-keys", "-t", pane.pane, "Enter"], nil).status == 0 else { throw Failure(message: "It's typed in but wasn't sent.") }
            }
        }
        if await verdict() == .pressEnter { throw Failure(message: "It's typed in but wasn't sent.") }
    }
}

/// A store's way to type into terminals: what each running session's terminal takes, remembered for a moment so a
/// listing of every session doesn't walk the process table each time.
@MainActor final class TerminalTyper {
    private var known: [Int: (reach: TerminalTyping.Reach?, at: Date)] = [:]

    #if DEBUG
    /// Tests: these pids count as reachable, and what's typed to one is kept here instead.
    var staged: [Int: TerminalTyping.Reach]?
    private(set) var typed: [(pid: Int, text: String)] = []
    /// Tests: typing into a staged pid fails with this.
    var refusing: TerminalTyping.Failure?
    #endif

    func reach(_ live: LiveSession) -> TerminalTyping.Reach? {
        guard live.hosted == nil else { return nil }
        #if DEBUG
        if let staged { return staged[live.pid] }
        #endif
        if let found = known[live.pid], Date().timeIntervalSince(found.at) < 30 { return found.reach }
        let reach = TerminalTyping.reach(pid: live.pid)
        known = known.filter { Date().timeIntervalSince($0.value.at) < 300 }
        known[live.pid] = (reach, Date())
        return reach
    }

    /// Whether a message can be typed into the session's terminal: one whose screen Side A reads.
    func types(_ live: LiveSession) -> Bool { reach(live)?.types == true }

    func type(_ text: String, into live: LiveSession) async throws(TerminalTyping.Failure) {
        #if DEBUG
        if staged != nil {
            if let refusing { throw refusing }
            typed.append((live.pid, text))
            return
        }
        #endif
        try await TerminalTyping.type(text, into: live.pid, agent: live.provider == .codex ? .codex : .claude)
    }
}
