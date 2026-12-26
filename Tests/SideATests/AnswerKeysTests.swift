import AppKit
@testable import SideA
import SideACore
import SwiftUI
import Testing

@MainActor @Suite struct AnswerKeysTests {
    private func key(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = [], cursor: AnswerKey.Press.Cursor = .nowhere,
                     repeats: Bool = false, commenting: Bool = false) -> AnswerKey? {
        AnswerKey.of(.init(code: code, characters: characters, flags: flags, repeats: repeats, cursor: cursor, commenting: commenting))
    }

    @Test func commandReturnAcceptsUnlessItBelongsToAnotherField() {
        #expect(key(36, "\r", .command) == .accept)
        #expect(key(76, "\r", [.command, .numericPad]) == .accept)
        #expect(key(36, "\r", .command, cursor: .request) == .accept)
        #expect(key(36, "\r", .command, cursor: .elsewhere) == nil)
        #expect(key(36, "\r", .command, commenting: true) == nil)
        #expect(key(36, "\r", [.command, .shift]) == nil)
        #expect(key(36, "\r") == nil)
        #expect(key(36, "\r", .command, repeats: true) == nil)
    }

    @Test(arguments: [AnswerKey.Press.Cursor.request, .elsewhere]) func commandDeleteNeverDeniesFromATextField(_ cursor: AnswerKey.Press.Cursor) {
        #expect(key(51, "\u{7F}", .command, cursor: cursor) == nil)
        #expect(key(51, "\u{7F}", .command) == .deny)
        #expect(key(51, "\u{7F}") == nil)
    }

    @Test func numbersPickOnlyWhenNobodyIsTyping() {
        #expect(key(18, "1") == .pick(0))
        #expect(key(21, "4") == .pick(3))
        #expect(key(29, "0") == nil)
        #expect(key(18, "1", cursor: .request) == nil)
        #expect(key(18, "1", .command) == nil)
        #expect(key(18, "1", .shift) == .pick(0), "a French keyboard")
        #expect(key(18, "!", .shift) == nil)
    }

    @Test func aKeyMeantForTheLostMessageFieldAnswersNothing() {
        let start = Date(), accept = AnswerKey.Press(code: 36, characters: "\r", flags: .command), one = AnswerKey.Press(code: 18, characters: "1")
        var wait = AnswerWait(now: start)
        func judge(_ press: AnswerKey.Press, _ at: TimeInterval) -> AnswerWait.Verdict { wait.judge(press, now: start.addingTimeInterval(at)) }
        #expect(judge(accept, 0.7) == .take(.accept))
        // Pressed again at once because nothing was sent: still the message's.
        wait = AnswerWait(now: start)
        #expect(judge(accept, 0.5) == .tooSoon)
        #expect(judge(accept, 0.7) == .tooSoon)
        #expect(judge(accept, 1.4) == .take(.accept))
        // The last word went into the message field just before the request took its place.
        wait = AnswerWait(now: start, typed: 0.1)
        #expect(judge(accept, 1.3) == .tooSoon)
        #expect(judge(accept, 2) == .take(.accept))

        // Typing went on for three seconds after the request took the field's place, then came the ⌘↩ to send it.
        wait = AnswerWait(now: start)
        for tenth in 1...30 { #expect(judge(.init(code: 0, characters: "a"), Double(tenth) / 10) == .pass) }
        #expect(judge(one, 3.1) == .tooSoon)
        #expect(judge(accept, 4) == .tooSoon)
        #expect(judge(accept, 4.7) == .take(.accept))
    }

    @Test func onlyCharactersNothingTakesPutOffAnAnswer() {
        let accept = AnswerKey.Press(code: 36, characters: "\r", flags: .command), later = Date().addingTimeInterval(5)
        let arrow = AnswerKey.Press(code: 125, characters: "\u{F701}", flags: [.function, .numericPad])
        let copy = AnswerKey.Press(code: 8, characters: "c", flags: .command), note = AnswerKey.Press(code: 0, characters: "a", cursor: .request)
        for press in [arrow, copy, note] {
            var wait = AnswerWait()
            let verdicts = [wait.judge(press, now: later), wait.judge(accept, now: later)]
            #expect(verdicts == [.pass, .take(.accept)])
        }
    }

    /// The last session stays on screen while the next one loads: its request is still drawn, and must not be answered.
    @Test func keysAnswerOnlyTheSelectedSession() async throws {
        let store = AccountStore.forTest()
        var sent = 0
        _ = try add("npm test", to: store) { _ in sent += 1 }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SessionActions(model: store.sessions, sessionID: "one"))
        window.contentView = host
        defer { window.contentView = nil }
        func watcher(_ view: NSView) -> AnswerKeys.Watcher? {
            if let found = view as? AnswerKeys.Watcher { return found }
            for child in view.subviews { if let found = watcher(child) { return found } }
            return nil
        }
        #expect(await eventually { host.layoutSubtreeIfNeeded(); return watcher(host) != nil })
        let keys = try #require(watcher(host))

        store.sessions.selectedID = "two"
        #expect(!keys.take(.accept) && !keys.take(.deny))
        #expect(sent == 0 && store.island.pending.count == 1)
        store.sessions.selectedID = "one"
        #expect(keys.take(.accept))
        #expect(sent == 1 && store.island.pending.isEmpty)
    }

    private func add(_ command: String, to store: AccountStore, _ answered: @escaping (IslandAnswer) -> Void) throws -> Island.Pending {
        let request = try request(["tool_name": "Bash", "tool_input": ["command": command]])
        let id = store.island.add(request, account: nil, respond: answered)
        return try #require(store.island.pending.first { $0.id == id })
    }

    private func request(_ body: [String: Any], agent: String = "claude") throws -> IslandRequest {
        let message: [String: Any] = ["v": 1, "agent": agent, "request": body.merging(["session_id": "one", "cwd": "/Users/you/studio"]) { a, _ in a }]
        return try #require(IslandRequest(message: JSONSerialization.data(withJSONObject: message)))
    }

    @Test func commandReturnSendsNothingForADestructiveRequest() throws {
        let store = AccountStore.forTest()
        var sent = 0
        let item = try add("rm -rf build", to: store) { _ in sent += 1 }
        #expect(item.request.risk == .destructive)
        store.island.accept(item)
        #expect(sent == 0)
        #expect(store.island.pending.map(\.id) == [item.id])
    }

    @Test func commandReturnSendsNothingWhenPartOfTheCommandIsOutOfSight() throws {
        let store = AccountStore.forTest()
        var sent = 0
        let item = try add("npm test" + String(repeating: "\n", count: 12) + "npm run lint", to: store) { _ in sent += 1 }
        #expect(item.request.risk != .destructive && item.request.hidesText)
        store.island.accept(item)
        #expect(sent == 0 && store.island.pending.count == 1)
        store.island.accept(item, clicked: true)
        #expect(sent == 1 && store.island.pending.isEmpty)
    }

    @Test func commandReturnAllowsAnOrdinaryRequest() throws {
        let store = AccountStore.forTest()
        var sent: [IslandAnswer] = []
        store.island.accept(try add("npm test", to: store) { sent.append($0) })
        guard case .allow? = sent.first, sent.count == 1 else { Issue.record("sent \(sent)"); return }
        #expect(store.island.pending.isEmpty)
    }

    private func label(_ tool: String, _ contents: String?...) throws -> String {
        let rules = contents.map { content in
            var rule = ["toolName": tool]
            rule["ruleContent"] = content
            return rule
        }
        let suggestion: [String: Any] = ["type": "addRules", "rules": rules, "behavior": "allow", "destination": "localSettings"]
        let request = try request(["tool_name": "Bash", "tool_input": ["command": "npm test"], "permission_suggestions": [suggestion]])
        return request.alwaysLabel(try #require(request.suggestions.first))
    }

    @Test func theAlwaysButtonNamesItsRule() throws {
        #expect(try label("Bash", "npm test") == "Always allow npm test")
        #expect(try label("Bash", "npm test:*") == "Always allow npm test commands")
        #expect(try label("Bash", "git status", "python3:*", "npm run lint") == "Always allow git status and 2 more")
        #expect(try label("WebFetch", "domain:example.com") == "Always allow WebFetch(domain:example.com)")
        #expect(try label("mcp__maps__search", nil) == "Always allow mcp__maps__search")
        let long = try label("Bash", "npm test -- --watch=false --reporter=verbose tests/settings")
        #expect(long == "Always allow npm test -- --…ests/settings")

        let patch = "*** Begin Patch\n*** Update File: Sources/Login.swift\n@@\n-a\n+b\n*** End Patch"
        let codex = try request(["tool_name": "apply_patch", "tool_input": ["command": patch]], agent: "codex")
        #expect(codex.alwaysLabel(try #require(codex.suggestions.first)) == "Allow edits to Login.swift this session")
    }
}
