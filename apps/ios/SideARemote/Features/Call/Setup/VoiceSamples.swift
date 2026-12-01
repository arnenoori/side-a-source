import AVFoundation
import Foundation
import Observation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// The voice picker's samples: the page's own fetched from the Mac as it lands, which may make it (signed by the unlock
/// key), and its neighbours' ahead only if the Mac has made them already; kept in the phone's caches, and played as
/// media, so the silent switch doesn't mute them. Nothing is fetched or played while a call is on.
/// Swiping stops one at once. The app's audio session is the picker's only while it is open and no call is on, and is
/// handed back as it was found before a call starts: WebKit's call takes a session of its own that won't mix.
@Observable
final class VoiceSamples {
    nonisolated deinit {}

    enum State: Equatable {
        case idle, loading, playing, failed
        /// The Mac can't make one of this voice.
        case unavailable
    }

    private(set) var states: [String: State] = [:]
    /// The voice whose sample plays, or is on its way to playing.
    private(set) var current: String?

    @ObservationIgnored private let store: CallSetupStore
    @ObservationIgnored private let cache: VoiceSampleCache
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var finished: Finished?
    @ObservationIgnored private var playing: Task<Void, Never>?
    @ObservationIgnored private var fetching: [String: (ask: CallSampleAsk, task: Task<URL?, Never>)] = [:]
    @ObservationIgnored private var session: SessionHandback?
    /// The demo's samples have no sound: when one started, for the orb's level.
    @ObservationIgnored private var demoStarted: Date?
    @ObservationIgnored private var glow: Float = 0
    @ObservationIgnored private var glowAt = Date.distantPast
    /// How long a silent sample "plays".
    @ObservationIgnored var silentLength = VoiceSamples.demoLength
    /// A call is on: its audio is WebKit's, and nothing here may take the session from it.
    @ObservationIgnored var blocked: () -> Bool = { Calls.shared.onCall }
    let silent: Bool

    init(store: CallSetupStore, cache: VoiceSampleCache = .shared, silent: Bool = false) {
        self.store = store; self.cache = cache; self.silent = silent
    }

    func state(_ voice: CallVoice) -> State {
        guard voice.sample == true else { return .unavailable }
        return states[voice.name] ?? .idle
    }

    /// A page came to rest on `voice`: its sample plays now.
    func settled(on voice: CallVoice, play: Bool) {
        stop()
        guard play, voice.sample == true, states[voice.name] != .unavailable, !blocked() else { return }
        current = voice.name
        playing = Task { [weak self] in await self?.play(voice) }
    }

    /// The pages either side of `index`, so a swipe to one plays at once: only samples the Mac has made already, as
    /// making one costs the user, and none while a call is on.
    func fetchAround(_ voices: [CallVoice], at index: Int) {
        guard !blocked() else { return }
        let near = [index - 1, index + 1].filter(voices.indices.contains).map { voices[$0] }
        for voice in near where voice.sample == true && states[voice.name] != .unavailable && cache.file(voice.name) == nil
            && fetching[voice.name] == nil {
            Task { [weak self] in _ = await self?.fetch(voice.name, ask: .ifMade) }
        }
    }

    /// Plays it now, from the start: the page landing, or its orb tapped; `.retry` for Retry, after it failed.
    func play(_ voice: CallVoice, ask: CallSampleAsk = .make) async {
        guard voice.sample == true, !blocked() else { return }
        stopSound()
        current = voice.name
        states[voice.name] = .loading
        guard let file = await fetch(voice.name, ask: ask), !Task.isCancelled, current == voice.name else {
            if current == voice.name, states[voice.name] == .loading { states[voice.name] = .failed }
            if current == voice.name { current = nil }
            return
        }
        if silent {
            states[voice.name] = .playing
            demoStarted = .now
            try? await Task.sleep(for: .seconds(silentLength))
            if !Task.isCancelled, current == voice.name, states[voice.name] == .playing { ended(voice.name) }
            return
        }
        do {
            session = session ?? SessionHandback()
            try session?.take()
            let player = try AVAudioPlayer(contentsOf: file)
            player.isMeteringEnabled = true
            let finished = Finished { [weak self] in self?.ended(voice.name) }
            player.delegate = finished
            self.finished = finished
            self.player = player
            states[voice.name] = player.play() ? .playing : .failed
        } catch {
            RemoteLog.log(.sync, "voice sample of \(voice.name) didn't play: \(error.localizedDescription)")
            states[voice.name] = .failed
        }
    }

    /// Whatever plays, or is about to, stops: the pager moved, or the button was tapped again.
    func stop() {
        playing?.cancel()
        playing = nil
        stopSound()
        if let current, states[current] == .loading || states[current] == .playing { states[current] = .idle }
        current = nil
    }

    /// The picker went: the audio session goes back to how it was.
    func end() {
        stop()
        for fetch in fetching.values { fetch.task.cancel() }
        fetching = [:]
        session?.giveBack()
        session = nil
    }

    /// The loudness, eased over about a tenth of a second, for the glow round the orb: the raw level would flicker a light
    /// that large.
    func glowLevel(at date: Date) -> Float {
        let level = level(at: date)
        let since = Float(min(max(date.timeIntervalSince(glowAt), 0), 1))
        glowAt = date
        glow += (level - glow) * min(since / 0.12, 1)
        return glow
    }

    /// How loud the sample is now, 0 to 1, for the orb.
    func level(at date: Date) -> Float {
        if silent, let started = demoStarted { return Self.demoLevel(date.timeIntervalSince(started)) }
        guard let player, player.isPlaying else { return 0 }
        player.updateMeters()
        // About -50 dB is silence and -8 dB a voice at its loudest.
        return Float(min(1, max(0, (Double(player.averagePower(forChannel: 0)) + 50) / 42)))
    }

    private func fetch(_ voice: String, ask: CallSampleAsk) async -> URL? {
        if let kept = cache.file(voice) { return kept }
        if let running = fetching[voice] {
            let file = await running.task.value
            // A look-ahead that found it not made yet doesn't answer a page that wants it made.
            guard file == nil, running.ask == .ifMade, ask != .ifMade else { return file }
            if let kept = cache.file(voice) { return kept }
        }
        let task = Task { [store, cache, weak self] () -> URL? in
            do {
                return try cache.keep(try await store.sample(voice, ask: ask), for: voice)
            } catch let failure as RemoteFailure where [.callNoSample, .callNoKey].contains(failure.error.code) {
                self?.states[voice] = .unavailable
                return nil
            } catch {
                return nil
            }
        }
        fetching[voice] = (ask, task)
        let file = await task.value
        if fetching[voice]?.ask == ask { fetching[voice] = nil }
        return file
    }

    private func ended(_ voice: String) {
        guard current == voice else { return }
        states[voice] = .idle
        current = nil
        player = nil
        demoStarted = nil
    }

    private func stopSound() {
        guard let player else { return }
        player.stop()
        self.player = nil
        finished = nil
    }

    static let demoLength = 3.4

    /// A voice's rise and fall over a sentence, for the demo's silent samples.
    static func demoLevel(_ elapsed: Double) -> Float {
        guard elapsed >= 0, elapsed < demoLength else { return 0 }
        let words = 0.5 + 0.5 * sin(elapsed * 11) * sin(elapsed * 3.1 + 0.4)
        let breath = min(1, elapsed / 0.25) * min(1, (demoLength - elapsed) / 0.4)
        return Float(max(0, min(1, (0.25 + 0.65 * words) * breath)))
    }

    private final class Finished: NSObject, AVAudioPlayerDelegate {
        nonisolated deinit {}
        let done: @MainActor () -> Void
        init(_ done: @escaping @MainActor () -> Void) { self.done = done }
        nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            Task { @MainActor in self.done() }
        }
    }
}

/// The app's audio session as it was before a sample played, put back once the picker goes.
private final class SessionHandback {
    nonisolated deinit {}

    private let category: AVAudioSession.Category
    private let mode: AVAudioSession.Mode
    private let options: AVAudioSession.CategoryOptions
    private var active = false

    init() {
        let session = AVAudioSession.sharedInstance()
        category = session.category; mode = session.mode; options = session.categoryOptions
    }

    /// Media playback: heard with the silent switch on, and over what else plays, which ducks.
    func take() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try session.setActive(true)
        active = true
    }

    func giveBack() {
        let session = AVAudioSession.sharedInstance()
        do {
            if active { try session.setActive(false, options: .notifyOthersOnDeactivation) }
            try session.setCategory(category, mode: mode, options: options)
        } catch {
            RemoteLog.log(.sync, "audio session not handed back after voice samples: \(error.localizedDescription)")
        }
        active = false
    }
}

/// Samples kept on the phone, by voice, in its caches: iOS may clear them, and the Mac still has its own.
final class VoiceSampleCache: Sendable {
    nonisolated deinit {}

    static let shared = VoiceSampleCache(folder: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CallSamples", isDirectory: true))

    /// The demo writes only to a temporary folder, and a new one each launch, so each state looks the same every time.
    static let demo = VoiceSampleCache(folder: FileManager.default.temporaryDirectory
        .appendingPathComponent("DemoCallSamples-\(UUID().uuidString)", isDirectory: true))

    let folder: URL

    init(folder: URL) { self.folder = folder }

    func file(_ voice: String) -> URL? {
        ["mp3", "m4a"].lazy.map { self.path(voice, $0) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Under the extension of what it is, which is how the player tells MP3 from the MP4 a live voice's sample comes in.
    func keep(_ audio: Data, for voice: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = path(voice, CallSampleAudio.fileExtension(audio))
        try audio.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return file
    }

    private func path(_ voice: String, _ type: String) -> URL {
        // A name the Mac sent: kept to letters, so it can only ever name a file in this folder.
        folder.appendingPathComponent(String(voice.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) + "." + type)
    }
}
