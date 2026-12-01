import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import WebKit

/// Why a call broke, other than a hang-up or the host's own word: what the end screen says and what to do about it, and
/// for the logs where it stopped (`stage`) and a short code. Never words said, an offer, a title or a device's name.
nonisolated struct CallTrouble: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// Another app, or a phone call, has the microphone.
        case microphoneBusy
        /// WebKit couldn't open the microphone for the call's page.
        case microphoneFailed
        /// The call's page couldn't load, isn't a secure context, has no WebRTC, or couldn't make its offer.
        case audioFailed
        /// A step that never finished: which one is `stage`.
        case timedOut
        /// The host couldn't be reached to start it.
        case unreachable
        /// Calls are off on the host, or it holds no OpenAI key.
        case callsOff
        /// The host is on a call already.
        case busy
        case keyRefused
        /// The host couldn't reach OpenAI.
        case openAIUnreachable
        /// OpenAI answered the host but couldn't set the call up, in its words.
        case provider(String)
        /// This hour's call minutes are used up.
        case limited
        /// The host refused, in its words.
        case refused(String)
        /// No signature: the app is locked, or its key wouldn't sign.
        case locked
        case pairAgain
        /// The audio didn't connect after the host answered.
        case connectFailed
        /// The page's process went away.
        case audioStopped
        /// The microphone's track ended.
        case microphoneStopped
    }

    let kind: Kind
    let stage: CallStartStage
    /// For the logs only, never shown.
    var code: String?

    init(_ kind: Kind, at stage: CallStartStage, code: String? = nil) {
        self.kind = kind; self.stage = stage; self.code = code
    }

    /// What the end screen says, and whether calling again is the way forward.
    @MainActor func shown(_ host: HostOS) -> (title: String, detail: String?, again: Bool) {
        let device = ThisDevice.kind
        switch kind {
        case .microphoneBusy: return ("Microphone In Use", "Another app or a phone call is using the microphone.", true)
        case .microphoneFailed: return ("Call Failed", "The microphone couldn't start for the call.", true)
        case .audioFailed: return ("Call Failed", "This \(device) couldn't start the call's audio.", true)
        case .timedOut:
            switch stage {
            case .host, .sign: return ("Call Timed Out", "Your \(host.noun) didn't answer in time.", true)
            case .connect: return ("Call Timed Out", "The call's audio couldn't connect. Check this \(device)'s internet connection.", true)
            default: return ("Call Timed Out", "The microphone didn't start in time.", true)
            }
        case .unreachable: return ("Can't Reach Your \(host.titleNoun)", "Check that Side A is open on \(host.your()) and Remote is on.", true)
        case .callsOff: return ("Calls Are Off", "Turn on Calls and add an OpenAI key in Side A's Settings on \(host.your()).", false)
        case .busy: return ("Already on a Call", "Your \(host.noun) is on another call. End it, then call again.", true)
        case .keyRefused: return ("OpenAI Refused the Key", "Check the OpenAI key in Side A's Settings on \(host.your()).", false)
        case .openAIUnreachable: return ("Couldn't Reach OpenAI", "Your \(host.noun) couldn't reach OpenAI. Check its internet connection.", true)
        case .provider(let words): return ("OpenAI Couldn't Start the Call", words.isEmpty ? nil : words, true)
        case .limited: return ("Call Minutes Used Up", "This hour's call minutes are used up. Try again later.", false)
        case .refused(let words): return ("Your \(host.titleNoun) Refused the Call", words.isEmpty ? nil : words, true)
        case .locked: return ("Call Failed", "Unlock your \(device), then call again.", true)
        case .pairAgain: return ("Pair Again to Call", "Pair this \(device) with \(host.your()) again to call from it.", false)
        case .connectFailed: return ("Call Failed", "The call's audio couldn't connect. Check this \(device)'s internet connection.", true)
        case .audioStopped: return ("Call Dropped", "The call's audio stopped on this \(device).", true)
        case .microphoneStopped: return ("Call Dropped", "The microphone stopped.", true)
        }
    }

    /// The kind's own name, the log's code when nothing more precise is known.
    var name: String {
        switch kind {
        case .microphoneBusy: "microphone_busy"
        case .microphoneFailed: "microphone_failed"
        case .audioFailed: "audio_failed"
        case .timedOut: "timed_out"
        case .unreachable: "unreachable"
        case .callsOff: "call_off"
        case .busy: "call_busy"
        case .keyRefused: "call_key_refused"
        case .openAIUnreachable: "call_unreachable"
        case .provider: "call_failed"
        case .limited: "call_limited"
        case .refused: "refused"
        case .locked: "locked"
        case .pairAgain: "pair_again"
        case .connectFailed: "connect_failed"
        case .audioStopped: "audio_stopped"
        case .microphoneStopped: "microphone_stopped"
        }
    }
}

// MARK: Where it came from

@MainActor extension CallTrouble {
    /// The page's `sideA.offer()` came back without an offer: `step` is where it was, `name` the DOMException's name.
    /// A refused microphone is the system's switch when that is off, and WebKit's own refusal otherwise.
    static func page(step: String?, name: String?, microphoneAllowed: Bool) -> CallEnd {
        let name = name ?? "Error"
        switch step {
        case "microphone":
            switch name {
            case "NotAllowedError", "SecurityError": return microphoneAllowed ? .trouble(Self(.microphoneFailed, at: .microphone, code: name)) : .microphone
            // Another app, a phone call, or the hardware holds it.
            case "NotReadableError", "AbortError": return .trouble(Self(.microphoneBusy, at: .microphone, code: name))
            default: return .trouble(Self(.microphoneFailed, at: .microphone, code: name))
            }
        case "page": return .trouble(Self(.audioFailed, at: .page, code: name))
        default: return .trouble(Self(.audioFailed, at: .offer, code: name))
        }
    }

    /// Why the host's start route didn't answer with a call, or why it couldn't be asked. Nil for a cancellation.
    static func host(_ error: Error) -> Self? {
        switch error {
        case is CancellationError: return nil
        case let failure as RemoteFailure:
            let code = failure.error.code
            let words = failure.error.message
            if failure.error.pairAgain { return Self(.pairAgain, at: .sign, code: code.rawValue) }
            let kind: Kind = switch code {
            case .callOff: .callsOff
            case .callBusy: .busy
            case .callKeyRefused: .keyRefused
            case .callUnreachable: .openAIUnreachable
            case .callFailed: .provider(words)
            case .callLimited: .limited
            default: .refused(words)
            }
            return Self(kind, at: .host, code: code.rawValue)
        case ToolError.locked: return Self(.locked, at: .sign, code: "locked")
        case ToolError.pairAgain: return Self(.pairAgain, at: .sign, code: "pair_again")
        case let error as ToolError: return Self(.refused(MacTools.message(error)), at: .sign, code: "\(error)")
        case let error as URLError where error.code == .timedOut: return Self(.timedOut, at: .host, code: Self.code(error))
        default: return Self(.unreachable, at: .host, code: Self.code(error))
        }
    }

    /// The error's type and number, never its words.
    static func code(_ error: Error) -> String {
        if let error = error as? URLError { return "URLError \(error.code.rawValue)" }
        if let error = error as? WKError { return "WKError \(error.code.rawValue)" }
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }
}

// MARK: For the logs

extension CallEnd {
    /// Where a call that ended for a reason of its own stopped, for this phone's log and the host's. Nil for a hang-up, the
    /// app leaving the foreground, and an end the host gave a reason for, which it logs itself.
    func failure(connected: Bool) -> CallStartFailure? {
        switch self {
        case .hungUp, .left, .closed: nil
        case .microphone: CallStartFailure(stage: .microphone, code: "denied")
        case .dropped: CallStartFailure(stage: connected ? .live : .connect, code: "connection_failed")
        case .failed: CallStartFailure(stage: connected ? .live : .offer, code: "failed")
        case .trouble(let trouble): CallStartFailure(stage: connected && trouble.stage != .live ? .live : trouble.stage, code: trouble.code ?? trouble.name)
        }
    }
}
