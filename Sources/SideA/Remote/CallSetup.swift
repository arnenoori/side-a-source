import Foundation
import SideACore
import SideAProtocol

/// Calls set up from the phone (capability `call.setup`, docs/remote/call.md): the switch and the voice Settings > iPhone >
/// Calls shows, the OpenAI key Dictation keeps, and the voices' samples. A key arrives only signed by the phone's confirm
/// key, is checked with OpenAI before it is saved, and is saved where Dictation's own field saves it. No answer carries it
/// and no log line names it.
@MainActor final class CallSetup {
    enum Failure: Error, Equatable {
        case noKey, keyRefused, unreachable, noSample
        /// The device was removed while its key was being checked.
        case unpaired
        /// OpenAI refused the key the phone sent, and why.
        case keyInvalid(CallKeyProblem)
        case provider(String)
        case notSaved(String)
        /// The hour's or the day's live samples are made, or this voice's failed a moment ago: each is a few seconds of
        /// the user's Live minutes.
        case busy, resting
        /// A live sample isn't made without the unlock key's signature: the route answers with its own refusal.
        case unsigned
        /// A call is on: nothing is made beside it.
        case callOn

        var response: HTTPResponse {
            switch self {
            case .noKey: RemoteServer.error(409, .callNoKey, "Add an OpenAI key first.")
            case .keyInvalid(let problem):
                RemoteServer.error(422, .callKeyInvalid, Self.said(problem), details: ["reason": problem.rawValue])
            case .keyRefused: RemoteServer.error(502, .callKeyRefused, "OpenAI refused the Mac's key.")
            case .unreachable: RemoteServer.error(504, .callUnreachable, "The Mac couldn't reach OpenAI.")
            case .noSample: RemoteServer.error(404, .callNoSample, "There's no sample of this voice.")
            case .unpaired: RemoteServer.error(401, .unauthorized, "This device is no longer paired.")
            case .provider(let message): RemoteServer.error(502, .callFailed, message)
            case .notSaved(let message): RemoteServer.error(500, .internalError, message)
            case .busy: RemoteServer.error(429, .callLimited, "Side A has made enough samples for now. Try again later.")
            case .resting: RemoteServer.error(429, .callLimited, "This voice's sample failed a moment ago. Tap Retry to try again.")
            case .unsigned: RemoteServer.error(404, .callNotMade, "This voice's sample isn't made yet.")
            case .callOn: RemoteServer.error(503, .callBusy, "A call is on. Try again after it.", retryAfter: 30)
            }
        }

        static func said(_ problem: CallKeyProblem) -> String {
            switch problem {
            case .wrong: "OpenAI didn't recognize this key."
            case .credit: "This OpenAI account has no credit."
            case .permission: "This key isn't allowed to use OpenAI's audio models."
            }
        }

        /// For the log: never a provider's words, which could quote the request.
        var logName: String {
            switch self {
            case .noKey: "no key"
            case .keyInvalid(let problem): "key refused: \(problem.rawValue)"
            case .keyRefused: "saved key refused"
            case .unreachable: "unreachable"
            case .noSample: "no sample"
            case .unpaired: "unpaired"
            case .provider: "provider error"
            case .notSaved: "not saved"
            case .busy: "hourly or daily limit"
            case .resting: "failed within the hour"
            case .unsigned: "unsigned"
            case .callOn: "call on"
            }
        }
    }

    /// The Mac's key and where a new one goes.
    struct Keys {
        var current: @MainActor () -> String?
        /// Nil once saved; otherwise why it wasn't.
        var save: @MainActor (String) -> String?
        var remove: @MainActor () -> Void = {}
    }

    var keys: Keys
    /// Whether OpenAI takes a key, asked before it is saved.
    var check: (String) async -> Failure?
    let samples: CallSamples
    var log = RemoteLog.shared
    /// A check that answers later than this is not acted on: the phone stops waiting at `CallSetupRoute.keyWaits`, and a
    /// key saved after it had given up would replace the old one behind the user's back.
    var checkWithin: Double = CallSetupRoute.keyWaits - 5
    /// Seconds on a clock that keeps counting while the Mac sleeps: a check the Mac slept through has outlasted the phone.
    var now: () -> Double = { CallSetup.continuous() }

    nonisolated static func continuous() -> Double {
        let since = ContinuousClock.now - origin
        return Double(since.components.seconds) + Double(since.components.attoseconds) / 1e18
    }

    private nonisolated static let origin = ContinuousClock.now

    init(keys: Keys, check: @escaping (String) async -> Failure?, samples: CallSamples) {
        self.keys = keys; self.check = check; self.samples = samples
    }

    /// Dictation's key and its own check (Test in Settings: a phrase the Mac speaks, transcribed), and samples kept in
    /// Remote's folder.
    static func forApp(_ controller: RemoteController) -> CallSetup {
        let keys = Keys(current: { [weak controller] in controller?.transcription.credentials()?.key },
                        save: { [weak controller] key in
                            guard let transcription = controller?.transcription else { return "Remote is off." }
                            transcription.save(key)
                            return transcription.hasKey && transcription.error == nil ? nil : transcription.error ?? "The Mac couldn't save the key."
                        },
                        remove: { [weak controller] in controller?.transcription.remove() })
        let model = { [weak controller] in controller?.transcription.model ?? RemoteTranscription.presets[0] }
        let folder = controller.store?.root.appendingPathComponent("remote/call-samples", isDirectory: true)
        LiveVoiceSample.observeSleepAndQuit()
        return CallSetup(keys: keys, check: { key in await Self.check(key, model: model()) }, samples: CallSamples(folder: folder))
    }

    func settings(_ calls: CallBroker) -> CallSettings {
        CallSettings(on: calls.on, hasKey: keys.current() != nil, voice: calls.voice, voices: LiveCall.callVoices, pricePerMinute: LiveCall.pricePerMinute)
    }

    func change(_ change: CallSettingsChange, calls: CallBroker, device: String) -> Result<CallSettings, Failure> {
        if change.on == true, keys.current() == nil { return .failure(.noKey) }
        if let voice = change.voice, voice != calls.voice {
            calls.setVoice(voice)
            log("call voice set to \(voice) from device \(device.prefix(6))")
        }
        if let on = change.on, on != calls.on {
            calls.set(on)
            log("calls turned \(on ? "on" : "off") from device \(device.prefix(6))")
        }
        return .success(settings(calls))
    }

    /// Checked with OpenAI first, so a key that doesn't work never replaces one that does; saved only while the phone that
    /// sent it is still waiting and still paired.
    func setKey(_ key: String, calls: CallBroker, device: String, stillPaired: @MainActor () -> Bool = { true }) async -> Result<CallSettings, Failure> {
        let started = now()
        if let failure = await check(key) {
            log("OpenAI key from device \(device.prefix(6)) not saved (\(failure.logName))")
            return .failure(failure)
        }
        guard now() - started <= checkWithin else {
            log("OpenAI key from device \(device.prefix(6)) not saved (checked too late)")
            return .failure(.unreachable)
        }
        guard stillPaired() else {
            log("OpenAI key from device \(device.prefix(6)) not saved (unpaired)")
            return .failure(.unpaired)
        }
        if let problem = keys.save(key) {
            log("OpenAI key from device \(device.prefix(6)) not saved (keychain)")
            return .failure(.notSaved(problem))
        }
        log("OpenAI key saved from device \(device.prefix(6))")
        return .success(settings(calls))
    }

    /// As Dictation's Remove does: Dictation and calls both stop until a key is added again, and a call on that key ends.
    func removeKey(calls: CallBroker, device: String) -> CallSettings {
        if keys.current() != nil {
            keys.remove()
            log("OpenAI key removed from device \(device.prefix(6))")
        }
        return settings(calls)
    }

    func sample(_ voice: String, ask: CallSamples.Ask = .make, callOn: Bool = false) async -> Result<Data, Failure> {
        let result = await samples.sample(voice, key: keys.current(), ask: ask, callOn: callOn)
        if case .failure(let failure) = result, ![.noSample, .unsigned].contains(failure) { log("sample of \(voice) not made (\(failure.logName))") }
        return result
    }

    /// The check's own session: it gives up well inside the time the phone waits.
    nonisolated static let checkSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 25
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    /// Dictation's Test, with a key not saved yet: one phrase the Mac speaks itself, transcribed, as Dictation would send
    /// it. What OpenAI answers is read more closely than Dictation does, so the phone can say which fix the key needs.
    nonisolated static func check(_ key: String, model: String) async -> Failure? {
        guard let sample = await TranscriptionSample.make() else { return .provider("The Mac couldn't make the test recording.") }
        let boundary = "SideA-\(UUID().uuidString)"
        var request = URLRequest(url: OpenAITranscription.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = OpenAITranscription.form([("model", model), ("response_format", "json")], file: sample, name: "speech.m4a",
                                                    mime: "audio/mp4", boundary: boundary)
        do {
            let (data, response) = try await checkSession.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .unreachable }
            return OpenAIKeyCheck.failure(status: http.statusCode, body: data)
        } catch {
            return .unreachable
        }
    }
}

/// Voices' samples: made with the Mac's key the first time a phone asks for one, kept on disk, and served from there.
/// Each costs a little of the user's credit, so none is made before it is asked for, and each only once.
@MainActor final class CallSamples {
    typealias Make = (String, String) async -> Result<Data, CallSetup.Failure>

    /// What a request may do: serve one already made (the token alone), make one (the unlock key's signature), or try
    /// again one that failed within the hour (the same, over `retry`).
    enum Ask: Equatable { case ifMade, make, retry }

    let folder: URL?
    var speak: Make
    /// A voice the speech endpoint doesn't take: a short live session in it (`LiveVoiceSample`).
    var live: Make
    var clock: () -> Date = Date.init
    private var making: [String: Task<Result<Data, CallSetup.Failure>, Never>] = [:]
    /// Every sample made or read since launch, so one the disk wouldn't take is still never paid for twice.
    private var memory: [String: Data] = [:]
    /// Voices OpenAI refused to speak with since launch: asking again would only be refused again.
    private var refused: Set<String> = []
    private let ledger: CallSampleLedger
    /// Live samples are made one after another: one session open at a time, within the key's concurrent sessions.
    private var liveQueue: Task<Void, Never>?

    init(folder: URL?, speak: @escaping Make = { await OpenAISpeech.sample($0, key: $1) },
         live: @escaping Make = { await LiveVoiceSample.make($0, key: $1) }) {
        self.folder = folder; self.speak = speak; self.live = live
        ledger = CallSampleLedger(folder: folder)
    }

    func sample(_ name: String, key: String?, ask: Ask = .make, callOn: Bool = false) async -> Result<Data, CallSetup.Failure> {
        guard let voice = LiveCall.voice(name), !refused.contains(voice.name) else { return .failure(.noSample) }
        // The catalogue's own name from here on, never the caller's string.
        let name = voice.name
        if let held = memory[name] { return .success(held) }
        if let kept = kept(name) {
            memory[name] = kept
            return .success(kept)
        }
        if let running = making[name] { return await running.value }
        guard let key else { return .failure(.noKey) }
        guard !callOn else { return .failure(.callOn) }
        let task: Task<Result<Data, CallSetup.Failure>, Never>
        if voice.speaks {
            let speak = speak
            task = Task { await speak(name, key) }
        } else {
            guard ask != .ifMade else { return .failure(.unsigned) }
            let now = clock()
            switch ledger.refusal(name, at: now, retry: ask == .retry) {
            case .resting?: return .failure(.resting)
            case .hour?, .day?: return .failure(.busy)
            case nil: break
            }
            ledger.started(at: now)
            let live = live, before = liveQueue
            task = Task {
                await before?.value
                return await live(name, key)
            }
            liveQueue = Task { _ = await task.value }
        }
        making[name] = task
        let result = await task.value
        making[name] = nil
        switch result {
        case .success(let data):
            memory[name] = data
            keep(data, name)
        case .failure(.noSample): refused.insert(name)
        case .failure: break
        }
        if !voice.speaks, result != .failure(.noSample) { ledger.ended(name, failed: (try? result.get()) == nil, at: clock()) }
        return result
    }

    private func file(_ name: String) -> URL? { folder?.appendingPathComponent(LiveCall.sampleName(name)) }

    private func kept(_ name: String) -> Data? {
        guard let file = file(name), let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        return data
    }

    private func keep(_ data: Data, _ name: String) {
        guard let folder, let file = file(name) else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            RemoteLog.shared("sample of \(name) not kept: \(error.localizedDescription)")
        }
    }
}

/// `POST /v1/audio/speech`, ephemeral like the Live API's requests: nothing of it is cached or kept by the session.
enum OpenAISpeech {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static func request(_ voice: String, key: String, base: URL) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(LiveCall.speechPath))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = LiveCall.speechBody(voice)
        return request
    }

    /// `{"error": {"param": "voice", …}}`, or a message about the voice where OpenAI gives no `param`.
    static func unsupportedVoice(_ data: Data) -> Bool {
        let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any]
        if let param = error?["param"] as? String { return param == "voice" }
        return (error?["message"] as? String)?.lowercased().contains("voice") == true
    }

    static func sample(_ voice: String, key: String, base: URL? = LiveCall.base,
                       send: Send = { try await OpenAILive.urlSession.data(for: $0) }) async -> Result<Data, CallSetup.Failure> {
        guard let base else { return .failure(.unreachable) }
        let data: Data, response: URLResponse
        do { (data, response) = try await send(request(voice, key: key, base: base)) } catch { return .failure(.unreachable) }
        guard let http = response as? HTTPURLResponse else { return .failure(.unreachable) }
        switch http.statusCode {
        case 200..<300:
            guard !data.isEmpty, data.count <= LiveCall.longestSample else { return .failure(.provider("OpenAI's sample couldn't be read.")) }
            return .success(data)
        case 401, 403: return .failure(.keyRefused)
        // Only OpenAI naming the voice as one it doesn't take means there will never be a sample; any other refusal may
        // pass, and is asked again next time.
        case 400 where unsupportedVoice(data): return .failure(.noSample)
        case 429: return .failure(.provider("OpenAI is busy, or the account is out of credit."))
        default: return .failure(.provider(LiveCall.said(data).map { "OpenAI: \($0)" } ?? "OpenAI answered \(http.statusCode)."))
        }
    }
}

/// What OpenAI's answer to a key check says of the key. OpenAI's errors are `{"error": {"message", "type", "code"}}`:
/// `invalid_api_key` for a key it doesn't know (401), `insufficient_quota` for an account with no credit (429), and a
/// message naming missing scopes or permissions for a restricted key (401 or 403).
enum OpenAIKeyCheck {
    static func failure(status: Int, body: Data) -> CallSetup.Failure? {
        let error = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any]
        let code = [error?["code"], error?["type"]].compactMap { $0 as? String }
        let message = (error?["message"] as? String ?? "").lowercased()
        let permission = message.contains("scope") || message.contains("permission")
        switch status {
        case 200..<300: return nil
        case 429 where code.contains("insufficient_quota"): return .keyInvalid(.credit)
        case 429: return .provider("OpenAI is busy. Try again in a minute.")
        case 401 where permission, 403 where permission: return .keyInvalid(.permission)
        case 401: return .keyInvalid(.wrong)
        case 403: return .keyInvalid(.permission)
        default: return .provider("OpenAI answered \(status).")
        }
    }
}
