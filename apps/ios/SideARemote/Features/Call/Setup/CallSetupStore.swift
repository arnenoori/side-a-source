import Foundation
import Observation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// Where a Mac's call settings come from and go: the Mac over Remote, or the demo's own.
protocol CallSetupBackend: AnyObject {
    func read() async throws -> CallSettings
    func change(_ change: CallSettingsChange) async throws -> CallSettings
    /// Signs with the confirm key after a Face ID of its own, and sends.
    func send(key: String) async throws -> CallSettings
    /// The same Face ID, for the removal.
    func removeKey() async throws -> CallSettings
    func sample(_ voice: String, ask: CallSampleAsk) async throws -> Data
    /// Calls turned on or off: what the Mac offers changed.
    func offersChanged() async
}

/// One Mac's call settings as this phone last read them, and the changes it makes there (capability `call.setup`). It
/// belongs to its `AppModel`, so a Mac paired again starts with a new one. The key passes through `sendKey` and is kept
/// nowhere here.
@Observable
final class CallSetupStore {
    nonisolated deinit {}

    enum Loading: Equatable { case idle, loading, loaded, failed(String) }

    /// The Mac didn't answer about the key within `CallSetupRoute.keyWaits`. It gives up checking before that, so the key
    /// it had stands; the settings have been read again.
    struct NoAnswer: Error {}

    private(set) var settings: CallSettings?
    private(set) var loading = Loading.idle
    @ObservationIgnored private var revision = 0
    @ObservationIgnored let backend: any CallSetupBackend
    /// The demo's stand-in for a Mac out of reach.
    var demoOffline = false

    init(backend: any CallSetupBackend, settings: CallSettings? = nil) {
        self.backend = backend
        self.settings = settings
        if settings != nil { loading = .loaded }
    }

    static func make(for model: AppModel) -> CallSetupStore {
        model.isDemo ? DemoCallSetup.store(tools: model.tools) : CallSetupStore(backend: MacCallSetup(model: model))
    }

    func refresh() async {
        let asked = revision
        if settings == nil { loading = .loading }
        do {
            let latest = try await backend.read()
            guard revision == asked else { return }
            settings = latest
            loading = .loaded
        } catch {
            if settings == nil { loading = .failed(MacTools.message(error)) }
        }
    }

    func setOn(_ on: Bool) async throws {
        try await apply(CallSettingsChange(on: on))
        await backend.offersChanged()
    }

    func setVoice(_ voice: String) async throws {
        guard voice != settings?.voice else { return }
        try await apply(CallSettingsChange(voice: voice))
    }

    /// The voice picked, and calls on, in one change; then what the Mac offers is read again so the call can start.
    func turnOn(voice: String) async throws {
        let change = CallVoicePick.change(settings, voice: voice, turningOn: true)
        if let change { try await apply(change) }
        await backend.offersChanged()
    }

    func sendKey(_ key: String) async throws {
        do {
            settings = try await backend.send(key: key)
            loading = .loaded
        } catch let error as URLError where error.code == .timedOut {
            await refresh()
            throw NoAnswer()
        }
    }

    func removeKey() async throws {
        settings = try await backend.removeKey()
        loading = .loaded
        await backend.offersChanged()
    }

    func sample(_ voice: String, ask: CallSampleAsk) async throws -> Data { try await backend.sample(voice, ask: ask) }

    private func apply(_ change: CallSettingsChange) async throws {
        revision += 1
        let before = settings
        if var optimistic = settings {
            if let on = change.on { optimistic.on = on }
            if let voice = change.voice { optimistic.voice = voice }
            settings = optimistic
        }
        do {
            settings = try await backend.change(change)
            loading = .loaded
        } catch {
            settings = before
            throw error
        }
    }
}

/// The Mac's side, over Remote.
final class MacCallSetup: CallSetupBackend {
    nonisolated deinit {}

    private weak var model: AppModel?

    init(model: AppModel) { self.model = model }

    private var tools: MacTools {
        get throws {
            guard let model else { throw ToolError.unavailable }
            return model.tools
        }
    }

    private var mac: String { model?.mac.name ?? "your Mac" }

    func read() async throws -> CallSettings { try await tools.callSettings() }
    func change(_ change: CallSettingsChange) async throws -> CallSettings { try await tools.changeCallSettings(change, on: mac) }
    func send(key: String) async throws -> CallSettings { try await tools.sendCallKey(key, to: mac) }
    func removeKey() async throws -> CallSettings { try await tools.removeCallKey(from: mac) }
    func sample(_ voice: String, ask: CallSampleAsk) async throws -> Data { try await tools.voiceSample(voice, ask: ask) }
    func offersChanged() async { await model?.tools.rereadHello() }
}

/// What a sample request may do on the Mac: bring one already made (the look-ahead), make it, signed by the unlock
/// key (the page landing), or make one that failed within the hour again (Retry).
enum CallSampleAsk: Equatable { case ifMade, make, retry }

/// Every voice is a page of the one picker: those with a sample first, then those only a live call speaks, each in the
/// order the Mac sends them.
enum CallVoicePick {
    static func pages(_ settings: CallSettings) -> [CallVoice] {
        settings.voices.filter { $0.sample == true } + settings.voices.filter { $0.sample != true }
    }

    /// Where the picker opens: on the Mac's voice, or the first page for one this list doesn't have.
    static func opening(_ settings: CallSettings) -> String? {
        let pages = pages(settings)
        return pages.contains { $0.name == settings.voice } ? settings.voice : pages.first?.name
    }

    /// What picking a voice changes on the Mac: nothing it already has.
    static func change(_ settings: CallSettings?, voice: String, turningOn: Bool) -> CallSettingsChange? {
        var change = CallSettingsChange()
        if voice != settings?.voice { change.voice = voice }
        if turningOn, settings?.on != true { change.on = true }
        return change == CallSettingsChange() ? nil : change
    }
}

/// Which step setup opens on, for what it was opened for.
enum CallSetupStep: Hashable {
    /// The key: the Mac has none, or it is being replaced.
    case key
    case voice
    /// Nothing to set up: the call can start.
    case call

    static func first(_ settings: CallSettings, for purpose: CallSetupPurpose) -> CallSetupStep {
        switch purpose {
        case .call: settings.ready ? .call : settings.hasKey ? .voice : .key
        case .setUp: settings.hasKey ? .voice : .key
        case .replaceKey: .key
        case .voice: .voice
        }
    }

    /// After the key is taken.
    static func afterKey(for purpose: CallSetupPurpose) -> CallSetupStep? { purpose == .replaceKey ? nil : .voice }
}

/// What setup was opened for: a call from the session's button; from Settings, calls set up, a new key, or a voice.
enum CallSetupPurpose: Hashable {
    case call(SessionKey), setUp, replaceKey, voice

    var calls: Bool { if case .call = self { true } else { false } }
    /// Its last step turns calls on.
    var turnsOn: Bool { calls || self == .setUp }
}
