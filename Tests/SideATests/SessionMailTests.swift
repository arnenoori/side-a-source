import Foundation
import os
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor private func working() throws -> (AccountStore, LiveSession) {
    let store = AccountStore(demo: true, root: FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString.prefix(8))"))
    store.island.installed[.claude] = true
    let object: [String: Any] = ["pid": 4343, "id": "s-mail", "status": "busy", "agent": "claude", "cwd": "/tmp/app", "started": 1_700_000_000]
    let live = try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object))
    store.sessions.live.append(live)
    return (store, live)
}

@MainActor private func mail(_ store: AccountStore) -> [String: Any]? {
    let file = store.root.appendingPathComponent("runtime/mail/4343.json")
    return (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
}

/// A second note before the session took the first goes with it, not over it; and a note never takes a stop's place.
@MainActor @Test func aNoteJoinsAnUnreadNoteAndWaitsBehindAStop() throws {
    let (store, live) = try working()
    try store.sessions.leaveMail("note", text: "first", to: live)
    try store.sessions.leaveMail("note", text: " second ", to: live)
    #expect(mail(store)?["kind"] as? String == "note" && mail(store)?["text"] as? String == "first\n\nsecond")

    try store.sessions.leaveMail("stop", to: live)
    #expect(throws: SessionStore.MailError.stopWaiting) { try store.sessions.leaveMail("note", text: "third", to: live) }
    #expect(mail(store)?["kind"] as? String == "stop")
    // Acted on, it still holds the response it ended for a few seconds; after that a note goes.
    let file = store.root.appendingPathComponent("runtime/mail/4343.json")
    try JSONSerialization.data(withJSONObject: ["kind": "stop", "since": Date().timeIntervalSince1970 - 1]).write(to: file)
    #expect(throws: SessionStore.MailError.stopWaiting) { try store.sessions.leaveMail("note", text: "third", to: live) }
    try JSONSerialization.data(withJSONObject: ["kind": "stop", "since": Date().timeIntervalSince1970 - SessionStore.stopHold - 1]).write(to: file)
    try store.sessions.leaveMail("note", text: "fourth", to: live)
    #expect(mail(store)?["kind"] as? String == "note" && mail(store)?["text"] as? String == "fourth")
}

/// A hook takes a note by renaming it away while notes keep coming, as tool calls finish while the phone sends: every note
/// reaches the session once. Reading the unread one and writing the two over it let a hook take the first in between,
/// and then get it a second time inside the joined note.
@MainActor @Test func notesSentWhileAHookTakesThemEachArriveOnce() throws {
    let (store, live) = try working()
    let file = store.root.appendingPathComponent("runtime/mail/4343.json")
    let taken = OSAllocatedUnfairLock(initialState: [String]())
    let done = OSAllocatedUnfairLock(initialState: false)
    let finished = DispatchSemaphore(value: 0)
    let hook = Thread {
        defer { finished.signal() }
        // island_hook's `take`: claim by rename, then read what was claimed.
        let claim = file.path + ".hook", deadline = Date().addingTimeInterval(120)
        while Date() < deadline, !done.withLock({ $0 }) {
            guard rename(file.path, claim) == 0, let data = FileManager.default.contents(atPath: claim),
                  let note = try? JSONDecoder().decode([String: String].self, from: data), let text = note["text"] else { continue }
            unlink(claim)
            taken.withLock { $0.append(text) }
        }
    }
    hook.start()
    let sent = (0..<400).map { "note \($0)" }
    for text in sent { try store.sessions.leaveMail("note", text: text, to: live) }
    done.withLock { $0 = true }
    #expect(finished.wait(timeout: .now() + 10) == .success)
    let arrived = (taken.withLock { $0 } + [mail(store)?["text"] as? String].compactMap { $0 }).flatMap { $0.components(separatedBy: "\n\n") }
    #expect(arrived.sorted() == sent.sorted(), "\(arrived.count) arrived for \(sent.count) sent")
    #expect(!FileManager.default.fileExists(atPath: file.path + ".joining"))
}

/// The phone's reply to a working session goes as a note; with "Stop before next step" waiting it is refused, not
/// written over the stop.
@MainActor @Test func aReplyAfterStopBeforeNextStepIsRefusedAndTheStopStays() async throws {
    let (store, live) = try working()
    let commands = SessionCommands(store: store)
    let key = WireBuilders.key(live)
    #expect(try await commands.reply(key, .init(text: "one")).delivery == .note)
    #expect(try await commands.reply(key, .init(text: "two")).delivery == .note)
    #expect(mail(store)?["text"] as? String == "one\n\ntwo")
    _ = try await commands.interrupt(key, when: .nextStep)
    await #expect(throws: SessionCommands.Failure.self) { try await commands.reply(key, .init(text: "three")) }
    do throws(SessionCommands.Failure) {
        _ = try await commands.reply(key, .init(text: "three"))
    } catch {
        #expect(error.status == 409 && error.code == .cannotDeliver && error.message.hasPrefix("A stop is waiting"))
    }
    #expect(mail(store)?["kind"] as? String == "stop" && mail(store)?["text"] == nil)
}
