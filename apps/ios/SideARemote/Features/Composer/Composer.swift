import PhotosUI
import SideAProtocol
import SideASessionKit
import SwiftUI
import UniformTypeIdentifiers

enum FollowBadge: Equatable {
    /// `working`: scrolled up from a running turn, its line out of sight.
    case none, newMessages(Int), working

    /// What the follow button says beside its arrow.
    var label: String? {
        switch self {
        case .none: nil
        case .newMessages(let count): "\(count) new"
        case .working: "Working"
        }
    }
}

enum Steer: Hashable, CaseIterable {
    case interruptNow, stopBeforeNextStep, note

    var title: String {
        switch self {
        case .interruptNow: "Interrupt Now"
        case .stopBeforeNextStep: "Stop Before Next Step"
        case .note: "Send a Message…"
        }
    }

    var symbol: String {
        switch self {
        case .interruptNow: "stop.fill"
        case .stopBeforeNextStep: "pause.circle"
        case .note: "text.bubble"
        }
    }

    static func available(for session: RemoteSession?) -> [Steer] {
        guard let session, SessionPhase(session) == .working || SessionPhase(session) == .needsYou else { return [] }
        var steers: [Steer] = []
        if (session.hosted != nil || session.abilities.contains(.replyTerminal)) && session.abilities.contains(.interrupt) {
            steers.append(.interruptNow)
        }
        if session.agent == .claude && session.abilities.contains(.interrupt) && session.mail == nil { steers.append(.stopBeforeNextStep) }
        if session.abilities.contains(.note) { steers.append(.note) }
        return steers
    }
}

enum ComposerStatus: Equatable {
    case unsent(TranscriptStore.Unsent)
    case disconnected(ConnectionNotice)
    case reconnectToSave
    case sendsWhenConnected
    case dropped(String)
    case message(String)
    case none

    static func resolve(
        unsent: TranscriptStore.Unsent?,
        disconnected: Bool,
        connectionNotice: ConnectionNotice?,
        editing: Bool,
        hasText: Bool,
        isAway: Bool,
        dropped: String?,
        message: String?
    ) -> ComposerStatus {
        if let unsent { return .unsent(unsent) }
        if disconnected, let connectionNotice { return .disconnected(connectionNotice) }
        if editing && isAway { return .reconnectToSave }
        if !editing && hasText && isAway { return .sendsWhenConnected }
        if let dropped { return .dropped(dropped) }
        if let message { return .message(message) }
        return .none
    }
}

enum ComposerAction: Equatable {
    enum SaveHold: Equatable {
        case offline
        case reconnecting
        case attachment
    }

    case hidden
    case send(symbol: String, label: String, disabled: Bool, briefReconnect: Bool)
    case save(hold: SaveHold?)
    case stop(disabled: Bool)

    static func resolve(
        round: ComposerTrailing.Round?,
        delivery: Delivery?,
        disconnected: Bool,
        isAway: Bool,
        photosHold: Bool
    ) -> ComposerAction {
        switch round {
        case nil:
            return .hidden
        case .stop:
            return .stop(disabled: disconnected)
        case .save:
            // Editing a queued message posts directly via HTTP and is not held in ReplyFlights during reconnect.
            if disconnected { return .save(hold: .offline) }
            if isAway { return .save(hold: .reconnecting) }
            if photosHold { return .save(hold: .attachment) }
            return .save(hold: nil)
        case .send:
            let briefReconnect = !disconnected && isAway
            let symbol = briefReconnect ? SendsWhenConnected.symbol : (delivery?.symbol ?? ComposerTrailing.Round.send.symbol)
            let label = briefReconnect ? SendsWhenConnected.action : (delivery?.title ?? ComposerTrailing.Round.send.accessibilityLabel)
            return .send(symbol: symbol, label: label, disabled: disconnected || photosHold, briefReconnect: briefReconnect)
        }
    }

    var isDisabled: Bool {
        switch self {
        case .hidden: true
        case .send(_, _, let disabled, _), .stop(let disabled): disabled
        case .save(let hold): hold != nil
        }
    }

    var isStop: Bool { if case .stop = self { true } else { false } }
    var isHidden: Bool { self == .hidden }

    var symbol: String {
        switch self {
        case .hidden: ComposerTrailing.Round.send.symbol
        case .send(let symbol, _, _, _): symbol
        case .save: ComposerTrailing.Round.save.symbol
        case .stop: ComposerTrailing.Round.stop.symbol
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .hidden: ComposerTrailing.Round.send.accessibilityLabel
        case .send(_, let label, _, _): label
        case .save: ComposerTrailing.Round.save.accessibilityLabel
        case .stop: ComposerTrailing.Round.stop.accessibilityLabel
        }
    }
}

struct Composer: View {
    @Binding var text: String
    let placeholder: String
    let canInterrupt: Bool
    let showsFollow: Bool
    let follow: FollowBadge
    @Binding var focused: Bool
    let onSend: () -> Void
    let onInterrupt: () -> Void
    let onFollow: () -> Void
    let session: RemoteSession?
    var steers: [Steer] = []
    var onSteer: (Steer) -> Void = { _ in }
    var disabledReason: String?
    var unsent: TranscriptStore.Unsent?
    var unsentLine: UnsentLine?
    var onUnsent: (UnsentLine.Action) -> Void = { _ in }
    var notice: String?
    var deliveries: [Delivery] = []
    var delivery: Delivery?
    var onDeliver: (Delivery) -> Void = { _ in }
    var dropped: String?
    var onRetryDropped: () -> Void = {}
    var choosingModel: Binding<Bool>?
    var onQuickCommands: (() -> Void)?

    @State private var showsAdd = false
    @State private var surface = AttachSurface()
    @State private var sends = 0
    @State private var interrupts = 0
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var highlighted = 0
    @State private var dismissedFor: String?
    @State private var files: [String] = []
    @State private var showsQueue = false
    @State private var pairingAgain = false
    @State private var now = Date.now
    private var editing: QueuedReply? { session.flatMap { model.transcripts.editing[$0.id]?.reply } }
    @State private var dictation = Dictation()
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppModel.self) private var model
    @Environment(AppRoot.self) private var root: AppRoot?

    private var caret: Int { min(selection.location + selection.length, text.utf16.count) }

    private var suggestion: (range: NSRange, options: [AgentOptions.Option], files: Bool)? {
        guard let session, dismissedFor != text else { return nil }
        if let commands = model.tools.agent(session.agent, providerID: session.providerID)?.commands,
           let word = CommandSuggestions.word(in: text, caret: caret, agent: session.agent) {
            let options = CommandSuggestions.matches(word.word, in: commands)
            if !options.isEmpty { return (word.range, options, false) }
        }
        guard let word = FileMentions.word(in: text, caret: caret), !files.isEmpty else { return nil }
        return (word.range, files.map { AgentOptions.Option(id: $0, label: "") }, true)
    }

    private var mention: String? { FileMentions.word(in: text, caret: caret)?.query }

    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var uploading: Bool { session.map { model.tools.attachments.isUploading($0.id) } ?? false }
    private var photosHold: Bool { session.map { ComposerTrailing.holds(model.tools.attachments.gate($0.id)) } ?? false }
    private var disconnected: Bool { !model.canSend(now: now) }
    private var canSaveNow: Bool { editing == nil || !model.mac.isAway }
    private var showsQueueTip: Bool {
        OnboardingTip.showsQueueDefault(
            hasSuggestion: suggestion != nil,
            stripShown: surface.strip.isShown,
            disconnected: disconnected,
            disabled: disabledReason != nil,
            editing: editing != nil,
            deliveries: deliveries,
            workingDelivery: model.tips.workingDelivery,
            dismissed: model.tips.isDismissed(.queueDefault)
        )
    }
    private var composerStatus: ComposerStatus {
        let connectionNotice = disconnected
            ? ConnectionNotice(model.mac.shown, mac: model.mac.name, host: model.mac.kind, now: now, tried: model.mac.lastTriedAt)
            : nil
        return ComposerStatus.resolve(
            unsent: unsent,
            disconnected: disconnected,
            connectionNotice: connectionNotice,
            editing: editing != nil,
            hasText: hasText,
            isAway: model.mac.isAway,
            dropped: dropped,
            message: blocked ?? notice ?? disabledReason
        )
    }
    private var blocked: String? {
        if let stuck { return stuck.message(mac: model.mac.name) }
        return hasText && uploading ? "Sends once the photo has uploaded." : nil
    }

    private var stuck: MacConnection.Offline? {
        if case .offline(let reason) = model.mac.shown, !reason.comesBack { reason } else { nil }
    }

    var body: some View {
        GlassEffectContainer(spacing: Space.s) {
            VStack(spacing: Space.s) {
                if showsFollow {
                    // At the side, clear of the agent's words, which run from the leading edge.
                    followButton.frame(maxWidth: .infinity, alignment: .trailing)
                }
                if let suggestion {
                    CommandSuggestionList(options: suggestion.options, highlighted: highlighted, files: suggestion.files) {
                        pick($0, at: suggestion.range, file: suggestion.files)
                    }
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
                if surface.strip.isShown {
                    RecentStripView(strip: surface.strip)
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .bottomLeading)), removal: .opacity))
                }
                if showsQueueTip {
                    InlineTipBanner(symbol: Delivery.afterTurn.symbol, title: "Use queues as your default", actionTitle: "Use Queue") {
                        withAnimation(Motion.snappy(reduceMotion)) {
                            applyWorkingDelivery(.queue)
                        }
                        Pill.show("Queues set as default")
                    } onDismiss: {
                        withAnimation(Motion.snappy(reduceMotion)) { model.tips.dismiss(.queueDefault) }
                    }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
                card
                DictationNote(dictation: dictation)
                if editing != nil || composerStatus != .none {
                    statusLine(composerStatus)
                        .padding(.horizontal, Space.xs)
                        .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.bottom, Space.xs)
        .animation(Motion.smooth(reduceMotion), value: showsFollow)
        .animation(Motion.snappy(reduceMotion), value: surface.strip.isShown)
        .animation(Motion.snappy(reduceMotion), value: suggestion == nil)
        .animation(Motion.snappy(reduceMotion), value: showsQueueTip)
        .onChange(of: text) { highlighted = 0 }
        .task(id: session?.agent) { await model.tools.loadOptions() }
        .task(id: mention) {
            guard let mention, let session else { files = []; return }
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let found = await model.tools.files(session.id, matching: mention)
            if !Task.isCancelled { files = found }
        }
        .animation(Motion.snappy(reduceMotion), value: queued)
        .onChange(of: session?.queued, initial: true) { _, queued in
            if let editing, queued?.contains(where: { $0.id == editing.id }) != true { stopEditing() }
        }
        .sheet(isPresented: $showsQueue) {
            if let session { QueueSheet(sessionID: session.id) { edit($0) } }
        }
        .animation(Motion.smooth(reduceMotion), value: follow)
        .animation(Motion.smooth(reduceMotion), value: unsent)
        .animation(Motion.smooth(reduceMotion), value: notice)
        .animation(Motion.smooth(reduceMotion), value: blocked)
        .animation(Motion.smooth(reduceMotion), value: session.map { model.tools.attachments.items($0.id).map(\.id) })
        .sensoryFeedback(.impact(weight: .light), trigger: sends)
        .sensoryFeedback(.impact(weight: .medium), trigger: interrupts)
        .sensoryFeedback(.error, trigger: unsent) { _, new in new != nil }
        .sheet(isPresented: $showsAdd) {
            AddSheet(session: session) { command in
                let picked = ComposerCommand.put(command, before: text)
                text = picked.text
                selection = NSRange(location: picked.caret, length: 0)
                focused = true
            }
        }
        #if DEBUG
        .task { await debugLaunch() }
        #endif
        .attachments(surface, key: photoKey, tools: model.tools)
        .dictation(dictation, text: $text, selection: $selection, focused: $focused, session: session)
        .modifier(ConnectionClock(state: model.mac.shown, tried: model.mac.lastTriedAt, now: $now))
        .pairAgain($pairingAgain, mac: model.mac.name)
        // A field turned off mid-recording (the session ended) turns off its mic button too: the recording stops and its words
        // are kept, rather than the microphone staying on with nothing left to stop it.
        .onChange(of: disabledReason != nil) { _, disabled in if disabled { dictation.leave() } }
    }

    #if DEBUG
    private func debugLaunch() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--focus-composer") || arguments.contains("--tray-full") || arguments.contains("--drawer") || arguments.contains("--show-picker") || arguments.contains("--show-options") || arguments.contains("--draft") || arguments.contains("--show-queue") else { return }
        try? await Task.sleep(for: .milliseconds(1200))
        if arguments.contains("--show-picker") { surface.showsPicker = true }
        if arguments.contains("--show-options") { showsAdd = true }
        if arguments.contains("--tray-full"), let session {
            for n in 0..<model.tools.attachments.room(session.id) {
                let picture = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200)).image { context in
                    UIColor(hue: CGFloat(n) / 10, saturation: 0.7, brightness: 0.9, alpha: 1).setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
                    ("\(n + 1)" as NSString).draw(at: CGPoint(x: 70, y: 50), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 90), .foregroundColor: UIColor.white])
                }
                model.tools.attachments.add(picture.jpegData(compressionQuality: 0.8)!, to: session.id)
            }
        }
        if let index = arguments.firstIndex(of: "--draft"), index + 1 < arguments.count {
            text = arguments[index + 1]
            selection = NSRange(location: text.utf16.count, length: 0)
        }
        if arguments.contains("--show-queue") { showsQueue = true }
        if arguments.contains("--focus-composer") { focused = true; try? await Task.sleep(for: .milliseconds(900)) }
        if let index = arguments.firstIndex(of: "--drawer"), index + 1 < arguments.count {
            if arguments[index + 1] == "camera" { surface.openCamera(key: photoKey, tools: model.tools) } else { surface.openPhotos(key: photoKey, tools: model.tools) }
            if arguments.contains("--camera-interrupted") { try? await Task.sleep(for: .milliseconds(900)); surface.camera?.setInterrupted(true) }
        }
    }
    #endif

    private var photoKey: SessionKey? { session.flatMap { model.tools.canAttach(to: $0.agent) ? $0.id : nil } }
    private var room: Int { surface.room(photoKey, tools: model.tools) }

    private var attachButton: AttachButton {
        let options: (() -> Void)? = session == nil ? nil : { showsAdd = true }
        let mention: (() -> Void)? = session == nil ? nil : { mentionFile() }
        return AttachButton(surface: surface, key: photoKey, tools: model.tools, diameter: 44, bare: true, onSessionFile: mention,
                            offersScreen: true, hosted: session?.hosted, onOptions: options)
    }

    private func mentionFile() {
        let string = text as NSString
        let at = min(caret, string.length)
        let spaced = at > 0 && !(string.substring(with: NSRange(location: at - 1, length: 1)).first?.isWhitespace ?? true)
        let insert = spaced ? " @" : "@"
        text = string.replacingCharacters(in: NSRange(location: at, length: 0), with: insert)
        selection = NSRange(location: at + insert.utf16.count, length: 0)
        dismissedFor = nil
        focused = true
    }

    /// What waits to go after this turn, inside the field it was written in. A note for the next step shows in the
    /// conversation instead, where it says whether it was taken.
    private var queued: Int { session?.queued?.count ?? 0 }

    private var hasTray: Bool { session.map { !model.tools.attachments.items($0.id).isEmpty } ?? false }

    private var card: some View {
        VStack(spacing: 0) {
            if queued > 0 || hasTray {
                VStack(alignment: .leading, spacing: Space.xs) {
                    if queued > 0 {
                        QueuedAccessory(count: queued) { showsQueue = true }
                            .transition(.opacity)
                    }
                    if let session {
                        AttachmentTray(session: session.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.xs)
                .padding(.top, Space.xs)
                // The card grows with them, carrying them up from the field: faded in at their full height first, they sat
                // on the field's words until the card had grown.
                .transition(.unfold(from: .top))
            }
            ComposerField(text: $text, selection: $selection, isFocused: $focused, placeholder: placeholder,
                          insets: UIEdgeInsets(top: 12, left: Space.m, bottom: 2, right: Space.m),
                          field: surface.field, paste: disconnected ? nil : surface.target, onKey: handle, highlights: highlights(in:), landing: dictation.landing)
                .heldWhileDictating(dictation)
            ComposerBar(dictation: dictation) {
                attachButton
                    .needsMac()
                    .opacity(disconnected ? 0.35 : 1)
                if model.tools.can(.quickCommands), let onQuickCommands, disabledReason == nil {
                    Button(action: onQuickCommands) {
                        Image(systemName: "bolt")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 36)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Quick Commands")
                    .needsMac()
                    .opacity(disconnected ? 0.35 : 1)
                }
                if let session, let choosingModel, disabledReason == nil {
                    ModelChip(session: session, isPresented: choosingModel)
                        .needsMac()
                        .opacity(disconnected ? 0.35 : 1)
                }
            } trailing: {
                if trailing.micBeside {
                    ComposerMic(dictation: dictation)
                        .transition(.opacity)
                }
                trailingControl
                    .opacity(disabledReason == nil ? 1 : 0)
                    .padding(.trailing, 8)
            }
        }
        .disabled(disabledReason != nil)
        .dictating(dictation)
        .composerCard()
    }

    private var trailing: ComposerTrailing {
        ComposerTrailing.of(hasText: hasText, editing: editing != nil, canInterrupt: canInterrupt, disabled: disabledReason != nil)
    }

    private var trailingAction: ComposerAction {
        ComposerAction.resolve(round: trailing.round, delivery: delivery, disconnected: disconnected,
                               isAway: model.mac.isAway, photosHold: photosHold)
    }

    @ViewBuilder private var trailingControl: some View {
        let action = trailingAction
        let muted = action.isDisabled && !action.isStop
        let foreground: AnyShapeStyle = muted
            ? AnyShapeStyle(.tertiary)
            : AnyShapeStyle(action.isStop ? Color.white : Color(.systemBackground))
        let fill: AnyShapeStyle = muted
            ? AnyShapeStyle(Color(.tertiarySystemFill))
            : AnyShapeStyle(action.isStop ? Color.destructive : Color(.label))
        Button {
            switch action {
            case .send, .save: send()
            case .stop:
                interrupts += 1
                onInterrupt()
            case .hidden: break
            }
        } label: {
            ComposerRound(symbol: action.symbol, size: action.isStop ? 13 : 15, foreground: foreground, fill: fill)
        }
        .buttonStyle(.plain)
        .disabled(action.isDisabled)
        .opacity(action.isHidden ? 0 : (action.isDisabled && action.isStop) ? 0.3 : 1)
        .accessibilityHidden(action.isHidden)
        .contentShape(.contextMenuPreview, Circle())
        .contextMenu {
            switch action {
            case .stop(disabled: false):
                ForEach(steers.filter { $0 != .interruptNow }, id: \.self) { steer in
                    Button(steer.title, systemImage: steer.symbol) { onSteer(steer) }
                }
            case .send where !disconnected:
                ForEach(deliveries, id: \.self) { option in
                    Button {
                        sends += 1
                        onDeliver(option)
                    } label: {
                        Label { Text(option.title); Text(option.hint) } icon: { Image(systemName: option == delivery ? "checkmark" : option.symbol) }
                    }
                }
                .disabled(photosHold || disconnected)
                if Delivery.offersQueueChoice(deliveries) {
                    Divider()
                    let queues = model.tips.workingDelivery == .queue
                    Button(queues ? "Default to Steer Now" : "Use Queues as Default",
                           systemImage: queues ? Delivery.steer.symbol : Delivery.afterTurn.symbol) {
                        applyWorkingDelivery(queues ? .steerNow : .queue)
                        Pill.show(queues ? "Steer Now set as default" : "Queues set as default")
                    }
                }
            default:
                EmptyView()
            }
        }
        .accessibilityLabel(action.accessibilityLabel)
        .accessibilityHint(trailingHint(for: action))
        .animation(Motion.snappy(reduceMotion), value: trailing.round)
        .animation(Motion.snappy(reduceMotion), value: action.isDisabled)
    }

    private func trailingHint(for action: ComposerAction) -> String {
        switch action {
        case .hidden: return ""
        case .stop(disabled: true): return "\(model.mac.name) is offline."
        case .stop(disabled: false): return steers.contains { $0 != .interruptNow } ? "Touch and hold for other ways to stop" : ""
        case .save(hold: .offline): return "\(model.mac.name) is offline."
        case .save(hold: .reconnecting): return "Reconnect to save changes."
        case .save(hold: .attachment): return "Wait for photos to upload, or remove failed ones."
        case .save(hold: nil): return ""
        case .send where disconnected: return "\(model.mac.name) is offline. Draft is saved."
        case .send: return deliveries.isEmpty ? "" : "Touch and hold for other ways to send"
        }
    }

    private func statusLine(_ status: ComposerStatus) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if editing != nil {
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    Text("Editing a queued message").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Cancel") { stopEditing() }.fontWeight(.semibold).buttonStyle(.borderless).hitArea(vertical: 12)
                }
                .font(.footnote)
            }
            problem(status)
        }
    }

    @ViewBuilder private func problem(_ status: ComposerStatus) -> some View {
        switch status {
        case .unsent(let unsent):
            let line = unsentLine ?? UnsentLine(detail: unsent.reason, action: .retry)
            HStack(alignment: .firstTextBaseline, spacing: Space.xxs) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.destructive)
                Text(line.detail.map { "Not sent · \($0)" } ?? "Not sent").foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
                if let action = line.action {
                    Button(action.title) { onUnsent(action) }.fontWeight(.semibold).buttonStyle(.borderless).disabled(disconnected)
                }
            }
            .font(.footnote)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(line.detail.map { "Not sent. \($0)" } ?? "Not sent")
            .accessibilityActions {
                if let action = line.action, !disconnected { Button(action.title) { onUnsent(action) } }
            }
        case .disconnected(let notice):
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(notice.title, systemImage: notice.symbol)
                    if hasText { Text(editing != nil ? "Reconnect to save" : "Draft saved — reconnect to send") }
                }
                .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let action = notice.action {
                    Button(action.title) {
                        MacFixEffect(action).run(on: model, open: { openURL($0) }) { pairingAgain = true }
                    }
                    .fontWeight(.semibold)
                    .buttonStyle(.borderless)
                    .hitArea(vertical: 12)
                    .disabled(action == .tryAgain && !model.hasTransport)
                }
            }
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .reconnectToSave:
            Label("Reconnect to save", systemImage: ConnectionNotice.tryingSymbol)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .sendsWhenConnected:
            Label(SendsWhenConnected.line, systemImage: SendsWhenConnected.symbol)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .dropped(let dropped):
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                Text(dropped).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
                Button("Retry", action: onRetryDropped).fontWeight(.semibold).buttonStyle(.borderless).disabled(disconnected)
            }
            .font(.footnote)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(dropped)
            .accessibilityAction(named: "Retry", onRetryDropped)
        case .message(let text):
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .none:
            EmptyView()
        }
    }

    private func highlights(in text: String) -> [NSRange] {
        guard let session else { return [] }
        return CommandHighlight.ranges(in: text, agent: session.agent, commands: model.tools.agent(session.agent, providerID: session.providerID)?.commands ?? [])
    }

    private func handle(_ key: HardwareKey) -> Bool {
        if let suggestion {
            let chosen = suggestion.options[min(highlighted, suggestion.options.count - 1)]
            switch key {
            case .up: highlighted = max(highlighted - 1, 0)
            case .down: highlighted = min(highlighted + 1, suggestion.options.count - 1)
            case .escape: dismissedFor = text
            case .tab: pick(chosen, at: suggestion.range, file: suggestion.files)
            case .enter(let shift):
                guard !shift else { return false }
                pick(chosen, at: suggestion.range, file: suggestion.files)
            }
            return true
        }
        guard case .enter(let shift) = key, !shift, hasText, !disconnected, !photosHold, canSaveNow else { return false }
        send()
        return true
    }

    private func pick(_ option: AgentOptions.Option, at range: NSRange, file: Bool = false) {
        let applied = file ? FileMentions.apply(option.id, agent: session?.agent ?? .claude, to: text, at: range)
            : CommandSuggestions.apply(option, to: text, at: range)
        text = applied.text
        selection = NSRange(location: min(applied.caret, applied.text.utf16.count), length: 0)
        focused = true
    }

    private func send() {
        guard !disconnected, canSaveNow else { return }
        sends += 1
        if let reply = editing, let session { return save(reply, in: session.id) }
        onSend()
    }

    private func edit(_ reply: QueuedReply) {
        guard let session else { return }
        model.transcripts.edit(reply, in: session.id)
        selection = NSRange(location: text.utf16.count, length: 0)
        focused = true
    }

    private func applyWorkingDelivery(_ value: WorkingDeliveryDefault) {
        if let root {
            root.setWorkingDelivery(value)
        } else {
            model.tips.setWorkingDelivery(value)
            model.deliveryChoices.clearAll()
        }
    }

    private func stopEditing() {
        if let session { model.transcripts.stopEditing(session.id) }
    }

    private func save(_ reply: QueuedReply, in session: SessionKey) {
        let reworded = text, held = model.transcripts.editing[session]?.draft ?? "", model = model
        stopEditing()
        Task {
            do { try await model.reword(reply, to: reworded, in: session) } catch ToolError.cancelled {} catch {
                model.transcripts.notice(MacTools.message(error), in: session)
                guard editing == nil, text == held, model.rewordRefused(reply, to: reworded, in: session) else { return }
                selection = NSRange(location: text.utf16.count, length: 0)
                focused = true
            }
        }
    }

    private var followButton: some View {
        Button(action: onFollow) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down").font(.system(size: 15, weight: .semibold))
                // One label whose words change at once: a view for each, the turn's end faded one into the other and the two
                // sat on each other for a third of a second.
                if let label = follow.label {
                    Text(label)
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .contentTransition(.identity)
                }
            }
            .padding(.horizontal, follow == .none ? 0 : Space.m)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel(follow == .working ? "Scroll to the running step" : "Scroll to the latest message")
    }
}

struct AddSheet: View {
    let session: RemoteSession?
    var onCommand: (String) -> Void = { _ in }
    @Environment(AppModel.self) private var model
    @Environment(AppRoot.self) private var root: AppRoot?
    @Environment(\.dismiss) private var dismiss

    private var commands: [AgentOptions.Option] { session.flatMap { model.tools.agent($0.agent, providerID: $0.providerID)?.commands } ?? [] }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(CommandRow.rows(commands), id: \.0) { command in
                        Button { onCommand(command.0); dismiss() } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(command.0).font(.body.monospaced())
                                Text(command.1).font(.subheadline).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Commands")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
            .task {
                await model.tools.loadOptions()
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private enum CommandRow {
    static let builtIn = [("/model", "Choose the model"), ("/effort", "Set reasoning effort"), ("/compact", "Summarize the conversation to free context"),
                          ("/clear", "Start over with an empty context"), ("/review", "Review the current changes")]

    static func rows(_ commands: [AgentOptions.Option]) -> [(String, String)] {
        commands.isEmpty ? builtIn : commands.map { ($0.id.hasPrefix("/") ? $0.id : "/\($0.id)", $0.label) }
    }
}
