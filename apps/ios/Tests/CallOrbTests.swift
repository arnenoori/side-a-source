import SideAProtocol
import UIKit
import XCTest
@testable import SideARemote

@MainActor
final class CallOrbTests: XCTestCase {
    // MARK: What the orb shows

    func testEachMoodComesFromWhatTheCallIsDoing() {
        let live = CallPhase.live(since: .now)
        func mood(_ phase: CallPhase = live, speaker: CallSpeaker? = nil, last: CallSpeaker? = nil, working: Bool = false, waiting: Bool = false,
                  away: Bool = false) -> CallMood {
            CallMood(phase: phase, speaker: speaker, lastSpeaker: last, working: working, waiting: waiting, away: away)
        }
        XCTAssertEqual(mood(.idle), .connecting)
        XCTAssertEqual(mood(.connecting, speaker: .voice), .connecting)
        XCTAssertEqual(mood(), .listening)
        XCTAssertEqual(mood(last: .voice), .listening, "the voice has answered: back to listening")
        XCTAssertEqual(mood(speaker: .you, last: .you), .hearing)
        XCTAssertEqual(mood(last: .you), .thinking, "you've stopped and nothing has answered yet")
        XCTAssertEqual(mood(last: .voice, working: true), .thinking, "an instruction on its way to the agent")
        XCTAssertEqual(mood(speaker: .voice, last: .you), .speaking)
        XCTAssertEqual(mood(last: .you, waiting: true), .needsYou)
        XCTAssertEqual(mood(speaker: .voice, waiting: true), .speaking, "the voice still speaks over a waiting card")
        XCTAssertEqual(mood(speaker: .voice, away: true), .reconnecting)
        XCTAssertEqual(mood(.ending(.hungUp), speaker: .voice), .ended)
        XCTAssertEqual(mood(.ended(.dropped)), .ended)
    }

    func testEveryMoodLooksUnlikeTheOthers() {
        let looks = CallMood.allCases.map { CallOrbLook($0) }
        XCTAssertEqual(Set(looks).count, CallMood.allCases.count)
        // Reduce Motion shows only the still look, with no levels: what it draws then must tell each mood apart.
        let stills = CallMood.allCases.map { mood in
            let form = CallOrbLook(mood).form
            return [form.size, form.opacity, form.warm, form.drain, form.rim, form.core, form.pale, form.spin, form.forming, form.beacon, form.flicker,
                    form.soft, form.halo]
        }
        XCTAssertEqual(Set(stills).count, CallMood.allCases.count, "\(stills)")
    }

    func testHearingYouAndSpeakingLookOpposite() {
        let hearing = CallOrbLook(.hearing).form, speaking = CallOrbLook(.speaking).form
        // Taking you in: pale, its light gathered in the middle and held close. Speaking: bright to its rim, bigger, and
        // its light reaching far out.
        XCTAssertGreaterThan(hearing.pale, speaking.pale)
        XCTAssertGreaterThan(hearing.core, speaking.core)
        XCTAssertGreaterThan(speaking.rim, hearing.rim)
        XCTAssertGreaterThan(speaking.size, hearing.size)
        XCTAssertGreaterThan(speaking.glow, hearing.glow)
        XCTAssertGreaterThan(speaking.halo, hearing.halo)
    }

    func testConnectingAndWorkingDifferWithoutMotion() {
        let connecting = CallOrbLook(.connecting).form, thinking = CallOrbLook(.thinking).form
        XCTAssertGreaterThan(connecting.forming, 0)
        XCTAssertEqual(connecting.spin, 0)
        XCTAssertGreaterThan(thinking.spin, 0)
        XCTAssertEqual(thinking.forming, 0)
        XCTAssertLessThan(connecting.opacity, thinking.opacity)
    }

    func testGreyStatesStayLightAndTheEndIsAnEmberMeltingAway() {
        let ended = CallOrbLook(.ended).form
        XCTAssertEqual(ended.soft, 1, "its edge melts into the dark")
        XCTAssertLessThan(ended.glow, 0.1)
        XCTAssertLessThan(ended.opacity, 0.5)
        XCTAssertGreaterThan(ended.core, 0, "a little light left in it")
        // Out of reach it is the same light, dimmed and unsteady.
        let away = CallOrbLook(.reconnecting).form
        XCTAssertGreaterThanOrEqual(away.drain, 0.5)
        XCTAssertGreaterThan(away.flicker, 0)
        XCTAssertGreaterThan(away.core, 0)
        XCTAssertGreaterThan(CallOrbLook(.listening, muted: true).form.soft, 0)
    }

    func testSomethingWaitingKeepsItAmberWhateverItDoes() {
        XCTAssertEqual(CallOrbLook(.needsYou).form.warm, 1)
        for mood in [CallMood.hearing, .thinking, .speaking] {
            XCTAssertEqual(CallOrbLook(mood).form.warm, 0)
            XCTAssertEqual(CallOrbLook(mood, waiting: true).form.warm, 1, "\(mood)")
        }
        XCTAssertEqual(CallOrbLook(.reconnecting, waiting: true).form.warm, 0, "out of reach, nothing waits on you that could go")
    }

    func testMutedItGoesGreyAndStopsHearingYou() {
        let muted = CallOrbLook(.listening, muted: true)
        XCTAssertNotEqual(muted, CallOrbLook(.listening))
        XCTAssertEqual(muted.form.youGain, 0)
        XCTAssertGreaterThanOrEqual(muted.form.drain, 0.7)
        XCTAssertNotEqual(muted, CallOrbLook(.reconnecting))
        XCTAssertEqual(CallOrbLook(.speaking, muted: true), CallOrbLook(.speaking), "muting you doesn't quiet the voice")
    }

    func testOnlyAnEndedCallHoldsStill() {
        for mood in CallMood.allCases {
            XCTAssertEqual(CallOrbLook(mood).still, mood == .ended, "\(mood)")
        }
    }

    func testWhatAVoiceMovesOrColourTurnsTakesSixtyFramesASecond() {
        let brisk = Set(CallMood.allCases.filter { CallOrbLook($0).brisk })
        XCTAssertEqual(brisk, [.hearing, .thinking, .speaking])
        XCTAssertFalse(CallOrbLook(.hearing, muted: true).brisk, "muted, nothing you say moves it")
        XCTAssertEqual(CallOrb.framesPerSecond(CallOrbLook(.speaking), lowPower: false), 60)
        XCTAssertEqual(CallOrb.framesPerSecond(CallOrbLook(.speaking), lowPower: true), 30, "Low Power Mode keeps to thirty")
        XCTAssertEqual(CallOrb.framesPerSecond(CallOrbLook(.listening), lowPower: false), 30)
    }

    func testListeningFollowsYouAndSpeakingFollowsTheVoice() {
        XCTAssertEqual(CallOrbLook(.listening).form.youGain, 1)
        XCTAssertEqual(CallOrbLook(.hearing).form.youGain, 1)
        XCTAssertEqual(CallOrbLook(.speaking).form.voiceGain, 1)
        XCTAssertEqual(CallOrbLook(.speaking).form.youGain, 0)
        XCTAssertEqual(CallOrbLook(.thinking).form.youGain + CallOrbLook(.thinking).form.voiceGain, 0)
    }

    // MARK: Motion

    func testALevelRisesFastAndFallsSlowly() {
        let start = Date(timeIntervalSince1970: 1000)
        var level = CallLevelFollower()
        level.aim(1, at: start)
        XCTAssertGreaterThan(level.value(at: start.addingTimeInterval(0.1)), 0.75, "up in about 60 ms")
        level.aim(0, at: start.addingTimeInterval(1))
        XCTAssertGreaterThan(level.value(at: start.addingTimeInterval(1.05)), 0.6, "down over about 140 ms")
        XCTAssertLessThan(level.value(at: start.addingTimeInterval(1.2)), 0.4, "low again before the next syllable")
        XCTAssertLessThan(level.value(at: start.addingTimeInterval(2.5)), 0.01)
        level.aim(4, at: start.addingTimeInterval(3))
        XCTAssertLessThanOrEqual(level.value(at: start.addingTimeInterval(9)), 1)
    }

    func testAMoodChangeMorphsAndOneMidWayCarriesOnFromWhereItIs() {
        let start = Date(timeIntervalSince1970: 1000)
        var morph = CallOrbMorph(CallOrbLook(.listening))
        XCTAssertEqual(morph.form(at: start), CallOrbLook(.listening).form)
        morph.go(to: CallOrbLook(.speaking), at: start)
        XCTAssertEqual(morph.form(at: start), CallOrbLook(.listening).form)
        let halfway = morph.form(at: start.addingTimeInterval(CallOrbMorph.length / 2)).size
        XCTAssertGreaterThan(halfway, CallOrbLook(.listening).form.size)
        XCTAssertLessThan(halfway, CallOrbLook(.speaking).form.size)
        morph.go(to: CallOrbLook(.ended), at: start.addingTimeInterval(CallOrbMorph.length / 2))
        XCTAssertEqual(morph.form(at: start.addingTimeInterval(CallOrbMorph.length / 2)).size, halfway, accuracy: 0.0001, "no jump")
        XCTAssertEqual(morph.form(at: start.addingTimeInterval(5)), CallOrbLook(.ended).form)
    }

    // MARK: The pill

    func testThePillSaysHowTheCallStands() {
        let live = CallPhase.live(since: .now)
        let calm = CallSignals(waiting: false, working: false, away: false)
        XCTAssertEqual(CallPillState(phase: .connecting, muted: false, signals: calm), .connecting)
        XCTAssertEqual(CallPillState(phase: live, muted: false, signals: calm), .live)
        XCTAssertEqual(CallPillState(phase: live, muted: true, signals: calm), .muted)
        XCTAssertEqual(CallPillState(phase: live, muted: true, signals: CallSignals(waiting: true, working: false, away: false)), .needsYou)
        XCTAssertEqual(CallPillState(phase: live, muted: false, signals: CallSignals(waiting: true, working: false, away: true)), .reconnecting)
        XCTAssertEqual(CallPillState.needsYou.word, "Needs you")
        XCTAssertNil(CallPillState.live.word)
    }

    // MARK: Controls

    /// Both ends of a call, recording what the controls asked of them.
    private final class FakeLine: CallTransport, CallHost {
        nonisolated deinit {}

        let events: AsyncStream<CallTransportEvent>
        let updates: AsyncStream<CallUpdate>
        let heard: AsyncStream<CallTransportEvent>.Continuation
        let told: AsyncStream<CallUpdate>.Continuation
        var muted = false
        var speaker = false
        var ends = 0
        var hangUps = 0
        var answered = false

        init() {
            (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self)
            (updates, told) = AsyncStream.makeStream(of: CallUpdate.self)
        }

        func start(exchange: @escaping @MainActor (String) async throws -> String) async throws {
            _ = try await exchange("offer")
            answered = true
        }
        func exchange(_ offer: String) async throws -> String { "answer" }
        func setMuted(_ muted: Bool) { self.muted = muted }
        func setSpeaker(_ on: Bool) { speaker = on }
        func end() async {
            ends += 1
            heard.finish()
            told.finish()
        }
        func sent(_ proposal: CallProposal, turn: String?) {}
        func discarded(_ proposal: CallProposal) {}
        func withdrawn(_ proposal: CallProposal) {}
        var takesRetry = true
        func hangUp() async { hangUps += 1 }
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    private func live(_ fake: FakeLine) async throws -> CallModel {
        let call = CallModel(sessionID: "s", macID: "m", model: nil)
        call.dial { .success(CallLine(transport: fake, host: fake)) }
        try await until("answered") { fake.answered }
        fake.heard.yield(.connected)
        try await until("live") { call.state.isLive }
        return call
    }

    func testTheControlsDoWhatTheyAlwaysDid() async throws {
        let fake = FakeLine()
        let call = try await live(fake)
        let route = CallAudioRoute()

        CallControlAction.mute.perform(on: call, route: route)
        XCTAssertTrue(call.muted)
        XCTAssertTrue(fake.muted)
        CallControlAction.mute.perform(on: call, route: route)
        XCTAssertFalse(call.muted)
        XCTAssertFalse(fake.muted)

        XCTAssertTrue(call.speaker)
        CallControlAction.speaker.perform(on: call, route: route)
        XCTAssertFalse(call.speaker)
        XCTAssertFalse(fake.speaker)
        CallControlAction.speaker.perform(on: call, route: route)
        XCTAssertTrue(call.speaker)
        XCTAssertTrue(fake.speaker)

        CallControlAction.end.perform(on: call, route: route)
        try await until("over") { call.state.isOver }
        XCTAssertEqual(call.state.end, .hungUp)
        XCTAssertEqual(fake.ends, 1)
        XCTAssertEqual(fake.hangUps, 1)
    }

    func testTheRouteMenuIsSpeakerOnOrOff() async throws {
        let fake = FakeLine()
        let call = try await live(fake)
        let route = CallAudioRoute()
        let headset = CallAudioRoute.Device(id: "h", name: "Headset", kind: .bluetooth)

        XCTAssertEqual(CallControlAction.chosen(speaker: call.speaker, using: nil), .speaker)
        CallControlAction.route(.speaker).perform(on: call, route: route)
        XCTAssertTrue(call.speaker, "already on: picking it again changes nothing")
        CallControlAction.route(.device(headset)).perform(on: call, route: route)
        XCTAssertFalse(call.speaker)
        XCTAssertFalse(fake.speaker)
        XCTAssertEqual(CallControlAction.chosen(speaker: call.speaker, using: headset), .device(headset))
        CallControlAction.route(.builtIn).perform(on: call, route: route)
        XCTAssertFalse(call.speaker)
        XCTAssertEqual(CallControlAction.chosen(speaker: call.speaker, using: nil), .builtIn)
        CallControlAction.route(.speaker).perform(on: call, route: route)
        XCTAssertTrue(call.speaker)
        XCTAssertTrue(fake.speaker)
        call.end()
        try await until("over") { call.state.isOver }
    }

    // MARK: Colour and words

    func testColoursMixAsTheEyeSeesThem() {
        let blue = SIMD4<Double>(0.04, 0.52, 1, 1), amber = SIMD4<Double>(1, 0.7, 0.2, 1), grey = SIMD4<Double>(0.5, 0.52, 0.6, 1)
        XCTAssertLessThan(CallOrbColor.lch(blue * 0.5 + amber * 0.5).y, 0.06, "by red, green and blue, halfway is grey")
        XCTAssertGreaterThan(CallOrbColor.lch(CallOrbColor.mix(blue, amber, by: 0.5)).y, 0.1, "by eye it is still a colour")
        let draining = CallOrbColor.lch(CallOrbColor.mix(blue, grey, by: 0.6))
        XCTAssertEqual(draining.z, CallOrbColor.lch(blue).z, accuracy: 0.35, "blue draining to grey stays blue, never olive")
        let end = CallOrbColor.mix(blue, amber, by: 1)
        for (got, want) in [(end.x, amber.x), (end.y, amber.y), (end.z, amber.z)] { XCTAssertEqual(got, want, accuracy: 0.005) }
    }

    /// Words said one at a time never move: a word that fits on a line stays there when the next arrives, though the
    /// system's own layout would pull it down to keep a lone last word company.
    func testACaptionsWordsStayOnTheirLineAsItGrows() {
        let font = UIFont.systemFont(ofSize: 20, weight: .medium)
        let first = "Got it. I'll tell Claude to do that"
        let width = (first as NSString).size(withAttributes: [.font: font]).width + 4
        func lines(_ text: NSAttributedString) -> [String] {
            let storage = NSTextStorage(attributedString: text)
            let manager = NSLayoutManager()
            storage.addLayoutManager(manager)
            let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            manager.addTextContainer(container)
            var lines: [String] = []
            manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, _, _, range, _ in
                let characters = manager.characterRange(forGlyphRange: range, actualGlyphRange: nil)
                lines.append((text.string as NSString).substring(with: characters).trimmingCharacters(in: .whitespaces))
            }
            return lines
        }
        XCTAssertEqual(lines(CallCaptionText.rendered(first, font: font, alignment: .left)), [first])
        XCTAssertEqual(lines(CallCaptionText.rendered(first + " after", font: font, alignment: .left)), [first, "after"])
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakStrategy = .standard
        let standard = NSAttributedString(string: first + " after", attributes: [.font: font, .paragraphStyle: paragraph])
        XCTAssertNotEqual(lines(standard).first, first, "the system's way moves \"that\" down")
    }

    func testAnOverCallTakesNoControls() async throws {
        let fake = FakeLine()
        let call = try await live(fake)
        let route = CallAudioRoute()
        call.end()
        try await until("over") { call.state.isOver }
        CallControlAction.mute.perform(on: call, route: route)
        CallControlAction.speaker.perform(on: call, route: route)
        CallControlAction.end.perform(on: call, route: route)
        XCTAssertFalse(call.muted)
        XCTAssertTrue(call.speaker)
        XCTAssertEqual(fake.hangUps, 1)
    }
}
