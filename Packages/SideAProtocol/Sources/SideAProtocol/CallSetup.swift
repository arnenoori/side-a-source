#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation

// Setting calls up from the phone (docs/remote/call.md, "Setting up from the phone"): whether calls are on, the voice, and
// the OpenAI key the Mac calls and transcribes with. The key goes one way, to the Mac, signed by the confirm key; nothing
// the Mac answers carries it.

public extension Capability {
    /// The Mac takes its call settings from the phone (`CallSetupRoute`): reads them back, turns calls on and off, sets the
    /// voice, takes an OpenAI key, and plays a voice's sample. Advertised whether or not calls are set up, so the phone
    /// shows the Call button and sets calls up from there.
    static let callSetup = Self(rawValue: "call.setup")
}

public extension ConfirmPurpose {
    /// `POST /v1/call/settings` (the unlock key) and `POST /v1/call/key` (the confirm key alone: a key spends the user's
    /// credit and replaces the one dictation uses).
    static let callSetup = Self(rawValue: "callSetup")
}

public extension ConfirmMessage {
    /// The `.callSetup` subject of a settings change, `settings:<base64url SHA-256 of the change as sorted-key JSON>` (the
    /// Mac hashes the change it decoded).
    static func subject(callSettings change: CallSettingsChange) throws -> String {
        "settings:\(Data(SHA256.hash(data: try CallSetupRoute.canonical.encode(change))).base64URL)"
    }

    /// The `.callSetup` subject of a key, `key:<base64url SHA-256 of the key's UTF-8, exactly as sent>`, so a signature for
    /// one key sets no other. The digest is never sent: both sides work it out.
    static func subject(callKey: CallKey) -> String { "key:\(Data(SHA256.hash(data: Data(callKey.key.utf8))).base64URL)" }

    /// The `.callSetup` subject of removing the Mac's key, by the confirm key as setting one is. No key's digest is ever
    /// `remove`, so neither signature does the other's work.
    static let removingCallKey = "key:remove"

    /// The `.callSetup` subject that lets the Mac make a voice's sample with a live session, by the unlock key:
    /// `sample:<voice>`, or `sample:<voice>:retry` to try one that just failed again. A sample already made needs none.
    static func subject(sample voice: String, retry: Bool) -> String { "sample:\(voice)" + (retry ? ":retry" : "") }
}

public extension ErrorCode {
    /// 422: OpenAI refused the key the phone sent. Nothing was saved. `details.reason` says why, as `CallKeyProblem`.
    static let callKeyInvalid = Self(rawValue: "call_key_invalid")
    /// 409: the Mac holds no OpenAI key, so calls can't be turned on and no sample can be made.
    static let callNoKey = Self(rawValue: "call_no_key")
    /// 403: what a paired phone may do and another device may not (a linked computer setting or removing the OpenAI key).
    static let forbidden = Self(rawValue: "forbidden")
    /// 404: no sample of that voice can be made (OpenAI's speech endpoint doesn't speak with it), or it isn't a voice.
    static let callNoSample = Self(rawValue: "call_no_sample")
    /// 404: that voice's sample isn't made yet, and the request wasn't signed to make it (a look-ahead). Not a 401, which
    /// would have the client drop its cached reads of the Mac each time.
    static let callNotMade = Self(rawValue: "call_not_made")
}

/// Why OpenAI refused a key, in `call_key_invalid`'s `details.reason`: each has its own fix.
public enum CallKeyProblem: String, Sendable, CaseIterable {
    /// Not a key OpenAI knows: mistyped, cut short, or revoked.
    case wrong
    /// A real key on an account with no credit, or no billing set up.
    case credit
    /// A restricted key not allowed to use the audio models.
    case permission

    /// From a refusal; a Mac older than the reasons, or one it doesn't know, reads as `wrong`.
    public init?(_ error: APIError) {
        guard error.code == .callKeyInvalid else { return nil }
        self = error.details?["reason"].flatMap(Self.init(rawValue:)) ?? .wrong
    }
}

public enum CallSetupRoute {
    /// `GET` → `CallSettings`; `POST` `CallSettingsChange` → `CallSettings`, signed `.callSetup` by the unlock key.
    public static let settings = "/v1/call/settings"
    /// `POST` `CallKey` → `CallSettings`, signed `.callSetup` by the confirm key. The Mac checks the key with OpenAI first.
    /// `DELETE` → `CallSettings`: the key is removed, signed `.callSetup` over `ConfirmMessage.removingCallKey`, by the
    /// confirm key too.
    public static let key = "/v1/call/key"
    /// `GET` → `audio/mpeg` or `audio/mp4` (`CallSampleAudio`): the voice saying one sentence. One already made needs
    /// only the token; making a live one needs the unlock key over `ConfirmMessage.subject(sample:retry:)`, and
    /// `?retry=1` to try one that failed within the hour. The client percent-encodes each path segment; `isVoiceName`
    /// keeps a name from being more than one.
    public static func sample(_ voice: String) -> String { "/v1/call/voices/\(voice)/sample" }
    public static let retryQuery = "retry"

    /// A voice's name as the Mac sends them: lowercase letters, digits, `-` and `_`, never a path of its own.
    public static func isVoiceName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" }
    }

    /// The longest key the Mac takes, in UTF-8 bytes; OpenAI's are well under it.
    public static let longestKey = 512
    /// The Mac checks a key with OpenAI before it saves it: a round trip there.
    public static let keyWaits: Double = 45

    static let canonical: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

/// A built-in voice, as the Mac offers it.
public struct CallVoice: Codable, Hashable, Sendable, Identifiable {
    /// The API's name for it, which is also what the phone shows, capitalised.
    public let name: String
    /// Its language and regional influence as OpenAI lists it ("Australian English"); absent where OpenAI lists none.
    public var accent: String?
    /// The Mac can make a short sample of it (`CallSetupRoute.sample`).
    // swiftlint:disable:next discouraged_optional_boolean -- absent: no sample of this voice can be made
    public var sample: Bool?

    public var id: String { name }

    // swiftlint:disable:next discouraged_optional_boolean -- the initialiser mirrors the optional field
    public init(name: String, accent: String? = nil, sample: Bool? = nil) { self.name = name; self.accent = accent; self.sample = sample }
}

/// `GET /v1/call/settings`, and what every change answers with. Never the key, nor any part of it.
public struct CallSettings: Codable, Hashable, Sendable {
    /// Calls is on at the Mac.
    public var on: Bool
    /// The Mac holds an OpenAI key (the one dictation uses too).
    public var hasKey: Bool
    /// The voice the next call speaks with.
    public var voice: String
    /// Every voice the Mac can call with, the best to start with first.
    public var voices: [CallVoice]
    /// What OpenAI charges for a minute of call, in US dollars.
    public var pricePerMinute: Double?

    public init(on: Bool, hasKey: Bool, voice: String, voices: [CallVoice], pricePerMinute: Double? = nil) {
        self.on = on; self.hasKey = hasKey; self.voice = voice; self.voices = voices; self.pricePerMinute = pricePerMinute
    }

    /// A call can start: calls on and a key to call with.
    public var ready: Bool { on && hasKey }
}

/// `POST /v1/call/settings`: what to change; anything absent stays as it is.
public struct CallSettingsChange: Codable, Hashable, Sendable {
    // swiftlint:disable:next discouraged_optional_boolean -- absent: calls stay on or off as they are
    public var on: Bool?
    /// One of `CallSettings.voices`.
    public var voice: String?

    // swiftlint:disable:next discouraged_optional_boolean -- the initialiser mirrors the optional field
    public init(on: Bool? = nil, voice: String? = nil) { self.on = on; self.voice = voice }
}

/// `POST /v1/call/key`. Its description is redacted, so printing, logging or dumping one never shows the key.
public struct CallKey: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let key: String

    public init(key: String) { self.key = key }

    public var description: String { "CallKey(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    /// A key as it was pasted, trimmed; nil for one the Mac won't take: empty, longer than `CallSetupRoute.longestKey`, or
    /// with a space, a control or a format character inside.
    public static func cleaned(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= CallSetupRoute.longestKey else { return nil }
        let odd = trimmed.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar) || [.control, .format].contains(scalar.properties.generalCategory)
        }
        return odd ? nil : trimmed
    }
}

/// What a sample is: MP3 from OpenAI's speech endpoint, or AAC in MP4 the Mac encoded from a live voice's own audio.
public enum CallSampleAudio {
    /// An MP4 file says `ftyp` four bytes in; MP3 never does.
    public static func isMP4(_ audio: Data) -> Bool {
        audio.count >= 8 && audio.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8)
    }

    public static func contentType(_ audio: Data) -> String { isMP4(audio) ? "audio/mp4" : "audio/mpeg" }
    public static func fileExtension(_ audio: Data) -> String { isMP4(audio) ? "m4a" : "mp3" }
}
