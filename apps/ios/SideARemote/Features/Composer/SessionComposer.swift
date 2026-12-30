import SideAProtocol
import SideARemoteKit
import SwiftUI

struct SessionComposer: View {
    let sessionID: SessionKey
    @Binding var focused: Bool
    var showsFollow = false
    var follow: FollowBadge = .none
    var onFollow: () -> Void = {}
    var lastTitle: String?
    var lastSession: RemoteSession?
    @Binding var replaced: HostedSession?
    var onNote: (() -> Void)?
    var choosingModel: Binding<Bool>?
    var onQuickCommands: (() -> Void)?
    var onSent: () -> Void = {}

    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions: SessionActions?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bringingBack = false
    @State private var confirmingHandoff = false
    @State private var handoffKey = SendKey<HandoffAttempt>()
    @AppStorage(PrefKey.openOnMac) private var openOnMac = true

    private var session: RemoteSession? { model.sessions.session(sessionID) }
    private var openRequests: [RemoteRequest] { session?.openRequests.compactMap(model.requests.request) ?? [] }
    private var approval: RemoteRequest? { openRequests.first { !$0.isQuestion && $0.answers.contains(.deny) } }
    /// Typed text can stand in for one question's answer, never for several at once.
    private var question: (request: RemoteRequest, asked: IslandQuestion)? {
        guard let request = openRequests.first(where: \.isQuestion), case .question(let questions) = request.action, questions.count == 1 else { return nil }
        return (request, questions[0])
    }
    private var answering: Bool { question != nil || approval != nil }
    private var draft: String { model.transcripts.drafts[sessionID] ?? "" }
    private var handingOff: Bool { model.handoffs.sending(sessionID) }
    private var draftBinding: Binding<String> {
        Binding { model.transcripts.drafts[sessionID] ?? "" } set: { model.transcripts.drafts[sessionID] = $0 }
    }

    var body: some View {
        let offered = model.deliveries(sessionID)
        let handsOff = model.handoffs[sessionID] != nil && session != nil || answering
        Composer(text: draftBinding, placeholder: placeholder, canInterrupt: canInterrupt, showsFollow: showsFollow, follow: follow,
                 focused: $focused, onSend: { send(as: model.sendsAs(sessionID)) }, onInterrupt: { model.interrupt(sessionID) },
                 onFollow: onFollow, session: session, steers: Steer.available(for: session).filter { onNote != nil || $0 != .note },
                 onSteer: { model.steer($0, sessionID) { onNote?() } }, disabledReason: disabledReason,
                 unsent: model.transcripts.unsent[sessionID], unsentLine: unsentLine, onUnsent: act,
                 notice: model.transcripts.notices[sessionID] ?? standingNotice,
                 deliveries: handsOff ? [] : offered, delivery: handsOff ? nil : model.delivery(sessionID),
                 onDeliver: { send(as: $0) },
                 dropped: dropped == nil ? nil : session?.flag?.text, onRetryDropped: retryDropped, choosingModel: choosingModel,
                 onQuickCommands: onQuickCommands)
            .onChange(of: offered.isEmpty) { _, none in if none { model.deliveryChoices.clear(sessionID) } }
            .onChange(of: session == nil) { _, ended in if ended { model.handoffs.move(sessionID, .sessionGone) } }
            .confirmationDialog("\(session?.agent.title ?? "It") is still working. Stop it and hand off?", isPresented: $confirmingHandoff,
                                titleVisibility: .visible) {
                Button("Stop and Hand Off", role: .destructive) { send(confirmed: true) }
                Button("Cancel", role: .cancel) {}
            }
            .pillClearance()
    }

    private var placeholder: String {
        if let draft = model.handoffs[sessionID], session != nil { return "Message for \(draft.agent.title)…" }
        guard let session else { return resumable ? "Reply to resume it…" : "Reply…" }
        if question != nil { return "Or type your own answer…" }
        if approval != nil { return "Reply to deny and redirect…" }
        // Through the inbox or a Stop hook, Claude reads it as a note, never as the user's own consent.
        if model.arrivesAsNote(sessionID) { return "Reply · arrives as a note" }
        if model.needsContinue(sessionID) { return "Reply · picks it up in Side A" }
        switch SessionPhase(session) {
        case .working: return model.sendsAs(sessionID)?.placeholder ?? "Message…"
        case .needsYou: return "Message…"
        default: return "Reply…"
        }
    }

    private var standingNotice: String? {
        if handingOff, let draft = model.handoffs[sessionID] { return "Handing off to \(draft.agent.title) on \(model.mac.name)…" }
        if bringingBack { return session == nil ? "Resuming it on \(model.mac.name)…" : "Moving it into Side A on \(model.mac.name)…" }
        return nil
    }

    private var resumable: Bool {
        session == nil && model.tools.can(.hosted) && lastSession?.conversationID != nil && lastSession?.cwd != nil
    }

    private var dropped: String? { model.droppedReply(sessionID)?.text }

    private func retryDropped() {
        withAnimation(Motion.smooth(reduceMotion)) { model.retryDropped(sessionID) }
    }

    private var canInterrupt: Bool {
        guard let session else { return false }
        return SessionPhase(session) == .working && session.abilities.contains(.interrupt)
    }

    private var disabledReason: String? {
        if bringingBack { return nil }
        if session == nil, lastTitle != nil, !resumable { return "This session has ended." }
        return session?.status == .unknown ? "\(model.mac.name) can't tell what this session is doing." : nil
    }

    private func send(as delivery: Delivery? = nil, confirmed: Bool = false) {
        guard model.canSend() else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !bringingBack, !handingOff else { return }
        if let handoff = model.handoffs[sessionID], let session { return handOff(session, handoff, text: text, confirmed: confirmed) }
        model.transcripts.drafts[sessionID] = ""
        if let question {
            withAnimation(Motion.smooth(reduceMotion)) {
                model.requests.answer(question.request.id, .answers([QuestionAnswer(question: question.asked.question, picked: [], other: text)]))
            }
            return onSent()
        }
        if let approval { return deny(approval, saying: text) }
        if model.needsContinue(sessionID) { return continueThenSend(text) }
        if session == nil, resumable, let last = lastSession { return resume(last, with: text) }
        withAnimation(Motion.smooth(reduceMotion)) {
            if let delivery { model.send(text, to: sessionID, as: delivery) } else { model.reply(text, to: sessionID) }
            if delivery != .interrupt { _ = model.tools.attachments.take(sessionID, for: model.transcripts.outgoing[sessionID]?.last?.id) }
        }
        onSent()
    }

    private func deny(_ request: RemoteRequest, saying text: String) {
        let answer = RemoteAnswer.deny(message: text)
        func send(_ confirm: String?) {
            withAnimation(Motion.smooth(reduceMotion)) { model.requests.answer(request.id, answer, confirm: confirm) }
            onSent()
        }
        guard request.wordsTakeFaceID else { return send(nil) }
        Task {
            // Not confirmed, or answered elsewhere meanwhile: the words go back in the field.
            if case .granted(let confirm) = await FaceIDAllow.ask(for: request, answer, on: model), model.requests.request(request.id) != nil {
                return send(confirm)
            }
            let typed = draft
            model.transcripts.drafts[sessionID] = typed.isEmpty ? text : NotificationDrafts.joined(text, typed)
        }
    }

    private var unsentLine: UnsentLine? {
        guard let unsent = model.transcripts.unsent[sessionID] else { return nil }
        let known = session ?? lastSession
        let now = UnsentLine.Context(listed: session != nil, hosted: session?.hosted != nil,
                                     idle: session.map { [.idle, .finished].contains($0.status) } ?? false,
                                     continues: model.canContinue(sessionID), sendContinues: model.needsContinue(sessionID),
                                     resumes: model.tools.can(.hosted) && known?.conversationID != nil && known?.cwd != nil,
                                     terminal: actions != nil && model.tools.can(.terminal) ? session?.hosted : nil, mac: model.mac.name)
        return UnsentLine.decide(reason: unsent.reason, refusal: unsent.refusal, now)
    }

    /// The Not-sent line's action, as `UnsentLine` named it for the refusal and the session as it is now.
    private func act(_ action: UnsentLine.Action) {
        guard let unsent = model.transcripts.unsent[sessionID], !bringingBack else { return }
        switch action {
        case .retry: model.retryUnsent(sessionID)
        case .continueOnPhone:
            take(unsent)
            continueThenSend(unsent.text)
        case .resume:
            guard let last = session ?? lastSession else { return }
            take(unsent)
            resume(last, with: unsent.text)
        case .openTerminal(let name): actions?.on(model).openTerminal(name)
        }
    }

    /// Its words go on another way, so nothing is left to offer them again as unsent.
    private func take(_ unsent: TranscriptStore.Unsent) {
        model.letGoUnsent(sessionID)
    }

    /// The reply goes only once the Mac answers the move, so a move that times out here sends nothing: its words stay
    /// unsent, and their Retry finds the session moved (hosted under the same key) or still where it was.
    private func continueThenSend(_ text: String) {
        let turn = model.transcripts.send(text, to: sessionID)
        bringingBack = true
        Task {
            defer { bringingBack = false }
            do {
                let hosted = try await model.tools.continueOnPhone(sessionID)
                model.transcripts.discard(turn.id, in: sessionID)
                model.transcripts.wait(text, for: hosted.name, at: turn.at)
                if openOnMac, model.tools.can(.hostedShow) { try? await model.tools.showOnMac(hosted.name) }
                replaced = hosted
            } catch {
                notSent(text, turn: turn.id, error)
            }
        }
    }

    private func notSent(_ text: String, turn: String, _ error: any Error) {
        let refusal = ReplyRefusal(thrown: error)
        let message = MacTools.message(error)
        let reason = refusal?.said(message) ?? message
        guard !model.transcripts.fail(turn, in: sessionID, reason: reason, item: nil, refusal: refusal) else { return }
        model.transcripts.unsent[sessionID] = TranscriptStore.Unsent(text: text, reason: reason, item: nil, refusal: refusal)
        model.transcripts.restore(text, in: sessionID)
    }

    private func handOff(_ session: RemoteSession, _ draft: HandoffDraft, text: String, confirmed: Bool) {
        if !session.openRequests.isEmpty {
            return model.transcripts.notice("Answer or deny \(session.agent.title)'s open request first.", in: sessionID)
        }
        let tray = model.tools.attachments
        var photos: [String] = []
        if !tray.items(sessionID).isEmpty {
            guard model.tools.can(.restartAgentImages) else {
                return model.transcripts.notice("Photos can't go with a handoff. Remove them to hand off, or send them to \(session.agent.title) first.",
                                                in: sessionID)
            }
            switch tray.gate(sessionID) {
            case .uploading: return model.transcripts.notice("A photo is still uploading. Hand off once it's done.", in: sessionID)
            case .failed: return model.transcripts.notice("A photo didn't upload. Retry it or remove it.", in: sessionID)
            case .ready(let ids): photos = ids
            }
        }
        if session.status == .waiting {
            return model.transcripts.notice("\(session.agent.title) is waiting on you in its terminal. Answer it there first.", in: sessionID)
        }
        guard model.mac.shown == .live, model.tools.isLive else {
            return model.transcripts.notice("\(model.mac.name) isn't connected, so nothing was handed off. Send again once it's back.", in: sessionID)
        }
        if SessionPhase(session) == .working, !confirmed { confirmingHandoff = true; return }
        model.transcripts.notice(nil, in: sessionID)
        model.handoffs.move(sessionID, .send(message: text))
        let key = handoffKey.sending(HandoffAttempt(draft: draft, message: text, photos: photos))
        Task {
            do {
                let hosted = try await model.tools.handOff(session, draft: draft, message: text, photos: photos, key: key)
                handoffKey.answered()
                // Gone with the send; a failure above never reaches this, so the tray keeps them.
                _ = tray.take(sessionID)
                if let link = hosted.handoffFrom { model.handoffs.started(hosted.name, from: link) }
                if model.transcripts.drafts[sessionID]?.trimmingCharacters(in: .whitespacesAndNewlines) == text { model.transcripts.drafts[sessionID] = "" }
                model.handoffs.move(sessionID, .started(name: hosted.name))
                onSent()
                replaced = hosted
            } catch let failure as RemoteFailure {
                handoffKey.answered()
                model.handoffs.move(sessionID, .notStarted)
                if failure.error.details?["reason"] == "unknown_upload" {
                    tray.reupload(sessionID)
                    return model.transcripts.notice("A photo went up again. Hand off once it's done.", in: sessionID)
                }
                model.transcripts.notice(failure.error.code == .outcomeUnknown
                    ? "This may or may not have reached \(model.mac.name). Check Sessions before sending again." : MacTools.message(failure),
                    in: sessionID)
            } catch {
                model.handoffs.move(sessionID, .notStarted)
                model.transcripts.notice(MacTools.message(error), in: sessionID)
            }
        }
    }

    private func resume(_ last: RemoteSession, with text: String) {
        guard let conversation = last.conversationID, let cwd = last.cwd else { return }
        let turn = model.transcripts.send(text, to: sessionID)
        bringingBack = true
        let start = StartHosted(cwd: cwd, agent: last.agent, prompt: text, resume: conversation,
                                providerID: last.providerID, openOnMac: openOnMac && model.tools.can(.hostedShow) ? true : nil)
        Task {
            defer { bringingBack = false }
            do {
                let hosted = try await model.tools.start(start, key: UUID().uuidString.lowercased())
                model.transcripts.discard(turn.id, in: sessionID)
                model.transcripts.started(hosted.name, prompt: text, at: turn.at)
                replaced = hosted
            } catch {
                notSent(text, turn: turn.id, error)
            }
        }
    }
}

struct ComposerSheet: View {
    let sessionID: SessionKey
    var delivery: Delivery?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focused = false
    @State private var started: HostedSession?
    @State private var following: HostedSession?
    @State private var reviewingHandoff = false
    @State private var attachHeld = false
    @State private var detent = PresentationDetent.medium
    @State private var choosingModel = false
    @State private var lastTitle: String?
    @State private var lastSession: RemoteSession?

    private var session: RemoteSession? { model.sessions.session(sessionID) }

    var body: some View {
        NavigationStack {
            Group {
                if let following {
                    StartingSessionView(started: following, giveBackTo: sessionID)
                } else {
                    reply
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            .onChange(of: started) { _, started in
                guard let started else { return }
                if model.handoffs.handedOff(sessionID) == started.name {
                    following = started
                    detent = .large
                } else {
                    dismiss()
                }
            }
            .onChange(of: model.handoffs[sessionID] != nil) { _, back in if back, following != nil { following = nil } }
            .sheet(isPresented: $reviewingHandoff) {
                if let session, let draft = model.handoffs[session.id] {
                    RestartSheet(session: session, review: draft, message: model.transcripts.drafts[sessionID] ?? "") { _ in }
                }
            }
            .liveModelSheet(isPresented: $choosingModel, session: session)
            // Kept once it ends, so the field says so and Send resumes it rather than answering 404 every time.
            .onChange(of: session?.title, initial: true) { _, title in if let title { lastTitle = title } }
            .onChange(of: session, initial: true) { _, session in if let session { lastSession = session } }
            .sessionActions()
            .task {
                if let delivery, model.deliveries(sessionID).contains(delivery) { model.chooseDelivery(delivery, for: sessionID) }
                focused = true
            }
        }
        .environment(\.attachHeld, $attachHeld)
        .interactiveDismissDisabled(attachHeld)
        .presentationDetents(attachHeld ? [detent] : [.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
    }

    private var reply: some View {
        ScrollView {
            if let reply = model.sessions.extras[sessionID]?.lastReply {
                Text(reply)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Space.m)
            }
        }
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: Space.xs) {
                SessionComposer(sessionID: sessionID, focused: $focused, lastTitle: lastTitle, lastSession: lastSession, replaced: $started,
                                choosingModel: $choosingModel, onSent: { if model.handoffs.handedOff(sessionID) == nil { dismiss() } })
                if let session, let draft = model.handoffs[session.id] {
                    HandoffPendingLine(session: session, draft: draft) { reviewingHandoff = true }
                        .transition(.opacity)
                }
            }
            .animation(Motion.smooth(reduceMotion), value: model.handoffs[sessionID])
        }
        .navigationTitle(session.map { model.tools.title(for: $0) } ?? lastTitle ?? "Reply")
        .navigationBarTitleDisplayMode(.inline)
    }
}
