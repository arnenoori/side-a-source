import Metal
import SideAProtocol
import SideARemoteShared
import SwiftUI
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
        XCTAssertEqual(CallOrbLook(.listening, muted: true).form.soft, 0, "muted, its glass is as crisp as ever: it says so by its colour and stillness")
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
        var swell = CallOrbSwell()
        let frame = 1.0 / 60
        for _ in 0..<6 { swell.follow(1, for: frame) }
        XCTAssertGreaterThan(swell.value, 0.6, "up in about 60 ms")
        for _ in 0..<30 { swell.follow(1, for: frame) }
        let top = swell.value
        XCTAssertGreaterThan(top, 0.99)
        for _ in 0..<6 { swell.follow(0, for: frame) }
        XCTAssertGreaterThan(swell.value, 0.6, "down over about 250 ms: it breathes out")
        for _ in 0..<30 { swell.follow(0, for: frame) }
        XCTAssertLessThan(swell.value, 0.25)
        swell.follow(4, for: 10)
        XCTAssertLessThanOrEqual(swell.value, 1)
    }

    /// Fed as a stepping, syllable-fast level, it never moves more than a little in one frame, nor after one that came
    /// late, so the orb doesn't twitch or pop.
    func testItsSwellNeverJumpsWhateverItIsFed() {
        var swell = CallOrbSwell()
        var previous = 0.0
        for index in 0..<600 {
            // Silence and full voice in turn, five times a second, with a frame now and then a tenth of a second late.
            let level = (index / 6).isMultiple(of: 2) ? 1.0 : 0
            swell.follow(level, for: index.isMultiple(of: 50) ? 0.11 : 1.0 / 60)
            XCTAssertLessThanOrEqual(abs(swell.value - previous), CallOrbSwell.step + 1e-9, "frame \(index)")
            previous = swell.value
        }
        // The radius moves with the voice by 16 % at most: a step's worth is under 2 % of it.
        let quiet = uniforms(CallOrbLook(.speaking)), stepped = uniforms(CallOrbLook(.speaking), voice: CallOrbSwell.step)
        XCTAssertLessThan(stepped.frame.z / quiet.frame.z, 1.02)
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

    // MARK: The shader

    func testTheShaderCompilesOnThisGPU() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no GPU here") }
        let library = try await device.makeLibrary(source: CallOrbShader.source, options: nil)
        XCTAssertNotNil(library.makeFunction(name: CallOrbShader.vertex))
        XCTAssertNotNil(library.makeFunction(name: CallOrbShader.fragment))
        CallOrbGPU.shared.prepare()
        try await until("compiled") { CallOrbGPU.shared.stage != .compiling }
        XCTAssertEqual(CallOrbGPU.shared.stage, .ready)
        XCTAssertNotNil(CallOrbGPU.shared.pipeline)
    }

    func testTheUniformsAreLaidOutAsTheShaderReadsThem() throws {
        // Four floats a field, none between and none after, in the shader's order.
        let fields = Mirror(reflecting: CallOrbUniforms()).children.compactMap { $0.label }
        XCTAssertEqual(MemoryLayout<CallOrbUniforms>.stride, fields.count * 16)
        XCTAssertEqual(MemoryLayout<CallOrbUniforms>.offset(of: \.turnB), (fields.count - 1) * 16)
        let source = CallOrbShader.source
        let start = try XCTUnwrap(source.range(of: "struct Orb {")), end = try XCTUnwrap(source.range(of: "};", range: start.upperBound..<source.endIndex))
        let declared = source[start.upperBound..<end.lowerBound].split(separator: "\n").compactMap { line -> String? in
            let words = line.split(whereSeparator: { $0 == " " || $0 == ";" })
            return words.first == "float4" && words.count > 1 ? String(words[1]) : nil
        }
        XCTAssertEqual(declared, fields)
    }

    func testTheShaderDrawsOnceCompiledAndTheCanvasOtherwise() {
        XCTAssertEqual(CallOrbPath.choose(.ready, canvasAsked: false), .shader)
        for stage in [CallOrbGPU.Stage.waiting, .compiling, .failed] {
            XCTAssertEqual(CallOrbPath.choose(stage, canvasAsked: false), .canvas, "\(stage)")
        }
        XCTAssertEqual(CallOrbPath.choose(.ready, canvasAsked: true), .canvas, "a debug flag can ask for the canvas")
    }

    private func uniforms(_ look: CallOrbLook, you: Double = 0, voice: Double = 0, time: Double = 1, side: Double = 300,
                          full: Bool = true) -> CallOrbUniforms {
        CallOrbScene.uniforms(CallOrbFrame(form: look.form, you: you, voice: voice, time: time), palette: CallOrbPalettes.of(.blue).blend(look.form),
                              side: side, scale: 2, full: full)
    }

    private func still(_ look: CallOrbLook) -> CallOrbUniforms {
        uniforms(look, you: look.rest.you, voice: look.rest.voice, time: look.rest.time)
    }

    func testEachMoodTellsTheShaderSomethingDifferentStandingStill() {
        let looks = CallMood.allCases.map { CallOrbLook($0) } + [CallOrbLook(.listening, muted: true)]
        let stills = looks.map(still)
        XCTAssertEqual(Set(stills).count, looks.count)
        XCTAssertEqual(Set(looks.map(\.rest.time)).count, looks.count - 1, "each its own pose but working's, which its colours tell apart")
        // Speaking and working apart even as stills: speaking burns brighter and warmer in its core, working turns.
        let speaking = still(CallOrbLook(.speaking)), working = still(CallOrbLook(.thinking))
        XCTAssertGreaterThan(speaking.light.x, working.light.x + 0.2)
        XCTAssertGreaterThan(speaking.core.x - speaking.core.z, working.core.x - working.core.z, "warmer")
        XCTAssertGreaterThan(working.light.w, 0.5)
        XCTAssertEqual(speaking.light.w, 0)
        // Waiting on you it is lit from inside like a sun: its core brighter than listening's.
        XCTAssertGreaterThan(still(CallOrbLook(.needsYou)).light.x, still(CallOrbLook(.listening)).light.x + 0.2)
        // Hearing you and speaking, the closest pair, apart: one drawn in and pale, the other swollen, its light strong.
        let hearing = still(CallOrbLook(.hearing))
        XCTAssertGreaterThan(hearing.voice.z, 0.5, "its light gathered in")
        XCTAssertGreaterThan(speaking.frame.z, hearing.frame.z * 1.1)
        XCTAssertGreaterThan(speaking.halo.x, hearing.halo.x + 0.2)
        XCTAssertGreaterThan(uniforms(CallOrbLook(.needsYou)).glow.x, uniforms(CallOrbLook(.needsYou)).glow.z, "amber: more red than blue")
        let grey = uniforms(CallOrbLook(.ended)).body
        XCTAssertLessThan(abs(grey.x - grey.z), abs(uniforms(CallOrbLook(.listening)).body.x - uniforms(CallOrbLook(.listening)).body.z), "drained")
    }

    func testTheVoicePushesItOutAndYouDrawItsLightIn() {
        let quiet = uniforms(CallOrbLook(.speaking)), loud = uniforms(CallOrbLook(.speaking), voice: 1)
        XCTAssertGreaterThan(loud.frame.z, quiet.frame.z * 1.12, "it swells, all round")
        XCTAssertGreaterThan(loud.light.x, quiet.light.x, "and brightens inside")
        XCTAssertGreaterThan(loud.halo.z, quiet.halo.z, "and blooms past its edge")
        let hush = uniforms(CallOrbLook(.hearing)), talking = uniforms(CallOrbLook(.hearing), you: 1)
        XCTAssertGreaterThan(talking.voice.z, hush.voice.z, "its light gathers in")
        XCTAssertLessThan(talking.frame.z / hush.frame.z, loud.frame.z / quiet.frame.z, "it grows less for you than for the voice")
        XCTAssertEqual(uniforms(CallOrbLook(.thinking), you: 1, voice: 1), uniforms(CallOrbLook(.thinking)), "working, nobody's voice moves it")
    }

    func testItsCanvasHoldsItsLightAndAnEdgeMeltsByItsLook() {
        let listening = uniforms(CallOrbLook(.listening))
        XCTAssertEqual(listening.frame.x, Float(300 * CallOrbScene.reach * 2), accuracy: 0.01)
        // Five steps out to nothing, inside the canvas.
        XCTAssertLessThanOrEqual(Double(listening.frame.z) * (0.96 + 5 * Double(listening.halo.y)), Double(listening.frame.x) / 2 + 0.01)
        XCTAssertGreaterThan(uniforms(CallOrbLook(.ended)).shape.x, uniforms(CallOrbLook(.listening)).shape.x, "an ember's edge melts away")
        XCTAssertEqual(listening.shape.z, 1)
        XCTAssertLessThan(uniforms(CallOrbLook(.ended)).shape.z, 0.5)
    }

    func testASmallOrbLeavesOutItsFinestWisps() {
        XCTAssertEqual(uniforms(CallOrbLook(.listening), side: 300).voice.w, 1)
        XCTAssertEqual(uniforms(CallOrbLook(.listening), side: 96).voice.w, 0, "a grid's orb: they would be streaks")
        XCTAssertEqual(uniforms(CallOrbLook(.listening), side: 119).voice.w, 0)
        let between = uniforms(CallOrbLook(.listening), side: 145).voice.w
        XCTAssertGreaterThan(between, 0)
        XCTAssertLessThan(between, 1)
    }

    func testReconnectingFeelsForTheLineWhereMutedIsSteady() {
        // How far the light it shows swings: its glow and how much of it there is, together.
        func swing(_ look: CallOrbLook) -> Float {
            let strengths = stride(from: 0.0, to: 3, by: 0.05).map { uniforms(look, time: 100 + $0) }.map { $0.halo.x * $0.shape.z }
            return (strengths.max() ?? 0) / (strengths.min() ?? 1)
        }
        XCTAssertGreaterThan(swing(CallOrbLook(.reconnecting)), 2.5, "it fades well down and comes back")
        XCTAssertLessThan(swing(CallOrbLook(.listening, muted: true)), 1.35)
    }

    // MARK: When it draws

    private func pacing(_ look: CallOrbLook = CallOrbLook(.listening), reduceMotion: Bool = false, active: Bool = true, settled: Bool = false,
                        onScreen: Bool = true, lowPower: Bool = false, hot: Bool = false) -> CallOrbPacing {
        CallOrbPacing(look: look, reduceMotion: reduceMotion, active: active, settled: settled, onScreen: onScreen, lowPower: lowPower, hot: hot)
    }

    func testItDrawsOnlyWhileSomethingMovesAndCanBeSeen() {
        XCTAssertTrue(pacing().running)
        XCTAssertFalse(pacing(reduceMotion: true).running, "Reduce Motion: drawn once for each change")
        XCTAssertFalse(pacing(active: false).running, "in the background or behind Control Center")
        XCTAssertFalse(pacing(onScreen: false).running, "scrolled out of sight")
        XCTAssertTrue(pacing(CallOrbLook(.ended)).running, "still on its way to its still look")
        XCTAssertFalse(pacing(CallOrbLook(.ended), settled: true).running)
        XCTAssertEqual(pacing().framesPerSecond, 30)
        XCTAssertEqual(pacing(CallOrbLook(.speaking)).framesPerSecond, 60)
    }

    func testLowPowerAndHeatLeaveOutALayerAndTheTilt() {
        XCTAssertTrue(pacing().full)
        XCTAssertTrue(pacing().tilts)
        for spare in [pacing(lowPower: true), pacing(hot: true)] {
            XCTAssertFalse(spare.full)
            XCTAssertFalse(spare.tilts)
            XCTAssertTrue(spare.running, "it still moves")
        }
        XCTAssertEqual(pacing(CallOrbLook(.speaking), lowPower: true).framesPerSecond, 30)
        XCTAssertEqual(pacing(CallOrbLook(.speaking), hot: true).framesPerSecond, 30)
        XCTAssertFalse(pacing(reduceMotion: true).tilts)
        XCTAssertFalse(pacing(onScreen: false).tilts)
        XCTAssertTrue(CallOrbPacing.hot(.serious))
        XCTAssertTrue(CallOrbPacing.hot(.critical))
        XCTAssertFalse(CallOrbPacing.hot(.fair))
        XCTAssertEqual(uniforms(CallOrbLook(.listening), full: false).shape.w, 0)
        XCTAssertEqual(uniforms(CallOrbLook(.listening)).shape.w, 1)
    }

    func testReduceMotionShowsEachMoodsStillLook() {
        let start = Date(timeIntervalSince1970: 1000)
        let driver = CallOrbDriver(phase: 0)
        driver.aim(CallLevels(you: 1, voice: 1))
        driver.go(from: CallOrbLook(.listening), to: CallOrbLook(.speaking), at: start)
        let still = driver.frame(at: start.addingTimeInterval(0.1), look: CallOrbLook(.speaking), still: true)
        XCTAssertEqual(still.form, CallOrbLook(.speaking).form, "at once, without the morph")
        XCTAssertEqual(still.voice, CallOrbLook(.speaking).rest.voice, "its own level, not the one it hears")
        XCTAssertEqual(still.time, CallOrbLook(.speaking).rest.time)
        var moving = driver.frame(at: start, look: CallOrbLook(.speaking), still: false)
        for frame in 1...6 { moving = driver.frame(at: start.addingTimeInterval(Double(frame) / 60), look: CallOrbLook(.speaking), still: false) }
        XCTAssertGreaterThan(moving.voice, 0.5, "the voice swells it within a tenth of a second")
        XCTAssertNotEqual(moving.form, CallOrbLook(.speaking).form, "mid-morph")
    }

    func testAFrameThatComesLateCarriesOnRatherThanJumping() {
        let start = Date(timeIntervalSince1970: 1000)
        let driver = CallOrbDriver(phase: 0)
        var frame = driver.frame(at: start, look: CallOrbLook(.thinking), still: false)
        driver.go(from: CallOrbLook(.thinking), to: CallOrbLook(.speaking), at: start)
        var date = start
        var sizes = [frame.form.size]
        // A tenth of a second goes by with no frame, as when the app stalls as playback starts.
        for gap in [1.0 / 60, 1.0 / 60, 0.11, 1.0 / 60, 1.0 / 60, 0.2] {
            date = date.addingTimeInterval(gap)
            frame = driver.frame(at: date, look: CallOrbLook(.speaking), still: false)
            sizes.append(frame.form.size)
        }
        let whole = CallOrbLook(.speaking).form.size - CallOrbLook(.thinking).form.size
        for (before, after) in zip(sizes, sizes.dropFirst()) {
            XCTAssertLessThan(after - before, whole * 0.12, "at most a thirtieth of a second's worth of the morph at once")
        }
        for _ in 0..<60 {
            date = date.addingTimeInterval(1.0 / 60)
            frame = driver.frame(at: date, look: CallOrbLook(.speaking), still: false)
        }
        XCTAssertEqual(frame.form, CallOrbLook(.speaking).form, "and gets there")
    }

    func testOrbsSideBySideDontMoveAsOne() {
        let date = Date(timeIntervalSince1970: 1000)
        let one = CallOrbDriver(phase: 0).frame(at: date, look: CallOrbLook(.listening), still: false)
        let other = CallOrbDriver(phase: 37).frame(at: date, look: CallOrbLook(.listening), still: false)
        XCTAssertEqual(other.time - one.time, 37, accuracy: 1e-6)
        XCTAssertNotEqual(CallOrbDriver().phase, CallOrbDriver().phase)
        let stills = [CallOrbDriver(), CallOrbDriver()].map { $0.frame(at: date, look: CallOrbLook(.listening), still: true).time }
        XCTAssertEqual(stills[0], stills[1], "under Reduce Motion each mood has the one still look")
    }

    // MARK: Tilt

    func testTiltMovesTheLightAFewPointsAndNoFurther() {
        let upright = SIMD2<Double>(0, -1), leaning = SIMD2<Double>(0.9, -0.4)
        var state = CallOrbTilt.step(CallOrbTilt.State(), gravity: upright, seconds: 0)
        XCTAssertEqual(state.offset, .zero, "however it is held at first is upright")
        let first = CallOrbTilt.step(state, gravity: leaning, seconds: 1.0 / 60)
        XCTAssertGreaterThan(first.offset.x, 0)
        XCTAssertLessThan(first.offset.x, CallOrbTilt.reach * 0.2, "eased, not at once")
        for _ in 0..<30 { state = CallOrbTilt.step(state, gravity: leaning, seconds: 1.0 / 30) }
        let length = (state.offset * state.offset).sum().squareRoot()
        XCTAssertLessThanOrEqual(length, CallOrbTilt.reach + 1e-9)
        XCTAssertGreaterThan(length, CallOrbTilt.reach * 0.7)
        XCTAssertGreaterThan(state.offset.x, 0)
        // Held that way, it comes to be how the phone is held: the light drifts back to the middle.
        for _ in 0..<(30 * 30) { state = CallOrbTilt.step(state, gravity: leaning, seconds: 1.0 / 30) }
        XCTAssertLessThan((state.offset * state.offset).sum().squareRoot(), 0.005)
        // A long gap between readings, as after a pause, counts as a short one: no jump.
        let gap = CallOrbTilt.step(CallOrbTilt.step(CallOrbTilt.State(), gravity: upright, seconds: 0), gravity: leaning, seconds: 30)
        XCTAssertLessThan((gap.offset * gap.offset).sum().squareRoot(), CallOrbTilt.reach)
        XCTAssertEqual(CallOrbTilt.clamped(SIMD2(1, 1)).x, CallOrbTilt.reach / 2.squareRoot(), accuracy: 1e-9)
        XCTAssertEqual(CallOrbTilt.clamped(SIMD2(0.01, 0)), SIMD2(0.01, 0))
    }

    // MARK: Colour

    func testItsLightRunsDeepToPaleWithinItsOwnFamily() {
        for accent in Accent.allCases where accent != .graphite {
            let palette = CallOrbPalettes.of(accent).accent
            let limb = CallOrbColor.lch(palette.limb), body = CallOrbColor.lch(palette.mesh[2]), core = CallOrbColor.lch(palette.core)
            XCTAssertLessThan(limb.x, body.x, "\(accent): the limb is the deepest")
            XCTAssertGreaterThan(core.x, body.x, "\(accent): the core the lightest")
            var turn = abs(limb.z - body.z)
            if turn > .pi { turn = 2 * .pi - turn }
            XCTAssertLessThan(turn, 0.6, "\(accent): still its own hue")
        }
        // Amber darkens toward red, not toward yellow-green.
        let amber = CallOrbPalettes.of(.blue).amber
        XCTAssertGreaterThan(amber.limb.x, amber.limb.y * 1.4)
    }

    func testAVoiceTurnsOnlyTheHue() {
        XCTAssertEqual(CallOrbPalettes.of(.blue, turn: 0), CallOrbPalettes.of(.blue))
        func hsb(_ color: UIColor) -> (hue: Double, saturation: Double, brightness: Double) {
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
            color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
            return (Double(hue), Double(saturation), Double(brightness))
        }
        let blue = hsb(Accent.blue.uiColor)
        // A third of the way round, far from red: the hue alone.
        let turned = hsb(CallOrbPalettes.turned(Accent.blue.uiColor, by: 1.0 / 3))
        XCTAssertEqual(turned.hue, (blue.hue + 1.0 / 3).truncatingRemainder(dividingBy: 1), accuracy: 0.002)
        XCTAssertEqual(turned.saturation, blue.saturation, accuracy: 0.002)
        XCTAssertEqual(turned.brightness, blue.brightness, accuracy: 0.002)
        let back = hsb(CallOrbPalettes.turned(Accent.blue.uiColor, by: -2.0 / 3))
        XCTAssertEqual(back.hue, turned.hue, accuracy: 0.002, "either way round")
        XCTAssertNotEqual(CallOrbPalettes.of(.blue, turn: 1.0 / 3).accent.glow, CallOrbPalettes.of(.blue).accent.glow)
        XCTAssertEqual(CallOrbPalettes.of(.blue, turn: 1.0 / 3).amber, CallOrbPalettes.of(.blue).amber, "waiting on you is amber for every voice")
        // Coral, as the picker turns to it: coral, not the red of an error.
        let coral = CallOrbPalettes.turned(Accent.blue.uiColor, by: 8.0 / 360 - blue.hue)
        var red: CGFloat = 0, green: CGFloat = 0, bluePart: CGFloat = 0, alpha: CGFloat = 0
        coral.getRed(&red, green: &green, blue: &bluePart, alpha: &alpha)
        XCTAssertGreaterThan(red, 0.95)
        XCTAssertGreaterThan(green, 0.38, "coral, not red")
        XCTAssertGreaterThan(bluePart, 0.28)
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

        CallControlAction.mute.perform(on: call)
        XCTAssertTrue(call.muted)
        XCTAssertTrue(fake.muted)
        CallControlAction.mute.perform(on: call)
        XCTAssertFalse(call.muted)
        XCTAssertFalse(fake.muted)

        CallControlAction.end.perform(on: call)
        try await until("over") { call.state.isOver }
        XCTAssertEqual(call.state.end, .hungUp)
        XCTAssertEqual(fake.ends, 1)
        XCTAssertEqual(fake.hangUps, 1)
    }

    // MARK: Words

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
        call.end()
        try await until("over") { call.state.isOver }
        CallControlAction.mute.perform(on: call)
        CallControlAction.end.perform(on: call)
        XCTAssertFalse(call.muted)
        XCTAssertEqual(fake.hangUps, 1)
    }
}
