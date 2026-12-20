#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import SideAProtocol
import SideAProtocolFixtures
import Testing

private enum ModeClass: CaseIterable {
    case asking, permissive, unknown

    var modes: [PermissionMode?] {
        switch self {
        case .asking: [.default, .plan, .acceptEdits]
        case .permissive: [.auto, .dontAsk, .bypassPermissions, .never, .dangerFullAccess]
        case .unknown: [nil, PermissionMode(rawValue: "future")]
        }
    }
}

private enum ReplyClass: CaseIterable {
    case plain, shell, slash, hidden, keys, followUp, note, queuedNote, queued, steer

    var texts: [String] {
        switch self {
        case .plain: ["Check the tests", "\tCheck main/dev\nCafé"]
        case .shell: ["!echo you", " \u{200B}!echo you", "\u{FEFF}!echo you", "!\u{0301}echo you", "!\u{FE0F}echo you"]
        case .slash: ["/clear", "\u{200B}/clear", "/\u{0301}clear"]
        case .hidden: ["Hi\u{2060}you", "Hi\u{0007}", "Hi\r\nalex", "Hi\u{202E}alex"]
        default: ["Check the tests"]
        }
    }

    func reply(_ text: String) -> RemoteReply {
        switch self {
        case .keys: RemoteReply(text: "", mode: .keys, keys: [.enter])
        case .followUp: RemoteReply(text: text, mode: .followUp)
        case .note: RemoteReply(text: text, mode: .note)
        case .queuedNote: RemoteReply(text: text, mode: .note, submit: .queue)
        case .queued: RemoteReply(text: text, submit: .queue)
        case .steer: RemoteReply(text: text, submit: .steer)
        default: RemoteReply(text: text)
        }
    }

    func level(_ mode: ModeClass, granted: Bool) -> ConfirmLevel {
        if self == .shell || self == .keys || mode == .unknown { return .biometric }
        if mode == .asking { return .unlock }
        return granted && self != .slash && self != .hidden ? .unlock : .biometric
    }

    func admits(_ delivery: CallDelivery, working: Bool, provider: AgentProvider?) -> Bool {
        if self == .keys { return false }
        if delivery == .now { return true }
        if delivery != .afterTurn { return false }
        switch self {
        case .followUp: return true
        case .note, .queuedNote: return false
        case .queued: return !working || provider == .codex
        default: return !working
        }
    }
}

@Test(arguments: ModeClass.allCases, ReplyClass.allCases)
private func callPolicyProduct(_ category: ModeClass, _ kind: ReplyClass) {
    let providers: [AgentProvider?] = AgentProvider.allCases.map(Optional.some) + [.custom, .unknown, nil]
    let deliveries: [CallDelivery] = [.now, .afterTurn, .restart, .init(rawValue: "future")]
    for mode in category.modes {
        for text in kind.texts {
            let reply = kind.reply(text)
            #expect(ConfirmPolicy.runsShell(text) == (kind == .shell))
            #expect(ConfirmPolicy.handsFreeHelps(sessionMode: mode) == (category == .permissive))
            for grant in [false, true] {
                let level = ConfirmPolicy.reply(reply, sessionMode: mode, granted: grant)
                #expect(level == kind.level(category, granted: grant))
                for delivery in deliveries {
                    for working in [false, true] {
                        for provider in providers {
                            let admitted = delivery.admits(reply, working: working, agent: provider)
                            let handsFree = admitted && level == .unlock && ConfirmPolicy.grantable(reply.text)
                            #expect(admitted == kind.admits(delivery, working: working, provider: provider))
                            if handsFree {
                                #expect(kind != .shell && kind != .slash && kind != .hidden && kind != .keys)
                            }
                        }
                    }
                }
            }
        }
    }
}

@Test func restartsRespectBothModesAndShellPrompts() {
    for current in ModeClass.allCases {
        for desired in ModeClass.allCases {
            for mode in current.modes {
                for next in desired.modes {
                    if let next { #expect(next.raises == (desired != .asking)) }
                    for text in ["Check", "!\u{0301}echo you", "\u{FEFF}!echo alex"] {
                        let shell = text != "Check"
                        let start = StartHosted(cwd: "/tmp/app", agent: .claude, prompt: text, permissionMode: next)
                        let handoff = Handoff(goal: "Check", failed: "", next: "", lastMessages: "", cwd: "/tmp/app", project: "app")
                        let restart = RestartRequest(handoff: handoff, permissionMode: next, message: text)
                        let raises = next != nil && desired != .asking
                        #expect(ConfirmPolicy.start(start) == (raises || shell ? .biometric : .unlock))
                        #expect(ConfirmPolicy.restart(restart, sessionMode: mode) == (current != .asking || raises || shell ? .biometric : .unlock))
                    }
                }
            }
        }
    }
}

@Test func admissionProductChecksStatusTurnAndLazyChain() {
    let universe = ["t0", "t1", "status 1.0", "status 2.0"]
    for mask in 0..<(1 << universe.count) {
        let marks = Set(universe.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element })
        for seen in universe + ["t2", "status 3.0"] {
            for working in [false, true] {
                for chained in [false, true] {
                    var requests = 0
                    func chain() -> Bool { requests += 1; return chained }
                    let status = ["status 1.0", "status 2.0", "status 3.0"].contains(seen)
                    let standing = status ? !working : marks.isDisjoint(with: ["t0", "t1"])
                    #expect(ReplyAdmission.admits(seen: seen, marks: marks, working: working, chained: chain()) ==
                            (marks.contains(seen) || chained || standing))
                    #expect(requests == (marks.contains(seen) ? 0 : 1))
                }
            }
        }
    }
}


private func roundTrips<T: Codable & Equatable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
}

private func object(_ value: some Encodable) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(value)) as? [String: Any])
}

@Test func proofEveryCallBodySurvivesTheWire() throws {
    let proposal = CallProposal(id: "p1", text: "Run the tests again", delivery: .afterTurn, turnID: "t7", seen: "t7")
    let values: [any Codable & Equatable] = [
        CallStart(sdp: "v=0\r\n"), CallStart(sdp: "v=0\r\n", voice: "marin"),
        CallStarted(callID: "c1", sdp: "answer", leaseSeconds: 30), CallStarted(callID: "c1", sdp: "answer", leaseSeconds: 30, maxSeconds: 1200),
        CallLease(leaseSeconds: 30, state: .live),
        proposal, CallProposal(id: "p2", text: "x", delivery: .now, state: .failed, reason: "The session moved on."),
        CallUpdate(callID: "c1", sessionID: "s1", state: .live), CallUpdate(callID: "c1", sessionID: "s1", state: .live, proposal: proposal),
        CallUpdate(callID: "c1", sessionID: "s1", state: .ended, ended: .leaseLapsed),
        CallProposalAck(outcome: .sent, item: CallSentItem(key: "k1", delivery: .queued)), CallProposalAck(outcome: .discarded),
        CallProposalAck(outcome: .failed, reason: "session_moved_on"),
    ]
    for value in values {
        func check<T: Codable & Equatable>(_ value: T) throws { #expect(try roundTrips(value) == value, "\(T.self)") }
        try check(value)
    }
}

@Test func proofEmptyCallFieldsAreLeftOutNotNull() throws {
    #expect(try object(CallStart(sdp: "o")).keys.sorted() == ["sdp"])
    #expect(try object(CallStarted(callID: "c", sdp: "a", leaseSeconds: 30)).keys.sorted() == ["callID", "leaseSeconds", "sdp"])
    #expect(try object(CallUpdate(callID: "c", sessionID: "s", state: .live)).keys.sorted() == ["callID", "sessionID", "state"])
    #expect(try object(CallProposal(id: "p", text: "t", delivery: .now)).keys.sorted() == ["delivery", "id", "state", "text"])
    #expect(try object(CallProposalAck(outcome: .discarded)).keys.sorted() == ["outcome"])
}

@Test func proofCallStatesAndReasonsAreOpenStrings() throws {
    let update = try JSONDecoder().decode(CallUpdate.self, from: Data(#"""
        {"callID":"c","sessionID":"s","state":"ringing","ended":"meteor","proposal":{"id":"p","text":"t","delivery":"later","state":"pondered"}}
        """#.utf8))
    #expect(update.state.rawValue == "ringing" && update.ended?.rawValue == "meteor")
    #expect(update.proposal?.delivery.rawValue == "later" && update.proposal?.state.rawValue == "pondered")
    let ack = try JSONDecoder().decode(CallProposalAck.self, from: Data(#"{"outcome":"shrugged"}"#.utf8))
    #expect(ack.outcome.rawValue == "shrugged")
}

@Test func proofACallUpdateTravelsAsItsOwnEventAndOldPhonesSeeAnUnknownOne() throws {
    let update = CallUpdate(callID: "c1", sessionID: "s1", state: .live, proposal: CallProposal(id: "p1", text: "hi", delivery: .now))
    let frame = try JSONEncoder().encode(CallUpdateFrame(at: 1_700_000_000, update: update))
    #expect(CallUpdateFrame(frame: frame)?.data == update)
    let envelope = try JSONDecoder().decode(EventEnvelope.self, from: frame)
    #expect(envelope.event == .unknown(type: "call.update") && envelope.seq == nil)
    let other = try JSONEncoder().encode(EventEnvelope(at: 1, event: .bye(reason: "sleep")))
    #expect(CallUpdateFrame(frame: other) == nil)
}

@Test func proofTheCallSignatureCoversTheSessionAndTheExactOffer() throws {
    let subject = try ConfirmMessage.subject(callSession: "s1", offer: "v=0\r\na=group:BUNDLE 0\r\n")
    #expect(subject.hasPrefix("s1:") && subject.count == "s1:".count + 43)
    #expect(try ConfirmMessage.subject(callSession: "s1", offer: "v=0\r\na=group:BUNDLE 1\r\n") != subject)
    #expect(try ConfirmMessage.subject(callSession: "s2", offer: "v=0\r\na=group:BUNDLE 0\r\n") != subject)
    #expect(throws: ConfirmMessage.Invalid.separator("sessionID")) { try ConfirmMessage.subject(callSession: "a:b", offer: "o") }
    #expect(ConfirmPurpose.call.rawValue == "call" && Capability.call.rawValue == "call")
}

@Test func proofCallRoutesNameTheSessionAndTheCall() {
    #expect(CallRoute.call("s1") == "/v1/sessions/s1/call")
    #expect(CallRoute.lease("s1", "c1") == "/v1/sessions/s1/call/c1/lease")
    #expect(CallRoute.end("s1", "c1") == "/v1/sessions/s1/call/c1")
    #expect(CallRoute.proposal("s1", "c1", "p1") == "/v1/sessions/s1/call/c1/proposals/p1")
}

@Test func proofTheGrantIsSignedOverItsOwnSubject() throws {
    let offer = "v=0\r\na=group:BUNDLE 0\r\n"
    let plain = try ConfirmMessage.subject(callSession: "s1", offer: offer)
    #expect(try ConfirmMessage.subject(callSession: "s1", offer: offer, handsFree: false) == plain)
    let granting = try ConfirmMessage.subject(callSession: "s1", offer: offer, handsFree: true)
    #expect(granting == plain + ":handsFree" && granting != plain)
    #expect(try ConfirmMessage.subject(callSession: "s2", offer: offer, handsFree: true) != granting)
    // A session id can't carry the separator, so no subject reads as another's grant.
    #expect(throws: ConfirmMessage.Invalid.separator("sessionID")) { try ConfirmMessage.subject(callSession: "s1:x", offer: offer, handsFree: true) }
    #expect(Capability.callHandsFree.rawValue == "call.handsFree")
    #expect(CallRoute.handsFree("s1", "c1") == "/v1/sessions/s1/call/c1/hands-free")
}

@Test func proofHandsFreeFieldsTravelAndAreLeftOutWhenAbsent() throws {
    let start = try JSONDecoder().decode(CallStart.self, from: Fixtures.data("CallStart.hands-free"))
    #expect(start.handsFree == true && start.voice == nil)
    let started = try JSONDecoder().decode(CallStarted.self, from: Fixtures.data("CallStarted.hands-free"))
    #expect(started.handsFree == true && started.maxSeconds == 1200)
    let update = try JSONDecoder().decode(CallUpdate.self, from: Fixtures.data("CallUpdate.hands-free"))
    #expect(update.handsFree == true && update.proposal?.handsFree == true && update.proposal?.state == .proposed)
    let reply = try JSONDecoder().decode(RemoteReply.self, from: Fixtures.data("RemoteReply.call"))
    #expect(reply.call == CallReply(callID: "call_9f3e1b2c4d5a6e7f", proposalID: "p3a91c0d2") && reply.text == update.proposal?.text)
    // An older Mac's or phone's bodies have none of them, and a newer one leaves them out unless they're true.
    #expect(try JSONDecoder().decode(RemoteReply.self, from: Fixtures.data("RemoteReply.follow-up")).call == nil)
    #expect(try object(RemoteReply(text: "t")).keys.contains("call") == false)
    #expect(try object(CallProposal(id: "p", text: "t", delivery: .now)).keys.contains("handsFree") == false)
    #expect(try object(CallUpdate(callID: "c", sessionID: "s", state: .live)).keys.contains("handsFree") == false)
    #expect(try roundTrips(CallStart(sdp: "o", handsFree: true)) == CallStart(sdp: "o", handsFree: true))
    // The reply's signature covers the proposal it names: the same words under another proposal sign differently.
    var named = RemoteReply(text: "t")
    named.call = CallReply(callID: "c", proposalID: "p1")
    var other = named
    other.call = CallReply(callID: "c", proposalID: "p2")
    #expect(try ConfirmMessage.subject(action: .reply, target: "s", body: named) != ConfirmMessage.subject(action: .reply, target: "s", body: other))
    #expect(try ConfirmMessage.subject(action: .reply, target: "s", body: named) != ConfirmMessage.subject(action: .reply, target: "s", body: RemoteReply(text: "t")))
}

@Test func proofACallThePhoneCouldntStartTravelsAsAStepAndAPlainCode() throws {
    let failure = try JSONDecoder().decode(CallStartFailure.self, from: Fixtures.data("CallStartFailure.microphone"))
    #expect(failure == CallStartFailure(stage: .microphone, code: "NotReadableError"))
    #expect(try roundTrips(CallStartFailure(stage: .host, code: "call_off")) == CallStartFailure(stage: .host, code: "call_off"))
    #expect(try object(CallStartFailure(stage: .offer)).keys.sorted() == ["stage"])
    // Never words, a line break or markup: letters, digits, space and ._:- only, and short.
    #expect(CallStartFailure(stage: .offer, code: "Hello \"there\"\n<script>").code == "Hello therescript")
    #expect(CallStartFailure(stage: .offer, code: "URLError -1001").code == "URLError -1001")
    #expect(CallStartFailure(stage: .offer, code: "\n\"<>\"").code == nil)
    #expect(CallStartFailure.plain(String(repeating: "a", count: 200))?.count == CallStartFailure.longestCode)
    #expect(CallStartFailure.plain("é😀") == nil)
    #expect(Capability.callReport.rawValue == "call.report")
    #expect(CallRoute.failed("s1") == "/v1/sessions/s1/call/failed")
    #expect(CallStartStage(rawValue: "later").rawValue == "later")
}
@Test func proofAnActionsSubjectCoversItsTargetAndBody() throws {
    let quit = ConfirmMessage.subject(action: .quit, target: "s1")
    #expect(quit != ConfirmMessage.subject(action: .quit, target: "s2"))
    #expect(quit != ConfirmMessage.subject(action: .restart, target: "s1"))
    let one = try ConfirmMessage.subject(action: .reply, target: "s1", body: RemoteReply(text: "yes"))
    #expect(one != (try ConfirmMessage.subject(action: .reply, target: "s1", body: RemoteReply(text: "no"))))
    #expect(try ConfirmMessage.text(macID: "m", deviceID: "d", purpose: .action, subject: quit, at: 1).contains("action"))
}

@Test func proofTheSendersOwnTurnChainsTheirNextReply() {
    let newest = (id: "t2", at: 100.0, text: "fix it")
    let mine = ReplyAdmission.Earlier(at: 99, words: "fix it", turn: nil)
    #expect(ReplyAdmission.chain([mine], newest: newest, sameWords: ==) == .claims(0))
    #expect(ReplyAdmission.chain([mine], newest: (id: "t2", at: 97.0, text: "fix it"), sameWords: ==) == .claims(0))
    #expect(ReplyAdmission.chain([mine], newest: (id: "t2", at: 96.9, text: "fix it"), sameWords: ==) == .none)
    #expect(ReplyAdmission.chain([ReplyAdmission.Earlier(at: 99, words: "fix it", turn: "t2")], newest: newest, sameWords: ==) == .known)
    #expect(ReplyAdmission.chain([], newest: newest, sameWords: ==) == .none)
    #expect(ReplyAdmission.chain([mine], newest: nil, sameWords: ==) == .none)
}

@Test func proofAnotherTurnInBetweenBreaksTheChain() {
    let mine = ReplyAdmission.Earlier(at: 99, words: "fix it", turn: nil)
    #expect(ReplyAdmission.chain([mine], newest: (id: "t3", at: 120, text: "typed at the Mac"), sameWords: ==) == .none)
    #expect(ReplyAdmission.chain([ReplyAdmission.Earlier(at: 99, words: "fix it", turn: "t2")], newest: (id: "t3", at: 120, text: "fix it"), sameWords: ==) == .none)
    let both = [ReplyAdmission.Earlier(at: 90, words: "first", turn: nil), ReplyAdmission.Earlier(at: 99, words: "fix it", turn: nil)]
    #expect(ReplyAdmission.chain(both, newest: (id: "t2", at: 100, text: "first"), sameWords: ==) == .claims(0))
    #expect(ReplyAdmission.chain(both + [ReplyAdmission.Earlier(at: 99.5, words: "x", turn: "t2")], newest: (id: "t2", at: 100, text: "first"), sameWords: ==) == .known)
}

@Test func proofAnEarlierReplyIsKeptHalfAMinuteUntilItsTurnIsKnownThenAnHour() {
    #expect(ReplyAdmission.keeps(age: 29.9, turnKnown: false) && !ReplyAdmission.keeps(age: 30, turnKnown: false))
    #expect(ReplyAdmission.keeps(age: 3599, turnKnown: true) && !ReplyAdmission.keeps(age: 3600, turnKnown: true))
}

@Test func callSetupBodiesDecodeFromTheirFixtures() throws {
    let ready = try JSONDecoder().decode(CallSettings.self, from: Fixtures.data("CallSettings.ready"))
    #expect(ready.ready && ready.voice == "cedar" && ready.pricePerMinute == 0.05)
    #expect(ready.voices == [CallVoice(name: "marin", sample: true), CallVoice(name: "cedar", sample: true), CallVoice(name: "pearl", accent: "Australian English")])
    let fresh = try JSONDecoder().decode(CallSettings.self, from: Fixtures.data("CallSettings.no-key"))
    #expect(!fresh.ready && !fresh.hasKey && fresh.voices.last?.accent == "Korean")
    #expect(try JSONDecoder().decode(CallSettingsChange.self, from: Fixtures.data("CallSettingsChange.on")) == CallSettingsChange(on: true))
    #expect(try JSONDecoder().decode(CallSettingsChange.self, from: Fixtures.data("CallSettingsChange.voice")) == CallSettingsChange(voice: "cedar"))
    #expect(try JSONDecoder().decode(CallKey.self, from: Fixtures.data("CallKey")) == CallKey(key: "sk-test-key"))
    // A newer Mac's fields and voices still read.
    let newer = try JSONDecoder().decode(CallSettings.self, from: Fixtures.data("future/CallSettings.unknown-fields"))
    #expect(newer.voice == "willow" && newer.voices == [CallVoice(name: "willow")] && newer.pricePerMinute == nil)
}

@Test func emptyCallSetupFieldsAreLeftOutNotNull() throws {
    #expect(try object(CallVoice(name: "marin")).keys.sorted() == ["name"])
    #expect(try object(CallSettingsChange()).isEmpty)
    #expect(try object(CallSettingsChange(voice: "ash")).keys.sorted() == ["voice"])
    #expect(try object(CallSettings(on: false, hasKey: false, voice: "marin", voices: [])).keys.sorted() == ["hasKey", "on", "voice", "voices"])
}

@Test func callSetupSubjectsBindWhatWasSigned() throws {
    let key = ConfirmMessage.subject(callKey: CallKey(key: "sk-test-key"))
    #expect(key.hasPrefix("key:") && !key.contains("sk-test"))
    #expect(key == ConfirmMessage.subject(callKey: CallKey(key: "sk-test-key")))
    #expect(key != ConfirmMessage.subject(callKey: CallKey(key: "sk-test-key2")))
    let on = try ConfirmMessage.subject(callSettings: CallSettingsChange(on: true))
    let off = try ConfirmMessage.subject(callSettings: CallSettingsChange(on: false))
    let both = try ConfirmMessage.subject(callSettings: CallSettingsChange(on: true, voice: "ash"))
    #expect(on.hasPrefix("settings:") && on != off && on != both)
    #expect(CallSetupRoute.sample("marin") == "/v1/call/voices/marin/sample")
}

@Test func aPastedKeyIsTrimmedAndOneWithAnythingInsideIsRefused() {
    #expect(CallKey.cleaned("  sk-test-key\n") == "sk-test-key")
    #expect(CallKey.cleaned("sk-test key") == nil && CallKey.cleaned("sk-test-\u{200B}key") == nil && CallKey.cleaned("sk\u{7}key") == nil)
    #expect(CallKey.cleaned("   ") == nil && CallKey.cleaned(String(repeating: "k", count: CallSetupRoute.longestKey + 1)) == nil)
    #expect(CallKey.cleaned(String(repeating: "k", count: CallSetupRoute.longestKey)) != nil)
}

@Test func aKeyNeverPrints() {
    let key = CallKey(key: "sk-test-secret")
    var dumped = ""
    dump(key, to: &dumped)
    #expect(!"\(key)".contains("secret") && !String(reflecting: key).contains("secret") && !dumped.contains("secret"))
}

@Test func aNewPhoneReadsAnOlderMac() throws {
    let account = try JSONDecoder().decode(RemoteAccount.self, from: Fixtures.data("RemoteAccount.claude"))
    #expect(account.priority == nil && account.allowAuto == nil && account.limited == nil && account.fableOut == nil && account.issue == nil && account.backAt == nil)
    let old = #"{"enabled":true,"decisions":[{"id":"a","at":1,"kind":"moved","title":"Moved","reason":"","sessions":[]}]}"#
    let state = try JSONDecoder().decode(AutopilotState.self, from: Data(old.utf8))
    #expect(state.next == nil && state.held == nil && state.waiting == nil && state.swapAt == nil && state.followFable == nil && state.fableMode == nil)
    #expect(state.decisions.first?.recacheTokens == nil)
    let snapshot = try JSONDecoder().decode(StateSnapshot.self, from: Data(#"{"seq":1,"epoch":"e","sessions":[],"finished":[],"requests":[],"hosted":[],"accounts":[]}"#.utf8))
    #expect(snapshot.autopilot == nil)
    let session = try JSONDecoder().decode(RemoteSession.self, from: Fixtures.data("future/RemoteSession.new-values"))
    #expect(session.limit == nil)
}

@Test func anOldPhoneReadsANewMac() throws {
    struct OldAccount: Decodable { let id, name, email: String; let provider: AgentProvider; let ready, active: Bool; let sessions: Int }
    struct OldDecision: Decodable { let id: String; let at: Double; let kind, title, reason: String; let sessions: [AutopilotDecision.Moved] }
    struct OldState: Decodable { let enabled: Bool; let pending: OldDecision?; let decisions: [OldDecision]; let answersRecommended: Bool? }

    let account = RemoteAccount(id: "a", name: "Work", provider: .claude, ready: true, priority: .last, allowAuto: false, limited: true, fableOut: false,
                                backAt: 9, issue: AccountIssue(kind: .signInEnds, endsAt: 9))
    let read = try JSONDecoder().decode(OldAccount.self, from: JSONEncoder().encode(account))
    #expect(read.name == "Work" && read.sessions == 0)

    let hold = AutopilotDecision(id: "h", at: 1, kind: .priorityWait, title: "Holding", reason: "", recacheTokens: 5)
    let state = AutopilotState(enabled: true, pending: hold, decisions: [hold], answersRecommended: false, held: [hold],
                               next: [NextMove(id: "a", from: "Work", to: "Personal", atPercent: 95, minutes: 40)],
                               waiting: WaitingSummary(account: "Work", at: 9), swapAt: 95, followFable: true, fableMode: false)
    let old = try JSONDecoder().decode(OldState.self, from: JSONEncoder().encode(state))
    #expect(old.enabled && old.decisions.first?.kind == "priorityWait" && old.pending?.id == "h")

    #expect(try JSONDecoder().decode(AutopilotDecision.self, from: JSONEncoder().encode(hold)).kind.rawValue == "priorityWait")

    let frame = try JSONEncoder().encode(EventEnvelope(seq: 7, at: 1, event: .autopilotUpdate(state)))
    let text = String(decoding: frame, as: UTF8.self).replacingOccurrences(of: "autopilot.update", with: "autopilot.tomorrow")
    let future = try JSONDecoder().decode(EventEnvelope.self, from: Data(text.utf8))
    #expect(future.seq == 7 && future.event == .unknown(type: "autopilot.tomorrow") && !future.event.isState)

    #expect(try JSONDecoder().decode(NotificationPrefs.self, from: Fixtures.data("future/NotificationPrefs.before-health")).rotation == nil)
    #expect(try JSONDecoder().decode(NotificationPrefs.self, from: Fixtures.data("future/NotificationPrefs.before-health")).macQuiet == nil)
    let quiet = NotificationPrefs(macQuiet: true, rotation: false)
    #expect(try JSONDecoder().decode(NotificationPrefs.self, from: JSONEncoder().encode(quiet)).macQuiet == true)
}

@Test func anAutopilotUpdateIsAStateEventThatSurvivesTheWire() throws {
    let state = AutopilotState(enabled: false, decisions: [], held: [], next: [], swapAt: 90, followFable: false, fableMode: true)
    let event = ServerEvent.autopilotUpdate(state)
    #expect(event.type == "autopilot.update" && event.isState)
    let decoded = try JSONDecoder().decode(EventEnvelope.self, from: JSONEncoder().encode(EventEnvelope(seq: 3, at: 1, event: event)))
    #expect(decoded.event == event)
    let snapshot = StateSnapshot(seq: 1, epoch: "e", autopilot: state)
    #expect(try JSONDecoder().decode(StateSnapshot.self, from: JSONEncoder().encode(snapshot)).autopilot == state)
}

@Test func priorityStaysOpenAndAccountsRoundTrip() throws {
    let unknown = try JSONDecoder().decode(PriorityChange.self, from: Data(#"{"priority":"sometimes"}"#.utf8))
    #expect(unknown.priority.rawValue == "sometimes")
    let account = RemoteAccount(id: "a", name: "W", provider: .claude, ready: true, priority: .first, allowAuto: true, limited: false, fableOut: true, backAt: 2,
                                issue: AccountIssue(kind: .replaced, replacedBy: "Other"))
    #expect(try JSONDecoder().decode(RemoteAccount.self, from: JSONEncoder().encode(account)) == account)
    let session = RemoteSession(id: "s", agent: .claude, title: "t", project: "p", status: .idle, limit: SessionLimit(window: "five_hour", accountID: "a", until: 5, worstCase: true))
    #expect(try JSONDecoder().decode(RemoteSession.self, from: JSONEncoder().encode(session)).limit == session.limit)
    let outlook = UsageOutlook(rooms: [.init(provider: .claude, accounts: 2, weeklyLeft: 41, runsOut: 9)])
    #expect(try JSONDecoder().decode(UsageOutlook.self, from: JSONEncoder().encode(outlook)) == outlook)
}

@Test func rotationSubjectsBindTheChange() throws {
    #expect(try ConfirmMessage.subject(account: "a1", priority: .last) == "a1:priority:last")
    #expect(try ConfirmMessage.subject(account: "a1", auto: false) == "a1:auto:false")
    #expect(ConfirmMessage.subject(swapAt: 90) == "swapAt:90")
    #expect(ConfirmMessage.subject(followFable: true) == "followFable:true")
    #expect(throws: ConfirmMessage.Invalid.self) { try ConfirmMessage.subject(account: "a:1", priority: .last) }
    #expect(throws: ConfirmMessage.Invalid.self) { try ConfirmMessage.subject(account: "a:1", auto: true) }
    #expect(ConfirmPurpose.rotation.rawValue == "rotation")

    let key = P256.Signing.PrivateKey()
    let text = try ConfirmMessage.text(macID: "m", deviceID: "d", purpose: .rotation, subject: "swapAt:90", at: 100)
    let signature = ConfirmSignature(at: 100, signer: .confirm, signature: try key.signature(for: Data(text.utf8)).derRepresentation)
    let pub = key.publicKey.x963Representation.base64URL
    #expect(signature.verify(publicKey: pub, macID: "m", deviceID: "d", purpose: .rotation, subject: "swapAt:90", now: 100))
    #expect(!signature.verify(publicKey: pub, macID: "m", deviceID: "d", purpose: .rotation, subject: "swapAt:95", now: 100))
    #expect(!signature.verify(publicKey: pub, macID: "m", deviceID: "d", purpose: .autopilot, subject: "swapAt:90", now: 100))
    #expect(!signature.verify(publicKey: pub, macID: "m", deviceID: "d2", purpose: .rotation, subject: "swapAt:90", now: 100))
    #expect(!signature.verify(publicKey: pub, macID: "m2", deviceID: "d", purpose: .rotation, subject: "swapAt:90", now: 100))
    #expect(!signature.verify(publicKey: pub, macID: "m", deviceID: "d", purpose: .rotation, subject: "swapAt:90", now: 100 + ConfirmSignature.window + 1))
}

@Test func aRotationPushIsItsOwnCategoryAndNoOtherOpensIt() throws {
    #expect(PushCategory.rotation.rawValue == "ROTATION" && PushCategory.rotation.locKey == "PUSH_ROTATION_FALLBACK")
    let payload = PushPayload(t: "rotation", mac: "m", sent: 1, title: "All out", account: "Work", resetsAt: 5)
    #expect(PushCategory.rotation.local(for: payload) == .rotation)
    let key = PushKey(key: SymmetricKey(size: .bits256), keyID: Data([1, 2, 3, 4]))
    let sealed = try PushEnvelope.seal(try JSONEncoder().encode(payload), with: key, category: .rotation, collapseID: "rotation", deviceID: "d")
    #expect(throws: (any Error).self) { try PushEnvelope.open(sealed, with: key, category: .limit, collapseID: "rotation", deviceID: "d") }
    #expect(try object(NotificationPrefs(rotation: true))["rotation"] as? Bool == true)
}

@Test func aSnapshotCarriesDroppedRepliesOnlyWhenThereAreAny() throws {
    let none = try JSONEncoder().encode(StateSnapshot(seq: 1, epoch: "e"))
    #expect(!String(decoding: none, as: UTF8.self).contains("droppedReplies"))
    let old = try JSONDecoder().decode(StateSnapshot.self, from: Data(#"{"seq":1,"epoch":"e","sessions":[],"finished":[],"requests":[],"hosted":[],"accounts":[]}"#.utf8))
    #expect(old.droppedReplies == nil)
    let reply = DroppedReply(id: "r", sessionID: "s", text: "t", at: 5, device: nil, reason: DroppedReply.Reason(rawValue: "later"))
    let back = try JSONDecoder().decode(StateSnapshot.self, from: JSONEncoder().encode(StateSnapshot(seq: 1, epoch: "e", droppedReplies: [reply])))
    #expect(back.droppedReplies == [reply])
}

@Test func aDroppedReplysWordsGoOnlyToTheDeviceThatSentIt() {
    let reply = DroppedReply(id: "r", sessionID: "s", text: "secret", at: 5, device: "d1", reason: .sessionEnded)
    let snapshot = StateSnapshot(seq: 1, epoch: "e", droppedReplies: [reply])
    #expect(snapshot.scoped(to: "d1").droppedReplies == [reply])
    let other = snapshot.scoped(to: "d2").droppedReplies?.first
    #expect(other?.text == nil && other?.device == nil && other?.id == "r" && other?.sessionID == "s" && other?.reason == .sessionEnded)
}

@Test func anUnknownRiskDecodesAsDestructive() throws {
    #expect(try JSONDecoder().decode([IslandRisk].self, from: Data(#"["whatever"]"#.utf8)) == [.destructive])
}

@Test func theKeyPinIsTheHashOfTheSubjectPublicKeyInfo() throws {
    let key = P256.Signing.PrivateKey().publicKey
    // CryptoKit's DER is the full SPKI, so both routes agree.
    #expect(SPKI.hash(p256: key.x963Representation) == SPKI.hash(key))
    #expect(SPKI.hash(p256: Data(count: 65)) == nil)
    #expect(SPKI.keyID(SPKI.hash(key))?.count == 16)
}

@Test func aMoveRequestWithoutWhenIsTheIdleMoveAnOlderPhoneSends() throws {
    let old = try JSONDecoder().decode(MoveRequest.self, from: Fixtures.data("MoveRequest.computer"))
    #expect(old.when == nil && old.computer == "9c1e7b3d4f2a5b6c")
    // Omitted, never null: an older host re-encodes it to the same bytes the phone signed.
    #expect(!String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("when"))

    let later = try JSONDecoder().decode(MoveRequest.self, from: Fixtures.data("MoveRequest.after-turn"))
    #expect(later.when == .afterTurn)
    #expect(try JSONDecoder().decode(MoveRequest.self, from: Fixtures.data("MoveRequest.now")).when == .now)
    let future = try JSONDecoder().decode(MoveRequest.self, from: Fixtures.data("future/MoveRequest.unknown-when"))
    #expect(future.when == MoveRequest.When(rawValue: "atLunch"))
    #expect(try JSONDecoder().decode(MoveRequest.self, from: JSONEncoder().encode(future)) == future)
}

@Test func theSignatureOfAMoveCoversWhenItGoes() throws {
    let idle = try ConfirmMessage.subject(action: .moveSession, target: "s1", body: MoveRequest(computer: "mini"))
    let later = try ConfirmMessage.subject(action: .moveSession, target: "s1", body: MoveRequest(computer: "mini", when: .afterTurn))
    let now = try ConfirmMessage.subject(action: .moveSession, target: "s1", body: MoveRequest(computer: "mini", when: .now))
    #expect(Set([idle, later, now]).count == 3)
}

@Test func aWaitingMoveIsListedAsWaiting() throws {
    let list = try JSONDecoder().decode(MoveList.self, from: Fixtures.data("MoveList.waiting"))
    #expect(list.moves.map(\.state) == [.waiting] && list.moves.first?.session == nil)
    #expect(Capability.movesWhen.rawValue == "moves.when")
}

@Suite struct HandoffWireProofs {
    @Test func handoffFixturesDecode() throws {
        let request = try JSONDecoder().decode(RestartRequest.self, from: try Fixtures.data("RestartRequest.agent"))
        #expect(request.agent == .codex && request.message?.hasPrefix("Take it") == true)
        let row = try JSONDecoder().decode(RemoteSession.self, from: try Fixtures.data("RemoteSession.handoff"))
        #expect(row.handoffFrom?.agent == .claude && row.handoffFrom?.prompt == true)
        let old = try JSONDecoder().decode(RestartRequest.self, from: try Fixtures.data("RestartRequest.edited"))
        #expect(old.agent == nil && old.message == nil && old.handoff.plan == nil && old.attachments == nil)
    }

    @Test func handoffPhotosAreAnAdditiveOptionalField() throws {
        let photos = try JSONDecoder().decode(RestartRequest.self, from: try Fixtures.data("RestartRequest.agent-photos"))
        #expect(photos.agent == .claude && photos.attachments == ["0123456789ab", "ba9876543210"])
        let plain = RestartRequest(handoff: photos.handoff, agent: .codex, message: "m", attachments: [])
        let json = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        #expect(plain.attachments == nil && !json.contains("attachments"))
        #expect(Capability.restartAgentImages.rawValue == "restart.agent.images")
    }
}
