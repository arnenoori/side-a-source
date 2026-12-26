import Foundation
import SideACore
import SideAProtocol

/// A session in a pane of the user's own tmux server: `claude` typed by hand, not started by Side A. The Mac's `TerminalTyping`
/// by the same rules: a reply is typed there as the user's own message while the session is idle, only when its composer can be
/// read and holds nothing. Side A never ends, resizes or presses keys in such a pane.
struct OwnPane: Sendable, Equatable {
    let socket: String
    let pane: String
    let tty: String

    /// The pane the process runs in, or nil: no tmux, Side A's own server, or something else in front of it.
    /// Reads `/proc` only, so it can be asked of every session at each look.
    static func of(pid: Int) -> OwnPane? {
        #if os(Linux)
        guard let environ = FileManager.default.contents(atPath: "/proc/\(pid)/environ"),
              let tty = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/fd/0") else { return nil }
        var values: [String: String] = [:]
        for entry in environ.split(separator: 0) {
            let pair = String(decoding: entry, as: UTF8.self).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if pair.count == 2 { values[String(pair[0])] = String(pair[1]) }
        }
        return OwnPane(pid: pid, environment: values, tty: tty) { id in
            (try? String(contentsOfFile: "/proc/\(id)/stat", encoding: .utf8)).flatMap(Stat.init)
        }
        #else
        return nil
        #endif
    }

    init?(pid: Int, environment: [String: String], tty: String, stat: (Int) -> Stat?) {
        // TMUX is `<socket>,<server pid>,<session>`, and the socket's path may hold commas.
        let parts = (environment["TMUX"] ?? "").split(separator: ",", omittingEmptySubsequences: false)
        guard environment["SIDE_A_HOSTED"] == nil, parts.count >= 3, let server = Int(parts[parts.count - 2]), let pane = environment["TMUX_PANE"],
              pane.hasPrefix("%"), tty.hasPrefix("/dev/") else { return nil }
        let socket = parts.dropLast(2).joined(separator: ",")
        guard socket.hasPrefix("/"), (socket as NSString).lastPathComponent != "sidea",
              let own = stat(pid), own.group > 0, own.group == own.front else { return nil }
        // Both variables are inherited by a terminal opened from a pane (an editor's, a graphical one), which is not that pane:
        // the program tmux itself started must be above this one, on the same terminal.
        var above = own
        for _ in 0..<32 where above.parent != server {
            guard above.parent > 1, let next = stat(above.parent) else { return nil }
            above = next
        }
        guard above.parent == server, above.terminal == own.terminal else { return nil }
        self.socket = socket; self.pane = pane; self.tty = tty
    }

    /// The fields of `/proc/<pid>/stat` this needs. `front` is the process group the terminal reads keys for: another one's while
    /// this is stopped with Ctrl-Z or behind an editor it opened.
    struct Stat {
        let parent: Int, group: Int, terminal: Int, front: Int

        init?(_ line: String) {
            // The name in parentheses may itself hold spaces and parentheses. After it: state, parent, group, session, terminal, front.
            guard let name = line.lastIndex(of: ")") else { return nil }
            let fields = line[line.index(after: name)...].split(separator: " ").prefix(6).dropFirst().compactMap { Int($0) }
            guard fields.count == 5 else { return nil }
            parent = fields[0]; group = fields[1]; terminal = fields[3]; front = fields[4]
        }
    }
}

extension LiveBuilder {
    /// `replyTyped` is the protocol's word for this, which phones already know from the Mac.
    static func offerReply(_ session: inout RemoteSession) {
        if session.status == .idle {
            session.abilities.insert(.replyTyped)
            session.abilityReasons?[SessionAbility.type.rawValue] = nil
            if session.abilityReasons?.isEmpty == true { session.abilityReasons = nil }
        } else {
            session.abilityReasons = [SessionAbility.type.rawValue: "It takes a reply once its turn is over."]
        }
    }
}

extension HostedTmux {
    /// Pastes `raw` into the user's own pane and presses Enter once the composer shows it.
    func type(into own: OwnPane, agent: Hosting.Agent, text raw: String) async throws {
        guard let tmux else { throw Failure.unavailable }
        let text = Hosting.clean(raw)
        guard !text.isEmpty else { throw Failure.refused("There's nothing to send.") }
        // One message at a time: a second one would land behind the first and go with it.
        guard typing.insert(own.socket + own.pane).inserted else { throw Failure.busy }
        defer { typing.remove(own.socket + own.pane) }
        let environment = env()
        func run(_ arguments: [String], input: Data? = nil) async -> ProcessResult {
            await Run.process(tmux, ["-u", "-S", own.socket] + arguments, environment: environment, input: input, timeout: 5)
        }
        func screen() async -> String { await run(["capture-pane", "-p", "-e", "-J", "-t", own.pane]).output }

        // The pane's number comes from the process's environment, which a program started from it can carry elsewhere.
        let found = await run(["display-message", "-p", "-t", own.pane, "#{pane_tty} #{pane_in_mode} #{pane_synchronized}"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard found.hasPrefix(own.tty + " ") else { throw Failure.failed("The session's tmux pane couldn't be found.") }
        // Enter would go to the window's other panes as well, and run what stands there.
        guard !found.hasSuffix(" 1") else { throw Failure.failed("Its tmux window sends keys to all its panes (synchronize-panes). Turn that off on the computer, then try again.") }
        guard found == own.tty + " 0 0" else { throw Failure.failed("Its tmux pane is in copy mode. Leave that on the computer, then try again.") }

        let way = Hosting.way(agent, sending: text, screen: await screen())
        switch way {
        case .asking: throw Failure.waiting
        case .draft, .held: throw Failure.busy
        case .notReady: throw Failure.failed("That session isn't ready for a message yet.")
        case .clear, .leftover: break
        }
        if way != .leftover {
            let buffer = "sidea-type-\(getpid())-\(own.pane.dropFirst())"
            guard await run(["load-buffer", "-b", buffer, "-", ";", "paste-buffer", "-p", "-d", "-b", buffer, "-t", own.pane], input: Data(text.utf8)).status == 0 else {
                _ = await run(["delete-buffer", "-b", buffer])
                throw Failure.failed("It couldn't be pasted.")
            }
        }
        // Someone may be typing here too: Enter only over exactly what was pasted.
        var expected: String?
        for _ in 0..<20 {
            expected = Hosting.owned(sent: text, agent: agent, screen: await screen())
            if expected != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let expected else { throw Failure.failed("It's typed in but wasn't sent.") }
        // Claude Code can swallow an Enter that comes right after a paste, so it is pressed again while the text still stands there.
        var pressed = false
        for pause in [60, 700, 1300] {
            try? await Task.sleep(for: .milliseconds(pause))
            switch Hosting.verdict(agent, expected: expected, screen: await screen()) {
            case .taken where pressed, .stop where pressed: return
            case .taken, .stop, .unsent: throw Failure.failed("It may not have been sent.")
            case .pressEnter:
                guard await run(["send-keys", "-t", own.pane, "Enter"]).status == 0 else { throw Failure.failed("It's typed in but wasn't sent.") }
                pressed = true
            }
        }
        try? await Task.sleep(for: .milliseconds(700))
        if Hosting.verdict(agent, expected: expected, screen: await screen()) == .pressEnter { throw Failure.failed("It's typed in but wasn't sent.") }
    }
}
