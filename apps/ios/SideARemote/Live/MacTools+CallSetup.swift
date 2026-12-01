import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// Setting calls up from the phone (capability `call.setup`). Turning calls off or picking the voice is signed by the
/// unlock key; turning them on, a new OpenAI key and removing it, by the confirm key alone, after a Face ID that says what
/// it does and where.
extension MacTools {
    /// What the session's Call button does on this Mac.
    var callEntry: CallEntry { CallEntry(capabilities) }

    func callSettings() async throws -> CallSettings {
        let client = try await client()
        return try await client.reaching { try await client.callSettings() }
    }

    func changeCallSettings(_ change: CallSettingsChange, on mac: String) async throws -> CallSettings {
        let live = try connection()
        guard !needsKeys else { throw ToolError.pairAgain }
        let subject = try ConfirmMessage.subject(callSettings: change)
        let confirm: String?
        if change.on == true {
            confirm = await live.signAfresh(.callSetup, subject, "Turn on calls to \(mac), billed to its OpenAI key")
            guard confirm != nil else { throw ToolError.cancelled }
        } else {
            confirm = await live.sign(.unlock, .callSetup, subject, "Change calls")
            guard confirm != nil else { throw ToolError.locked }
        }
        let key = UUID().uuidString.lowercased()
        return try await signed {
            let client = try await client()
            return try await client.reaching { try await client.changeCallSettings(change, confirm: confirm, idempotencyKey: key) }
        }
    }

    /// The key goes once, over the paired connection's pinned TLS, and the phone keeps nothing of it: the caller clears its
    /// field whatever the answer.
    func sendCallKey(_ key: String, to mac: String) async throws -> CallSettings {
        let live = try connection()
        guard !needsKeys else { throw ToolError.pairAgain }
        let body = CallKey(key: key)
        guard let confirm = await live.signAfresh(.callSetup, ConfirmMessage.subject(callKey: body), "Send this OpenAI key to \(mac)") else {
            throw ToolError.cancelled
        }
        let idempotency = UUID().uuidString.lowercased()
        return try await signed {
            let client = try await client()
            return try await client.reaching { try await client.sendCallKey(body, confirm: confirm, idempotencyKey: idempotency) }
        }
    }

    func removeCallKey(from mac: String) async throws -> CallSettings {
        let live = try connection()
        guard !needsKeys else { throw ToolError.pairAgain }
        guard let confirm = await live.signAfresh(.callSetup, ConfirmMessage.removingCallKey, "Remove the OpenAI key from \(mac)") else {
            throw ToolError.cancelled
        }
        let idempotency = UUID().uuidString.lowercased()
        return try await signed {
            let client = try await client()
            return try await client.reaching { try await client.removeCallKey(confirm: confirm, idempotencyKey: idempotency) }
        }
    }

    /// Making a sample spends the user's credit, so it is signed by the unlock key; one the Mac has made needs nothing.
    /// Paired before keys, the request goes unsigned and brings only one already made.
    func voiceSample(_ voice: String, ask: CallSampleAsk) async throws -> Data {
        let live = try connection()
        var confirm: String?
        if ask != .ifMade, !needsKeys {
            confirm = await live.sign(.unlock, .callSetup, ConfirmMessage.subject(sample: voice, retry: ask == .retry), "Hear a voice")
        }
        let client = try await client()
        return try await client.reaching { try await client.voiceSample(voice, confirm: confirm, retry: ask == .retry) }
    }

    /// What the Mac offers changes with calls on or off, and only a hello says so. Taken here at once, so the call setup
    /// was opened for can start as soon as setup closes.
    func rereadHello() async {
        guard let live = try? connection() else { return }
        do {
            let hello = try await live.engine.refreshHello()
            if hello.paired == true { take(hello.capabilities) }
        } catch {
            RemoteLog.log(.sync, "hello not read again after a call setting changed: \(MacTools.message(error))")
        }
    }
}

extension MacTools {
    /// The demo's Calls switch: what its Mac offers follows it, as a real Mac's hello does.
    func showDemoCalls(_ on: Bool) {
        guard isDemo else { return }
        take(on ? capabilities.union([.call, .callHandsFree]) : capabilities.subtracting([.call, .callHandsFree]))
    }
}

/// The session's Call button: hidden on a Mac that can't call; on one that can be set up for calls but isn't, it opens
/// setup; on one that is set up, it calls.
enum CallEntry: Equatable {
    case hidden, setUp, call

    /// A Mac with calls but not setup from the phone (0.5.66 and before) calls as it always has, and has no setup here.
    init(_ capabilities: Set<Capability>) {
        if capabilities.contains(.call) { self = .call } else if capabilities.contains(.callSetup) { self = .setUp } else { self = .hidden }
    }

    var shown: Bool { self != .hidden }
}

extension MacTools {
    /// Settings' Calls, and setup itself: only a Mac that takes call settings from the phone.
    var setsUpCalls: Bool { can(.callSetup) }
}
