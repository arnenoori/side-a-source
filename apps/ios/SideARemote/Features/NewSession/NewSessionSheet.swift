import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// New Session: a session's composer before the session. Where and who in the title, what else the start goes to under
/// it, and the prompt written in the composer a session has, with Start as its send button. Start sends it as the
/// session's first message: the prompt rises out of the composer into the first bubble, the composer becomes the one a
/// running session has, and the title and buttons become its page's, so the page the presenter swaps in is this one.
struct NewSessionSheet: View {
    let onStarted: (HostedSession, AppModel) -> Void
    @Environment(AppRoot.self) private var root
    @Environment(KeyRequests.self) private var keys: KeyRequests?
    @Environment(AppModel.self) private var shown
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.windowIsRegular) private var wide
    private var form: NewSessionForm { root.newSession }
    private var macID: String? { get { form.macID } nonmutating set { form.macID = newValue } }
    private var prompt: String { get { form.prompt } nonmutating set { form.prompt = newValue } }
    private var project: RemoteProject? { get { form.project } nonmutating set { form.project = newValue } }
    private var agent: AgentProvider { get { form.agent } nonmutating set { form.agent = newValue } }
    private var modelID: String? { form.modelID }
    private var effort: Effort? { form.effort }
    private var worktree: Bool { form.worktree }
    private var accountID: String? { get { form.accountID } nonmutating set { form.accountID = newValue } }
    private var key: String { get { form.key } nonmutating set { form.key = newValue } }
    private var error: String? { get { form.error } nonmutating set { form.error = newValue } }
    private var draft: String { form.draft }
    @AppStorage(PrefKey.openOnMac) private var openOnMac = true
    @State private var loadError: String?
    /// The start in flight, shown as the session's first turn.
    @State private var launch: Launch?
    @State private var waitingForMac = false
    @State private var startTask: Task<Void, Never>?
    @State private var loading = true
    @State private var picking = false
    @State private var discarding = false
    @State private var choosingModel = false
    @State private var confirmingOut = false
    @State private var starts = 0
    @State private var room: CGFloat = 0
    @State private var focused = false
    @State private var promptSelection = NSRange(location: 0, length: 0)
    @State private var attach = AttachSurface()
    @State private var held: ComposerAttachments?
    @State private var dictation = Dictation()
    /// Where the prompt and its photos sit in the composer, which the first bubble rises from.
    @State private var composed: CGRect = .zero
    @State private var risingFrom: CGRect?
    /// The card while it starts, which a start that didn't happen settles the bubble back onto.
    @State private var startingCard: CGRect = .zero
    @State private var settling: CGRect?
    @State private var pageWidth: CGFloat = 390
    @Environment(\.dynamicTypeSize) private var typeSize

    /// A phone's New Session grows out of the compose button and shrinks back into it.
    static let zoomID = "new-session"

    struct Launch: Equatable {
        let turn: TranscriptStore.Outgoing
        /// The photos' tray, which a reset form no longer names.
        let draft: String
        let title: String
        let project: String
        let agent: AgentProvider
        let chip: NewSessionStart.Chip
    }

    private var hosts: [AppModel] { root.macs.filter { $0.tools.can(.hosted) } }
    private var asksMac: Bool { hosts.count > 1 }
    private var defaultMac: String? { Self.target(picked: nil, shown: root.shown, last: ListPrefsStore.lastHost(), hosts: hosts.map(\.macID)) }
    private var model: AppModel {
        Self.target(picked: macID, shown: root.shown, last: ListPrefsStore.lastHost(), hosts: hosts.map(\.macID)).flatMap(root.model(for:)) ?? shown
    }
    /// Where a new session starts: the computer picked in the sheet, else the one the list is showing, else the one the
    /// last session was started on, else the first that can host. Never one that can't host while another can.
    static func target(picked: String?, shown: String?, last: String?, hosts: [String]) -> String? {
        if let picked { return picked }
        return [shown, last].compactMap(\.self).first(where: hosts.contains) ?? hosts.first
    }
    private var tools: MacTools { model.tools }
    /// The computer answered and has no folder to start in, and none was typed in.
    private var noFolders: Bool { tools.projects.isEmpty && !loading && project == nil }
    private var composerHidden: Bool { noFolders && launch == nil }
    private var hasPrompt: Bool { !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// A computer that won't come back by itself (removed, a new key, a version apart) can't take a start; one that sleeps
    /// or is out of reach takes it when it's back.
    private var unreachable: Bool {
        if case .offline(let reason) = model.mac.shown { !reason.comesBack } else { false }
    }
    private var canStart: Bool {
        project != nil && hasPrompt && launch == nil && !uploading && !dictation.isBusy && !unreachable
    }
    private var attachments: ComposerAttachments { tools.attachments }
    private var canAttach: Bool { tools.can(.uploads) }
    private var uploading: Bool { attachments.isUploading(draft) }
    private var hasDraft: Bool {
        hasPrompt || !attachments.items(draft).isEmpty || dictation.holdsRecording
    }
    private var photoRoom: Int { attach.room(draft, tools: tools) }
    private var models: [ModelOption] { tools.models(for: agent) }
    private var chosenModel: ModelOption? { models.first { $0.id == modelID } }
    private var accounts: [RemoteAccount] { model.accounts.accounts.filter { $0.provider == agent && $0.ready } }
    private var pinned: RemoteAccount? { accounts.first { $0.id == accountID } }
    /// The login a session with no account picked runs on: the one in use on that computer.
    private var inUse: RemoteAccount? { accounts.first(where: \.active) }
    private var canOpenTab: Bool { tools.can(.hostedShow) }

    var body: some View {
        NavigationStack {
            page
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarTitleMenu {
                    if launch == nil {
                        NewSessionContext(form: form, folders: folders, tools: tools, computer: model.mac.name) { picking = true }
                    } else {
                        StartingTitleMenu()
                    }
                }
                .toolbar { toolbar }
                .sensoryFeedback(.selection, trigger: project?.id)
                .sensoryFeedback(.selection, trigger: agent)
                .navigationDestination(isPresented: $picking) { ProjectPicker(selection: Bindable(form).project).environment(model) }
        }
        .frame(idealHeight: wide ? 540 : nil)
        .interactiveDismissDisabled(launch != nil || dictation.isBusy || attach.strip.holdsTouch)
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .attachments(attach, key: draft, tools: tools)
        .onChange(of: ObjectIdentifier(tools.attachments), initial: true) {
            if let held, held !== tools.attachments { held.rehome(draft, to: tools.attachments) }
            held = tools.attachments
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: starts)
        .sensoryFeedback(.error, trigger: error) { _, new in new != nil }
        .task(id: model.macID) { await load() }
        .onChange(of: model.macID) { project = nil; loading = true }
        .onChange(of: agent) { keepOffered() }
        .onChange(of: modelID) { keepOffered() }
        .onChange(of: prompt) { newDraftStarted() }
        .onAppear { focused = true }
        .confirmationDialog(outTitle, isPresented: $confirmingOut, titleVisibility: .visible) { outChoices }
        #if DEBUG
        .task { await debugLaunch() }
        #endif
    }

    private var title: String {
        if let launch { return launch.title }
        // Beside it, the title menu's chevron.
        let fits = NewSessionStart.fits(pageWidth - 176, .headline, size: UIContentSizeCategory(typeSize))
        return noFolders ? "New Session" : NewSessionContext.title(form, loading: loading, fits: fits)
    }

    /// Under the title: where else the start goes. Started, the folder, as the session's page has it.
    private var subtitle: String {
        if let launch { return launch.project }
        if noFolders { return model.mac.name }
        return NewSessionStart.subtitle(computer: asksMac ? model.mac.name : nil, login: login, worktree: worktree && project?.gitRoot != nil,
                                        noTab: canOpenTab && !openOnMac ? "No \(model.mac.kind.titleNoun) tab" : nil,
                                        fits: NewSessionStart.fits(pageWidth - 148, .caption1, size: UIContentSizeCategory(typeSize)))
    }

    // MARK: The page

    @ViewBuilder private var page: some View {
        ZStack(alignment: .top) {
            Color.clear
                .contentShape(.rect)
                .onTapGesture { if launch == nil { focused = true } }
            if let launch {
                // The bubble carries itself up from the composer; the page around it is there from the start.
                StartingTranscript(sessionID: launch.draft, prompt: launch.turn, agent: launch.agent, since: launch.turn.at, rising: risingFrom,
                                   settling: settling)
                    .transition(reduceMotion ? .opacity : .identity)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: {
            room = $0.height
            pageWidth = $0.width
        }
        .overlay {
            if noFolders, launch == nil { emptyState }
        }
        .safeAreaBar(edge: .bottom) { bottom }
        .environment(model)
    }

    @ViewBuilder private var emptyState: some View {
        if let loadError {
            ContentUnavailableView {
                Label("Can't Load Folders", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("Try Again") {
                    loading = true
                    Task { await load() }
                }
                .buttonStyle(.glass)
            }
            .background(Color(.systemBackground))
        } else {
            ContentUnavailableView {
                Label("No Folders Yet", systemImage: "folder")
            } actions: {
                Button("Choose Folder…") { picking = true }
                    .buttonStyle(.glassProminent)
                    .padding(.top, Space.s)
            }
            .background(Color(.systemBackground))
        }
    }

    // MARK: The composer

    private var bottom: some View {
        VStack(spacing: Space.xs) {
            if launch == nil {
                notices
                if attach.strip.isShown {
                    RecentStripView(strip: attach.strip, window: attach.drawer.window)
                        .padding(.horizontal, Space.m)
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .bottomLeading)), removal: .opacity))
                }
            }
            card
                .padding(.horizontal, Space.m)
            DictationNote(dictation: dictation)
                .padding(.horizontal, Space.m)
            if launch != nil, waitingForMac { waitingLine }
        }
        // A sheet in a wide window ends at its own edge, with no home indicator's inset under the card.
        .padding(.bottom, wide ? Space.m : Space.xs)
        .readableWidth()
        .disabled(composerHidden)
        .opacity(composerHidden ? 0 : 1)
        .accessibilityHidden(composerHidden)
        .animation(Motion.smooth(reduceMotion), value: error)
        .animation(Motion.smooth(reduceMotion), value: waitingForMac)
        .animation(Motion.smooth(reduceMotion), value: attachments.items(draft).map(\.id))
        .animation(Motion.snappy(reduceMotion), value: attach.strip.isShown)
        .animation(Motion.smooth(reduceMotion), value: model.mac.shown)
        .dictation(dictation, text: Bindable(form).prompt, selection: $promptSelection, focused: $focused, session: nil, project: project?.name, shelf: draft)
    }

    /// One card throughout: the composer the prompt is written in, then, as Start sends it, the composer of a session that
    /// is running. The two swap at once rather than fading, and only the field and the round button differ.
    private var card: some View {
        VStack(spacing: 0) {
            if let launch {
                StartingComposerContent(chip: launch.chip, agent: launch.agent)
                    .transition(.identity)
            } else {
                composing
                    .transition(.identity)
            }
        }
        .composerCard()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { if launch != nil { startingCard = $0 } }
    }

    private var composing: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if !attachments.items(draft).isEmpty {
                    AttachmentTray(session: draft)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Space.xs)
                        .padding(.top, Space.xs)
                        // In once the card has grown to hold them, not over the bar while it grows.
                        .transition(.opacity.animation(Motion.smooth(reduceMotion).delay(0.15)))
                }
                ComposerField(text: Bindable(form).prompt, selection: $promptSelection, isFocused: $focused, placeholder: "What should \(agent.title) do?",
                              label: "Prompt", minLines: 3, maxLines: maxLines, insets: UIEdgeInsets(top: 12, left: Space.m, bottom: 2, right: Space.m),
                              drawer: attach.drawer, paste: attach.target)
                    // A long prompt scrolls under the card's edge rather than stopping half a line into it. The first line
                    // sits below the fade until it scrolls.
                    .mask {
                        VStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 10)
                            Color.black
                        }
                    }
            }
            // What Start sends leaves from here: the photos and the words rise together into the first bubble.
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { composed = $0 }
            bar
                .background {
                    Color.clear
                        .contentShape(.rect)
                        .onTapGesture { focused = true }
                }
        }
        .dictating(dictation)
    }

    /// As many lines as the page has room for over the bar and the keyboard, so a long prompt scrolls inside the field.
    private var maxLines: Int { max(3, Int((room - 160) / 24)) }

    private var bar: some View {
        ComposerBar {
            if canAttach {
                AttachButton(surface: attach, key: draft, tools: tools, diameter: 44, label: "Attach photos", bare: true)
                    .attachPopover(attach)
                    .disabled(photoRoom == 0)
                    .needsMac()
            }
            if !models.isEmpty { modelChip }
        } trailing: {
            ComposerMic(dictation: dictation)
            startButton
                .padding(.trailing, 8)
        }
    }

    private var chip: NewSessionStart.Chip {
        guard let model = chosenModel ?? models.first(where: { $0.isDefault == true }) else {
            return NewSessionStart.Chip(title: agent.title, effort: nil)
        }
        return NewSessionStart.Chip(title: ModelName.brief(model.title), effort: effort ?? model.defaultEffort)
    }

    private var modelChip: some View {
        Button { choosingModel = true } label: {
            ModelChipLabel(title: chip.title, effort: chip.effort)
        }
        .buttonStyle(ComposerChipStyle(open: choosingModel))
        .accessibilityLabel("Model")
        .accessibilityValue(ModelOption.chipText(chosenModel, effort: effort))
        .accessibilityHint("Changes the model and effort")
        .sheet(isPresented: $choosingModel) {
            ModelEffortSheet(models: models, offersDefault: true, modelID: Bindable(form).modelID, effort: Bindable(form).effort)
        }
    }

    /// The bar's send button, as Start: the accent while there is something to start, grey until then.
    private var startButton: some View {
        let deferred = model.mac.isAway
        return Button(action: tapStart) {
            ComposerRound(symbol: deferred ? SendsWhenConnected.symbol : "arrow.up",
                          foreground: canStart ? AnyShapeStyle(Color.white) : AnyShapeStyle(.tertiary),
                          fill: canStart ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(.tertiarySystemFill)))
        }
        .buttonStyle(.plain)
        .disabled(!canStart)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel(deferred ? "Start When Connected" : "Start")
        .animation(Motion.snappy(reduceMotion), value: canStart)
    }

    /// What stands in the way of a start, over the composer, with what fixes it. Capped as the card is: larger, a notice's
    /// button leaves its words no room.
    private var notices: some View {
        Group {
            if let error {
                ComposerNotice(symbol: "exclamationmark.triangle.fill", title: "Didn't start", detail: error, tone: AnyShapeStyle(Color.destructive))
            } else if model.mac.shown.isOffline {
                NewSessionConnection()
            } else if let out = accountOut {
                ComposerNotice(symbol: "gauge.with.dots.needle.100percent", title: "\(out.account.name) is out",
                               detail: out.back.map { "Back \(Formatting.until($0, now: .now))" }, tone: AnyShapeStyle(Color.amberText),
                               action: out.spare.map { spare in (title: "Use \(spare.name)", perform: { accountID = spare.id }) })
            }
        }
        .padding(.horizontal, Space.m)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .transition(.opacity)
    }

    private var waitingLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            Label("Starts when \(model.mac.name) is back", systemImage: SendsWhenConnected.symbol).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Stop Waiting") { startTask?.cancel() }
                .fontWeight(.semibold)
                .buttonStyle(.borderless)
                .hitArea(vertical: 12)
        }
        .font(.footnote)
        .padding(.horizontal, Space.m + Space.xs)
        .transition(.opacity)
    }

    // MARK: The account

    private var startingOn: RemoteAccount? { pinned ?? inUse }

    private func gauge(_ account: RemoteAccount) -> AccountGauge {
        AccountGauge(account, now: .now, fableMode: tools.autopilot?.fableMode == true)
    }

    private var login: NewSessionStart.Login? {
        guard let account = startingOn else { return nil }
        let gauge = gauge(account)
        return NewSessionStart.Login(name: account.name, left: gauge.tightest?.left, out: gauge.out)
    }

    /// The login this starts on, when it has no room: when it has room again, and the other login of this agent with the
    /// most room now.
    private var accountOut: (account: RemoteAccount, back: Date?, spare: RemoteAccount?)? {
        guard let account = startingOn else { return nil }
        let gauge = gauge(account)
        guard gauge.out else { return nil }
        let spare = accounts.filter { $0.id != account.id }.map(self.gauge).filter { !$0.out }
            .max { ($0.tightest?.left ?? 0) < ($1.tightest?.left ?? 0) }?.account
        return (account, gauge.back, spare)
    }

    private var outTitle: String {
        guard let out = accountOut else { return "" }
        return out.back.map { "\(out.account.name) is out, back \(Formatting.until($0, now: .now))" } ?? "\(out.account.name) is out"
    }

    /// Start never goes to a login that is out without asking: another with room, or this one anyway.
    @ViewBuilder private var outChoices: some View {
        if let out = accountOut {
            if let spare = out.spare {
                Button("Start on \(spare.name)") {
                    accountID = spare.id
                    start()
                }
            }
            Button("Start on \(out.account.name) Anyway") { start() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func tapStart() {
        if accountOut != nil { confirmingOut = true } else { start() }
    }

    // MARK: The toolbar

    /// One leading button and one ⋯ throughout, their contents changing as it starts, so the bar's buttons stay put and
    /// only what they do becomes the session page's.
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Group {
                if launch == nil {
                    Button("Cancel", systemImage: "xmark") { hasDraft ? (discarding = true) : leave() }
                        .keyboardShortcut(attach.drawer.isOpen ? nil : .cancelAction)
                } else {
                    // Back to the list; the start goes on.
                    Button("Back", systemImage: "chevron.backward", action: hide)
                }
            }
            .tint(Color(.label))
            .confirmationDialog("Discard this session?", isPresented: $discarding) {
                Button("Discard", role: .destructive) { leave() }
            }
        }
        if launch != nil {
            SessionPageToolbar(name: nil, compact: width == .compact, tools: tools, includesMore: false)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Group {
                if launch != nil {
                    SessionMoreMenu(name: nil, compact: width == .compact, tools: tools)
                } else if options.offersAnything {
                    options
                }
            }
            .tint(Color(.label))
        }
    }

    private var options: NewSessionOptions {
        NewSessionOptions(form: form, hosts: hosts, current: model, accounts: accounts, canWorktree: project?.gitRoot != nil,
                          canOpenTab: canOpenTab, opensTab: $openOnMac)
    }


    private var recent: [RemoteProject] { tools.recentProjects }

    /// The chosen folder leads even when it isn't among the recent ones.
    private var folders: [RemoteProject] {
        guard let project, !recent.contains(where: { $0.id == project.id }) else { return recent }
        return [project] + recent
    }
}

// MARK: Loading, leaving and starting

extension NewSessionSheet {
    private func load() async {
        // Before anything is awaited, so what is picked while the computer answers isn't overwritten when it does.
        seed()
        async let options: Void = tools.loadOptions()
        loadError = nil
        do { try await tools.loadProjects() } catch { if !Task.isCancelled { loadError = MacTools.message(error) } }
        await options
        // Cancelled when another computer is picked: what follows is that computer's load to do.
        guard !Task.isCancelled else { return }
        loading = false
        if project == nil { project = recent.first }
        // Nothing to start in: the keyboard would type into a field the empty page covers.
        if noFolders { focused = false }
        let available = NewSessionChoices.available(agent, among: tools.options?.agents ?? [])
        if available != agent { agent = available }
        keepOffered()
    }

    private func seed() {
        guard form.seeded != model.macID else { return }
        let opening = form.seeded == nil
        form.seeded = model.macID
        form.choices = NewSessionChoices.seeded(ListPrefsStore.newSession(mac: model.macID), opening: opening, agent: agent,
                                                agents: tools.options?.agents ?? [])
        keepOffered()
    }

    private func keepOffered() {
        let offered = form.choices.offered(models: tools.options == nil ? nil : models, accounts: accounts.map(\.id))
        if offered != form.choices { form.choices = offered }
    }

    private func leave() {
        startTask?.cancel()
        // Thrown away, not finished: closing the sheet would otherwise send what's being said.
        dictation.cancel(refocus: false)
        let form = root.newSession, photos = draft, tray = attachments, app = root, requests = keys, undoable = hasDraft
        app.newSession = NewSessionForm()
        dismiss()
        guard undoable else { return tray.discard(photos) }
        Self.discardNotice = Pill.undoable("Draft discarded", expired: { tray.discard(photos) }) {
            Self.discardNotice = nil
            let newer = app.newSession
            guard newer.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, tray.items(newer.draft).isEmpty else {
                return tray.discard(photos)
            }
            app.newSession = form
            requests?.newSession += 1
        }
    }

    /// Back while it starts: the page goes and the start goes on. Started, the session is in the list; refused, New Session
    /// comes back with the prompt, the photos and the reason.
    private func hide() {
        form.hidden = true
        dismiss()
    }

    @MainActor private static var discardNotice: Pill.Item.ID?

    private func newDraftStarted() {
        guard let notice = Self.discardNotice, hasPrompt else { return }
        Self.discardNotice = nil
        Pill.end(notice)
    }

    private func start() {
        guard let project, canStart else { return }
        let photos: [String]
        switch attachments.gate(draft) {
        case .uploading: return
        case .failed:
            error = "A photo didn't upload. Retry it or remove it."
            return
        case .ready(let ids): photos = ids
        }
        let request = NewSessionStart.request(project: project, choices: form.choices, models: models, accounts: accounts.map(\.id), prompt: prompt,
                                              photos: photos, opensTab: openOnMac, canOpenTab: canOpenTab)
        let choice = form.choices.offered(models: models, accounts: accounts.map(\.id)).current
        // The computer as chosen now: picking another while this waits must not move where it lands.
        let model = model, tools = tools, attachments = attachments, worktree = worktree, draft = draft, form = form, requests = keys
        let tapped = Date.now
        let text = request.prompt ?? ""
        // The turn keeps this id as the session's first prompt, so the bubble, its photos and its place carry over.
        let shown = Launch(turn: TranscriptStore.Outgoing(id: UUID().uuidString.lowercased(), text: text, at: tapped, state: .sending), draft: draft,
                           title: NewSessionStart.title(prompt: text, folder: project.path), project: project.name, agent: request.agent, chip: chip)
        attachments.preview(draft, as: shown.turn.id)
        starts += 1
        error = nil
        form.hidden = false
        // The bubble leaves from just over the card it becomes, where the photos and the words were, so it never passes
        // behind the card's glass.
        risingFrom = reduceMotion || composed.isEmpty ? nil
            : CGRect(x: composed.minX, y: composed.minY, width: composed.width, height: max(0, composed.height - StartingComposerContent.fieldHeight))
        settling = nil
        // The keyboard goes down as the prompt rises: the session's page has none. Down before the field goes, or it
        // vanishes rather than slides.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        focused = false
        // At once: the card takes its new size in the same frame, its controls where they were, and the bubble moves
        // itself. Reduced, the page fades in.
        if reduceMotion { withAnimation(Motion.smooth(true)) { launch = shown } } else { launch = shown }
        startTask = Task {
            defer { waitingForMac = false }
            do {
                #if DEBUG
                try await NewSessionDebug.pace(tools)
                #endif
                let hosted = try await tools.start(request, key: key) { waitingForMac = true }
                model.transcripts.started(hosted.name, prompt: text, at: tapped, id: shown.turn.id)
                _ = attachments.take(draft, for: shown.turn.id)
                NewSessionStart.chips[hosted.name] = shown.chip
                dictation.cancel(refocus: false)
                ListPrefsStore.recordNewSession(agent: request.agent, modelID: choice.modelID, effort: choice.effort, worktree: worktree,
                                                mac: model.macID)
                ListPrefsStore.setLastHost(model.macID)
                onStarted(hosted, model)
                root.newSession = NewSessionForm()
                #if DEBUG
                NewSessionDebug.arrive(hosted, request: request, chip: shown.chip, in: model)
                #endif
            } catch let failure as RemoteFailure where failure.error.code == .outcomeUnknown {
                // The first try may have started it; a new key is a new session, so only the user decides. The prompt
                // and the photos stay where they are.
                key = UUID().uuidString.lowercased()
                back(from: shown, "This may or may not have reached \(model.mac.name). Check Sessions before starting again.", form: form, requests: requests)
            } catch let failure as RemoteFailure where failure.error.details?["reason"] == "unknown_upload" {
                attachments.reupload(draft)
                back(from: shown, "A photo went up again. Start once it's done.", form: form, requests: requests)
            } catch {
                back(from: shown, Task.isCancelled ? nil : MacTools.message(error), form: form, requests: requests)
            }
        }
    }

    /// A start that didn't happen goes back to the composer: the bubble settles back onto the card, which becomes the
    /// composer it rose from with the prompt and its photos in it, and what went wrong over it. One whose page was left
    /// opens New Session again to say so.
    private func back(from launch: Launch, _ reason: String?, form: NewSessionForm, requests: KeyRequests?) {
        if form.hidden {
            attachments.forget(launch.turn.id)
            form.error = reason
            form.hidden = false
            if reason != nil { requests?.newSession += 1 }
            return
        }
        let returned = {
            attachments.forget(launch.turn.id)
            settling = nil
            self.launch = nil
            promptSelection = NSRange(location: prompt.utf16.count, length: 0)
            focused = true
        }
        guard !reduceMotion, !startingCard.isEmpty else {
            withAnimation(Motion.smooth(reduceMotion)) {
                returned()
                form.error = reason
            }
            return
        }
        withAnimation(Motion.move(reduceMotion)) {
            settling = CGRect(x: startingCard.minX, y: startingCard.minY - 1, width: startingCard.width, height: 1)
        } completion: {
            // The bubble becomes the composer's tray and field where it lies, in one frame; the reason then fades in.
            var swap = Transaction()
            swap.disablesAnimations = true
            withTransaction(swap, returned)
            form.error = reason
        }
    }

    #if DEBUG
    /// `--new-session` opens the sheet; `--prompt-text`, `--demo-agent codex`, `--attach <n>`, `--attach-failed`,
    /// `--pick-folder`, `--new-session-pick worktree,account,computer,notab`, `--long-names`, `--start`, `--drawer` and
    /// `--dictate` set it up for a screenshot. `NewSessionDebug` has the demo's start.
    private func debugLaunch() async {
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? { arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } }
        guard arguments.contains("--new-session") else { return }
        try? await Task.sleep(for: .milliseconds(1200))
        if let text = value("--prompt-text") {
            prompt = text
            promptSelection = NSRange(location: text.utf16.count, length: 0)
        }
        if value("--demo-agent") == "codex" { agent = .codex }
        if arguments.contains("--attach-failed"), let id = attachments.reserve(preview: NewSessionDebug.picture(0), in: draft, refetch: { nil }) {
            attachments.fail(id, "The photo couldn't be loaded.", in: draft)
        }
        for n in 0..<(value("--attach").flatMap(Int.init) ?? 0) {
            if let data = NewSessionDebug.picture(n).jpegData(compressionQuality: 0.8) { attachments.add(data, to: draft) }
        }
        if arguments.contains("--pick-folder") { project = tools.projects.first }
        if arguments.contains("--long-names") { project = NewSessionDebug.longFolder }
        // The tab choice is kept between launches: each shot starts from the default.
        openOnMac = true
        for pick in value("--new-session-pick")?.split(separator: ",") ?? [] {
            switch pick {
            case "worktree": form.worktree = true
            case "account": accountID = accounts.first { !$0.active && !gauge($0).out }?.id
            case "computer": macID = hosts.first { $0.macID != defaultMac }?.macID
            case "notab": openOnMac = false
            default: break
            }
        }
        if arguments.contains("--start") {
            try? await Task.sleep(for: .milliseconds(600))
            tapStart()
        }
        if arguments.contains("--dictate") { await dictation.begin() }
        if let mode = value("--drawer") {
            try? await Task.sleep(for: .milliseconds(900))
            attach.open(key: draft, tools: tools, reduceMotion: reduceMotion)
            if mode == "large" { try? await Task.sleep(for: .milliseconds(900)); attach.drawer.toggleDetent() }
        }
    }
    #endif
}

@Observable
final class NewSessionForm {
    nonisolated deinit {}

    var macID: String?
    var prompt = ""
    var project: RemoteProject?
    var choices = NewSessionChoices()
    var agent: AgentProvider { get { choices.agent } set { choices.agent = newValue } }
    var modelID: String? { get { choices.current.modelID } set { choices.current.modelID = newValue } }
    var effort: Effort? { get { choices.current.effort } set { choices.current.effort = newValue } }
    var worktree: Bool { get { choices.worktree } set { choices.worktree = newValue } }
    var accountID: String? { get { choices.current.accountID } set { choices.current.accountID = newValue } }
    /// The computer whose saved choices the sheet was last given.
    var seeded: String?
    var key = UUID().uuidString.lowercased()
    let draft = "new-session-" + UUID().uuidString.lowercased()
    /// Why the last start didn't happen, kept with the draft so a page left while it started says so when it comes back.
    var error: String?
    /// Left with Back while it started.
    var hidden = false
}
