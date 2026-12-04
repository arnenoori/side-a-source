import Foundation
@testable import SideA
import SideAProtocol
import SideASessionKit
import Testing

private func message(_ seq: Int, _ role: TranscriptRole, _ text: String? = nil, tools: [TranscriptTool] = [], inherited: Bool = false) -> TranscriptMessage {
    TranscriptMessage(seq: seq, uuid: "u\(seq)", role: role, at: Double(seq), inherited: inherited, text: text, tools: tools)
}

private func page(_ messages: [TranscriptMessage], generation: String = "g1", before: String? = nil, replaced: [TranscriptMessage] = [], after: String = "a") -> TranscriptPage {
    let object: [String: Any?] = [
        "sessionID": "claude-s1", "generation": generation, "messages": [], "replaced": [], "before": before, "after": after, "hasMoreAfter": false,
        "count": messages.count, "inheritedBefore": 0, "reset": false,
    ]
    // Built through its decoder, as the bridge's reply is, then given the messages.
    let data = try! JSONSerialization.data(withJSONObject: object.compactMapValues { $0 }) // swiftlint:disable:this force_try
    var json = try! JSONSerialization.jsonObject(with: data) as! [String: Any] // swiftlint:disable:this force_try force_cast
    json["messages"] = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(messages)) // swiftlint:disable:this force_try
    json["replaced"] = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(replaced)) // swiftlint:disable:this force_try
    return try! JSONDecoder().decode(TranscriptPage.self, from: JSONSerialization.data(withJSONObject: json)) // swiftlint:disable:this force_try
}

@Test func theMacsWindowKeepsWordsForItsMessageViewAndStepsForTheLayout() {
    let run = TranscriptTool(id: "t1", name: "Bash", summary: "swift test", action: .command("swift test"), status: .failed, startedAt: 2, endedAt: 9, output: "1 failure")
    let window = WireWindow(page([message(1, .user, "fix it"), message(2, .thinking, "hm"), message(3, .tools, tools: [run]), message(4, .assistant, "Done.\n\n```swift\nlet a = 1\n```"),
                                  message(5, .compact, "Compacted")]))
    // Words are laid out once, off the main thread, in the shape the Mac's message view already draws.
    #expect(window.prepared.keys.sorted() == [1, 4, 5])
    #expect(window.prepared[1]?.role == "user" && window.prepared[1]?.text == "fix it" && window.prepared[1]?.key == "w1")
    #expect(window.prepared[4]?.segments.map(\.kind) == [.prose, .code] && window.prepared[5]?.role == "compact")
    // Steps and thinking are the layout's, with what the old view dropped: status, time and output.
    let items = MacLayout.items(messages: window.messages, earlier: 0, working: false)
    #expect(items.map(\.id) == ["m-1", "t-thinking-2", "t-t1", "m-4", "m-5", "end-4"], "\(items.map(\.id))")
    guard case .tool(let step) = items[2] else { return #expect(Bool(false)) }
    #expect(step.status == .failed && step.duration == 7 && step.output == "1 failure" && ToolLabel(step).accessibilityText == "Ran swift test")
    #expect(WireWindow.classic(.tools) == nil && WireWindow.classic(.thinking) == nil && WireWindow.classic(.error) == "error")
}

@Test func anEarlierPageJoinsTheFrontOnce() {
    var window = WireWindow(page([message(5, .user, "later"), message(6, .assistant, "reply")], before: "c5"))
    #expect(window.before?.raw == "c5")
    window.prepend(page([message(3, .user, "earlier"), message(4, .assistant, "ok"), message(5, .user, "later")], before: "c3"))
    #expect(window.messages.map(\.seq) == [3, 4, 5, 6] && window.before?.raw == "c3" && window.prepared[3]?.text == "earlier")
    // The start of the conversation: nothing is before it.
    window.prepend(page([message(1, .user, "first")]))
    #expect(window.messages.map(\.seq) == [1, 3, 4, 5, 6] && window.before == nil)
    // A page of a rebuilt transcript doesn't belong to this window.
    window.prepend(page([message(0, .user, "other")], generation: "g2", before: "x"))
    #expect(window.messages.map(\.seq) == [1, 3, 4, 5, 6] && window.before == nil)
}

@MainActor @Test func theWindowsKeptAreTheOnesOpenedLast() {
    let desk = SessionDesk(prefs: SessionPrefs(defaults: temporaryDefaults()))
    for index in 0..<(SessionDesk.wireKept + 3) {
        desk.wire["c\(index)"] = WireWindow(page([message(1, .user, "hi")]))
        desk.keepWire("c\(index)")
    }
    desk.keepWire("c3")
    desk.wire["new"] = WireWindow(page([message(1, .user, "hi")]))
    desk.keepWire("new")
    #expect(desk.wire.count == SessionDesk.wireKept && desk.wire["c0"] == nil && desk.wire["c3"] != nil && desk.wire["c4"] == nil && desk.wire["new"] != nil)
}

@Test func wireDeltasReplaceRowsAndPreserveEarlierPagesAndPreparedWords() {
    var window = WireWindow(page([message(3, .user, "question"), message(4, .assistant, "partial")], before: "g1.3.0", after: "g1.4.0"))
    window.prepend(page([message(1, .user, "first"), message(2, .assistant, "unchanged")]))
    let original = window.prepared[2]?.segments.map { String($0.text.characters) }
    let revision = window.revision
    let merged = window.append(page([message(5, .assistant, "another")], replaced: [message(4, .assistant, "complete")], after: "g1.5.1"))
    #expect(merged)
    #expect(window.messages.map(\.seq) == [1, 2, 3, 4, 5])
    #expect(window.prepared[4]?.text == "complete")
    #expect(window.prepared[2]?.segments.map { String($0.text.characters) } == original)
    #expect(window.starts == [2, 4])
    #expect(window.after.raw == "g1.5.1" && window.before == nil && window.revision > revision)
    let rebuilt = window.append(page([message(6, .user, "rebuilt")], generation: "g2"))
    #expect(!rebuilt)
    #expect(window.messages.map(\.seq) == [1, 2, 3, 4, 5])
}

@Test func classicTurnAndDayMarkersAreBuiltInOnePass() {
    let messages = [SessionMessage(role: "compact", text: "summary", tools: [], uuid: "1", ts: 1, inherited: false, model: nil),
                    SessionMessage(role: "assistant", text: "reply", tools: [], uuid: "2", ts: nil, inherited: false, model: nil),
                    SessionMessage(role: "tool", text: "step", tools: [], uuid: "3", ts: 2, inherited: false, model: nil),
                    SessionMessage(role: "user", text: "next", tools: [], uuid: "4", ts: 4000, inherited: false, model: nil),
                    SessionMessage(role: "error", text: "failed", tools: [], uuid: "5", ts: 4001, inherited: false, model: nil)]
    let markers = ClassicMarkers(messages)
    #expect(markers.starts == [1, 4])
    #expect(Set(markers.days.keys) == [0, 3])
}

@MainActor @Test func changedHiddenWindowsAreInvalidatedWhileTheOpenWireWindowKeepsItsCursor() {
    let store = AccountStore.forTest(), defaults = temporaryDefaults()
    let model = SessionStore(store: store, prefs: SessionPrefs(defaults: defaults))
    // A harness source enables the wire path in a demo, without starting an interpreter in this test.
    model.transcriptSource = (home: store.root, bridge: store.root.appendingPathComponent("fixture.py"), python: "/usr/bin/python3", root: store.root)
    model.selectedID = "s1"
    model.desk.wire["s1"] = WireWindow(page([message(1, .user, "question")], after: "g1.1.0"))
    model.invalidate("s1")
    #expect(model.desk.wire["s1"]?.after.raw == "g1.1.0")
    model.selectedID = "s2"
    model.invalidate("s1")
    #expect(model.desk.wire["s1"] == nil)
    model.selectedID = "s1"
    model.desk.wire["s1"] = WireWindow(page([message(1, .user, "question")]))
    defaults.set(true, forKey: SessionPrefs.classicKey)
    model.invalidate("s1")
    #expect(model.desk.wire["s1"] == nil)
}
