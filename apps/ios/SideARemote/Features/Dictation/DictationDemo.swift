#if DEBUG
import AVFoundation
import Foundation
import SideARemoteShared

/// `--demo-dictation <state>` runs the composer's dictation on a made-up voice, so a screenshot or a recording shows each
/// state without the simulator's microphone hearing the room: `listening` (talking), `quiet` (the line open, nobody
/// talking), `transcribing`, `failed`, `denied`, `nothing` (heard nothing), `fellback` (the phone transcribed it),
/// `whole` (talks for a few seconds, stops, and the words land), and `twice` (two dictations into one message).
enum DictationDemo {
    static var state: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--demo-dictation"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static let words = "Run the sync test ten times and tell me which run fails first."
    /// `twice`'s two, in the order they are said.
    static let halves = ["Run the sync test ten times.", "Then tell me which run fails first."]
    private static var said = 0

    static func hardware(_ state: String) -> Dictation.Hardware {
        Dictation.Hardware(permission: { state == "denied" ? .denied : .granted }, request: { state != "denied" }) { _, _, target in
            switch state {
            case "transcribing":
                try await Task.sleep(for: .seconds(3600))
                throw CancellationError()
            case "failed":
                try await Task.sleep(for: .milliseconds(900))
                throw URLError(.timedOut)
            case "nothing":
                try await Task.sleep(for: .milliseconds(1400))
                return ("", nil)
            case "twice":
                try await Task.sleep(for: .milliseconds(1800))
                said += 1
                return (halves[(said - 1) % halves.count], nil)
            case "fellback":
                try await Task.sleep(for: .milliseconds(1400))
                return (words, Dictation.fellBack("no key on \(target.model.mac.name)"))
            default:
                try await Task.sleep(for: .milliseconds(1800))
                return (words, nil)
            }
        }
    }

    /// Starts the dictation once the composer is up, and stops it as the state needs.
    static func run(_ dictation: Dictation) async {
        guard let state else { return }
        // With `--focus-composer` the composer raises the keyboard 1.2 s in and it is up 0.9 s later: begun before then, the
        // keyboard would come up over a running dictation.
        let focusing = ProcessInfo.processInfo.arguments.contains("--focus-composer")
        try? await Task.sleep(for: .milliseconds(focusing ? 2200 : 1200))
        guard !Task.isCancelled else { return }
        await dictation.begin()
        switch state {
        case "listening", "quiet", "denied": return
        case "whole": try? await Task.sleep(for: .milliseconds(5600))
        case "twice": return await twice(dictation)
        default: try? await Task.sleep(for: .milliseconds(1600))
        }
        guard !Task.isCancelled else { return }
        dictation.finish()
    }

    /// Talks, stops, and once the words are in and the keyboard is up, taps the mic again and adds a second sentence.
    private static func twice(_ dictation: Dictation) async {
        try? await Task.sleep(for: .milliseconds(3400))
        guard !Task.isCancelled else { return }
        dictation.finish()
        try? await Task.sleep(for: .milliseconds(4200))
        guard !Task.isCancelled else { return }
        await dictation.begin()
        try? await Task.sleep(for: .milliseconds(3400))
        guard !Task.isCancelled else { return }
        dictation.finish()
    }
}

/// A voice for the demo, read off a clock rather than a microphone.
final class DemoVoice: DictationMic {
    nonisolated deinit {}

    var onInterrupted: () -> Void = {}
    private let quiet: Bool
    private var began: Date?

    init(quiet: Bool) { self.quiet = quiet }

    var isRecording: Bool { began != nil }
    var time: TimeInterval { began.map { Date.now.timeIntervalSince($0) } ?? 0 }
    var level: Float { began == nil ? 0 : Float(Self.level(at: time, quiet: quiet)) }

    func start() throws -> URL {
        try FileManager.default.createDirectory(at: DictationRecorder.folder, withIntermediateDirectories: true)
        let url = DictationRecorder.folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        guard FileManager.default.createFile(atPath: url.path, contents: Data()) else { throw DictationRecorder.Failure.couldNotStart }
        began = .now
        return url
    }

    func stop() { began = nil }

    /// As a voice reads on the recorder's meter: a room's hum under it, phrases of two to three seconds with a breath
    /// between, and in each four or five syllables a second that rise and fall, some stressed.
    static func level(at time: TimeInterval, quiet: Bool) -> Double {
        let hum = 0.12 + 0.03 * sin(time * 7.3) + 0.02 * sin(time * 13.1 + 1)
        let spoken = time - 0.5
        guard !quiet, spoken > 0 else { return hum }
        let cycle = 3.2
        let phrase = (spoken / cycle).rounded(.down)
        let within = spoken - phrase * cycle
        let length = 2.2 + 0.7 * noise(phrase)
        guard within < length else { return hum }
        let edges = min(1, within / 0.12, (length - within) / 0.12)
        let syllable = within * 4.6
        let index = syllable.rounded(.down)
        let shape = pow(sin(.pi * (syllable - index)), 1.5)
        let peak = (index.truncatingRemainder(dividingBy: 3) == 0 ? 0.8 : 0.55) + 0.2 * noise(phrase * 31 + index)
        return min(1, hum + (peak - hum) * shape * edges)
    }

    /// 0 to 1, the same for the same seed.
    private static func noise(_ seed: Double) -> Double {
        let value = sin(seed * 12.9898 + 78.233) * 43_758.5453
        return value - value.rounded(.down)
    }
}
#endif
