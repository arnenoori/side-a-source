import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import UIKit
import XCTest
@testable import SideARemote

/// A Mac's call settings without a Mac: what the phone sent, and what it answers.
private final class FakeSetup: CallSetupBackend {
    nonisolated deinit {}

    var settings: CallSettings
    var keys: [String] = []
    var changes: [CallSettingsChange] = []
    var asked: [String] = []
    var sampleError: Error?
    var keyError: Error?
    var removed = 0
    var offers = 0
    /// Runs as a key arrives, before the answer: the Mac checking it.
    var onKey: (() -> Void)?

    /// Each sample asked for, with how: "halo ifMade".
    var asks: [String] = []
    var notMade: Set<String> = []

    init(_ settings: CallSettings) { self.settings = settings }

    func read() async throws -> CallSettings { settings }

    func change(_ change: CallSettingsChange) async throws -> CallSettings {
        changes.append(change)
        if let on = change.on { settings.on = on }
        if let voice = change.voice { settings.voice = voice }
        return settings
    }

    func send(key: String) async throws -> CallSettings {
        keys.append(key)
        onKey?()
        if let keyError { throw keyError }
        settings.hasKey = true
        return settings
    }

    func removeKey() async throws -> CallSettings {
        removed += 1
        settings.hasKey = false
        return settings
    }

    func sample(_ voice: String, ask: CallSampleAsk) async throws -> Data {
        asked.append(voice)
        asks.append("\(voice) \(ask)")
        if let sampleError { throw sampleError }
        // A live voice the Mac hasn't made: a look-ahead doesn't make it.
        if notMade.contains(voice) {
            guard ask != .ifMade else { throw RemoteFailure(status: 404, error: APIError(code: .callNotMade, message: "Not made yet.")) }
            notMade.remove(voice)
        }
        return Data("ID3 \(voice)".utf8)
    }

    func offersChanged() async { offers += 1 }
}

private let voices = [CallVoice(name: "marin", sample: true), CallVoice(name: "cedar", sample: true), CallVoice(name: "pearl", accent: "Australian English"),
                      CallVoice(name: "halo", accent: "British English")]

private func settings(on: Bool = false, hasKey: Bool = false, voice: String = "marin") -> CallSettings {
    CallSettings(on: on, hasKey: hasKey, voice: voice, voices: voices, pricePerMinute: 0.05)
}

private func refusal(_ problem: CallKeyProblem) -> RemoteFailure {
    RemoteFailure(status: 422, error: APIError(code: .callKeyInvalid, message: "No.", details: ["reason": problem.rawValue]))
}

@MainActor
final class CallSetupTests: XCTestCase {
    // MARK: The button, and which Macs set up from here

    func testTheCallButtonShowsWheneverTheMacCanCallOrBeSetUp() {
        XCTAssertEqual(CallEntry([]), .hidden, "an older Mac without calls: no button, as before")
        XCTAssertEqual(CallEntry([.callSetup]), .setUp, "a Mac not set up for calls: the button opens setup")
        XCTAssertEqual(CallEntry([.call, .callSetup, .callHandsFree]), .call)
        XCTAssertEqual(CallEntry([.call]), .call, "a Mac set up before setup came to the phone still calls at once")
        XCTAssertFalse(CallEntry.hidden.shown)
        XCTAssertTrue(CallEntry.setUp.shown && CallEntry.call.shown)
    }

    func testOnlyAMacThatTakesSetupFromThePhoneHasItsCallsInSettings() {
        let model = AppModel.demo()
        model.tools.take([.call, .callHandsFree])
        XCTAssertFalse(model.tools.setsUpCalls, "0.5.66 has calls but no call settings route: no Calls section, no setup")
        XCTAssertEqual(model.tools.callEntry, .call)
        model.tools.take([.callSetup])
        XCTAssertTrue(model.tools.setsUpCalls)
    }

    // MARK: Steps and voices

    func testSetupOpensOnTheFirstStepTheMacStillNeeds() {
        let session = CallSetupPurpose.call("s1")
        XCTAssertEqual(CallSetupStep.first(settings(), for: session), .key)
        XCTAssertEqual(CallSetupStep.first(settings(hasKey: true), for: session), .voice, "the key Dictation uses is enough")
        XCTAssertEqual(CallSetupStep.first(settings(on: true, hasKey: true), for: session), .call, "set up already: straight to the call")
        XCTAssertEqual(CallSetupStep.first(settings(on: true, hasKey: true), for: .setUp), .voice)
        XCTAssertEqual(CallSetupStep.first(settings(), for: .setUp), .key)
        XCTAssertEqual(CallSetupStep.first(settings(on: true, hasKey: true), for: .replaceKey), .key)
        XCTAssertEqual(CallSetupStep.first(settings(), for: .voice), .voice)
        XCTAssertEqual(CallSetupStep.afterKey(for: session), .voice)
        XCTAssertNil(CallSetupStep.afterKey(for: .replaceKey), "a replaced key goes back to Settings")
        XCTAssertTrue(session.turnsOn && CallSetupPurpose.setUp.turnsOn)
        XCTAssertFalse(CallSetupPurpose.voice.turnsOn || CallSetupPurpose.replaceKey.turnsOn)
    }

    func testEveryVoiceIsAPageWithThoseThatCanBeHeardFirst() {
        XCTAssertEqual(CallVoicePick.pages(settings()).map(\.name), ["marin", "cedar", "pearl", "halo"])
        var mixed = settings()
        mixed.voices = [voices[2], voices[0], voices[3], voices[1]]
        XCTAssertEqual(CallVoicePick.pages(mixed).map(\.name), ["marin", "cedar", "pearl", "halo"], "heard first, each in the Mac's order")
    }

    func testThePickerOpensWhereTheMacsVoiceIs() {
        XCTAssertEqual(CallVoicePick.opening(settings(voice: "cedar")), "cedar")
        XCTAssertEqual(CallVoicePick.opening(settings(voice: "halo")), "halo", "a voice with no preview opens on its own page")
        XCTAssertEqual(CallVoicePick.opening(settings(voice: "robot")), "marin", "a voice this list doesn't have: the first page")
        XCTAssertEqual(CallVoicePick.change(settings(), voice: "pearl", turningOn: true), CallSettingsChange(on: true, voice: "pearl"))
        XCTAssertEqual(CallVoicePick.change(settings(), voice: "marin", turningOn: true), CallSettingsChange(on: true))
        XCTAssertNil(CallVoicePick.change(settings(on: true), voice: "marin", turningOn: true))
    }

    func testAnAccentIsShownOnlyWhereItIsntTheUsersOwn() {
        let pearl = CallVoice(name: "pearl", accent: "Australian English"), nuri = CallVoice(name: "nuri", accent: "German")
        let delta = CallVoice(name: "delta", accent: "Southern US English")
        XCTAssertEqual(CallVoiceLook.accent(pearl, locale: Locale(identifier: "en_US")), "Australian English")
        XCTAssertNil(CallVoiceLook.accent(pearl, locale: Locale(identifier: "en_AU")))
        XCTAssertNil(CallVoiceLook.accent(nuri, locale: Locale(identifier: "de_AT")), "German is German in Austria too")
        XCTAssertEqual(CallVoiceLook.accent(nuri, locale: Locale(identifier: "fr_FR")), "German")
        XCTAssertEqual(CallVoiceLook.accent(delta, locale: Locale(identifier: "en_US")), "Southern US English", "a regional accent is always said")
        XCTAssertNil(CallVoiceLook.accent(CallVoice(name: "marin", sample: true)))
    }

    func testEachVoiceHasAColourOfItsOwnAndTheNextPageIsAClearStepAway() throws {
        let catalogue = DemoCallSetup.voices.map(\.name)
        XCTAssertEqual(catalogue.count, 37)
        XCTAssertTrue(catalogue.allSatisfy { CallVoiceLook.lights[$0] != nil }, "every voice OpenAI lists has a colour chosen for it")
        let heard = catalogue.prefix(10).compactMap { CallVoiceLook.lights[$0]?.hue }.sorted()
        let gaps = zip(heard, heard.dropFirst() + [heard[0] + 360]).map { $1 - $0 }
        XCTAssertTrue(gaps.allSatisfy { $0 >= 18 }, "the ten heard first spread round the wheel: \(heard)")
        for (one, next) in zip(catalogue, catalogue.dropFirst()) {
            let a = try XCTUnwrap(CallVoiceLook.lights[one]?.hue), b = try XCTUnwrap(CallVoiceLook.lights[next]?.hue)
            XCTAssertGreaterThanOrEqual(min(abs(a - b), 360 - abs(a - b)), 15, "\(one) to \(next)")
        }
        // The orb takes only a turn from the accent: it lands on the voice's hue whatever the accent.
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        let accent = Accent.purple.uiColor
        accent.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let landed = (Double(hue) + CallVoiceLook.turn("sage", from: accent) + 1).truncatingRemainder(dividingBy: 1)
        XCTAssertEqual(landed * 360, 108, accuracy: 1)
        let later = "newvoice"
        XCTAssertEqual(CallVoiceLook.light(later), CallVoiceLook.light("new" + "voice"), "a voice a later Mac adds keeps its colour")
    }

    // MARK: The store

    func testTheStoreBelongsToItsModelSoAMacPairedAgainStartsAfresh() {
        let first = AppModel.demo(), second = AppModel.demo()
        let kept = first.callSetup
        XCTAssertTrue(kept === first.callSetup, "made once, then the same for Settings and the Call button")
        XCTAssertFalse(first.callSetup === second.callSetup, "re-pairing builds a new model, and with it a new store")
        // What a store kept for the app's life went wrong with: its model gone, every call failed until relaunch.
        var gone: AppModel? = AppModel.demo()
        let orphan = gone.map { MacCallSetup(model: $0) }
        gone = nil
        let read = expectation(description: "read")
        Task {
            do { _ = try await orphan?.read() } catch ToolError.unavailable { read.fulfill() } catch {}
        }
        wait(for: [read], timeout: 5)
    }

    func testThePickedVoiceAndCallsOnReachTheMacAndItsOffersAreReadAgain() async throws {
        let fake = FakeSetup(settings(hasKey: true))
        let store = CallSetupStore(backend: fake)
        await store.refresh()
        try await store.turnOn(voice: "cedar")
        XCTAssertEqual(fake.changes, [CallSettingsChange(on: true, voice: "cedar")])
        XCTAssertTrue(store.settings?.ready == true)
        XCTAssertEqual(fake.offers, 1, "calls turned on: the Mac's hello is read again so the call can start")
        try await store.setVoice("cedar")
        XCTAssertEqual(fake.changes.count, 1, "the voice it already has: nothing sent")
        try await store.removeKey()
        XCTAssertEqual(fake.removed, 1)
        XCTAssertFalse(store.settings?.hasKey == true)
        XCTAssertEqual(fake.offers, 2, "no key, no calls: read again")
    }

    func testAKeyTheMacDidntAnswerForInTimeReadsTheSettingsAgain() async {
        let fake = FakeSetup(settings())
        fake.keyError = URLError(.timedOut)
        let store = CallSetupStore(backend: fake)
        let entry = CallKeyEntry()
        entry.text = "sk-test-key"
        let taken = await entry.send(to: store, reachable: true)
        XCTAssertFalse(taken)
        XCTAssertEqual(entry.problem, .noAnswer)
        XCTAssertEqual(store.settings, settings(), "read again, not left as it was before the key went")
        XCTAssertEqual(entry.text, "sk-test-key", "still here to send again")
    }

    // MARK: The key's field

    func testTheKeyLeavesTheFieldWhenTheMacTakesIt() async {
        let fake = FakeSetup(settings())
        let entry = CallKeyEntry()
        entry.paste("  sk-test-key\n")
        XCTAssertEqual(entry.text, "sk-test-key")
        let taken = await entry.send(to: CallSetupStore(backend: fake), reachable: true)
        XCTAssertTrue(taken)
        XCTAssertEqual(fake.keys, ["sk-test-key"])
        XCTAssertEqual(entry.text, "")
        XCTAssertEqual(entry.accepted, 1)
    }

    func testARefusedKeyStaysToBeCorrectedWithItsOwnReason() async {
        let fake = FakeSetup(settings())
        let store = CallSetupStore(backend: fake)
        for problem in CallKeyProblem.allCases {
            fake.keyError = refusal(problem)
            let entry = CallKeyEntry()
            entry.text = "sk-test-key"
            let taken = await entry.send(to: store, reachable: true)
            XCTAssertFalse(taken)
            XCTAssertEqual(entry.problem, .refused(problem))
            XCTAssertEqual(entry.text, "sk-test-key")
            entry.text += "x"
            XCTAssertNil(entry.problem, "editing it clears what was said of the old one")
        }
        let reasons = Set(CallKeyProblem.allCases.map { CallKeyStep.message(.refused($0), mac: "Mac") })
        XCTAssertEqual(reasons.count, 3, "wrong, no credit and not allowed each say their own fix")
        // An older Mac's refusal, with no reason, reads as a wrong key.
        XCTAssertEqual(CallKeyProblem(APIError(code: .callKeyInvalid, message: "No.")), .wrong)
    }

    func testAKeyForAMacOutOfReachWaitsAndGoesWhenItIsBack() async {
        let fake = FakeSetup(settings())
        let store = CallSetupStore(backend: fake)
        let entry = CallKeyEntry()
        entry.text = "sk-test-key"
        let sentOffline = await entry.send(to: store, reachable: false)
        XCTAssertFalse(sentOffline)
        XCTAssertEqual(entry.phase, .waiting)
        XCTAssertTrue(fake.keys.isEmpty)
        XCTAssertEqual(entry.text, "sk-test-key", "no wipe while it waits")
        let sentWhenBack = await entry.macBack(store)
        XCTAssertTrue(sentWhenBack)
        XCTAssertEqual(fake.keys, ["sk-test-key"])

        // The way to the Mac failing mid-send is waiting too.
        fake.keyError = URLError(.networkConnectionLost)
        let second = CallKeyEntry()
        second.text = "sk-test-other"
        _ = await second.send(to: store, reachable: true)
        XCTAssertEqual(second.phase, .waiting)
        XCTAssertNil(second.problem)
    }

    func testTheKeyLeavesTheFieldWhenSetupClosesOrTheAppLeaves() async {
        let fake = FakeSetup(settings())
        let store = CallSetupStore(backend: fake)
        let entry = CallKeyEntry()
        entry.text = "sk-test-key"
        fake.keyError = refusal(.wrong)
        _ = await entry.send(to: store, reachable: true)
        entry.left()
        XCTAssertEqual(entry.text, "")
        XCTAssertNil(entry.problem)

        let waiting = CallKeyEntry()
        waiting.text = "sk-test-key"
        _ = await waiting.send(to: store, reachable: false)
        waiting.left()
        XCTAssertEqual(waiting.text, "")
        XCTAssertEqual(waiting.phase, .editing, "nothing goes by itself once it has left")
        let sentAfterLeaving = await waiting.macBack(store)
        XCTAssertFalse(sentAfterLeaving)

        // Leaving while the Mac checks: the field is empty whatever the answer, and a refusal of a key no longer there
        // isn't shown on coming back.
        let checking = CallKeyEntry()
        checking.text = "sk-test-key"
        fake.keyError = refusal(.credit)
        fake.onKey = { checking.left() }
        _ = await checking.send(to: store, reachable: true)
        XCTAssertEqual(checking.text, "")
        XCTAssertNil(checking.problem)
        XCTAssertEqual(checking.phase, .editing)
    }

    func testFaceIDCancelledSendsNothingAndKeepsTheKey() async {
        let fake = FakeSetup(settings())
        fake.keyError = ToolError.cancelled
        let entry = CallKeyEntry()
        entry.text = "sk-test-key"
        _ = await entry.send(to: CallSetupStore(backend: fake), reachable: true)
        XCTAssertEqual(entry.phase, .editing)
        XCTAssertNil(entry.problem)
        XCTAssertEqual(entry.text, "sk-test-key")
        entry.text = "sk-test key"
        _ = await entry.send(to: CallSetupStore(backend: fake), reachable: true)
        XCTAssertEqual(entry.problem, .notAKey)
    }

    // MARK: Samples

    func testOnlyTheNeighboursSamplesAreFetchedAheadAndEachOnlyOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("samples-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fake = FakeSetup(settings(hasKey: true))
        let samples = VoiceSamples(store: CallSetupStore(backend: fake), cache: VoiceSampleCache(folder: folder), silent: true)
        samples.blocked = { false }
        samples.silentLength = 0
        let pages = ["marin", "cedar", "coral", "ash", "sage"].map { CallVoice(name: $0, sample: true) } + [CallVoice(name: "halo", accent: "British English")]
        samples.fetchAround(pages, at: 2)
        try await eventually("both neighbours fetched") { Set(fake.asked) == ["cedar", "ash"] }
        XCTAssertEqual(Set(fake.asks), ["cedar ifMade", "ash ifMade"])
        await samples.play(pages[2])
        samples.fetchAround(pages, at: 2)
        XCTAssertEqual(fake.asked.sorted(), ["ash", "cedar", "coral"], "the page's own as it plays; none fetched twice, and not all 37 up front")
        samples.fetchAround(pages, at: 4)
        try await eventually("ash kept, halo has none") { fake.asked.count == 3 }
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("coral.mp3")), Data("ID3 coral".utf8))
        XCTAssertEqual(samples.state(pages[5]), .unavailable, "a voice with no sample: its page says No preview")
    }

    func testAPageLandingPlaysAtOnceAndASwipeStopsIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("samples-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fake = FakeSetup(settings(hasKey: true))
        let samples = VoiceSamples(store: CallSetupStore(backend: fake), cache: VoiceSampleCache(folder: folder), silent: true)
        samples.blocked = { false }
        samples.settled(on: voices[0], play: false)
        XCTAssertNil(samples.current, "under VoiceOver nothing plays by itself")
        samples.settled(on: voices[0], play: true)
        XCTAssertEqual(samples.current, "marin")
        try await eventually("playing") { samples.state(voices[0]) == .playing }
        samples.stop()
        XCTAssertNil(samples.current)
        XCTAssertEqual(samples.state(voices[0]), .idle)
    }

    func testNoSamplePlaysOrIsFetchedDuringACall() async throws {
        let fake = FakeSetup(settings(hasKey: true))
        let samples = VoiceSamples(store: CallSetupStore(backend: fake), cache: VoiceSampleCache(folder: FileManager.default.temporaryDirectory), silent: true)
        samples.blocked = { true }
        samples.settled(on: voices[0], play: true)
        await samples.play(voices[0])
        samples.fetchAround(voices, at: 1)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(samples.current)
        XCTAssertTrue(fake.asked.isEmpty, "the call's audio is WebKit's, and the Mac makes nothing beside a call")
    }

    func testTheLookAheadNeverMakesASampleOnlyAPageOrRetryDoes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("samples-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fake = FakeSetup(settings(hasKey: true))
        fake.notMade = ["halo"]
        let cache = VoiceSampleCache(folder: folder)
        let samples = VoiceSamples(store: CallSetupStore(backend: fake), cache: cache, silent: true)
        samples.blocked = { false }
        samples.silentLength = 0
        let halo = CallVoice(name: "halo", accent: "British English", sample: true)
        let pages = [voices[0], halo, voices[1]]
        samples.fetchAround(pages, at: 0)
        samples.fetchAround(pages, at: 2)
        try await eventually("halo looked for") { fake.asks.contains("halo ifMade") }
        XCTAssertTrue(fake.asks.filter { $0.hasPrefix("halo") }.allSatisfy { $0 == "halo ifMade" }, "asked only for one already made")
        XCTAssertEqual(samples.state(halo), .idle, "not made yet isn't No preview")
        XCTAssertNil(cache.file("halo"))
        await samples.play(halo)
        XCTAssertEqual(fake.asks.last, "halo make", "its page landing makes it")
        XCTAssertNotNil(cache.file("halo"))
        fake.sampleError = RemoteFailure(status: 429, error: APIError(code: .callLimited, message: "Tap Retry to try again."))
        await samples.play(voices[1])
        XCTAssertEqual(samples.state(voices[1]), .failed)
        await samples.play(voices[1], ask: .retry)
        XCTAssertEqual(fake.asks.last, "cedar retry")
    }

    func testTheScrubberHoldsEveryVoiceAtOnceGroupedByLanguage() {
        let width: CGFloat = 353
        let layout = CallVoiceScrubberLayout(DemoCallSetup.voices, width: width)
        XCTAssertEqual(layout.centres.count, 37)
        XCTAssertLessThan(layout.centres[0], width * 0.03, "the first voice at the leading edge: no empty half")
        XCTAssertGreaterThan(layout.centres[36], width * 0.97)
        let steps = zip(layout.centres, layout.centres.dropFirst()).map { $1 - $0 }
        let pitch = steps.min() ?? 0
        XCTAssertGreaterThan(pitch, 7, "every voice has room to be found")
        // The ten with no accent, then English, Portuguese, Spanish, German, French, Hindi, Japanese, Korean.
        XCTAssertEqual(steps.filter { $0 > pitch * 1.5 }.count, 8)
        for index in layout.centres.indices { XCTAssertEqual(layout.index(at: layout.centres[index]), index) }
        XCTAssertEqual(layout.index(at: -30), 0, "a finger past either end has the voice at that end")
        XCTAssertEqual(layout.index(at: width + 30), 36)
        XCTAssertEqual(CallVoiceLook.language(CallVoice(name: "delta", accent: "Southern US English")), "English")
        XCTAssertNil(CallVoiceLook.language(CallVoice(name: "marin")))
    }

    /// A touch the system takes back (a sheet, the app leaving, the view going) never lifts: it picks nothing, and the scrub
    /// is said over once, so the pages land and play samples again.
    func testACancelledScrubPicksNothingAndEnds() {
        var scrub = CallVoiceScrub()
        XCTAssertTrue(scrub.move(over: 3, by: 0), "the first move starts the scrub")
        XCTAssertFalse(scrub.move(over: 4, by: 20))
        XCTAssertEqual(scrub.hovered, 4)
        XCTAssertTrue(scrub.dragged)
        XCTAssertTrue(scrub.cancel())
        XCTAssertEqual(scrub, CallVoiceScrub())
        XCTAssertFalse(scrub.cancel(), "said over once")
        XCTAssertTrue(scrub.move(over: 2, by: 0), "the next touch starts again")
        XCTAssertEqual(scrub.lift(over: 2, page: 5), 2)
        XCTAssertEqual(scrub.picked, 2)
        XCTAssertNil(scrub.hovered)
        XCTAssertFalse(scrub.cancel(), "lifted: nothing to end")
    }

    func testAFailedSampleSaysSoAndOneTheMacCantMakeOffersNone() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("samples-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fake = FakeSetup(settings(hasKey: true))
        let samples = VoiceSamples(store: CallSetupStore(backend: fake), cache: VoiceSampleCache(folder: folder), silent: true)
        samples.blocked = { false }
        fake.sampleError = RemoteFailure(status: 504, error: APIError(code: .callUnreachable, message: "The Mac couldn't reach OpenAI."))
        await samples.play(voices[0])
        XCTAssertEqual(samples.state(voices[0]), .failed)
        XCTAssertNil(samples.current, "tapping the orb, or Retry, tries again")
        fake.sampleError = RemoteFailure(status: 404, error: APIError(code: .callNoSample, message: "There's no sample of this voice."))
        await samples.play(voices[1])
        XCTAssertEqual(samples.state(voices[1]), .unavailable)
    }

    func testADemoSampleRisesAndFallsAndEnds() {
        XCTAssertEqual(VoiceSamples.demoLevel(-1), 0)
        XCTAssertEqual(VoiceSamples.demoLevel(VoiceSamples.demoLength), 0)
        let levels = stride(from: 0.3, to: 3.0, by: 0.05).map(VoiceSamples.demoLevel)
        XCTAssertGreaterThan(levels.max() ?? 0, 0.5)
        XCTAssertTrue(levels.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }
}
