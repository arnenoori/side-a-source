import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// A live voice's sample, made over a fake primary WebSocket: nothing here reaches OpenAI or spends anything.
private final class FakeLiveSession: LiveSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var sentFrames: [String] = []
    private var waiting: [CheckedContinuation<String, Error>] = []
    private var queued: [String] = []
    private var shut = false
    /// What the session answers to each frame the Mac sends, by its type.
    let answer: @Sendable (String) -> [String]

    init(answer: @escaping @Sendable (String) -> [String]) { self.answer = answer }

    var sent: [String] { lock.withLock { sentFrames } }
    var types: [String] { sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["type"] as? String } }
    var closed: Bool { lock.withLock { shut } }

    func send(_ text: String) async throws {
        let type = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["type"] as? String ?? ""
        lock.withLock { sentFrames.append(text) }
        for frame in answer(type) { deliver(frame) }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<String, Error>) in
            let ready = lock.withLock { () -> Result<String, Error>? in
                if !queued.isEmpty { return .success(queued.removeFirst()) }
                if shut { return .failure(URLError(.cancelled)) }
                waiting.append(done)
                return nil
            }
            if let ready { done.resume(with: ready) }
        }
    }

    func ping() async throws {}

    func close() {
        let woken = lock.withLock { () -> [CheckedContinuation<String, Error>] in
            shut = true
            defer { waiting = [] }
            return waiting
        }
        for waiter in woken { waiter.resume(throwing: URLError(.cancelled)) }
    }

    private func deliver(_ frame: String) {
        let waiter = lock.withLock { () -> CheckedContinuation<String, Error>? in
            if waiting.isEmpty {
                queued.append(frame)
                return nil
            }
            return waiting.removeFirst()
        }
        waiter?.resume(returning: frame)
    }
}

private let fast = LiveVoiceSample.Timing(tick: 0.01, opening: 2, quiet: 0.15, within: 4, closing: 0.1)

private func audio(_ bytes: Int) -> String {
    #"{"type":"session.output_audio.delta","delta":"\#(Data(repeating: 7, count: bytes).base64EncodedString())"}"#
}

private func json(_ frame: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any]) ?? [:] }

@Test func aLiveVoiceIsSampledOverItsOwnSessionWordForWordAndClosedAtOnce() async throws {
    let session = FakeLiveSession { type in
        switch type {
        case "session.start": [#"{"type":"session.started","session":{"id":"live_1","status":"active"}}"#]
        case "session.instructions.append": [audio(9600), audio(9600), #"{"type":"session.output_transcript.delta","delta":"Hi"}"#, audio(4800)]
        case "session.close": [#"{"type":"session.closed","reason":"close_requested"}"#]
        default: []
        }
    }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livesample-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let opened = Box<URLRequest>()
    let hungUp = Hung()
    let made = await LiveVoiceSample.make("pearl", key: "sk-test-key", timing: fast, open: { request in
        opened.value = request
        return session
    }, hangUp: hungUp.record, scratch: folder)
    let sample = try made.get()
    #expect(CallSampleAudio.isMP4(sample) && sample.count < 24_000 * 2, "AAC in MP4, smaller than the PCM it came from")
    #expect(opened.value?.url?.absoluteString == "wss://api.openai.com/v1/live/sessions")
    #expect(opened.value?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-key")

    let start = json(try #require(session.sent.first))
    #expect(start["type"] as? String == "session.start")
    let config = try #require(start["session"] as? [String: Any])
    #expect(config["model"] as? String == LiveCall.model && config["store"] as? Bool == false)
    let audioConfig = try #require(config["audio"] as? [String: Any])
    #expect((audioConfig["output"] as? [String: Any])?["voice"] as? String == "pearl")
    #expect((audioConfig["format"] as? [String: Any])?["type"] as? String == "audio/pcm")
    #expect((audioConfig["format"] as? [String: Any])?["rate"] as? Int == 24_000)
    let say = try #require(session.sent.map(json).first { $0["type"] as? String == "session.instructions.append" })
    #expect(say["content"] as? String == LiveCall.liveSampleAsk("pearl") && say.keys.contains("delegation_id"))
    #expect(LiveCall.liveSampleAsk("pearl").contains("<say>Hi, I'm Pearl, an AI voice."))
    #expect(session.types.contains("session.input_audio.append"), "silence streams in as the docs ask")
    #expect(session.types.last == "session.close" || session.types.suffix(3).contains("session.close"))
    #expect(session.closed)
    #expect(!session.sent.contains { $0.contains("sk-test-key") }, "the key is only ever in the handshake's header")
    #expect(hungUp.ids.isEmpty, "closed as asked: nothing to hang up")
}

@Test func aVoiceOpenAIRefusesIsNoSampleAndAnythingElseCanBeAskedAgain() async throws {
    func made(_ error: String) async -> Result<Data, CallSetup.Failure> {
        let session = FakeLiveSession { type in
            type == "session.start" ? [#"{"type":"error","error":{"type":"invalid_request_error","code":"invalid_value","message":"\#(error)","param":"session.audio.output.voice"}}"#] : []
        }
        return await LiveVoiceSample.speak("pearl", over: session, timing: fast, hangUp: { _ in }, sessions: .init())
    }
    #expect(await made("Invalid voice.") == .failure(.noSample))
    let other = FakeLiveSession { type in
        type == "session.start" ? [#"{"type":"error","error":{"type":"server_error","message":"Try later"}}"#] : []
    }
    #expect(await LiveVoiceSample.speak("pearl", over: other, timing: fast, hangUp: { _ in }, sessions: .init()) == .failure(.provider("OpenAI: Try later")))
}

@Test func aVoiceThatNeverBeginsIsEndedAfterAFewSecondsNotTheWholeSession() async throws {
    let silent = FakeLiveSession { type in type == "session.start" ? [#"{"type":"session.started","session":{"id":"live_2"}}"#] : [] }
    var timing = fast
    timing.speaks = 0.4
    timing.within = 30
    let clock = ContinuousClock(), began = clock.now
    let hungUp = Hung()
    #expect(await LiveVoiceSample.speak("halo", over: silent, timing: timing, hangUp: hungUp.record, sessions: .init())
        == .failure(.provider("The voice didn't speak. Try again.")))
    #expect(clock.now - began < .seconds(10), "ended once it hadn't begun, not at the session's cap")
    #expect(silent.types.contains("session.close"))
    #expect(hungUp.ids == ["live_2"], "no session.closed came back: hung up by its id")
}

@Test func aLiveSampleIsHungUpByItsIDWheneverItEndsWithoutClosed() async throws {
    // The socket drops mid-session: nothing can be sent on it, so only the hang-up ends it.
    let dropping = FakeLiveSession { type in type == "session.start" ? [#"{"type":"session.started","session":{"id":"live_3"}}"#] : [] }
    let dropped = Hung()
    async let made = LiveVoiceSample.speak("halo", over: dropping, timing: fast, hangUp: dropped.record, sessions: .init())
    try await waitFor { dropping.types.contains("session.instructions.append") }
    dropping.close()
    #expect(await made == .failure(.provider("The voice didn't speak. Try again.")))
    #expect(dropped.ids == ["live_3"] && !dropping.types.contains("session.close"))

    // It starts only after the Mac has given up waiting for it: the close goes anyway, and its late id is hung up.
    let late = FakeLiveSession { type in type == "session.close" ? [#"{"type":"session.started","session":{"id":"live_4"}}"#] : [] }
    var timing = fast
    timing.opening = 0.2
    let lateHung = Hung()
    let lateResult = await LiveVoiceSample.speak("halo", over: late, timing: timing, hangUp: lateHung.record, sessions: .init())
    #expect((try? lateResult.get()) == nil)
    #expect(late.types.contains("session.close") && lateHung.ids == ["live_4"])
}

@Test func liveSamplesInFlightEndWhenTheMacSleeps() async throws {
    let session = FakeLiveSession { type in type == "session.start" ? [#"{"type":"session.started","session":{"id":"live_5"}}"#] : [] }
    let sessions = LiveVoiceSample.InFlight()
    let hungUp = Hung()
    var timing = fast
    timing.speaks = 30
    timing.within = 30
    async let made = LiveVoiceSample.speak("halo", over: session, timing: timing, hangUp: hungUp.record, sessions: sessions)
    try await waitFor { sessions.count == 1 && session.types.contains("session.instructions.append") }
    await sessions.endAll()
    #expect(session.closed && hungUp.ids.first == "live_5")
    _ = await made
    #expect(sessions.isEmpty)
}

@Test func theSessionEndsOnTimeEvenWhenItsTurnsRunSlow() async throws {
    // Never starts, and waits long for it: only the session's cap ends it.
    let silent = FakeLiveSession { _ in [] }
    var timing = fast
    timing.tick = 0.05
    timing.opening = 30
    timing.within = 0.6
    timing.closing = 0.1
    // Each turn takes six times what it asks, as under App Nap: counted by time, the cap comes in three or four turns;
    // counted by turns, in twelve.
    let turns = Hung()
    let slow: LiveVoiceSample.Pause = { seconds in
        await turns.record("turn")
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- a slow turn of the loop under test, not a wait for anything
        try? await Task.sleep(for: .seconds(seconds * 6))
    }
    _ = await LiveVoiceSample.speak("halo", over: silent, timing: timing, hangUp: { _ in }, pause: slow, sessions: .init())
    #expect(turns.ids.count < 8, "bounded by time, not by turns of the loop: \(turns.ids.count) turns")
}

@Test func aVoiceThatRunsOnIsCutAtTwelveSeconds() async throws {
    let flood = FakeLiveSession { type in
        switch type {
        case "session.start": [#"{"type":"session.started","session":{"id":"live_7"}}"#]
        case "session.instructions.append": Array(repeating: audio(240_000), count: 4)
        default: []
        }
    }
    let pcm = try await LiveVoiceSample.speak("halo", over: flood, timing: fast, hangUp: { _ in }, sessions: .init()).get()
    #expect(pcm.count == Int(LiveCall.longestLiveSpeech) * LiveCall.liveSampleRate * 2)
}

@Test func pcmFromALiveSessionIsEncodedAsAAC() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livesample-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    // Four seconds of a 440 Hz tone at the session's rate: a sentence's length.
    var pcm = Data()
    for index in 0..<(4 * LiveCall.liveSampleRate) {
        let value = Int16(8000 * sin(Double(index) * 2 * .pi * 440 / Double(LiveCall.liveSampleRate)))
        withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) }
    }
    let encoded = try #require(LiveVoiceSample.encode(pcm, in: folder))
    // AVAudioFile leaves 32 KB of room for the header; the audio itself is a few KB a second.
    #expect(CallSampleAudio.isMP4(encoded) && encoded.count < pcm.count / 3, "\(encoded.count) of \(pcm.count)")
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "nothing left behind")
    #expect(LiveVoiceSample.encode(Data(), in: folder) == nil)
}

@MainActor @Test func liveSamplesAreMadeOneAtATimeAtMostTwelveAnHourAndOncePerVoice() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livesample-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tally = Tally()
    defer { try? FileManager.default.removeItem(at: folder) }
    let samples = CallSamples(folder: folder, speak: { voice, _ in .success(Data("ID3 \(voice)".utf8)) }, live: { voice, _ in
        tally.running += 1
        tally.most = max(tally.most, tally.running)
        await Task.yield()
        tally.running -= 1
        tally.made.append(voice)
        return .success(Data("\0\0\0\u{18}ftypM4A \(voice)".utf8))
    })
    samples.clock = { tally.date }
    let live = LiveCall.catalogue.filter { !$0.speaks }.map(\.name)
    let first = Array(live.prefix(LiveCall.liveSamplesAnHour))
    let asks = first.map { voice in Task { @MainActor in _ = await samples.sample(voice, key: "sk-test-key") } }
    for ask in asks { await ask.value }
    let made = tally.made
    #expect(made.count == LiveCall.liveSamplesAnHour && tally.most == 1, "one session at a time")
    let over = live[LiveCall.liveSamplesAnHour]
    #expect(await samples.sample(over, key: "sk-test-key") == .failure(.busy))
    #expect(try await samples.sample(first[0], key: "sk-test-key").get() == Data("\0\0\0\u{18}ftypM4A \(first[0])".utf8))
    #expect(tally.made.count == LiveCall.liveSamplesAnHour, "one made already is never made again")
    // The speech endpoint's voices don't count against it.
    #expect(try await samples.sample("marin", key: "sk-test-key").get() == Data("ID3 marin".utf8))
    tally.date += 3600
    #expect(try await samples.sample(over, key: "sk-test-key").get().isEmpty == false)
    #expect(code(CallSetup.Failure.busy.response) == "call_limited")
}

@MainActor private final class Tally {
    var running = 0, most = 0, made: [String] = [], date = Date(timeIntervalSince1970: 2_000_000_000)
}

@MainActor @Test func aFailingLiveVoiceRestsForAnHourUnlessTheUserRetries() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livesample-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tally = Tally()
    var answer = Result<Data, CallSetup.Failure>.failure(.provider("The voice didn't speak. Try again."))
    let samples = CallSamples(folder: folder, live: { voice, _ in
        tally.made.append(voice)
        return answer
    })
    samples.clock = { tally.date }
    #expect(await samples.sample("halo", key: "k") == answer)
    #expect(await samples.sample("halo", key: "k") == .failure(.resting) && tally.made == ["halo"], "not paid for again on the next ask")
    #expect(await samples.sample("halo", key: "k", ask: .ifMade) == .failure(.unsigned), "and never made unsigned")
    // Across a relaunch too.
    let relaunched = CallSamples(folder: folder, live: { voice, _ in
        tally.made.append(voice)
        return answer
    })
    relaunched.clock = { tally.date }
    #expect(await relaunched.sample("halo", key: "k") == .failure(.resting) && tally.made == ["halo"])
    answer = .success(Data("\0\0\0\u{18}ftypM4A halo".utf8))
    #expect(try await relaunched.sample("halo", key: "k", ask: .retry).get().isEmpty == false && tally.made == ["halo", "halo"], "Retry asks again")
    // Another voice failing rests on its own; after the hour it is asked again.
    answer = .failure(.unreachable)
    _ = await relaunched.sample("pearl", key: "k")
    tally.date += LiveCall.liveSampleCoolDown
    _ = await relaunched.sample("pearl", key: "k")
    #expect(tally.made == ["halo", "halo", "pearl", "pearl"])
}

@MainActor @Test func liveSampleLimitsOutlastARelaunchAndADay() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livesample-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tally = Tally()
    func fresh() -> CallSamples {
        // Every live sample fails, so none is kept and each ask is a new session.
        let samples = CallSamples(folder: folder, live: { voice, _ in
            tally.made.append(voice)
            return .failure(.unreachable)
        })
        samples.clock = { tally.date }
        return samples
    }
    let live = LiveCall.catalogue.filter { !$0.speaks }.map(\.name)
    for voice in live.prefix(LiveCall.liveSamplesAnHour) { _ = await fresh().sample(voice, key: "k") }
    #expect(await fresh().sample(live[LiveCall.liveSamplesAnHour], key: "k") == .failure(.busy), "the hour's cap survives a relaunch")
    // Hour by hour, the day's cap holds.
    var asked = LiveCall.liveSamplesAnHour
    for _ in 0..<4 {
        tally.date += 3600
        for voice in live.prefix(LiveCall.liveSamplesAnHour) { _ = await fresh().sample(voice, key: "k", ask: .retry) }
        asked += LiveCall.liveSamplesAnHour
    }
    #expect(tally.made.count == LiveCall.liveSamplesADay && asked > LiveCall.liveSamplesADay)
    tally.date += 86400
    _ = await fresh().sample(live[0], key: "k", ask: .retry)
    #expect(tally.made.count == LiveCall.liveSamplesADay + 1, "a day later it may again")
}

@MainActor @Test func noSampleIsMadeWhileACallIsOnButOneMadeStillPlays() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livesample-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let tally = Tally()
    let samples = CallSamples(folder: folder, speak: { voice, _ in
        tally.made.append(voice)
        return .success(Data("ID3 \(voice)".utf8))
    }, live: { voice, _ in
        tally.made.append(voice)
        return .success(Data("\0\0\0\u{18}ftypM4A \(voice)".utf8))
    })
    #expect(await samples.sample("halo", key: "k", callOn: true) == .failure(.callOn))
    #expect(await samples.sample("marin", key: "k", callOn: true) == .failure(.callOn))
    #expect(tally.made.isEmpty)
    _ = await samples.sample("marin", key: "k")
    #expect(try await samples.sample("marin", key: "k", callOn: true).get() == Data("ID3 marin".utf8))
    #expect(code(CallSetup.Failure.callOn.response) == "call_busy")
}

/// Polls with a bound.
private func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

private final class Hung: @unchecked Sendable {
    private let lock = NSLock()
    private var hung: [String] = []
    var ids: [String] { lock.withLock { hung } }
    var record: LiveVoiceSample.HangUp { { [self] id in lock.withLock { hung.append(id) } } }
}

private final class Box<Value>: @unchecked Sendable {
    var value: Value?
}

private func code(_ response: HTTPResponse) -> String? {
    (try? JSONDecoder().decode(ErrorBody.self, from: response.body))?.error.code.rawValue
}

/// Setting the Mac's clock back put every start ahead of now, and the ledger dropped those: the hour's and the day's
/// limits were gone. A date ahead of now counts as now, and a failed voice rests an hour from there, not from the future.
@MainActor @Test func aClockSetBackKeepsTheLiveSampleLimits() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livesample-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let ledger = CallSampleLedger(folder: folder)
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    for _ in 0..<LiveCall.liveSamplesAnHour { ledger.started(at: now) }
    ledger.ended("halo", failed: true, at: now)
    let back = now.addingTimeInterval(-3 * 86_400)
    #expect(ledger.refusal("pearl", at: back, retry: false) == .hour, "a clock set back three days")
    #expect(CallSampleLedger(folder: folder).refusal("pearl", at: back, retry: false) == .hour, "and across a relaunch")
    #expect(ledger.refusal("halo", at: back, retry: false) == .resting)
    let later = back.addingTimeInterval(max(3_600, LiveCall.liveSampleCoolDown))
    #expect(ledger.refusal("pearl", at: later, retry: false) == nil && ledger.refusal("halo", at: later, retry: false) == nil,
            "an hour on from where the clock is now")
}

/// A ledger that can't be read started empty, giving back the hour's and the day's samples. It counts the hour it was
/// found in as spent (fail closed) and is written afresh; no ledger at all is a fresh start.
@MainActor @Test func anUnreadableLiveSampleLedgerCountsTheHourAsSpent() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("livesample-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("live-samples.json")
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    #expect(CallSampleLedger(folder: folder).refusal("pearl", at: now, retry: false) == nil)
    for damage in ["garbled", "unreadable"] {
        try Data((damage == "garbled" ? "not a ledger" : "{\"starts\":[],\"failed\":{}}").utf8).write(to: file)
        if damage == "unreadable" { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path) }
        let ledger = CallSampleLedger(folder: folder)
        #expect(ledger.refusal("pearl", at: now, retry: false) == .hour, "\(damage)")
        #expect(CallSampleLedger(folder: folder).refusal("pearl", at: now, retry: false) == .hour, "\(damage): written afresh, spent")
        #expect(ledger.refusal("pearl", at: now.addingTimeInterval(3_600), retry: false) == nil, "\(damage): for the hour it was found in")
        try FileManager.default.removeItem(at: file)
    }
}
