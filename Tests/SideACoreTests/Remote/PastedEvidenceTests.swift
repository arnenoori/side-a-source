import Foundation
@testable import SideACore
import Testing

// A reply of several lines Side A types is one paste, and Claude Code 2.1.289 to 2.1.332 logs it between whole-line tags
// in every line about it: the queue's enqueue and remove, the queued_command echo, and the prompt. Made-up words.
private let stamp = "\"timestamp\":\"2026-11-01T10:00:00.500Z\""
private let at = 1_793_527_200.5
private let reply = "Ship the pelican fix\n\n- keep the beak\n- drop the hat"

private func wrapped(_ text: String, id: String = "d05e") -> String { "<pasted_content id=\"\(id)\">\n\(text)\n</pasted_content id=\"\(id)\">" }

/// `text` as it stands inside a JSON string.
private func json(_ text: String) -> String {
    String(String(decoding: (try? JSONSerialization.data(withJSONObject: [text])) ?? Data(), as: UTF8.self).dropFirst().dropLast())
}

private func line(_ fields: String) -> Substring { Substring("{\(fields),\(stamp)}") }

@Test func everyQueueLineAboutAPastedReplyCarriesItsWords() {
    let logged = json(wrapped(reply))
    let lines: [(Substring, ClaudeQueueEvidence.Event)] = [
        (line(#""type":"queue-operation","operation":"enqueue","content":\#(logged)"#), .held(text: reply, at: at)),
        (line(#""type":"queue-operation","operation":"remove","reason":"absorbed_mid_turn","content":\#(logged)"#), .read(text: reply, at: at, from: .removed)),
        (line(#""type":"queue-operation","operation":"remove","content":\#(logged)"#), .letGo(text: reply, at: at)),
        (line(#""type":"attachment","attachment":{"type":"queued_command","prompt":\#(logged)}"#), .read(text: reply, at: at, from: .attachment)),
        (line(#""type":"attachment","attachment":{"type":"queued_command","prompt":[{"type":"text","text":\#(logged)}]}"#),
         .read(text: reply, at: at, from: .attachment)),
        (line(#""type":"user","message":{"content":\#(logged)}"#), .read(text: reply, at: at, from: .prompt)),
    ]
    for (line, event) in lines {
        let read = ClaudeQueueEvidence.event(line)
        #expect(read == event, "\(line)")
        if case .held(let text, _)? = read { #expect(ClaudeQueueEvidence.match(text, reply) == .exact) }
    }
}

@Test func aPhotoAheadOfAPastedReplyStillMatchesIt() {
    let logged = json("[Image #1] \n\n" + wrapped(reply))
    guard case .held(let text, _)? = ClaudeQueueEvidence.event(line(#""type":"queue-operation","operation":"enqueue","content":\#(logged)"#)) else {
        Issue.record("not read as held")
        return
    }
    #expect(ClaudeQueueEvidence.match(text, reply) == .exact)
}

@Test func aPastedPromptIsTheTurnWithTheWordsThatWereSent() {
    let turn = ClaudeQueueEvidence.turn(line(#""type":"user","uuid":"u1","message":{"content":\#(json(wrapped(reply)))}"#))
    #expect(turn?.id == "u1" && turn?.text == reply)
    // Claude Code's own notes are never pasted: a paste that starts like one is the user's turn.
    let note = "<system-reminder>\nfrom a log\n</system-reminder>"
    #expect(ClaudeQueueEvidence.turn(line(#""type":"user","uuid":"u2","message":{"content":\#(json(wrapped(note)))}"#))?.text == note)
    #expect(ClaudeQueueEvidence.turn(line(#""type":"user","uuid":"u3","message":{"content":\#(json(note))}"#)) == nil)
}

@Test func onlyClaudeCodesOwnTagLinesComeOff() {
    // A paste of a transcript keeps the tags it holds, so it matches the reply that held them.
    let quoted = wrapped("hello")
    guard case .held(let text, _)? = ClaudeQueueEvidence.event(line(#""type":"queue-operation","operation":"enqueue","content":\#(json(wrapped(quoted, id: "6f64")))"#)) else {
        Issue.record("not read as held")
        return
    }
    #expect(text == quoted && ClaudeQueueEvidence.match(text, quoted) == .exact)
    let prose = "It shows up as <pasted_content id=\"d05e\"> in the bubble"
    #expect(ClaudeQueueEvidence.event(line(#""type":"queue-operation","operation":"enqueue","content":\#(json(prose))"#)) == .held(text: prose, at: at))
}
