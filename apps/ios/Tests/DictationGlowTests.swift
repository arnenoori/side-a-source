import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// What the composer's glow shows in each state, and how it takes the voice.
@MainActor
final class DictationGlowTests: XCTestCase {
    func testEachPhaseHasItsLook() {
        typealias Look = DictationGlowLook
        XCTAssertEqual(Look(phase: .idle, heard: true), .off)
        XCTAssertEqual(Look(phase: .recording, heard: true), .listening)
        XCTAssertEqual(Look(phase: .transcribing, heard: true), .processing)
        XCTAssertEqual(Look(phase: .failed("No."), heard: true), .drained)
        XCTAssertEqual(Look(phase: .denied, heard: true), .drained)
        XCTAssertEqual(Look(phase: .idle, heard: false), .drained, "nothing heard drains rather than settling as if words came")
    }

    func testListeningAndProcessingLookUnlikeEachOther() {
        let listening = DictationGlowForm.of(.listening, reduceMotion: false)
        let processing = DictationGlowForm.of(.processing, reduceMotion: false, after: listening)
        XCTAssertEqual(listening.bloom, 1, "the voice moves it")
        XCTAssertEqual(listening.sweep, 0, "it stays in the middle")
        XCTAssertEqual(processing.bloom, 0, "the beam ignores the microphone")
        XCTAssertEqual(processing.sweep, 1)
        XCTAssertLessThan(processing.width, listening.width / 2, "gathered into a beam")
        XCTAssertGreaterThan(processing.glow, listening.glow)
        XCTAssertEqual(listening.opacity, 1)
        XCTAssertEqual(processing.opacity, 1)
    }

    /// Working under Reduce Motion is the listening glow held still, not a ring round the card that reads as a focused field.
    func testReduceMotionNeverTravels() {
        let listening = DictationGlowForm.of(.listening, reduceMotion: true)
        let processing = DictationGlowForm.of(.processing, reduceMotion: true, after: listening)
        XCTAssertEqual(processing.sweep, 0)
        XCTAssertEqual(processing.bloom, 0)
        XCTAssertEqual(processing.width, listening.width)
        XCTAssertGreaterThanOrEqual(processing.glow, listening.glow)
    }

    /// Silence still shows: a low glow that breathes, not a hairline.
    func testAnOpenLineWithNobodyTalkingStillShows() {
        let listening = DictationGlowForm.of(.listening, reduceMotion: false)
        XCTAssertGreaterThanOrEqual(listening.lift, 0.3)
        XCTAssertGreaterThanOrEqual(listening.glow, 0.5)
    }

    /// The beam sets out from the middle, where the voice was, and sweeps only the edge clear of the bar's controls and
    /// words; once the words are in, it carries on to the end of that stretch.
    func testTheBeamGathersToTheMiddleAndKeepsClearOfTheBar() {
        let width: CGFloat = 370, radius: CGFloat = 26, half: CGFloat = 40, clear: CGFloat = 140
        func center(_ beam: DictationBeam, sweep: Double = 1, arriving: Double? = nil) -> CGFloat {
            DictationGlowLight.center(width: width, radius: radius, half: half, sweep: sweep, beam: beam, arriving: arriving)
        }
        XCTAssertEqual(center(DictationBeam(clearTo: clear), sweep: 0), width / 2, "listening, it stands in the middle")
        XCTAssertEqual(center(DictationBeam(clearTo: clear, working: 0)), width / 2, accuracy: 0.5, "and gathers there")
        for step in 0...48 {
            let x = center(DictationBeam(clearTo: clear, working: Double(step) * 0.05))
            XCTAssertGreaterThanOrEqual(x - half * 0.8, clear - 0.5, "clear of the label at \(step)")
            XCTAssertLessThanOrEqual(x, width - radius + 0.5)
        }
        // A long label: the middle is behind it, so the beam starts at the nearest clear point.
        XCTAssertGreaterThanOrEqual(center(DictationBeam(clearTo: 250, working: 0)) - half * 0.8, 249.5)
        let landing = DictationBeam(clearTo: clear, working: 1.3, landed: 0.3)
        let before = center(DictationBeam(clearTo: clear, working: 1))
        XCTAssertEqual(center(landing, arriving: 0), before, accuracy: 0.5, "no jump as the words land")
        XCTAssertEqual(center(landing, arriving: 1), width - radius, accuracy: 0.5, "at the end as the last arrives")
    }

    /// Where the mic and the round button will stand as the words land, the beam never goes: it sweeps short of them and,
    /// as the words arrive, ends short of them, and whatever its shape it is rubbed out behind the controls either side.
    func testTheBeamEndsShortOfTheMicAndSend() {
        let width: CGFloat = 370, radius: CGFloat = 26, half: CGFloat = 40, clearTo: CGFloat = 140, clearFrom: CGFloat = 280
        func center(_ working: Double, landed: Double? = nil, arriving: Double? = nil) -> CGFloat {
            DictationGlowLight.center(width: width, radius: radius, half: half, sweep: 1,
                                      beam: DictationBeam(clearTo: clearTo, clearFrom: clearFrom, working: working, landed: landed), arriving: arriving)
        }
        for step in 0...48 {
            XCTAssertLessThanOrEqual(center(Double(step) * 0.05) + half * 0.8, clearFrom + 0.5, "short of the mic at \(step)")
            XCTAssertGreaterThanOrEqual(center(Double(step) * 0.05) - half * 0.8, clearTo - 0.5)
        }
        for arriving in stride(from: 0.0, through: 1, by: 0.1) {
            XCTAssertLessThanOrEqual(center(1.5, landed: 0.5, arriving: arriving) + half * 0.8, clearFrom + 0.5, "landing, at \(arriving)")
        }
        // As the words land, rubbed out fully behind both and kept between; before, nothing stands at the trailing end.
        let landing = DictationGlowLight.ends(width: width, beam: DictationBeam(clearTo: clearTo, clearFrom: clearFrom, landed: 0.1, keepsClear: true))
        let locations = landing.stops.map(\.location)
        XCTAssertEqual(locations, locations.sorted())
        XCTAssertEqual(locations[1], clearTo / width, accuracy: 0.001)
        XCTAssertEqual(locations[4], clearFrom / width, accuracy: 0.001)
        let working = DictationGlowLight.ends(width: width, beam: DictationBeam(clearTo: clearTo, clearFrom: clearFrom, keepsClear: true))
        XCTAssertEqual(working.stops.map(\.location)[1], clearTo / width, accuracy: 0.001)
        XCTAssertEqual(working.stops.map(\.location)[4], 1)
    }

    /// An error or a cancel stops the light where it is: it neither sweeps on nor slides back across what the bar says
    /// next, and greys and goes out in a fifth of a second.
    func testAFailureFreezesTheBeamWhereItIsAndDrainsIt() {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        let width: CGFloat = 370
        for end in [DictationGlowLook.drained, .off] {
            var scene = DictationGlowScene()
            scene.change(to: .listening, from: .off, landing: false, reduceMotion: false, at: start)
            scene.measure(clearTo: 60, clearFrom: nil, look: .listening)
            scene.change(to: .processing, from: .listening, landing: false, reduceMotion: false, at: start + 2)
            scene.measure(clearTo: 140, clearFrom: nil, look: .processing)
            let failed = start + 3.37
            scene.change(to: end, from: .processing, landing: false, reduceMotion: false, at: failed)
            // The bar now shows the message: the beam doesn't make room for it by moving.
            scene.measure(clearTo: 44, clearFrom: nil, look: end)
            func x(_ date: Date) -> CGFloat {
                let frame = scene.frame(at: date, voice: DictationVoiceFollower())
                return DictationGlowLight.center(width: width, radius: 26, half: width * frame.form.width / 2, sweep: frame.form.sweep,
                                                 beam: frame.beam)
            }
            let held = x(failed)
            XCTAssertGreaterThan(abs(x(failed - 0.1) - held), 1, "it was sweeping")
            for later in [0.02, 0.05, 0.1, 0.15, 0.2, 0.5] {
                XCTAssertEqual(x(failed + later), held, accuracy: 0.01, "still where it stopped \(later) s on, \(end)")
                XCTAssertEqual(scene.frame(at: failed + later, voice: DictationVoiceFollower()).time,
                               scene.frame(at: failed, voice: DictationVoiceFollower()).time, "its waves stop too")
            }
            let gone = scene.frame(at: failed + DictationGlowScene.stop, voice: DictationVoiceFollower())
            XCTAssertEqual(gone.form.opacity, 0, accuracy: 0.001)
            XCTAssertEqual(gone.form.drain, end == .drained ? 1 : 0, accuracy: 0.001)
            XCTAssertLessThanOrEqual(DictationGlowScene.stop, 0.25)
            XCTAssertTrue(gone.beam.keepsClear)
            // The next dictation starts it again.
            scene.change(to: .listening, from: end, landing: false, reduceMotion: false, at: failed + 2)
            XCTAssertNil(scene.stopped)
        }
    }

    /// At the stop the crest is still wide: from that moment it is rubbed out behind "Transcribing…" while it gathers.
    func testTheGatheringBeamKeepsClearOfTheLabelFromTheStop() {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        var scene = DictationGlowScene()
        scene.change(to: .listening, from: .off, landing: false, reduceMotion: false, at: start)
        XCTAssertFalse(scene.frame(at: start + 1, voice: DictationVoiceFollower()).beam.keepsClear, "listening, it isn't cut")
        scene.change(to: .processing, from: .listening, landing: false, reduceMotion: false, at: start + 2)
        XCTAssertTrue(scene.frame(at: start + 2, voice: DictationVoiceFollower()).beam.keepsClear)
        XCTAssertTrue(scene.frame(at: start + 2.1, voice: DictationVoiceFollower()).beam.keepsClear)
        // The words land: it carries on, still clear, with the stretch it had.
        scene.measure(clearTo: 140, clearFrom: 300, look: .processing)
        scene.change(to: .off, from: .processing, landing: true, reduceMotion: false, at: start + 3)
        scene.measure(clearTo: 0, clearFrom: 300, look: .off)
        let landing = scene.frame(at: start + 3.2, voice: DictationVoiceFollower()).beam
        XCTAssertTrue(landing.keepsClear)
        XCTAssertEqual(landing.clearTo, 140)
        XCTAssertEqual(landing.clearFrom, 300)
    }

    /// The caret leads the words in rather than waiting at their end ahead of them.
    func testTheCaretShowsAtTheFrontOfTheArrivingWords() {
        let count = 62
        XCTAssertEqual(DictationArrival.caret(in: count, at: 0), 0)
        XCTAssertEqual(DictationArrival.caret(in: count, at: 1), count)
        var last = 0
        for step in 1...19 {
            let progress = Double(step) / 20
            let caret = DictationArrival.caret(in: count, at: progress)
            XCTAssertGreaterThanOrEqual(caret, last)
            if DictationArrival.alpha(of: count - 1, in: count, at: progress) < 0.5 {
                XCTAssertLessThan(caret, count, "not at the end while words are still to come, at \(progress)")
            }
            if caret > 0 {
                XCTAssertGreaterThanOrEqual(DictationArrival.alpha(of: caret - 1, in: count, at: progress), 0.4, "just past what's in, at \(progress)")
            }
            if caret + 2 < count {
                XCTAssertLessThan(DictationArrival.alpha(of: caret + 2, in: count, at: progress), 0.6, "ahead of what isn't, at \(progress)")
            }
            last = caret
        }
    }

    func testSettlingAndDrainingFadeWhatWasThere() {
        let processing = DictationGlowForm.of(.processing, reduceMotion: false)
        let settled = DictationGlowForm.of(.off, reduceMotion: false, after: processing)
        XCTAssertEqual(settled.opacity, 0)
        XCTAssertEqual(settled.width, processing.width, "the beam fades where it is rather than changing shape")
        XCTAssertEqual(settled.drain, 0)
        let drained = DictationGlowForm.of(.drained, reduceMotion: false, after: processing)
        XCTAssertEqual(drained.opacity, 0)
        XCTAssertEqual(drained.drain, 1, "a failure greys as it fades")
        XCTAssertEqual(drained.sweep, processing.sweep)
    }

    func testChangesEaseOverTheOrbsMorph() {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        let listening = DictationGlowForm.of(.listening, reduceMotion: false)
        let processing = DictationGlowForm.of(.processing, reduceMotion: false, after: listening)
        var morph = DictationGlowMorph(listening)
        morph.go(to: processing, at: start)
        XCTAssertEqual(morph.form(at: start), listening, "no jump")
        XCTAssertEqual(morph.form(at: start.addingTimeInterval(CallOrbMorph.length)), processing)
        let half = morph.form(at: start.addingTimeInterval(CallOrbMorph.length / 2))
        XCTAssertEqual(half.width, (listening.width + processing.width) / 2, accuracy: 0.001)
        // Changed again half way: it carries on from where it was.
        let failed = DictationGlowForm.of(.drained, reduceMotion: false, after: processing)
        morph.go(to: failed, at: start.addingTimeInterval(CallOrbMorph.length / 2))
        XCTAssertEqual(morph.form(at: start.addingTimeInterval(CallOrbMorph.length / 2)), half)
    }

    func testSilenceIsGatedAndAVoiceOpensIt() {
        XCTAssertEqual(VoiceGate.open(0), 0)
        XCTAssertEqual(VoiceGate.open(0.18), 0, "a quiet room's hum doesn't move it")
        XCTAssertEqual(VoiceGate.open(VoiceGate.floor), 0)
        XCTAssertEqual(VoiceGate.open(VoiceGate.full), 1)
        XCTAssertEqual(VoiceGate.open(1), 1)
        var last = 0.0
        for step in 0...20 {
            let open = VoiceGate.open(Float(step) / 20)
            XCTAssertGreaterThanOrEqual(open, last)
            last = open
        }
        XCTAssertEqual(VoiceGate.stepped(0), 0)
        XCTAssertEqual(VoiceGate.stepped(0.1), 1 / 3, accuracy: 0.0001)
        XCTAssertEqual(VoiceGate.stepped(0.5), 2 / 3, accuracy: 0.0001)
        XCTAssertEqual(VoiceGate.stepped(0.9), 1)
    }

    /// The glow takes a voice up as fast as the call orb does, and lets it down over a third of a second, so the end of a
    /// word eases off rather than dropping.
    func testTheVoiceRisesFastAndFallsSlowly() {
        let start = Date(timeIntervalSinceReferenceDate: 2000)
        var voice = DictationVoiceFollower(), orb = CallLevelFollower()
        voice.aim(VoiceGate.open(0.85), at: start)
        orb.aim(VoiceGate.open(0.85), at: start)
        XCTAssertEqual(voice.value(at: start.addingTimeInterval(0.06)), orb.value(at: start.addingTimeInterval(0.06)), accuracy: 0.0001)
        voice.aim(0, at: start.addingTimeInterval(1))
        let peak = voice.value(at: start.addingTimeInterval(1))
        XCTAssertGreaterThan(voice.value(at: start.addingTimeInterval(1.13)), peak * 0.6, "not down by half in 130 ms")
        XCTAssertLessThan(voice.value(at: start.addingTimeInterval(1.4)), peak * 0.45, "most of the way down in 400 ms")
        XCTAssertLessThan(voice.value(at: start.addingTimeInterval(3)), 0.01, "and settles to calm")
    }

    func testCalmAtThirtyAndBriskOnlyWhileSomethingMoves() {
        XCTAssertEqual(DictationGlow.framesPerSecond(.listening, speaking: false, lowPower: false), CallOrb.calmRate)
        XCTAssertEqual(DictationGlow.framesPerSecond(.listening, speaking: true, lowPower: false), CallOrb.briskRate)
        XCTAssertEqual(DictationGlow.framesPerSecond(.processing, speaking: false, lowPower: false), CallOrb.briskRate)
        XCTAssertEqual(DictationGlow.framesPerSecond(.drained, speaking: true, lowPower: false), CallOrb.calmRate)
        XCTAssertEqual(DictationGlow.framesPerSecond(.listening, speaking: true, lowPower: true), CallOrb.calmRate)
        XCTAssertEqual(DictationGlow.framesPerSecond(.processing, speaking: false, lowPower: true), CallOrb.calmRate)
    }

    func testColoursAreTheAccentsFamilyAndDrainToGrey() {
        for dark in [true, false] {
            let blue = DictationGlowPalette.of(.blue, dark: dark)
            XCTAssertNotEqual(blue.left, blue.right, "neighbouring hues either side")
            // Drained, every colour is the grey's lightness with next to no colour left: a grey keeps a trace of the hue
            // it drained from, as the orb's does, rather than turning through another.
            let grey = blue.drained(1)
            for color in [grey.left, grey.middle, grey.right, grey.core, grey.edge] {
                XCTAssertEqual(CallOrbColor.lch(color).x, CallOrbColor.lch(blue.grey).x, accuracy: 0.01)
                XCTAssertLessThan(CallOrbColor.lch(color).y, 0.03)
            }
            XCTAssertGreaterThan(CallOrbColor.lch(blue.middle).y, 0.08, "in colour before it drains")
            XCTAssertEqual(blue.drained(0), blue)
        }
        let green = DictationGlowPalette.of(.green, dark: true)
        XCTAssertGreaterThan(green.middle.y, green.middle.x, "the green accent glows green")
        XCTAssertGreaterThan(green.middle.y, green.middle.z)
        // Its neighbours either side, about 35° round: a family, not a rainbow.
        for dark in [true, false] {
            let blue = DictationGlowPalette.of(.blue, dark: dark)
            let middle = CallOrbColor.lch(blue.middle).z
            func turn(_ color: SIMD4<Double>) -> Double { remainder(CallOrbColor.lch(color).z - middle, 2 * .pi) }
            XCTAssertLessThan(turn(blue.left) * turn(blue.right), 0, "one each way, dark \(dark)")
            for color in [blue.left, blue.right] {
                XCTAssertEqual(abs(turn(color)), DictationGlowPalette.spread, accuracy: 0.2, "dark \(dark)")
                XCTAssertLessThan(abs(turn(color)), 0.8, "dark \(dark)")
            }
        }
        // Graphite on a light card is its own grey, matching its grey Done, not a tint of another colour.
        let graphite = DictationGlowPalette.of(.graphite, dark: false)
        XCTAssertLessThan(CallOrbColor.lch(graphite.middle).y, 0.03)
    }

    #if DEBUG
    func testTheDemoVoiceSoundsLikeSomeoneTalking() {
        let samples = stride(from: 0.0, to: 12, by: 0.06).map { Float(DemoVoice.level(at: $0, quiet: false)) }
        let open = samples.map(VoiceGate.open)
        XCTAssertGreaterThan(open.filter { $0 > 0.5 }.count, samples.count / 10, "loud often")
        XCTAssertGreaterThan(open.filter { $0 == 0 }.count, samples.count / 5, "with gaps between words and phrases")
        let quiet = stride(from: 0.0, to: 12, by: 0.06).map { VoiceGate.open(Float(DemoVoice.level(at: $0, quiet: true))) }
        XCTAssertEqual(quiet.max(), 0, "the room alone stays under the gate")
    }
    #endif
}
