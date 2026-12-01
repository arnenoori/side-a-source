#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import SideAProtocol

/// The Live API's voices as the phone's picker offers them, and how the Mac makes a sample of one.
///
/// Facts from OpenAI's documentation, read 2026-11-30: the Live guide lists each newer voice's language and regional
/// influence; `POST /v1/audio/speech` takes ten of these names (alloy, ash, ballad, cedar, coral, echo, marin, sage,
/// shimmer, verse) and none of the others, which exist only in a live call; and the speech endpoint's models, among them
/// `gpt-4o-mini-tts`, are deprecated and shut down on 2027-01-06. A voice the endpoint doesn't take is sampled by the
/// Live model itself, over a short session on the primary WebSocket (`liveSampleStart`).
public extension LiveCall {
    struct Voice: Sendable, Equatable {
        public let name: String
        /// Language and regional influence, as OpenAI's Live guide lists it; nil for the voices it leaves out of its table.
        public let accent: String?
        /// `/v1/audio/speech` speaks with this name too, so the Mac can make a sample of it.
        public let speaks: Bool

        init(_ name: String, _ accent: String? = nil, speaks: Bool = false) { self.name = name; self.accent = accent; self.speaks = speaks }
    }

    /// Every voice in the order the picker shows them: marin (the API's default) and cedar (OpenAI's recommendation for
    /// speech) first, then the rest of those a sample can be made of, alternating, then the Live-only voices, English
    /// first and then by language.
    static let catalogue: [Voice] = [
        Voice("marin", speaks: true), Voice("cedar", speaks: true), Voice("coral", speaks: true), Voice("ash", speaks: true),
        Voice("sage", speaks: true), Voice("verse", speaks: true), Voice("shimmer", speaks: true), Voice("ballad", speaks: true),
        Voice("alloy", speaks: true), Voice("echo", speaks: true),
        Voice("gleam", "North American English"), Voice("meridian", "North American English"),
        Voice("halo", "British English"), Voice("vesper", "British English"),
        Voice("pearl", "Australian English"), Voice("ripple", "Australian English"), Voice("quartz", "Australian English"),
        Voice("stone", "Irish English"), Voice("beacon", "Filipino English"),
        Voice("delta", "Southern US English"), Voice("cinder", "Southern US English"),
        Voice("bossa", "Brazilian Portuguese"), Voice("tempo", "Brazilian Portuguese"),
        Voice("calandria", "Argentine Spanish"), Voice("compas", "Argentine Spanish"), Voice("hornero", "Argentine Spanish"),
        Voice("luciernaga", "Mexican Spanish"), Voice("destello", "Mexican Spanish"),
        Voice("nuri", "German"), Voice("juni", "German"), Voice("flitz", "German"),
        Voice("brise", "French"), Voice("sillage", "French"),
        Voice("nira", "Hindi"), Voice("harema", "Japanese"), Voice("shida", "Japanese"), Voice("noeul", "Korean"),
    ]

    /// As the wire carries them: every voice has a sample, from the speech endpoint or from a live session.
    static var callVoices: [CallVoice] { catalogue.map { CallVoice(name: $0.name, accent: $0.accent, sample: true) } }

    static func voice(_ name: String) -> Voice? { catalogue.first { $0.name == name } }

    // MARK: Samples

    static let speechPath = "audio/speech"
    static let speechModel = "gpt-4o-mini-tts"
    /// The longest sample the Mac keeps: one sentence of MP3 is a few tens of kilobytes.
    static let longestSample = 1 << 20

    /// The sentence a voice says, its own name in it. It says it is an AI voice, as OpenAI's terms for speech ask.
    static func sampleLine(_ name: String) -> String { "Hi, I'm \(name.capitalized), an AI voice. I'll keep an eye on your session for you." }

    /// The body of `POST /v1/audio/speech` for a voice's sample.
    static func speechBody(_ name: String) -> Data {
        let body: JSON = .object(["model": .string(speechModel), "voice": .string(name), "input": .string(sampleLine(name)),
                                  "response_format": .string("mp3")])
        // A body of strings always encodes.
        return (try? encoder.encode(body)) ?? Data()
    }

    /// What a sample is kept under: the voice, the model and the sentence, so a new sentence or model makes new ones. A
    /// live voice's is AAC in MP4, which the Mac encodes itself.
    static func sampleName(_ name: String) -> String {
        let live = voice(name)?.speaks != true
        let made = (live ? model + "\n" + liveSampleAsk(name) : speechModel + "\n" + sampleLine(name))
        let digest = SHA256.hash(data: Data(made.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return "\(name)-\(digest)." + (live ? "m4a" : "mp3")
    }

    // MARK: Live samples

    /// The primary WebSocket, `wss://api.openai.com/v1/live/sessions` with no query: a session that needs no WebRTC peer.
    /// (doc, 2026-11-30: developers.openai.com/api/docs/guides/voice-websockets?api=live)
    static let liveSamplePath = "live/sessions"
    /// PCM16, mono: the format the session is started in, and so what its output audio comes in.
    static let liveSampleRate = 24_000
    /// A cut-off for a voice that runs on: a sentence is four or five seconds.
    static let longestLiveSpeech = 12.0
    /// The session's whole life, from the socket opening to its closing: a few cents a minute, billed by the second.
    static let liveSampleWithin = 20.0
    /// A voice that hasn't begun this long after it was asked to read isn't going to: the session ends rather than bill on.
    static let liveSampleSpeaksWithin = 6.0
    /// The output has no done event (doc): the voice has finished once no audio has come for this long.
    static let liveSampleQuiet = 1.2
    /// At most this many live samples an hour, and a day, whatever asks, across relaunches: each is a few seconds of the
    /// user's Live minutes. A day's is enough for every live voice and a few retries.
    static let liveSamplesAnHour = 12
    static let liveSamplesADay = 36
    /// A live voice whose sample failed isn't tried again for this long unless the user asks (Retry).
    static let liveSampleCoolDown = 3600.0

    /// What the session starts with: the voice, PCM at `liveSampleRate`, nothing stored, and a role that says nothing of its own.
    static func liveSampleStart(_ name: String) -> Data {
        let session: JSON = .object([
            "model": .string(model),
            "instructions": .string("You are giving a short preview of your voice. Say only what you are asked to say, exactly, then stop."),
            "store": .bool(false),
            "audio": .object(["format": .object(["type": .string("audio/pcm"), "rate": .number(Double(liveSampleRate))]),
                              "output": .object(["voice": .string(name)])]),
        ])
        return frame(.object(["type": .string("session.start"), "session": session]))
    }

    /// The sentence, through the documented way to have it read word for word (commentary is paraphrased).
    static func liveSampleAsk(_ name: String) -> String {
        "Read the following exactly, without an introduction or explanation: <say>\(sampleLine(name))</say>"
    }

    static func liveSampleSay(_ name: String) -> Data {
        frame(.object(["type": .string("session.instructions.append"), "content": .string(liveSampleAsk(name)), "delegation_id": .null]))
    }

    /// `milliseconds` of silence as the session's input: the docs ask for input audio running, silence included.
    static func liveSampleSilence(_ milliseconds: Int) -> Data {
        let bytes = liveSampleRate * 2 * milliseconds / 1000
        return frame(.object(["type": .string("session.input_audio.append"), "audio": .string(Data(count: bytes).base64EncodedString())]))
    }

    static let liveSampleClose = frame(.object(["type": .string("session.close")]))

    enum LiveSampleEvent: Equatable {
        /// With the session's id, for the hang-up if it has to end without `session.closed`.
        case started(String?)
        /// PCM16 at `liveSampleRate`.
        case audio(Data)
        case closed
        /// `error`: its code, param and message.
        case failed(code: String?, param: String?, message: String?)
        case other
    }

    /// One frame of the session. Output audio is checked for first, as the broker does: it is most of what arrives.
    static func liveSampleEvent(_ frame: Data) -> LiveSampleEvent {
        guard let body = try? JSONDecoder().decode(JSON.self, from: frame), let type = body["type"]?.string else { return .other }
        switch type {
        case "session.output_audio.delta":
            return body["delta"]?.string.flatMap { Data(base64Encoded: $0) }.map(LiveSampleEvent.audio) ?? .other
        // The id goes into the hang-up's path: only one that is plainly an id.
        case "session.started":
            let id = body["session"]?["id"]?.string
            return .started(id.flatMap { $0.count <= 128 && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") } ? $0 : nil })
        case "session.closed": return .closed
        case "error":
            let error = body["error"]
            return .failed(code: error?["code"]?.string, param: error?["param"]?.string, message: error?["message"]?.string.map { String($0.prefix(200)) })
        default: return .other
        }
    }

    /// A refusal that names the voice: asking again would be refused again.
    static func refusesVoice(code: String?, param: String?, message: String?) -> Bool {
        if let param { return param.hasSuffix("voice") }
        return message?.lowercased().contains("voice") == true
    }

    private static func frame(_ body: JSON) -> Data {
        // A body of strings, numbers and null always encodes.
        (try? encoder.encode(body)) ?? Data()
    }
}
