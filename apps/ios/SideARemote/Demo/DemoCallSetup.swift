import Foundation
import SideAProtocol
import SideARemoteKit

/// The demo Mac's call settings. It starts set up, as the demo's Call button calls at once; `--demo-call-setup <state>`
/// opens setup at one state so each can be looked at and captured the same way every time:
///
/// - `button`: not set up; the session page with its Call button.
/// - `key`, `key-pasted`, `checking`, `bad-key`, `no-credit`, `no-permission`, `offline`: the key step, empty, with a key
///   in it, with the Mac checking it, with each of OpenAI's refusals, and waiting for a Mac out of reach.
/// - `voices`, `loading`, `failed`: the voice step, a sample playing (silently: the demo has no audio), on its way, and
///   failed. `no-sample`: the picker on the Mac's voice, one OpenAI wouldn't make a sample of: No preview.
/// - `pick`: the voice picker as Settings opens it. `settings`, `settings-off`, `settings-no-key`: Settings' Calls section
///   (open it with `--open sidea-remote://settings`).
final class DemoCallSetup: CallSetupBackend {
    nonisolated deinit {}

    enum State: String, CaseIterable {
        case button, key, keyPasted = "key-pasted", checking, badKey = "bad-key", noCredit = "no-credit", noPermission = "no-permission"
        case offline, voices, loading, failed
        case noSample = "no-sample", pick, settings, settingsOff = "settings-off", settingsNoKey = "settings-no-key"
    }

    private var settings: CallSettings
    private weak var tools: MacTools?
    /// Live voices whose sample the demo Mac has "made": as on a real Mac, a look-ahead finds the rest not made.
    private var made: Set<String> = []
    let state: State?

    init(state: State?, tools: MacTools?) {
        self.state = state
        self.tools = tools
        let voices = Self.voices
        switch state {
        case .button?, .key?, .keyPasted?, .checking?, .badKey?, .noCredit?, .noPermission?, .offline?, .settingsNoKey?:
            settings = CallSettings(on: false, hasKey: false, voice: "marin", voices: voices, pricePerMinute: 0.05)
        case .voices?, .loading?, .failed?, .settingsOff?:
            settings = CallSettings(on: false, hasKey: true, voice: "marin", voices: voices, pricePerMinute: 0.05)
        case .noSample?:
            settings = CallSettings(on: false, hasKey: true, voice: "halo", voices: voices, pricePerMinute: 0.05)
        case .pick?, .settings?, nil:
            settings = CallSettings(on: true, hasKey: true, voice: state == nil ? "marin" : "cedar", voices: voices, pricePerMinute: 0.05)
        }
    }

    static func store(tools: MacTools?) -> CallSetupStore {
        let backend = DemoCallSetup(state: requested, tools: tools)
        let store = CallSetupStore(backend: backend, settings: backend.settings)
        store.demoOffline = requested == .offline
        return store
    }

    func read() async throws -> CallSettings {
        if state == .offline { throw RemoteFailure(status: 504, error: APIError(code: .callUnreachable, message: "MacBook Pro is out of reach.")) }
        return settings
    }

    func change(_ change: CallSettingsChange) async throws -> CallSettings {
        try await Task.sleep(for: .milliseconds(350))
        if let on = change.on { settings.on = on }
        if let voice = change.voice { settings.voice = voice }
        return settings
    }

    func send(key: String) async throws -> CallSettings {
        try await Task.sleep(for: .seconds(1.4))
        guard !key.contains("bad") else {
            throw RemoteFailure(status: 422, error: APIError(code: .callKeyInvalid, message: "OpenAI didn't recognize this key.", details: ["reason": "wrong"]))
        }
        settings.hasKey = true
        return settings
    }

    func removeKey() async throws -> CallSettings {
        try await Task.sleep(for: .milliseconds(350))
        settings.hasKey = false
        tools?.showDemoCalls(false)
        return settings
    }

    func sample(_ voice: String, ask: CallSampleAsk) async throws -> Data {
        switch state {
        case .loading?:
            try await Task.sleep(for: .seconds(600))
        case .failed?:
            try await Task.sleep(for: .milliseconds(500))
            throw RemoteFailure(status: 504, error: APIError(code: .callUnreachable, message: "The Mac couldn't reach OpenAI."))
        case .noSample? where voice == settings.voice:
            throw RemoteFailure(status: 404, error: APIError(code: .callNoSample, message: "There's no sample of this voice."))
        default:
            let live = Self.voices.first { $0.name == voice }?.accent != nil
            if live, !made.contains(voice) {
                guard ask != .ifMade else { throw RemoteFailure(status: 404, error: APIError(code: .callNotMade, message: "Not made yet.")) }
                // About what a live session takes to read the sentence.
                try await Task.sleep(for: .milliseconds(900))
                made.insert(voice)
            } else {
                try await Task.sleep(for: .milliseconds(450))
            }
        }
        // The demo plays no sound: a marker the silent player never opens.
        return Data("demo \(voice)".utf8)
    }

    func offersChanged() async { tools?.showDemoCalls(settings.ready) }

    /// The demo Mac's voices, as a Mac sends them.
    static let voices: [CallVoice] = {
        let english: [(String, String)] = [("gleam", "North American English"), ("meridian", "North American English"), ("halo", "British English"),
                                           ("vesper", "British English"), ("pearl", "Australian English"), ("ripple", "Australian English"),
                                           ("quartz", "Australian English"), ("stone", "Irish English"), ("beacon", "Filipino English"),
                                           ("delta", "Southern US English"), ("cinder", "Southern US English")]
        let others: [(String, String)] = [("bossa", "Brazilian Portuguese"), ("tempo", "Brazilian Portuguese"), ("calandria", "Argentine Spanish"),
                                          ("compas", "Argentine Spanish"), ("hornero", "Argentine Spanish"), ("luciernaga", "Mexican Spanish"),
                                          ("destello", "Mexican Spanish"), ("nuri", "German"), ("juni", "German"), ("flitz", "German"),
                                          ("brise", "French"), ("sillage", "French"), ("nira", "Hindi"), ("harema", "Japanese"),
                                          ("shida", "Japanese"), ("noeul", "Korean")]
        return ["marin", "cedar", "coral", "ash", "sage", "verse", "shimmer", "ballad", "alloy", "echo"].map { CallVoice(name: $0, sample: true) }
            + (english + others).map { CallVoice(name: $0.0, accent: $0.1, sample: true) }
    }()

    // MARK: Launch arguments

    static var requested: State? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--demo-call-setup"), index + 1 < arguments.count else { return nil }
        return State(rawValue: arguments[index + 1])
        #else
        return nil
        #endif
    }

    /// What the demo's session page opens setup for, if anything.
    static var opens: CallSetupPurpose? {
        switch requested {
        case .key?, .keyPasted?, .checking?, .badKey?, .noCredit?, .noPermission?, .offline?, .voices?, .loading?, .failed?, .noSample?:
            .call(DemoData.ID.ship)
        default: nil
        }
    }

    /// Settings' picker, opened by itself for `pick`.
    static var opensPicker: Bool { requested == .pick }

    /// The key step's field for each state: a made-up key, shown masked, kept after a refusal as in the app.
    static var keyEntry: CallKeyEntry {
        #if DEBUG
        let key = "sk-demo-not-a-real-key-0000"
        switch requested {
        case .keyPasted?: return CallKeyEntry(text: key, phase: .editing, problem: nil)
        case .checking?: return CallKeyEntry(text: key, phase: .checking, problem: nil)
        case .badKey?: return CallKeyEntry(text: key, phase: .editing, problem: .refused(.wrong))
        case .noCredit?: return CallKeyEntry(text: key, phase: .editing, problem: .refused(.credit))
        case .noPermission?: return CallKeyEntry(text: key, phase: .editing, problem: .refused(.permission))
        case .offline?: return CallKeyEntry(text: key, phase: .waiting, problem: nil)
        default: return CallKeyEntry()
        }
        #else
        return CallKeyEntry()
        #endif
    }
    /// The demo Mac is set up for calls unless a state says otherwise.
    static var setUp: Bool { requested.map { [.pick, .settings].contains($0) } ?? true }
}
