import Foundation
import SideACore
import SideAProtocol

/// Setting calls up from the phone (capability `call.setup`). Reading the settings and a voice's sample needs only the
/// pairing; changing them, the unlock key; a new OpenAI key, or removing it, the confirm key alone, after a Face ID of its
/// own, over that very key or over the removal. The key is never in an answer: every route answers with `CallSettings`, which says only whether there is one.
extension RemoteRoutes {
    static let callSetupRoutes: [Route] = [
        Route("GET", "v1/call/settings", readCallSettings),
        Route("POST", "v1/call/settings", changeCallSettings),
        Route("POST", "v1/call/key", setCallKey),
        Route("DELETE", "v1/call/key", removeCallKey),
        Route("GET", "v1/call/voices/{voice}/sample", voiceSample),
    ]

    /// A linked computer's confirm key is software, with no Face ID behind it: the key is a phone's to set or remove.
    static let phoneOnly = RemoteServer.error(403, .forbidden, "Only a paired phone can change the OpenAI key.")
    static let phoneTurnsOn = RemoteServer.error(403, .forbidden, "Only a paired phone can turn calls on.")

    @Sendable static func readCallSettings(_ context: Context) async -> HTTPResponse {
        await onMain(context) { _ in json(200, context.controller.callSetup.settings(context.controller.calls)) }
    }

    @Sendable static func changeCallSettings(_ context: Context) async -> HTTPResponse {
        guard let change = context.body(CallSettingsChange.self) else { return badJSON }
        if let voice = change.voice, !LiveCall.voices.contains(voice) {
            return RemoteServer.error(400, .badRequest, "That isn't a voice this Mac knows.")
        }
        guard let subject = try? ConfirmMessage.subject(callSettings: change) else { return badJSON }
        // Turning calls on lets this Mac's key be spent from a phone: the owner's opt-in, so Face ID, as on the Mac it is a
        // deliberate switch. Off and the voice stay with the unlock key.
        let needs: ConfirmProof = change.on == true ? .biometric : .unlock
        // A linked computer's confirm key is software, not Face ID: it can't stand in for the owner's opt-in.
        if change.on == true, await MainActor.run(body: { isComputer(context) }) { return phoneTurnsOn }
        if let refused = await refusal(context, .callSetup, subject: subject, needs: needs) { return refused }
        return await onMain(context) { _ in
            switch context.controller.callSetup.change(change, calls: context.controller.calls, device: context.device) {
            case .success(let settings): json(200, settings)
            case .failure(let failure): failure.response
            }
        }
    }

    /// The key as the phone signed it is the key saved, trimmed of nothing: a key with spaces or hidden characters in it
    /// is refused rather than cleaned into one the user didn't sign.
    @Sendable static func setCallKey(_ context: Context) async -> HTTPResponse {
        guard let body = context.body(CallKey.self) else { return badJSON }
        guard CallKey.cleaned(body.key) == body.key else { return RemoteServer.error(400, .badRequest, "That isn't an OpenAI key.") }
        if await MainActor.run(body: { isComputer(context) }) { return phoneOnly }
        if let refused = await refusal(context, .callSetup, subject: ConfirmMessage.subject(callKey: body), needs: .biometric) { return refused }
        return await onMainAsync(context) { _ in
            let controller = context.controller, device = context.device
            let result = await controller.callSetup.setKey(body.key, calls: controller.calls, device: device,
                                                           stillPaired: { controller.devices.devices.contains { $0.id == device } })
            switch result {
            case .success(let settings): return json(200, settings)
            case .failure(let failure): return failure.response
            }
        }
    }

    /// By the confirm key, as setting one is: removing it stops Dictation and calls alike.
    @Sendable static func removeCallKey(_ context: Context) async -> HTTPResponse {
        if await MainActor.run(body: { isComputer(context) }) { return phoneOnly }
        if let refused = await refusal(context, .callSetup, subject: ConfirmMessage.removingCallKey, needs: .biometric) { return refused }
        return await onMain(context) { _ in json(200, context.controller.callSetup.removeKey(calls: context.controller.calls, device: context.device)) }
    }

    /// One already made needs only the token. Making a live one spends the user's Live minutes, so it needs the unlock
    /// key over this voice (and `retry` for one that failed within the hour). Unsigned, one not made yet is 404
    /// `call_not_made`; signed wrongly, the signature's own refusal.
    @Sendable static func voiceSample(_ context: Context) async -> HTTPResponse {
        let voice = context.params["voice"] ?? ""
        let retry = context.request.query[CallSetupRoute.retryQuery] == "1"
        let refused = await refusal(context, .callSetup, subject: ConfirmMessage.subject(sample: voice, retry: retry), needs: .unlock)
        let ask: CallSamples.Ask = refused != nil ? .ifMade : retry ? .retry : .make
        return await onMainAsync(context) { _ in
            let controller = context.controller
            switch await controller.callSetup.sample(voice, ask: ask, callOn: controller.calls.current != nil) {
            case .success(let audio):
                return HTTPResponse(status: 200, headers: HTTPHeaders([("Content-Type", CallSampleAudio.contentType(audio)),
                                                                            ("Cache-Control", "private, max-age=86400")]), body: audio)
            case .failure(.unsigned):
                let signed = context.request.headers[ConfirmSignature.header] != nil
                return signed ? refused ?? CallSetup.Failure.unsigned.response : CallSetup.Failure.unsigned.response
            case .failure(let failure): return failure.response
            }
        }
    }
}

extension RemoteController {
    /// Kept beside the controller, whose body is at its length limit, and made the first time a route asks.
    var callSetup: CallSetup {
        get { CallSetup.kept(for: self) }
        set { CallSetup.keep(newValue, for: self) }
    }
}

extension CallSetup {
    private struct Kept {
        weak var controller: RemoteController?
        let setup: CallSetup
    }

    private static var kept: [ObjectIdentifier: Kept] = [:]

    static func kept(for controller: RemoteController) -> CallSetup {
        // A controller gone and another made at its address must not inherit its setup.
        if let kept = kept[ObjectIdentifier(controller)], kept.controller === controller { return kept.setup }
        let setup = forApp(controller)
        keep(setup, for: controller)
        return setup
    }

    static func keep(_ setup: CallSetup, for controller: RemoteController) {
        kept = kept.filter { $0.value.controller != nil }
        kept[ObjectIdentifier(controller)] = Kept(controller: controller, setup: setup)
    }
}
