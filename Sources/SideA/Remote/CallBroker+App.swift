import Foundation
import SideACore
import SideAProtocol

extension CallBroker {
    /// The app's broker: the dictation key, the sessions Remote already shows, and `call.update` to the caller's sockets.
    static func forApp(_ controller: RemoteController) -> CallBroker {
        let sources = Sources(
            key: { [weak controller] in controller?.transcription.credentials()?.key },
            session: { [weak controller] id in controller?.events?.session(id) },
            request: { [weak controller] id in
                controller?.store?.island.pending.first { $0.id.uuidString.lowercased() == id.lowercased() }.map(WireBuilders.request)
            },
            transcript: { [weak controller] id in await transcript(id, controller) },
            sent: sent(controller),
            sending: sending(controller),
            mode: { [weak controller] id in controller?.store.flatMap { SessionCommands(store: $0).permissionMode(id) } ?? .some(nil) },
            claude: { [weak controller] in await ClaudeCallDelegate.forApp(controller?.store) })
        // swiftlint:disable:next user_defaults_standard -- the broker owns the Calls switch
        let broker = CallBroker(defaults: UserDefaults.standard, sources: sources) { [weak controller] update, device in
            guard let data = try? RemoteRoutes.encoder.encode(CallUpdateFrame(at: Date().timeIntervalSince1970, update: update)) else { return }
            controller?.hub?.direct(data, to: device)
        }
        controller.transcription.removed = { [weak broker] in broker?.keyRemoved() }
        broker.grantEnded = ungranting(controller)
        return broker
    }

    /// The reply route's record of the replies it sent (`SentReplies`), as a call's proposals read it.
    static func sent(_ controller: RemoteController) -> @MainActor (SessionKey, String, Double) -> String? {
        { [weak controller] id, text, since in
            guard let store = controller?.store, let conversation = RemoteRoutes.conversation(id, store: store) else { return nil }
            return SentReplies.shared.key(conversation: conversation, text: text, since: since)
        }
    }

    static func sending(_ controller: RemoteController) -> @MainActor (SessionKey, String, Double) -> Bool {
        { [weak controller] id, text, since in
            guard let store = controller?.store, let conversation = RemoteRoutes.conversation(id, store: store) else { return false }
            return SentReplies.shared.sending(conversation: conversation, text: text, since: since)
        }
    }

    /// What a call's grant ending does to the follow-ups it queued.
    static func ungranting(_ controller: RemoteController) -> @MainActor (String) -> Void {
        { [weak controller] callID in controller?.store?.island.ungrant(callID) }
    }

    /// The newest rows of the session's transcript, through the bridge's reader as the transcript route reads them.
    private static func transcript(_ id: SessionKey, _ controller: RemoteController?) async -> [TranscriptMessage] {
        guard let store = controller?.store, let conversation = RemoteRoutes.conversation(id, store: store) else { return [] }
        do {
            let reply = try await store.sessions.remoteReply(["show", "--format", "remote", "--limit", "40", "--max-bytes", String(RemoteRoutes.pageBytes),
                                                              "--", conversation])
            return try RemoteTranscript.page(reply).messages
        } catch {
            return []
        }
    }
}
