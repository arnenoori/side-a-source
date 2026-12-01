import AVFoundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI
import XCTest
@testable import SideARemote

/// How dictation starts, stops, is cancelled and fails, on a microphone and a transcriber of the test's own.
@MainActor
final class DictationTests: XCTestCase {
    @MainActor private final class FakeMic: DictationMic {
        nonisolated deinit {}

        var onInterrupted: () -> Void = {}
        var level: Float = 0
        var time: TimeInterval = 0
        var refuses = false
        private(set) var starts = 0
        private(set) var stops = 0
        private(set) var file: URL?

        var isRecording: Bool { file != nil && starts > stops }

        func start() throws -> URL {
            if refuses { throw DictationRecorder.Failure.couldNotStart }
            starts += 1
            try FileManager.default.createDirectory(at: DictationRecorder.folder, withIntermediateDirectories: true)
            let url = DictationRecorder.folder.appendingPathComponent("test-\(UUID().uuidString).m4a")
            XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data("audio".utf8)))
            file = url
            return url
        }

        func stop() { stops += 1 }
    }

    /// The field a dictation writes into.
    @MainActor private final class Field {
        nonisolated deinit {}

        var text = ""
        var selection = NSRange(location: 0, length: 0)
        var focused = true

        var bindings: (Binding<String>, Binding<NSRange>, Binding<Bool>) {
            (Binding { self.text } set: { self.text = $0 }, Binding { self.selection } set: { self.selection = $0 },
             Binding { self.focused } set: { self.focused = $0 })
        }
    }

    /// What the transcriber is asked, and what it answers.
    @MainActor private final class Transcriber {
        nonisolated deinit {}

        var answers: [Result<(String, String?), Error>] = []
        var holds = false
        private(set) var asked = 0

        func transcribe() async throws -> (String, String?) {
            asked += 1
            for _ in 0..<2000 where holds { try await Task.sleep(for: .milliseconds(5)) }
            guard !answers.isEmpty else { return ("", nil) }
            return try answers.removeFirst().get()
        }
    }

    private var permission = AVAudioApplication.recordPermission.granted
    private var asks: [Bool] = []
    private let mic = FakeMic()
    private let field = Field()
    private let transcriber = Transcriber()
    private let shelf = "dictation-test-\(UUID().uuidString)"

    override func tearDown() async throws {
        DictationShelf.shared.remove(shelf)
        if let file = mic.file { try? FileManager.default.removeItem(at: file) }
        try await super.tearDown()
    }

    private func dictation() -> Dictation {
        let hardware = Dictation.Hardware(permission: { self.permission }, request: { self.asks.removeFirst() }) { _, _, _ in
            try await self.transcriber.transcribe()
        }
        let dictation = Dictation(mic: mic, hardware: hardware)
        let (text, selection, focused) = field.bindings
        dictation.target = Dictation.Target(text: text, selection: selection, focused: focused, model: AppModel.demo(), session: nil, shelf: shelf)
        return dictation
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    // MARK: Starting

    func testTapStartsRecording() async throws {
        let dictation = dictation()
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .recording)
        XCTAssertEqual(dictation.starts, 1)
        XCTAssertEqual(mic.starts, 1)
        XCTAssertTrue(field.focused, "the keyboard stays up")
        XCTAssertEqual(Microphone.shared.current, .dictation)
        XCTAssertTrue(dictation.isBusy)
        dictation.cancel()
    }

    func testDeniedShowsTheFixAndRecordsNothing() async {
        permission = .denied
        let dictation = dictation()
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .denied)
        XCTAssertEqual(mic.starts, 0)
        XCTAssertEqual(dictation.starts, 0)
        XCTAssertNil(Microphone.shared.current)
        dictation.leave()
        XCTAssertEqual(dictation.phase, .idle, "leaving closes the message")
    }

    func testAskedFirstThenRefusedOrAllowed() async {
        permission = .undetermined
        asks = [false, true]
        let dictation = dictation()
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .denied)
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .recording, "tapping again from the message asks again")
        XCTAssertEqual(mic.starts, 1)
        dictation.cancel()
    }

    func testNoDictationDuringACall() async {
        let call = NSObject()
        XCTAssertTrue(Microphone.shared.take(.call, for: call))
        defer { Microphone.shared.release(call) }
        let dictation = dictation()
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertEqual(mic.starts, 0)
    }

    func testAMicrophoneThatWontStartSaysSo() async {
        mic.refuses = true
        let dictation = dictation()
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .failed("The microphone couldn't start. Try again in a moment."))
        XCTAssertEqual(dictation.failures, 1)
        XCTAssertNil(Microphone.shared.current, "let go")
        XCTAssertFalse(dictation.canRetry)
    }

    func testTappingTwiceStartsOnce() async {
        let dictation = dictation()
        await dictation.begin()
        await dictation.begin()
        XCTAssertEqual(mic.starts, 1)
        dictation.cancel()
    }

    // MARK: Stopping

    func testStopTranscribesAndTheWordsLandAtTheCaret() async throws {
        field.text = "Then"
        field.selection = NSRange(location: 4, length: 0)
        transcriber.answers = [.success(("run the tests", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        XCTAssertEqual(dictation.stops, 1)
        XCTAssertEqual(mic.stops, 1)
        XCTAssertNil(Microphone.shared.current)
        try await until("landed") { dictation.phase == .idle }
        XCTAssertEqual(field.text, "Then run the tests")
        XCTAssertEqual(field.selection, NSRange(location: 18, length: 0))
        XCTAssertTrue(field.focused, "the keyboard as it was")
        XCTAssertEqual(dictation.landing, DictationLanding(id: 1, range: NSRange(location: 5, length: 13)), "the words, not the space before them")
        XCTAssertNil(dictation.note)
        XCTAssertFalse(dictation.canRetry)
        XCTAssertEqual(dictation.landings, 1)
        XCTAssertTrue(dictation.heard)
    }

    func testTranscribingShowsUntilTheWordsCome() async throws {
        transcriber.holds = true
        transcriber.answers = [.success(("hello", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        XCTAssertEqual(dictation.phase, .transcribing)
        XCTAssertTrue(dictation.isBusy)
        dictation.finish()
        XCTAssertEqual(dictation.stops, 1, "a second stop does nothing")
        transcriber.holds = false
        try await until("landed") { dictation.phase == .idle }
        XCTAssertEqual(field.text, "hello")
    }

    func testHeardNothingSaysSoAndLeavesTheField() async throws {
        field.text = "Keep this"
        transcriber.answers = [.success(("", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        try await until("done") { dictation.phase == .idle }
        XCTAssertEqual(field.text, "Keep this")
        XCTAssertEqual(dictation.note, "Didn't catch anything.")
        XCTAssertEqual(dictation.failures, 0)
        XCTAssertEqual(dictation.misses, 1)
        XCTAssertEqual(dictation.landings, 0)
        XCTAssertFalse(dictation.heard, "the glow drains rather than settling")
        await dictation.begin()
        XCTAssertTrue(dictation.heard, "a new recording starts over")
        dictation.cancel()
    }

    func testTranscribedOnThePhoneSaysWhy() async throws {
        transcriber.answers = [.success(("hi", Dictation.fellBack("no key on Studio")))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        try await until("done") { dictation.phase == .idle }
        XCTAssertEqual(field.text, "hi")
        XCTAssertEqual(dictation.note, "Transcribed on this \(ThisDeviceKind.word) · no key on Studio")
    }

    func testAnInterruptionStopsAndTranscribes() async throws {
        transcriber.answers = [.success(("cut off", nil))]
        let dictation = dictation()
        await dictation.begin()
        mic.onInterrupted()
        XCTAssertEqual(dictation.stops, 1)
        try await until("landed") { field.text == "cut off" }
    }

    func testLeavingWhileRecordingTranscribesWhatWasSaid() async throws {
        transcriber.answers = [.success(("said", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.leave()
        XCTAssertEqual(dictation.stops, 1)
        try await until("landed") { field.text == "said" }
    }

    func testTheMeterFollowsTheMicAndAsksBeforeDiscardingALongOne() async throws {
        let dictation = dictation()
        await dictation.begin()
        XCTAssertFalse(dictation.asksToDiscard)
        mic.level = 0.7
        mic.time = 11
        try await until("metered") { dictation.level == 0.7 && dictation.elapsed == 11 }
        XCTAssertTrue(dictation.asksToDiscard)
        dictation.cancel()
    }

    // MARK: Cancelling

    func testCancelThrowsTheRecordingAway() async throws {
        let dictation = dictation()
        await dictation.begin()
        let file = try XCTUnwrap(mic.file)
        dictation.cancel()
        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertEqual(mic.stops, 1)
        XCTAssertEqual(dictation.stops, 0, "a cancel isn't a stop")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(Microphone.shared.current)
        XCTAssertEqual(transcriber.asked, 0)
    }

    /// A dictation never raises or lowers the keyboard: lowering it moved the composer and left the conversation scrolled
    /// off its end, and raising it after the words moved it again.
    func testTheKeyboardIsLeftAsItWas() async throws {
        transcriber.answers = [.success(("one", nil)), .failure(URLError(.timedOut))]
        for up in [false, true] {
            field.focused = up
            let dictation = dictation()
            await dictation.begin()
            XCTAssertEqual(field.focused, up, "starting")
            dictation.finish()
            XCTAssertEqual(field.focused, up, "stopping")
            try await until("done") { !dictation.isBusy }
            XCTAssertEqual(field.focused, up, "words in, or failed")
            dictation.cancel()
            XCTAssertEqual(field.focused, up, "cancelled")
        }
    }

    func testCancelWhileTranscribingDropsTheWords() async throws {
        transcriber.holds = true
        transcriber.answers = [.success(("late", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        dictation.cancel()
        XCTAssertEqual(dictation.phase, .idle)
        transcriber.holds = false
        try await until("asked") { transcriber.asked == 1 }
        await Task.yield()
        XCTAssertEqual(field.text, "")
    }

    // MARK: Failing

    func testAFailedTranscriptionKeepsTheRecordingToRetry() async throws {
        transcriber.answers = [.failure(URLError(.timedOut)), .success(("second time", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        try await until("failed") { dictation.phase == .failed("Couldn't transcribe the recording. It's kept.") }
        XCTAssertEqual(dictation.failures, 1)
        XCTAssertTrue(dictation.canRetry)
        XCTAssertTrue(dictation.holdsRecording)
        XCTAssertNotNil(DictationShelf.shared.recording(for: shelf), "kept for this field")
        dictation.retry()
        XCTAssertEqual(dictation.phase, .transcribing)
        try await until("landed") { dictation.phase == .idle }
        XCTAssertEqual(field.text, "second time")
        XCTAssertNil(DictationShelf.shared.recording(for: shelf), "gone once it's words")
    }

    func testDiscardingAKeptRecording() async throws {
        transcriber.answers = [.failure(URLError(.timedOut))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        try await until("failed") { if case .failed = dictation.phase { true } else { false } }
        dictation.cancel()
        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertFalse(dictation.canRetry)
        XCTAssertNil(DictationShelf.shared.recording(for: shelf))
    }

    func testAKeptRecordingComesBackToItsField() async throws {
        transcriber.answers = [.failure(URLError(.timedOut))]
        let first = dictation()
        await first.begin()
        first.finish()
        try await until("failed") { if case .failed = first.phase { true } else { false } }
        let again = dictation()
        again.adopt()
        XCTAssertEqual(again.phase, .failed("An earlier recording couldn't be transcribed. It's kept."))
        XCTAssertTrue(again.canRetry)
    }

    // MARK: Dictating again

    /// Two dictations into one message: the second adds to what the first left, and the glow starts over for it.
    func testASecondDictationAddsToTheFirst() async throws {
        transcriber.answers = [.success(("Fix the flaky test.", nil)), .success(("Then run it ten times", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        try await until("first landed") { dictation.landings == 1 }
        XCTAssertEqual(DictationGlowLook(phase: dictation.phase, heard: dictation.heard), .off)
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .recording, "the mic works again once the words are in")
        XCTAssertEqual(DictationGlowLook(phase: dictation.phase, heard: dictation.heard), .listening)
        dictation.finish()
        try await until("second landed") { dictation.landings == 2 }
        XCTAssertEqual(field.text, "Fix the flaky test. Then run it ten times")
        XCTAssertEqual(field.selection, NSRange(location: (field.text as NSString).length, length: 0))
        XCTAssertEqual(mic.starts, 2)
    }

    /// Words typed or dictated earlier are never written over: a dictation goes in at the caret, and after a selection
    /// rather than in its place, which the keyboard going down hid.
    func testDictatingNeverReplacesWhatIsThere() async throws {
        field.text = "Fix the test"
        field.selection = NSRange(location: 4, length: 3)
        transcriber.answers = [.success(("flaky", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        try await until("landed") { dictation.landings == 1 }
        XCTAssertEqual(field.text, "Fix the flaky test")
        XCTAssertEqual(field.selection, NSRange(location: 13, length: 0))
    }

    func testAfterANewLineNoSpaceIsAdded() async throws {
        field.text = "Steps:\n"
        field.selection = NSRange(location: 7, length: 0)
        transcriber.answers = [.success(("run the tests", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.finish()
        try await until("landed") { dictation.landings == 1 }
        XCTAssertEqual(field.text, "Steps:\nrun the tests")
    }

    func testDictatingAgainAfterACancelOrAFailure() async throws {
        field.text = "Keep"
        field.selection = NSRange(location: 4, length: 0)
        transcriber.answers = [.failure(URLError(.timedOut)), .success(("this too", nil))]
        let dictation = dictation()
        await dictation.begin()
        dictation.cancel()
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .recording, "after a cancel")
        dictation.finish()
        try await until("failed") { if case .failed = dictation.phase { true } else { false } }
        dictation.cancel()
        await dictation.begin()
        XCTAssertEqual(dictation.phase, .recording, "after a failure is closed")
        dictation.finish()
        try await until("landed") { dictation.landings == 1 }
        XCTAssertEqual(field.text, "Keep this too")
    }

    // MARK: Messages

    func testWhyTheHostWasntUsed() {
        func failure(_ code: ErrorCode) -> RemoteFailure { RemoteFailure(status: 400, error: APIError(code: code, message: "")) }
        XCTAssertEqual(Dictation.fallback(failure(.transcribeNoKey), mac: "Studio"), "no key on Studio")
        XCTAssertEqual(Dictation.fallback(failure(.transcribeKeyRefused), mac: "Studio"), "Studio's key was refused")
        XCTAssertEqual(Dictation.fallback(failure(.transcribeFailed), mac: "Studio"), "Studio couldn't transcribe")
        XCTAssertEqual(Dictation.fallback(URLError(.timedOut), mac: "Studio"), "Studio didn't answer")
        XCTAssertEqual(Dictation.fellBack(nil), "Transcribed on this \(ThisDeviceKind.word)")
        XCTAssertEqual(Dictation.fellBack(Dictation.unreachable("Studio")), "Transcribed on this \(ThisDeviceKind.word) · Studio is out of reach")
    }

    func testWhatAFailedTranscriptionSays() {
        XCTAssertEqual(Dictation.message(PhoneTranscriber.Failure.unsupportedLanguage),
                       "This \(ThisDeviceKind.word) can't transcribe this language on its own. The recording is kept.")
        XCTAssertEqual(Dictation.message(URLError(.timedOut)), "Couldn't transcribe the recording. It's kept.")
    }
}

/// The device's noun, as the messages use it.
private enum ThisDeviceKind {
    static var word: String { "\(ThisDevice.kind)" }
}
