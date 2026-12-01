import Foundation
import SideAProtocol

/// Setting calls up from the phone (capability `call.setup`).
extension RemoteClient {
    /// 200 `CallSettings`.
    public func callSettings() async throws -> CallSettings { try await get(CallSetupRoute.settings) }

    /// `confirm` signs `ConfirmPurpose.callSetup` with the unlock key over `ConfirmMessage.subject(callSettings:)`. 409
    /// `call_no_key` for turning calls on without a key.
    public func changeCallSettings(_ change: CallSettingsChange, confirm: String?,
                                   idempotencyKey: String = UUID().uuidString.lowercased()) async throws -> CallSettings {
        try await post(CallSetupRoute.settings, json: change, idempotencyKey: idempotencyKey, confirm: confirm)
    }

    /// `confirm` signs `ConfirmPurpose.callSetup` with the confirm key over `ConfirmMessage.subject(callKey:)`. The Mac
    /// checks the key with OpenAI before it saves it: 422 `call_key_invalid`, 502 `call_failed`, 504 `call_unreachable`,
    /// each with nothing saved.
    public func sendCallKey(_ key: CallKey, confirm: String, idempotencyKey: String = UUID().uuidString.lowercased()) async throws -> CallSettings {
        var request = try await request("POST", CallSetupRoute.key, body: try Self.encoder.encode(key), idempotencyKey: idempotencyKey)
        request.setValue(confirm, forHTTPHeaderField: ConfirmSignature.header)
        request.timeoutInterval = CallSetupRoute.keyWaits
        return try JSONDecoder().decode(CallSettings.self, from: try await send(request).0)
    }

    /// `confirm` signs `ConfirmPurpose.callSetup` with the confirm key over `ConfirmMessage.removingCallKey`. Dictation
    /// and calls both stop until a key is added again.
    public func removeCallKey(confirm: String, idempotencyKey: String = UUID().uuidString.lowercased()) async throws -> CallSettings {
        var request = try await request("DELETE", CallSetupRoute.key, idempotencyKey: idempotencyKey)
        request.setValue(confirm, forHTTPHeaderField: ConfirmSignature.header)
        return try JSONDecoder().decode(CallSettings.self, from: try await send(request).0)
    }

    /// The voice saying one sentence, as MP3 or MP4. Without `confirm` only one already made comes back; with the unlock
    /// key's signature over `ConfirmMessage.subject(sample:retry:)` the Mac may make it. 401 `confirm_required` (not made
    /// yet, and unsigned), 404 `call_no_sample`, 409 `call_no_key` or `call_busy` (a call is on), 429 `call_limited`,
    /// 502 `call_key_refused` or `call_failed`, 504 `call_unreachable`.
    public func voiceSample(_ voice: String, confirm: String? = nil, retry: Bool = false) async throws -> Data {
        guard CallSetupRoute.isVoiceName(voice) else {
            throw RemoteFailure(status: 404, error: APIError(code: .callNoSample, message: "That isn't a voice."))
        }
        var request = try await request("GET", CallSetupRoute.sample(voice), query: retry ? [URLQueryItem(name: CallSetupRoute.retryQuery, value: "1")] : [])
        request.timeoutInterval = CallSetupRoute.keyWaits
        if let confirm { request.setValue(confirm, forHTTPHeaderField: ConfirmSignature.header) }
        return try await send(request).0
    }
}
