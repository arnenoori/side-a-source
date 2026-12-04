import SideASessionKit
import AppKit
import AVFoundation
import Foundation
import SideACore
import SideAProtocol

/// A voice only a live call speaks, sampled by the Live model itself (docs/remote/call.md, Mac): a session on the primary
/// WebSocket in that voice, with no WebRTC peer, told to read the sample's sentence word for word while silence streams
/// in as its input; its output audio gathered until it falls quiet, the session closed at once, and the audio encoded as
/// AAC. Billed by the second at the Live rate. A session that ends without `session.closed` (the socket dropped, the
/// close couldn't be sent, it started too late, or the Mac sleeps or Side A quits) is hung up by its id, as a call is.
enum LiveVoiceSample {
    /// How long each step may take, on a clock that keeps counting while the Mac sleeps; a test's are short.
    struct Timing: Sendable {
        var tick = 0.1
        var opening = 8.0
        var speaks = LiveCall.liveSampleSpeaksWithin
        var quiet = LiveCall.liveSampleQuiet
        var within = LiveCall.liveSampleWithin
        var closing = 1.5
    }

    typealias Open = @Sendable (URLRequest) async throws -> any LiveSocket
    typealias HangUp = @Sendable (String) async -> Void
    /// Waits about this long: a test's can run slow, as App Nap can stretch a real one.
    typealias Pause = @Sendable (Double) async -> Void

    static let pause: Pause = { seconds in try? await Task.sleep(for: .seconds(seconds)) }
    /// Sessions open now, ended by `endAll` when the Mac sleeps or Side A quits.
    static let sessions = InFlight()

    static func make(_ name: String, key: String, base: URL? = LiveCall.base, timing: Timing = Timing(), open: Open = LiveVoiceSample.connect,
                     hangUp: HangUp? = nil, scratch: URL = FileManager.default.temporaryDirectory) async -> Result<Data, CallSetup.Failure> {
        guard let url = base.flatMap({ OpenAILive.socketURL($0.appendingPathComponent(LiveCall.liveSamplePath)) }) else { return .failure(.unreachable) }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let socket: any LiveSocket
        do { socket = try await open(request) } catch { return .failure(.unreachable) }
        defer { socket.close() }
        let transport = OpenAILive(base: base)
        let hangUp = hangUp ?? { id in await transport.hangup(id, key: key) }
        switch await speak(name, over: socket, timing: timing, hangUp: hangUp) {
        case .success(let pcm):
            guard let audio = encode(pcm, in: scratch), audio.count <= LiveCall.longestSample else {
                return .failure(.provider("The Mac couldn't encode the sample."))
            }
            return .success(audio)
        case .failure(let failure):
            return .failure(failure)
        }
    }

    @Sendable static func connect(_ request: URLRequest) async throws -> any LiveSocket {
        let task = OpenAILive.urlSession.webSocketTask(with: request)
        task.maximumMessageSize = 4 << 20
        let socket = URLSessionLiveSocket(task)
        task.resume()
        do {
            try await socket.opened(within: 8)
        } catch {
            socket.close()
            throw error
        }
        return socket
    }

    /// The session from `session.start` to its end: the voice's PCM, or why there is none.
    static func speak(_ name: String, over socket: any LiveSocket, timing: Timing, hangUp: @escaping HangUp,
                      pause: @escaping Pause = LiveVoiceSample.pause, sessions: InFlight = LiveVoiceSample.sessions) async -> Result<Data, CallSetup.Failure> {
        let heard = Heard()
        let clock = ContinuousClock(), opened = clock.now
        let elapsed: @Sendable () -> Double = {
            let since = clock.now - opened
            return Double(since.components.seconds) + Double(since.components.attoseconds) / 1e18
        }
        let ticket = sessions.add { await end(socket, heard, hangUp: hangUp) }
        defer { sessions.remove(ticket) }
        do { try await socket.send(String(decoding: LiveCall.liveSampleStart(name), as: UTF8.self)) } catch { return .failure(.unreachable) }
        let reading = Task {
            while !Task.isCancelled {
                do { heard.take(LiveCall.liveSampleEvent(Data(try await socket.receive().utf8)), at: elapsed()) } catch {
                    heard.lost()
                    return
                }
            }
        }
        var feeding: Task<Void, Never>?
        var asked: Double?
        defer {
            feeding?.cancel()
            reading.cancel()
        }
        // Bounded by time, not by turns of the loop: a slow turn still ends the session on time.
        while elapsed() < timing.within {
            await pause(timing.tick)
            let now = heard.state
            if now.failure != nil || now.lost { break }
            if now.started, feeding == nil {
                feeding = Task { await feed(socket, every: timing.tick, pause: pause) }
                do { try await socket.send(String(decoding: LiveCall.liveSampleSay(name), as: UTF8.self)) } catch { break }
                asked = elapsed()
            }
            if !now.started, elapsed() > timing.opening { break }
            if now.lastAudio == nil, let asked, elapsed() - asked >= timing.speaks { break }
            if let last = now.lastAudio, elapsed() - last >= timing.quiet { break }
            if now.pcm.count >= Heard.most { break }
        }
        feeding?.cancel()
        await close(socket, heard, timing: timing, elapsed: elapsed, pause: pause)
        if !heard.state.closed, let id = heard.state.id { await hangUp(id) }
        let ended = heard.state
        if let failure = ended.failure {
            return .failure(LiveCall.refusesVoice(code: failure.code, param: failure.param, message: failure.message) ? .noSample
                : .provider("OpenAI: " + (failure.message ?? "the voice couldn't start.")))
        }
        guard !ended.pcm.isEmpty else { return .failure(ended.started ? .provider("The voice didn't speak. Try again.") : .unreachable) }
        // A PCM16 sample is two bytes: an odd one left over is half a sample.
        return .success(ended.pcm.count.isMultiple(of: 2) ? ended.pcm : ended.pcm.dropLast())
    }

    /// Silence at the pace it would be spoken, as the docs ask input to keep running.
    private static func feed(_ socket: any LiveSocket, every tick: Double, pause: Pause) async {
        let chunk = String(decoding: LiveCall.liveSampleSilence(Int(tick * 1000)), as: UTF8.self)
        for _ in 0..<Int(LiveCall.liveSampleWithin / tick) where !Task.isCancelled {
            do { try await socket.send(chunk) } catch { return }
            await pause(tick)
        }
    }

    /// `session.close`, sent whether or not the session has said it started (it may yet), then a moment for
    /// `session.closed`, or a late `session.started` whose id the hang-up needs.
    private static func close(_ socket: any LiveSocket, _ heard: Heard, timing: Timing, elapsed: @Sendable () -> Double, pause: Pause) async {
        guard !heard.state.lost else { return }
        do { try await socket.send(String(decoding: LiveCall.liveSampleClose, as: UTF8.self)) } catch { return }
        let until = elapsed() + timing.closing
        while elapsed() < until, !heard.state.closed, !heard.state.lost { await pause(timing.tick) }
    }

    /// The Mac is going to sleep or Side A is quitting: the session goes now, by its id if it has one.
    private static func end(_ socket: any LiveSocket, _ heard: Heard, hangUp: HangUp) async {
        socket.close()
        if !heard.state.closed, let id = heard.state.id { await hangUp(id) }
    }

    /// Ends every sample in flight when the Mac sleeps, and when Side A quits: there it waits up to a second for the
    /// hang-ups to go, as quitting doesn't wait for anything.
    @MainActor static func observeSleepAndQuit() {
        guard !observing else { return }
        observing = true
        observers.observe(NSWorkspace.willSleepNotification, center: NSWorkspace.shared.notificationCenter, queue: .main) { _ in
            Task { await sessions.endAll() }
        }
        observers.observe(NSApplication.willTerminateNotification, queue: .main) { _ in
            sessions.endAll(waitingUpTo: 1)
        }
    }

    @MainActor private static var observing = false
    @MainActor private static let observers = NotificationBag()

    /// PCM16 at the session's rate, as AAC in MP4: a sentence is about 40 KB (32 of them room AVAudioFile leaves for the
    /// header) rather than 200.
    static func encode(_ pcm: Data, in scratch: URL) -> Data? {
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard frames > 0, let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(LiveCall.liveSampleRate), channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let samples = buffer.int16ChannelData else { return nil }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            for index in 0..<Int(frames) { samples[0][index] = raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self).littleEndian }
        }
        let file = scratch.appendingPathComponent("sample-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try write(buffer, to: file)
            return try Data(contentsOf: file)
        } catch {
            RemoteLog.shared("live sample not encoded: \(error.localizedDescription)")
            return nil
        }
    }

    /// In a function of its own: the file is finished when it is let go.
    private static func write(_ buffer: AVAudioPCMBuffer, to file: URL) throws {
        // Speech, mono: 32 kbit/s is plenty.
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Double(LiveCall.liveSampleRate), AVNumberOfChannelsKey: 1,
                                       AVEncoderBitRateKey: 32_000]
        let output = try AVAudioFile(forWriting: file, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        try output.write(from: buffer)
    }

    /// Live sample sessions open now, each with how to end it.
    final class InFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var ends: [UUID: @Sendable () async -> Void] = [:]

        var count: Int { lock.withLock { ends.count } }
        var isEmpty: Bool { lock.withLock { ends.isEmpty } }

        func add(_ end: @escaping @Sendable () async -> Void) -> UUID {
            let ticket = UUID()
            lock.withLock { ends[ticket] = end }
            return ticket
        }

        func remove(_ ticket: UUID) { lock.withLock { _ = ends.removeValue(forKey: ticket) } }

        func endAll() async {
            let all = lock.withLock { Array(ends.values) }
            for end in all { await end() }
        }

        /// From a notification that won't wait: the ends run on their own, and this returns when they have or the time is up.
        func endAll(waitingUpTo seconds: Double) {
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                await self.endAll()
                done.signal()
            }
            _ = done.wait(timeout: .now() + seconds)
        }
    }
}

/// What the session has said so far, read by the loop that decides when it is done.
private final class Heard: @unchecked Sendable {
    /// The most PCM kept: `LiveCall.longestLiveSpeech` of it. Anything after is dropped, however it arrives.
    static let most = Int(LiveCall.longestLiveSpeech) * LiveCall.liveSampleRate * 2

    struct State {
        var started = false
        var id: String?
        var closed = false
        var lost = false
        var pcm = Data()
        /// Seconds since the socket opened that the last audio came.
        var lastAudio: Double?
        var failure: (code: String?, param: String?, message: String?)?
    }

    private let lock = NSLock()
    private var held = State()

    var state: State { lock.withLock { held } }

    func take(_ event: LiveCall.LiveSampleEvent, at time: Double) {
        lock.withLock {
            switch event {
            case .started(let id):
                held.started = true
                held.id = id ?? held.id
            case .audio(let pcm):
                held.pcm.append(pcm.prefix(max(Self.most - held.pcm.count, 0)))
                held.lastAudio = time
            case .closed: held.closed = true
            case let .failed(code, param, message): held.failure = (code, param, message)
            case .other: break
            }
        }
    }

    func lost() { lock.withLock { held.lost = true } }
}
