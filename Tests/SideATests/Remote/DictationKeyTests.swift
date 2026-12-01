import Foundation
@testable import SideA
import SideAProtocol
import Testing

/// Settings > iPhone > Dictation and Calls. The key is in memory and Test's recording and request are fakes, so nothing
/// here reaches OpenAI or spends anything.
@MainActor final class KeyScene {
    let defaults = temporaryDefaults()
    let transcription: RemoteTranscription
    let calls: CallBroker
    /// "key model" for each request Test sent.
    private(set) var sent: [String] = []
    var answer: Result<OpenAITranscription.Answer, OpenAITranscription.Failure> = .success(KeyScene.heard)
    var sample: Data? = Data("m4a".utf8)
    /// Holds the next request until `release()`.
    var holds = false
    private var held: CheckedContinuation<Void, Never>?

    static let key = "sk-proj-test-0000000000wxyz"
    static let heard = OpenAITranscription.Answer(status: 200, body: Data(#"{"text":"Side A dictation test."}"#.utf8))

    init() {
        transcription = RemoteTranscription(keychain: .inMemory(), defaults: defaults)
        let sources = CallBroker.Sources(key: { nil }, session: { _ in nil }, request: { _ in nil }, transcript: { _ in [] }, sent: { _, _, _ in nil })
        calls = CallBroker(defaults: defaults, sources: sources, publish: { _, _ in })
        transcription.testSample = { [weak self] in self?.sample }
        transcription.testSend = { [weak self] _, key, model in
            guard let self else { return .failure(.unreachable) }
            sent.append("\(key) \(model)")
            if holds { await withCheckedContinuation { held = $0 } }
            return answer
        }
    }

    var waiting: Bool { held != nil }

    func release() {
        held?.resume()
        held = nil
    }

    static func refusal(_ status: Int, code: String?, message: String) -> Result<OpenAITranscription.Answer, OpenAITranscription.Failure> {
        var error: [String: Any] = ["message": message, "type": "invalid_request_error"]
        if let code { error["code"] = code }
        let body = (try? JSONSerialization.data(withJSONObject: ["error": error])) ?? Data()
        return .success(OpenAITranscription.Answer(status: status, body: body))
    }
}

@MainActor @Test func addingAKeyKeepsItWithoutAskingOpenAI() {
    let scene = KeyScene()
    scene.transcription.save("  \(KeyScene.key) \n")
    #expect(scene.transcription.hasKey && scene.transcription.masked == "sk-…wxyz")
    #expect(scene.sent.isEmpty && scene.transcription.test == .idle)
}

@MainActor @Test func testSendsTheSavedKeyOnceWithTheChosenModel() async {
    let scene = KeyScene()
    scene.transcription.save(KeyScene.key)
    scene.transcription.setModel("whisper-1")
    await scene.transcription.runTest()
    #expect(scene.sent == ["\(KeyScene.key) whisper-1"])
    #expect(scene.transcription.test == .heard("Side A dictation test."))
}

/// Each refusal says which fix it needs: another key, credit, or trying again.
@MainActor @Test func eachRefusalNamesItsProblem() async {
    let cases: [(Result<OpenAITranscription.Answer, OpenAITranscription.Failure>, RemoteTranscription.Problem)] = [
        (KeyScene.refusal(401, code: "invalid_api_key", message: "Incorrect API key provided."), .key(.wrong)),
        (KeyScene.refusal(429, code: "insufficient_quota", message: "You exceeded your current quota."), .key(.credit)),
        (KeyScene.refusal(403, code: nil, message: "You have insufficient permissions for this operation."), .key(.permission)),
        (KeyScene.refusal(401, code: nil, message: "Missing scopes: model.request."), .key(.permission)),
        (KeyScene.refusal(429, code: "rate_limit_exceeded", message: "Rate limit reached."), .busy),
        (KeyScene.refusal(400, code: "model_not_found", message: "The model `my-model` does not exist."), .other("OpenAI: The model `my-model` does not exist.")),
        (.success(OpenAITranscription.Answer(status: 200, body: Data("not json".utf8))), .other("OpenAI's answer couldn't be read.")),
        (.failure(.unreachable), .unreachable),
    ]
    for (answer, problem) in cases {
        let scene = KeyScene()
        scene.transcription.save(KeyScene.key)
        scene.answer = answer
        await scene.transcription.runTest()
        #expect(scene.transcription.test == .failed(problem), "expected \(problem)")
    }
    let silent = KeyScene()
    silent.transcription.save(KeyScene.key)
    silent.sample = nil
    await silent.transcription.runTest()
    #expect(silent.transcription.test == .failed(.noRecording) && silent.sent.isEmpty)
}

@MainActor @Test func anAnswerAboutAKeyReplacedMeanwhileIsDropped() async {
    let scene = KeyScene()
    scene.transcription.save(KeyScene.key)
    scene.holds = true
    scene.answer = KeyScene.refusal(401, code: "invalid_api_key", message: "Incorrect API key provided.")
    let running = Task { await scene.transcription.runTest() }
    #expect(await eventually { scene.waiting })
    #expect(scene.transcription.test == .running)
    scene.transcription.save("sk-proj-test-1111111111abcd")
    scene.release()
    await running.value
    #expect(scene.transcription.test == .idle && scene.transcription.masked == "sk-…abcd")
}

@MainActor @Test func theModelIsKeptInTheStoreItWasGiven() {
    let scene = KeyScene()
    scene.transcription.setModel(" my-transcribe-model ")
    #expect(scene.defaults.string(forKey: RemoteTranscription.modelKey) == "my-transcribe-model")
    #expect(RemoteTranscription(keychain: .inMemory(), defaults: scene.defaults).model == "my-transcribe-model")
}

@MainActor @Test func theSavedKeyShowsOnlyItsLastFour() {
    let transcription = RemoteTranscription(keychain: .inMemory(), defaults: temporaryDefaults())
    transcription.save("org-abcdefghijklmnop9876")
    #expect(transcription.masked == "…9876")
    transcription.save("sk-short")
    #expect(transcription.masked == "••••••••")
}

// MARK: The key's row

/// Without a key the row is the field to paste one in, whatever Test last said of the one before.
@MainActor @Test func withoutAKeyTheRowAsksForOne() {
    let scene = KeyScene()
    let row = KeyRowLook(scene.transcription, replacing: false)
    #expect(row.entry && row.mark == nil && row.status == nil && row.fix == nil)
}

/// Saved, being tested, working: the mark and what VoiceOver says, the last four spelled out after it.
@MainActor @Test func aSavedKeySaysWhatItIsDoing() async {
    let scene = KeyScene()
    scene.transcription.save(KeyScene.key)
    let saved = KeyRowLook(scene.transcription, replacing: false)
    // No mark until a test passes: the key shown already says it is saved.
    #expect(!saved.entry && saved.mark == nil && saved.spoken == "Key saved" && saved.ending == "wxyz")
    #expect(saved.status == nil && saved.fix == nil && saved.testTitle == "Test Key")
    #expect(KeyRowLook(scene.transcription, replacing: true).entry)

    scene.holds = true
    let running = Task { await scene.transcription.runTest() }
    #expect(await eventually { scene.waiting })
    let checking = KeyRowLook(scene.transcription, replacing: false)
    #expect(checking.mark == .checking && checking.spoken == "Checking the key")
    scene.release()
    await running.value
    let works = KeyRowLook(scene.transcription, replacing: false)
    #expect(works.mark == .works && works.spoken == "The key works" && works.testTitle == "Test Again" && works.status == nil)
}

/// A refusal is one line in the key's row, beside the one thing that fixes it.
@MainActor @Test func eachProblemComesWithItsFix() async {
    let cases: [(Result<OpenAITranscription.Answer, OpenAITranscription.Failure>, String, KeyRowLook.Fix)] = [
        (KeyScene.refusal(401, code: "invalid_api_key", message: "Incorrect API key provided."), "OpenAI didn't recognize this key.", .replaceKey),
        (KeyScene.refusal(429, code: "insufficient_quota", message: "You exceeded your current quota."), "This OpenAI account has no credit.", .addCredit),
        (KeyScene.refusal(403, code: nil, message: "You have insufficient permissions for this operation."), "This key can't use audio models.",
         .editPermissions),
        (.failure(.unreachable), "This Mac couldn't reach OpenAI.", .testAgain),
        (KeyScene.refusal(429, code: "rate_limit_exceeded", message: "Rate limit reached."), "OpenAI is busy.", .testAgain),
    ]
    for (answer, status, fix) in cases {
        let scene = KeyScene()
        scene.transcription.save(KeyScene.key)
        scene.answer = answer
        await scene.transcription.runTest()
        let row = KeyRowLook(scene.transcription, replacing: false)
        #expect(row.status == status && row.fix == fix && row.mark == nil && !row.entry, "expected \(fix) for \(status)")
        // Replacing it puts the field back, and the old key's problem goes with it.
        #expect(KeyRowLook(scene.transcription, replacing: true).status == nil)
    }
}

@MainActor @Test func aKeyTooShortToShowAnyOfIsSpokenWhole() {
    let scene = KeyScene()
    scene.transcription.save("sk-short")
    let row = KeyRowLook(scene.transcription, replacing: false)
    #expect(row.ending == nil && row.spoken == "Key saved")
}

/// Custom keeps today's way to use any model: an id typed below the menu, shown for one already in use.
@MainActor @Test func customShowsItsFieldWhenPickedOrInUse() {
    #expect(!DictationCallsSection.showsCustom("whisper-1", picked: false))
    #expect(!DictationCallsSection.showsCustom("", picked: false))
    #expect(DictationCallsSection.showsCustom("whisper-1", picked: true))
    #expect(DictationCallsSection.showsCustom("my-transcribe-model", picked: false))
}
