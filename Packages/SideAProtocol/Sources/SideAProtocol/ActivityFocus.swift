#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation

public extension Capability {
    /// From a phone's `hello`: its Live Activity draws `ActivityContentState.focus` (the session that matters most, its
    /// timer, a finished turn with Reply). A phone without it gets the counts alone.
    static let activityFocus = Self(rawValue: "activity.focus")
}

/// What the focused session is doing. A phase that changes what a phone shows needs a new relay feature word, since a
/// relay that answers `activity.focus` takes only these two.
public struct ActivityPhase: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Its turn runs; `focusSince` is when it started.
    public static let working = Self(rawValue: "working")
    /// Its turn finished and waits for a reply; `focusSince` is when it finished.
    public static let done = Self(rawValue: "done")
}

/// The name a Live Activity gives a session: `base64url(HMAC-SHA256(K, sessionID)[0..<12])`, 16 characters, where
/// `K = HKDF-SHA256(pushKey, salt: none, info: "SideA activity focus v1", 32 bytes)`, a key of its own beside the one that
/// seals notifications. Keyed per phone, so Apple and the relay can't tell which session it is, nor match it to another
/// phone's or to a collapse id. It is the same for a session on one phone for as long as the pairing lasts, so updates
/// about one session can be told apart from another's, and their timing seen.
public enum ActivityFocusTag {
    static let info = Data("SideA activity focus v1".utf8)

    /// Derives the tag key once, for naming many sessions.
    public static func maker(_ key: PushKey) -> @Sendable (SessionKey) -> String {
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: key.key, info: info, outputByteCount: 32)
        return { session in
            Data(Data(HMAC<SHA256>.authenticationCode(for: Data(session.utf8), using: derived)).prefix(12)).base64URL
        }
    }

    public static func make(session: SessionKey, key: PushKey) -> String { maker(key)(session) }
}

public extension ActivityContentState {
    /// What a phone without `activity.focus`, or a relay that doesn't take it, is sent.
    var withoutFocus: ActivityContentState {
        var state = self
        state.focus = nil; state.focusPhase = nil; state.focusSince = nil
        return state
    }
}
