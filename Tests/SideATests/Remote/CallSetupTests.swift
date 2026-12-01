import CryptoKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
@testable import SideARemoteKit
import Testing

/// The phone sets calls up (capability `call.setup`). The Mac's key lives in this scene, not the Keychain; OpenAI's check
/// and its speech endpoint are fakes, so nothing here reaches OpenAI or spends anything.
@MainActor
private final class SetupScene {
    let store = AccountStore(demo: true)
    let unlocked = P256.Signing.PrivateKey(), faceID = P256.Signing.PrivateKey()
    let suite = "callsetup-\(UUID().uuidString)"
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("callsetup-\(UUID().uuidString)", isDirectory: true)
    let log = RemoteLog()
    /// The key the Mac holds.
    var key: String?
    var checked: [String] = []
    /// What OpenAI says of the next key checked.
    var verdict: CallSetup.Failure?
    var spoken: [String] = []
    var speech: Result<Data, CallSetup.Failure>?
    /// Voices sampled by a live session, a fake one.
    var livened: [String] = []
    /// The Mac's uptime as the key check reads it; the fake check moves it on by `checkTakes`.
    var uptime: Double = 1000
    var checkTakes: Double = 1
    /// Runs while the fake check is out, as a device being removed then would.
    var duringCheck: (@MainActor () -> Void)?

    init() throws {
        guard let defaults = UserDefaults(suiteName: suite) else { throw NoDefaults() }
        let keys = ConfirmGate.Keys(confirm: faceID.publicKey.x963Representation.base64URL, unlock: unlocked.publicKey.x963Representation.base64URL)
        let replay = ConfirmGate.ReplayCache()
        store.remote.confirmCheck = { request, device, purpose, subject, needs in
            // "old" paired before confirm keys: it has none.
            RemoteServer.confirm(request.headers[ConfirmSignature.header], macID: "mac", device: device, purpose: purpose, subject: subject, needs: needs,
                                 keys: device == "old" ? ConfirmGate.Keys(confirm: nil, unlock: nil) : keys, replay: replay)
        }
        let sources = CallBroker.Sources(key: { [weak self] in self?.key }, session: { _ in nil }, request: { _ in nil }, transcript: { _ in [] },
                                         sent: { _, _, _ in nil })
        store.remote.calls = CallBroker(defaults: defaults, sources: sources, publish: { _, _ in })
        let setup = CallSetup(keys: CallSetup.Keys(current: { [weak self] in self?.key }, save: { [weak self] in self?.key = $0; return nil },
                                                   remove: { [weak self] in self?.key = nil }),
                              check: { [weak self] key in
                                  await MainActor.run {
                                      self?.checked.append(key)
                                      self?.uptime += self?.checkTakes ?? 0
                                      self?.duringCheck?()
                                  }
                                  return await MainActor.run { self?.verdict }
                              },
                              samples: samples())
        setup.log = log
        setup.now = { [weak self] in self?.uptime ?? 0 }
        for id in ["d1", "old"] { try store.remote.devices.add(paired(id), replacing: nil) }
        store.remote.callSetup = setup
    }

    func samples() -> CallSamples {
        CallSamples(folder: folder, speak: { [weak self] voice, _ in
            self?.spoken.append(voice)
            return self?.speech ?? .success(Data("ID3 \(voice)".utf8))
        }, live: { [weak self] voice, _ in
            self?.livened.append(voice)
            return .success(Data("\0\0\0\u{18}ftypM4A \(voice)".utf8))
        })
    }

    func close() {
        store.remote.calls.end(.remoteOff)
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    func header(_ subject: String, signer: ConfirmSignature.Signer, purpose: ConfirmPurpose = .callSetup, device: String = "d1") throws -> String {
        let at = Int(Date().timeIntervalSince1970)
        let text = Data(try ConfirmMessage.text(macID: "mac", deviceID: device, purpose: purpose, subject: subject, at: at).utf8)
        let key = signer == .confirm ? faceID : unlocked
        return ConfirmSignature(at: at, signer: signer, signature: try key.signature(for: text).derRepresentation).headerValue
    }

    func call(_ method: String, _ path: String, _ body: Data = Data(), device: String = "d1", confirm: String? = nil) async -> HTTPResponse {
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
        let route = parts[0].split(separator: "/").map(String.init)
        let query = Dictionary((parts.count > 1 ? parts[1] : "").split(separator: "&").map { pair -> (String, String) in
            let half = pair.split(separator: "=", maxSplits: 1).map(String.init)
            return (half[0], half.count > 1 ? half[1] : "")
        }, uniquingKeysWith: { _, last in last })
        let request = HTTPRequest(method: method, target: "/" + path, path: route, query: query,
                                  headers: HTTPHeaders([("Host", "100.64.0.1:47800")] + (confirm.map { [(ConfirmSignature.header, $0)] } ?? [])), body: body)
        return await RemoteRoutes.route(request, RemoteServer.Caller(device: device, connection: 1), store.remote)
    }

    func sendKey(_ key: String, signer: ConfirmSignature.Signer = .confirm, signedFor: String? = nil, device: String = "d1") async throws -> HTTPResponse {
        let body = try JSONEncoder().encode(CallKey(key: key))
        let subject = ConfirmMessage.subject(callKey: CallKey(key: signedFor ?? key))
        return await call("POST", "v1/call/key", body, device: device, confirm: try header(subject, signer: signer, device: device))
    }

    func change(_ change: CallSettingsChange, signer: ConfirmSignature.Signer? = .unlock) async throws -> HTTPResponse {
        let header = try signer.map { try header(try ConfirmMessage.subject(callSettings: change), signer: $0) }
        return await call("POST", "v1/call/settings", try JSONEncoder().encode(change), confirm: header)
    }
}

private func paired(_ id: String, computer: String? = nil) -> RemoteDevice {
    var device = RemoteDevice(id: id, name: "iPhone", model: "", system: "", app: "", build: 1, hash: Data(count: 32), secretHash: "s", created: 1, lastSeen: 2)
    device.computer = computer
    return device
}

private func code(_ response: HTTPResponse) -> String? {
    ((try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["error"] as? [String: Any])?["code"] as? String
}

private func level(_ response: HTTPResponse) -> String? {
    (((try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["error"] as? [String: Any])?["details"] as? [String: String])?["level"]
}

private func settings(_ response: HTTPResponse) throws -> CallSettings { try JSONDecoder().decode(CallSettings.self, from: response.body) }

@MainActor @Test func theMacOffersSetupWhetherOrNotCallsAreSetUp() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    #expect(scene.store.remote.capabilities.contains(.callSetup) && !scene.store.remote.capabilities.contains(.call))
    scene.key = "sk-test-key"
    scene.store.remote.calls.set(true)
    #expect(scene.store.remote.capabilities.isSuperset(of: [.callSetup, .call, .callHandsFree]))
}

@MainActor @Test func readingTheSettingsNeedsOnlyThePairingAndSaysWhetherThereIsAKey() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    let empty = try settings(await scene.call("GET", "v1/call/settings"))
    #expect(!empty.on && !empty.hasKey && empty.voice == CallBroker.defaultVoice && empty.pricePerMinute == LiveCall.pricePerMinute)
    #expect(empty.voices.map(\.name) == LiveCall.catalogue.map(\.name) && empty.voices.first?.name == "marin")
    #expect(empty.voices.first { $0.name == "pearl" } == CallVoice(name: "pearl", accent: "Australian English", sample: true))
    #expect(empty.voices.allSatisfy { $0.sample == true }, "every voice can be heard: the speech endpoint's, or a live session's")
    #expect(empty.voices.first { $0.name == "cedar" } == CallVoice(name: "cedar", sample: true))
    scene.key = "sk-test-key"
    let answer = await scene.call("GET", "v1/call/settings")
    #expect(try settings(answer).hasKey)
    #expect(!String(decoding: answer.body, as: UTF8.self).contains("sk-test-key"))
}

/// Who may set the key: the confirm key alone, over that very key, from a device that has one.
@MainActor @Test func onlyTheConfirmKeyOverThatKeySetsIt() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    let key = "sk-test-from-phone"
    let body = try JSONEncoder().encode(CallKey(key: key))
    let unsigned = await scene.call("POST", "v1/call/key", body)
    #expect(code(unsigned) == "confirm_required" && level(unsigned) == "biometric")
    // The unlock key, which the phone holds whenever it is unlocked, is not enough.
    let unlocked = try await scene.sendKey(key, signer: .unlock)
    #expect(unlocked.status == 401 && code(unlocked) == "confirm_required" && level(unlocked) == "biometric")
    #expect(code(try await scene.sendKey(key, signedFor: "sk-test-other")) == "confirm_invalid")
    let otherPurpose = try scene.header(ConfirmMessage.subject(callKey: CallKey(key: key)), signer: .confirm, purpose: .call)
    #expect(code(await scene.call("POST", "v1/call/key", body, confirm: otherPurpose)) == "confirm_invalid")
    // A signature for a settings change sets no key.
    let settingsSigned = try scene.header(try ConfirmMessage.subject(callSettings: CallSettingsChange(on: true)), signer: .confirm)
    #expect(code(await scene.call("POST", "v1/call/key", body, confirm: settingsSigned)) == "confirm_invalid")
    // A phone paired before confirm keys has to pair again.
    #expect(code(try await scene.sendKey(key, device: "old")) == "confirm_required")
    #expect(scene.checked.isEmpty && scene.key == nil)

    let saved = try await scene.sendKey(key)
    #expect(saved.status == 200 && scene.key == key && scene.checked == [key])
    #expect(try settings(saved).hasKey)
    // The same signature again is a replay.
    let header = try scene.header(ConfirmMessage.subject(callKey: CallKey(key: key)), signer: .confirm)
    #expect(await scene.call("POST", "v1/call/key", body, confirm: header).status == 200)
    #expect(code(await scene.call("POST", "v1/call/key", body, confirm: header)) == "confirm_invalid")
}

@MainActor @Test func aKeyOpenAIRefusesIsNeverSaved() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    scene.key = "sk-test-works"
    for problem in CallKeyProblem.allCases {
        scene.verdict = .keyInvalid(problem)
        let refused = try await scene.sendKey("sk-test-wrong")
        let error = try JSONDecoder().decode(ErrorBody.self, from: refused.body).error
        #expect(refused.status == 422 && CallKeyProblem(error) == problem && scene.key == "sk-test-works")
    }
    scene.checked = []
    scene.verdict = .unreachable
    #expect(code(try await scene.sendKey("sk-test-wrong")) == "call_unreachable" && scene.key == "sk-test-works")
    scene.verdict = .provider("OpenAI is busy, or the account is out of credit.")
    #expect(code(try await scene.sendKey("sk-test-wrong")) == "call_failed" && scene.key == "sk-test-works")
    // Spaces or hidden characters inside: refused before any check, never cleaned into a key the phone didn't sign.
    #expect(code(try await scene.sendKey("sk-test bad")) == "bad_request")
    #expect(code(try await scene.sendKey(" sk-test-padded")) == "bad_request")
    #expect(code(try await scene.sendKey("sk-test-\u{200B}hidden")) == "bad_request")
    #expect(code(try await scene.sendKey(String(repeating: "k", count: CallSetupRoute.longestKey + 1))) == "bad_request")
    #expect(scene.checked == ["sk-test-wrong", "sk-test-wrong"])
}

@MainActor @Test func theKeyIsInNoAnswerAndNoLogLine() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    let key = "sk-test-secret-\(UUID().uuidString)"
    var answers = [try await scene.sendKey(key)]
    scene.verdict = .keyInvalid(.wrong)
    answers.append(try await scene.sendKey(key + "x"))
    answers.append(await scene.call("GET", "v1/call/settings"))
    answers.append(try await scene.change(CallSettingsChange(on: true, voice: "cedar"), signer: .confirm))
    answers.append(await scene.call("GET", "v1/call/voices/marin/sample"))
    for answer in answers {
        #expect(!String(decoding: answer.body, as: UTF8.self).contains(key))
        #expect(!answer.headers.fields.contains { $0.value.contains(key) })
    }
    #expect(await eventually { scene.log.recent.contains { $0.contains("OpenAI key saved from device d1") } })
    #expect(!scene.log.recent.contains { $0.contains(key) } && !RemoteLog.shared.recent.contains { $0.contains(key) })
    let body = CallKey(key: key)
    #expect(!String(describing: body).contains(key) && !String(reflecting: body).contains(key))
    var dumped = ""
    dump(body, to: &dumped)
    #expect(!dumped.contains(key))
}

/// Removing the key stops Dictation too, so it takes what setting one takes: the confirm key, over the removal.
@MainActor @Test func onlyTheConfirmKeyRemovesTheKey() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    scene.key = "sk-test-key"
    let unsigned = await scene.call("DELETE", "v1/call/key")
    #expect(code(unsigned) == "confirm_required" && level(unsigned) == "biometric")
    let unlocked = await scene.call("DELETE", "v1/call/key", confirm: try scene.header(ConfirmMessage.removingCallKey, signer: .unlock))
    #expect(code(unlocked) == "confirm_required" && level(unlocked) == "biometric")
    // A signature for setting a key, or for a settings change, removes nothing.
    let forAKey = try scene.header(ConfirmMessage.subject(callKey: CallKey(key: "sk-test-key")), signer: .confirm)
    #expect(code(await scene.call("DELETE", "v1/call/key", confirm: forAKey)) == "confirm_invalid")
    let forSettings = try scene.header(try ConfirmMessage.subject(callSettings: CallSettingsChange(on: false)), signer: .confirm)
    #expect(code(await scene.call("DELETE", "v1/call/key", confirm: forSettings)) == "confirm_invalid")
    let old = await scene.call("DELETE", "v1/call/key", device: "old", confirm: try scene.header(ConfirmMessage.removingCallKey, signer: .confirm, device: "old"))
    #expect(code(old) == "confirm_required" && scene.key == "sk-test-key")

    let removed = await scene.call("DELETE", "v1/call/key", confirm: try scene.header(ConfirmMessage.removingCallKey, signer: .confirm))
    let after = try settings(removed)
    #expect(removed.status == 200 && !after.hasKey && scene.key == nil)
    #expect(await eventually { scene.log.recent.contains { $0.contains("OpenAI key removed from device d1") } })
}

/// OpenAI's refusals, as its error bodies say them, each with its own fix.
@Test func whatOpenAISaysOfAKeyIsReadAsWrongNoCreditOrNotAllowed() {
    func body(_ code: String?, type: String? = nil, _ message: String) -> Data {
        var error: [String: String] = ["message": message]
        error["code"] = code
        error["type"] = type
        return (try? JSONSerialization.data(withJSONObject: ["error": error])) ?? Data()
    }
    #expect(OpenAIKeyCheck.failure(status: 200, body: Data("{\"text\":\"hello\"}".utf8)) == nil)
    #expect(OpenAIKeyCheck.failure(status: 401, body: body("invalid_api_key", "Incorrect API key provided.")) == .keyInvalid(.wrong))
    #expect(OpenAIKeyCheck.failure(status: 401, body: Data()) == .keyInvalid(.wrong))
    #expect(OpenAIKeyCheck.failure(status: 429, body: body("insufficient_quota", type: "insufficient_quota",
                                                            "You exceeded your current quota, please check your plan and billing details.")) == .keyInvalid(.credit))
    #expect(OpenAIKeyCheck.failure(status: 429, body: body("rate_limit_exceeded", "Rate limit reached.")) == .provider("OpenAI is busy. Try again in a minute."))
    #expect(OpenAIKeyCheck.failure(status: 401, body: body(nil, "You have insufficient permissions for this operation. Missing scopes: model.request."))
        == .keyInvalid(.permission))
    #expect(OpenAIKeyCheck.failure(status: 403, body: body("model_not_found", "Project does not have access to model.")) == .keyInvalid(.permission))
    #expect(OpenAIKeyCheck.failure(status: 500, body: Data()) == .provider("OpenAI answered 500."))
}

@MainActor @Test func settingsRoundTripAndTurningOnNeedsAKey() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    #expect(code(try await scene.change(CallSettingsChange(on: true), signer: nil)) == "confirm_required")
    let otherChange = try scene.header(try ConfirmMessage.subject(callSettings: CallSettingsChange(on: false)), signer: .unlock)
    #expect(code(await scene.call("POST", "v1/call/settings", try JSONEncoder().encode(CallSettingsChange(on: true)), confirm: otherChange)) == "confirm_invalid")
    #expect(code(try await scene.change(CallSettingsChange(on: true), signer: .confirm)) == "call_no_key" && !scene.store.remote.calls.on)
    #expect(code(try await scene.change(CallSettingsChange(voice: "robot"))) == "bad_request")

    scene.key = "sk-test-key"
    // On is the owner's opt-in to spending the key from a phone: Face ID. Off and the voice take the unlock key.
    let unlockedOn = try await scene.change(CallSettingsChange(on: true))
    #expect(code(unlockedOn) == "confirm_required" && level(unlockedOn) == "biometric" && !scene.store.remote.calls.on)
    let on = try settings(try await scene.change(CallSettingsChange(on: true), signer: .confirm))
    #expect(on.ready && scene.store.remote.calls.on && scene.store.remote.capabilities.contains(.call))
    let voiced = try settings(try await scene.change(CallSettingsChange(voice: "pearl")))
    #expect(voiced.voice == "pearl" && scene.store.remote.calls.voice == "pearl" && voiced.on)
    // What the Mac's own Settings sets, the phone reads back.
    scene.store.remote.calls.setVoice("cedar")
    scene.store.remote.calls.set(false)
    let read = try settings(await scene.call("GET", "v1/call/settings"))
    #expect(read.voice == "cedar" && !read.on && read.hasKey)
    #expect(try await scene.change(CallSettingsChange(on: false)).status == 200 && !scene.store.remote.calls.on)
    // The confirm key does for the unlock key.
    #expect(try await scene.change(CallSettingsChange(voice: "cedar"), signer: .confirm).status == 200)
}

@MainActor @Test func aSampleIsMadeOnceWhenAskedForAndKeptOnDisk() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    #expect(code(await scene.call("GET", "v1/call/voices/marin/sample")) == "call_no_key" && scene.spoken.isEmpty)
    scene.key = "sk-test-key"
    let first = await scene.call("GET", "v1/call/voices/marin/sample")
    #expect(first.status == 200 && first.headers["Content-Type"] == "audio/mpeg" && first.body == Data("ID3 marin".utf8))
    #expect(await scene.call("GET", "v1/call/voices/marin/sample").body == first.body)
    #expect(scene.spoken == ["marin"])
    let file = scene.folder.appendingPathComponent(LiveCall.sampleName("marin"))
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    // Kept across a relaunch, even without the key.
    scene.key = nil
    let later = scene.samples()
    #expect(try await later.sample("marin", key: nil).get() == first.body && scene.spoken == ["marin"])

    // A voice only a live call has comes from a live session, as MP4; no voice at all asks nothing of OpenAI.
    scene.key = "sk-test-key"
    #expect(code(await scene.call("GET", "v1/call/voices/pearl/sample")) == "call_not_made" && scene.livened.isEmpty,
            "a live sample is made only under the unlock key")
    let signed = try scene.header(ConfirmMessage.subject(sample: "pearl", retry: false), signer: .unlock)
    let pearl = await scene.call("GET", "v1/call/voices/pearl/sample", confirm: signed)
    #expect(pearl.status == 200 && pearl.headers["Content-Type"] == "audio/mp4" && scene.livened == ["pearl"])
    #expect(scene.folder.appendingPathComponent(LiveCall.sampleName("pearl")).pathExtension == "m4a")
    #expect(await scene.call("GET", "v1/call/voices/pearl/sample").status == 200, "one already made needs only the token")
    #expect(code(await scene.call("GET", "v1/call/voices/nope/sample")) == "call_no_sample")
    #expect(scene.spoken == ["marin"] && scene.livened == ["pearl"])
}

@MainActor @Test func aVoiceOpenAIWontSpeakIsNotAskedAgainAndTwoAsksMakeOne() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    scene.key = "sk-test-key"
    scene.speech = .failure(.noSample)
    #expect(code(await scene.call("GET", "v1/call/voices/cedar/sample")) == "call_no_sample")
    #expect(code(await scene.call("GET", "v1/call/voices/cedar/sample")) == "call_no_sample")
    #expect(scene.spoken == ["cedar"])
    scene.speech = .failure(.unreachable)
    #expect(code(await scene.call("GET", "v1/call/voices/coral/sample")) == "call_unreachable")
    scene.speech = .failure(.keyRefused)
    #expect(code(await scene.call("GET", "v1/call/voices/coral/sample")) == "call_key_refused")
    // Failures that say nothing about the voice are asked again next time.
    #expect(scene.spoken == ["cedar", "coral", "coral"])

    scene.speech = nil
    let samples = scene.store.remote.callSetup.samples
    async let one = samples.sample("sage", key: "sk-test-key")
    async let two = samples.sample("sage", key: "sk-test-key")
    let both = await [one, two]
    let made = both.compactMap { try? $0.get() }
    #expect(made == [Data("ID3 sage".utf8), Data("ID3 sage".utf8)])
    #expect(scene.spoken.filter { $0 == "sage" }.count == 1)
}

@MainActor @Test func theMacsOwnSettingsShowAKeySentFromThePhone() async throws {
    let store = AccountStore(demo: true)
    let faceID = P256.Signing.PrivateKey()
    let keys = ConfirmGate.Keys(confirm: faceID.publicKey.x963Representation.base64URL, unlock: nil)
    let replay = ConfirmGate.ReplayCache()
    store.remote.confirmCheck = { request, device, purpose, subject, needs in
        RemoteServer.confirm(request.headers[ConfirmSignature.header], macID: "mac", device: device, purpose: purpose, subject: subject, needs: needs,
                             keys: keys, replay: replay)
    }
    // Dictation's own store (in memory in the demo), with OpenAI's check standing in.
    store.remote.callSetup.check = { _ in nil }
    try store.remote.devices.add(paired("d1"), replacing: nil)
    #expect(!store.remote.transcription.hasKey)
    let key = CallKey(key: "sk-test-from-phone-1234")
    let at = Int(Date().timeIntervalSince1970)
    let text = Data(try ConfirmMessage.text(macID: "mac", deviceID: "d1", purpose: .callSetup, subject: ConfirmMessage.subject(callKey: key), at: at).utf8)
    let header = ConfirmSignature(at: at, signer: .confirm, signature: try faceID.signature(for: text).derRepresentation).headerValue
    let request = HTTPRequest(method: "POST", target: "/v1/call/key", path: ["v1", "call", "key"], query: [:],
                              headers: HTTPHeaders([("Host", "100.64.0.1:47800"), (ConfirmSignature.header, header)]), body: try JSONEncoder().encode(key))
    let answer = await RemoteRoutes.route(request, RemoteServer.Caller(device: "d1", connection: 1), store.remote)
    #expect(answer.status == 200)
    #expect(store.remote.transcription.hasKey && store.remote.transcription.masked == "sk-…1234")
    #expect(store.remote.transcription.credentials()?.key == key.key)
}

@Test func theSpeechRequestIsTheDocumentedShape() throws {
    let base = try #require(URL(string: "https://api.openai.com/v1/"))
    let request = OpenAISpeech.request("cedar", key: "sk-test-key", base: base)
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/speech" && request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-key")
    let sent = try #require(request.httpBody)
    let body = try #require(try JSONSerialization.jsonObject(with: sent) as? [String: String])
    #expect(body == ["model": "gpt-4o-mini-tts", "voice": "cedar", "response_format": "mp3", "input": LiveCall.sampleLine("cedar")])
    #expect(LiveCall.sampleLine("cedar").contains("Cedar") && LiveCall.sampleLine("cedar").contains("AI voice"))
}

@Test func whatOpenAISaysOfASampleIsReadAsTheVoicesOrTheKeys() async throws {
    let base = try #require(URL(string: "https://api.openai.com/v1/"))
    func answering(_ status: Int, _ body: Data = Data(), fails: Bool = false) -> OpenAISpeech.Send {
        { request in
            guard !fails, let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.notConnectedToInternet)
            }
            return (body, response)
        }
    }
    #expect(try await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(200, Data("ID3".utf8))).get() == Data("ID3".utf8))
    #expect(await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(200)) == .failure(.provider("OpenAI's sample couldn't be read.")))
    #expect(await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(401)) == .failure(.keyRefused))
    let unsupported = Data(#"{"error":{"message":"Invalid value: 'pearl'.","type":"invalid_request_error","param":"voice","code":"invalid_value"}}"#.utf8)
    #expect(await OpenAISpeech.sample("pearl", key: "k", base: base, send: answering(400, unsupported)) == .failure(.noSample))
    // Any other refusal may pass: asked again next time, never marked as a voice without a sample.
    let otherBadRequest = Data(#"{"error":{"message":"Input too long.","param":"input"}}"#.utf8)
    #expect(await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(400, otherBadRequest)) == .failure(.provider("OpenAI: Input too long.")))
    #expect(await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(400)) == .failure(.provider("OpenAI answered 400.")))
    #expect(await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(404)) == .failure(.provider("OpenAI answered 404.")))
    #expect(await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(429)) == .failure(.provider("OpenAI is busy, or the account is out of credit.")))
    let said = Data(#"{"error":{"message":"Server trouble"}}"#.utf8)
    #expect(await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(500, said)) == .failure(.provider("OpenAI: Server trouble")))
    #expect(await OpenAISpeech.sample("marin", key: "k", base: base, send: answering(0, fails: true)) == .failure(.unreachable))
}


/// A check that outlasts the phone's wait saves nothing: the phone has already told the user the old key stands.
@MainActor @Test func aKeyCheckedAfterThePhoneGaveUpIsNotSaved() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    scene.key = "sk-test-old"
    scene.checkTakes = CallSetupRoute.keyWaits
    let late = try await scene.sendKey("sk-test-new")
    #expect(code(late) == "call_unreachable" && scene.key == "sk-test-old")
    #expect(await eventually { scene.log.recent.contains { $0.contains("not saved (checked too late)") } })
    scene.checkTakes = 1
    #expect(try await scene.sendKey("sk-test-new").status == 200 && scene.key == "sk-test-new")
}

/// A phone removed while its key is with OpenAI doesn't get it saved.
@MainActor @Test func aKeyFromAPhoneUnpairedDuringItsCheckIsNotSaved() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    scene.key = "sk-test-old"
    scene.duringCheck = { try? scene.store.remote.devices.remove("d1") }
    let answer = try await scene.sendKey("sk-test-new")
    #expect(answer.status == 401 && scene.key == "sk-test-old" && scene.checked == ["sk-test-new"])
}

/// A linked computer's confirm key is software, with no Face ID behind it.
@MainActor @Test func aLinkedComputerCantSetOrRemoveTheKey() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    try scene.store.remote.devices.add(paired("mini", computer: "MAC2"), replacing: nil)
    scene.key = "sk-test-old"
    #expect(code(try await scene.sendKey("sk-test-new", device: "mini")) == "forbidden")
    let removal = try scene.header(ConfirmMessage.removingCallKey, signer: .confirm, device: "mini")
    #expect(code(await scene.call("DELETE", "v1/call/key", device: "mini", confirm: removal)) == "forbidden")
    #expect(scene.key == "sk-test-old" && scene.checked.isEmpty)
}

/// A linked computer's confirm key is software: it can't opt the owner in to calls spending their credit.
@MainActor @Test func aLinkedComputerCantTurnCallsOn() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    try scene.store.remote.devices.add(paired("mini", computer: "MAC2"), replacing: nil)
    scene.key = "sk-test-key"
    let on = CallSettingsChange(on: true)
    let signed = try scene.header(try ConfirmMessage.subject(callSettings: on), signer: .confirm, device: "mini")
    #expect(code(await scene.call("POST", "v1/call/settings", try JSONEncoder().encode(on), device: "mini", confirm: signed)) == "forbidden")
    #expect(!scene.store.remote.calls.on)
    // Off, and the voice, stay open to it as before.
    let voice = CallSettingsChange(voice: "cedar")
    let unlock = try scene.header(try ConfirmMessage.subject(callSettings: voice), signer: .unlock, device: "mini")
    #expect(await scene.call("POST", "v1/call/settings", try JSONEncoder().encode(voice), device: "mini", confirm: unlock).status == 200)
}

/// Unsigned, a live sample is only served once made; a request that would spend gets the unlock key's refusal.
@MainActor @Test func makingALiveSampleNeedsTheUnlockKeyButServingOneDoesNot() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    scene.key = "sk-test-key"
    let unsigned = await scene.call("GET", "v1/call/voices/halo/sample")
    #expect(unsigned.status == 404 && code(unsigned) == "call_not_made" && scene.livened.isEmpty, "a look-ahead: not a 401")
    // Signed for another voice, or for a retry, it is still unsigned for this one.
    let other = try scene.header(ConfirmMessage.subject(sample: "pearl", retry: false), signer: .unlock)
    #expect(code(await scene.call("GET", "v1/call/voices/halo/sample", confirm: other)) == "confirm_invalid" && scene.livened.isEmpty)
    let byConfirmKey = try scene.header(ConfirmMessage.subject(sample: "halo", retry: false), signer: .confirm)
    #expect(await scene.call("GET", "v1/call/voices/halo/sample", confirm: byConfirmKey).status == 200, "the confirm key's proof is stronger")
    #expect(scene.livened == ["halo"])
    let signed = try scene.header(ConfirmMessage.subject(sample: "halo", retry: false), signer: .unlock)
    #expect(await scene.call("GET", "v1/call/voices/halo/sample", confirm: signed).status == 200 && scene.livened == ["halo"])
    #expect(await scene.call("GET", "v1/call/voices/halo/sample").status == 200 && scene.livened == ["halo"])
    // A retry is signed as one: the plain signature doesn't stand in for it.
    let pearl = try scene.header(ConfirmMessage.subject(sample: "pearl", retry: false), signer: .unlock)
    #expect(code(await scene.call("GET", "v1/call/voices/pearl/sample?retry=1", confirm: pearl)) == "confirm_invalid")
}

/// A sample the disk wouldn't keep is still made only once while Side A runs.
@MainActor @Test func aSampleTheDiskWontKeepIsStillMadeOnce() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    // A file where the folder should be: nothing can be written under it.
    try Data("not a folder".utf8).write(to: scene.folder)
    let samples = scene.samples()
    #expect(try await samples.sample("ash", key: "sk-test-key").get() == Data("ID3 ash".utf8))
    #expect(try await samples.sample("ash", key: "sk-test-key").get() == Data("ID3 ash".utf8))
    #expect(scene.spoken == ["ash"])
}

/// The whole way in: TLS, the server's token and idempotency checks with its record on disk, the routes, the remote log.
/// The key's bytes end up in none of them.
@MainActor @Test func aKeySentThroughTheServerIsInNoRecordOnDisk() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let record = scene.folder.appendingPathComponent("idempotency.sqlite")
    let remote = scene.store.remote
    let server = RemoteServer(identity: identity, epoch: "e1", idempotency: IdempotencyStore(url: record)) { request, caller in
        await RemoteRoutes.route(request, caller, remote)
    }
    let token = DeviceToken.make()
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    let port = freePort()
    server.serve(addresses: ["127.0.0.1"], port: port)
    defer { server.stop() }
    #expect(await eventually { server.listenerStates.values.first == .ready })

    let key = "sk-test-ondisk-\(UUID().uuidString)"
    let body = try JSONEncoder().encode(CallKey(key: key))
    let transport = NWTransport(trust: PinnedTrust(.pinned(identity.spkiHash.base64URL)))
    let idempotency = UUID().uuidString.lowercased()
    func send() async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try #require(URL(string: "https://127.0.0.1:\(port)/v1/call/key")))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(idempotency, forHTTPHeaderField: "Idempotency-Key")
        request.setValue(try scene.header(ConfirmMessage.subject(callKey: CallKey(key: key)), signer: .confirm), forHTTPHeaderField: ConfirmSignature.header)
        return try await transport.send(request, fresh: true)
    }
    let (first, answer) = try await send()
    #expect(answer.statusCode == 200 && scene.key == key)
    // The same Idempotency-Key again is answered from the record.
    let (again, replayed) = try await send()
    #expect(replayed.statusCode == 200 && again == first && scene.checked == [key])

    let bytes = Data(key.utf8)
    let files = try FileManager.default.contentsOfDirectory(at: scene.folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("idempotency") }
    #expect(files.contains { $0.lastPathComponent.hasSuffix(".sqlite") })
    for file in files {
        let data = try Data(contentsOf: file)
        #expect(!data.contains(bytes), "\(file.lastPathComponent)")
    }
    #expect(!String(decoding: first, as: UTF8.self).contains(key))
    #expect(!RemoteLog.shared.recent.contains { $0.contains(key) } && !scene.log.recent.contains { $0.contains(key) })
}

/// A call still starting is a call: no live sample is made beside it.
@MainActor @Test func noSampleIsMadeWhileACallIsStarting() async throws {
    let scene = try SetupScene()
    defer { scene.close() }
    scene.key = "sk-test-key"
    let live = try FakeLive()
    defer { live.stop() }
    let held = HeldLive(OpenAILive(base: try await live.base(), session: URLSession(configuration: .ephemeral)))
    let desk = CallDesk()
    let suite = scene.suite + ".calls"
    guard let defaults = UserDefaults(suiteName: suite) else { throw NoDefaults() }
    defer { UserDefaults().removePersistentDomain(forName: suite) }
    let broker = CallBroker(defaults: defaults, sources: desk.sources, transport: held, publish: { _, _ in })
    broker.set(true)
    scene.store.remote.calls = broker
    held.holdAttach()
    let start = Task { await broker.start("s1", CallStart(sdp: "v=0 offer"), device: "d1") }
    #expect(await eventually { held.attachesHeld == 1 })
    let signed = try scene.header(ConfirmMessage.subject(sample: "pearl", retry: false), signer: .unlock)
    #expect(code(await scene.call("GET", "v1/call/voices/pearl/sample", confirm: signed)) == "call_busy")
    #expect(scene.livened.isEmpty)
    held.releaseAttach()
    #expect((try? await start.value.get()) != nil)
    #expect(code(await scene.call("GET", "v1/call/voices/pearl/sample", confirm: signed)) == "call_busy")
}
