import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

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
    private var agent: AgentProvider { form.provider.agent }
    private var providerName: String { tools.providerName(form.provider) }
    private var modelID: String? { form.modelID }
    private var effort: Effort? { form.effort }
    private var worktree: Bool { form.worktree }
    private var accountID: String? { get { form.accountID } nonmutating set { form.accountID = newValue } }
    private var key: String { get { form.key } nonmutating set { form.key = newValue } }
    private var error: String? { get { form.error } nonmutating set { form.error = newValue } }
    private var draft: String { form.draft }
    @AppStorage(PrefKey.openOnMac) private var openOnMac = true
    @State private var loadError: String?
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
    @State private var composed: CGRect = .zero
    @State private var risingFrom: CGRect?
    @State private var startingCard: CGRect = .zero
    @State private var settling: CGRect?
    @State private var pageWidth: CGFloat = 390
    @Environment(\.dynamicTypeSize) private var typeSize

    static let zoomID = "new-session"

    struct Launch: Equatable {
        let turn: TranscriptStore.Outgoing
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
    static func target(picked: String?, shown: String?, last: String?, hosts: [String]) -> String? {
        if let picked { return picked }
        return [shown, last].compactMap(\.self).first(where: hosts.contains) ?? hosts.first
    }
    private var tools: MacTools { model.tools }
    private var noFolders: Bool { tools.projects.isEmpty && !loading && project == nil }
    private var composerHidden: Bool { noFolders && launch == nil }
    private var hasPrompt: Bool { !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    @State private var now = Date.now
    /// Only live or briefly reconnecting hosts can start a new session; offline hosts keep the draft editable until back.
    private var disconnected: Bool {
        !ConnectionNotice.takesAnswers(model.mac.shown, now: now, tried: model.mac.lastTriedAt)
    }
    private var canStart: Bool {
        project != nil && hasPrompt && launch == nil && !uploading && !dictation.isBusy && !disconnected && tools.launchProviders.contains { $0.id == form.provider && $0.installed }
    }
    private var attachments: ComposerAttachments { tools.attachments }
    private var canAttach: Bool { tools.canAttach(to: agent) }
    private var photoKey: SessionKey? { canAttach ? draft : nil }
    private var uploading: Bool { attachments.isUploading(draft) }
    private var hasDraft: Bool {
        hasPrompt || !attachments.items(draft).isEmpty || dictation.holdsRecording
    }
    private var photoRoom: Int { attach.room(photoKey, tools: tools) }
    private var models: [ModelOption] { tools.models(for: agent, providerID: form.provider.instanceID) }
    private var chosenModel: ModelOption? { models.first { $0.id == modelID } }
    private var accounts: [RemoteAccount] { form.provider.accounts(in: model.accounts.accounts).filter(\.ready) }
    private var pinned: RemoteAccount? { accounts.first { $0.id == accountID } }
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
                        StartingTitleMenu(tools: tools)
                    }
                }
                .toolbar { toolbar }
                .sensoryFeedback(.selection, trigger: project?.id)
                .sensoryFeedback(.selection, trigger: form.provider)
                .navigationDestination(isPresented: $picking) { ProjectPicker(selection: Bindable(form).project).environment(model) }
        }
        .frame(idealHeight: wide ? 540 : nil)
        .interactiveDismissDisabled(launch != nil || dictation.isBusy || attach.strip.holdsTouch)
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .attachments(attach, key: photoKey, tools: tools)
        .onChange(of: ObjectIdentifier(tools.attachments), initial: true) {
            if let held, held !== tools.attachments { held.rehome(draft, to: tools.attachments) }
            held = tools.attachments
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: starts)
        .sensoryFeedback(.error, trigger: error) { _, new in new != nil }
        .task(id: model.macID) { await load() }
        .onChange(of: model.macID) { project = nil; loading = true }
        .onChange(of: form.provider) {
            if form.provider.instanceID != nil || (form.provider.agent != .claude && form.provider.agent != .codex) {
                form.choices.launchBoth = false
            }
            keepOffered()
        }
        .onChange(of: tools.options) { chooseAvailableProvider(); keepOffered() }
        .onChange(of: modelID) { keepOffered() }
        .onChange(of: prompt) { newDraftStarted() }
        .onAppear { focused = true }
        .modifier(ConnectionClock(state: model.mac.shown, tried: model.mac.lastTriedAt, now: $now))
        .confirmationDialog(outTitle, isPresented: $confirmingOut, titleVisibility: .visible) { outChoices }
        #if DEBUG
        .task { await debugLaunch() }
        #endif
    }

    private var title: String {
        if let launch { return launch.title }
        let fits = NewSessionStart.fits(pageWidth - 176, .headline, size: UIContentSizeCategory(typeSize))
        return noFolders ? "New Session" : NewSessionContext.title(form, providerName: providerName, loading: loading, fits: fits)
    }

    private var subtitle: String {
        if let launch { return launch.project }
        if noFolders { return model.mac.name }
        return NewSessionStart.subtitle(computer: asksMac ? model.mac.name : nil, login: login, worktree: worktree && project?.gitRoot != nil,
                                        noTab: canOpenTab && !openOnMac ? "No \(model.mac.kind.titleNoun) tab" : nil,
                                        fits: NewSessionStart.fits(pageWidth - 148, .caption1, size: UIContentSizeCategory(typeSize)))
    }

    @ViewBuilder private var page: some View {
        ZStack(alignment: .top) {
            Color.clear
                .contentShape(.rect)
                .onTapGesture { if launch == nil { focused = true } }
            if let launch {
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

    private var bottom: some View {
        VStack(spacing: Space.xs) {
            if launch == nil {
                notices
                if attach.strip.isShown {
                    RecentStripView(strip: attach.strip)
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
                        .transition(.opacity.animation(Motion.smooth(reduceMotion).delay(0.15)))
                }
                ComposerField(text: Bindable(form).prompt, selection: $promptSelection, isFocused: $focused, placeholder: "What should \(providerName) do?",
                              label: "Prompt", minLines: 3, maxLines: maxLines, insets: UIEdgeInsets(top: 12, left: Space.m, bottom: 2, right: Space.m),
                              field: attach.field, paste: disconnected ? nil : attach.target, landing: dictation.landing)
                    .heldWhileDictating(dictation)
                    .mask {
                        VStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 10)
                            Color.black
                        }
                    }
            }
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

    private var maxLines: Int { max(3, Int((room - 160) / 24)) }

    private var bar: some View {
        ComposerBar(dictation: dictation) {
            if canAttach {
                AttachButton(surface: attach, key: draft, tools: tools, diameter: 44, label: "Attach photos", bare: true)
                    .disabled(photoRoom == 0)
                    .needsMac()
                    .opacity(disconnected ? 0.35 : 1)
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
            return NewSessionStart.Chip(title: providerName, effort: nil)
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
            if agent == .antigravity {
                let mode = form.choices.current.permissionMode ?? .default
                ModelEffortSheet(models: models, offersDefault: true, modelID: Bindable(form).modelID, effort: Bindable(form).effort,
                                 mode: .init(offered: PermissionMode.offered(agent, current: mode), current: mode, busy: false),
                                 apply: { if let mode = $0.mode { form.choices.current.permissionMode = mode } })
            } else {
                ModelEffortSheet(models: models, offersDefault: true, modelID: Bindable(form).modelID, effort: Bindable(form).effort)
            }
        }
    }

    private var startButton: some View {
        let briefReconnect = !disconnected && model.mac.isAway
        return Button(action: tapStart) {
            ComposerRound(symbol: briefReconnect ? SendsWhenConnected.symbol : "arrow.up",
                          foreground: canStart ? AnyShapeStyle(Color.white) : AnyShapeStyle(.tertiary),
                          fill: canStart ? AnyShapeStyle(.tint) : AnyShapeStyle(Color(.tertiarySystemFill)))
        }
        .buttonStyle(.plain)
        .disabled(!canStart)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel(briefReconnect ? "Start When Connected" : "Start")
        .accessibilityHint(disconnected ? "\(model.mac.name) is offline. Draft is kept." : "")
        .animation(Motion.snappy(reduceMotion), value: canStart)
    }

    private var notices: some View {
        Group {
            if let error {
                ComposerNotice(symbol: "exclamationmark.triangle.fill", title: "Didn't start", detail: error, tone: AnyShapeStyle(Color.destructive))
            } else if disconnected {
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

    private var startingOn: RemoteAccount? { pinned ?? inUse }

    private func gauge(_ account: RemoteAccount) -> AccountGauge {
        AccountGauge(account, now: .now, fableMode: tools.autopilot?.fableMode == true)
    }

    private var login: NewSessionStart.Login? {
        guard let account = startingOn else { return nil }
        let gauge = gauge(account)
        return NewSessionStart.Login(name: account.name, left: gauge.tightest?.left, out: gauge.out)
    }

    private var accountOut: NewSessionStart.Out? {
        guard let account = startingOn else { return nil }
        return NewSessionStart.Out(gauge(account), others: accounts.map(gauge))
    }

    private var outTitle: String {
        guard let out = accountOut else { return "" }
        return out.back.map { "\(out.account.name) is out, back \(Formatting.until($0, now: .now))" } ?? "\(out.account.name) is out"
    }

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

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Group {
                if launch == nil {
                    Button("Cancel", systemImage: "xmark") { hasDraft ? (discarding = true) : leave() }
                        .keyboardShortcut(.cancelAction)
                } else {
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

    private var folders: [RemoteProject] {
        guard let project, !recent.contains(where: { $0.id == project.id }) else { return recent }
        return [project] + recent
    }
}

extension NewSessionSheet {
    private func load() async {
        // Before anything is awaited, so what is picked while the computer answers isn't overwritten when it does.
        seed()
        loading = tools.recentProjects.isEmpty || tools.options == nil
        async let options: Void = tools.loadOptions(force: true)
        loadError = nil
        do { try await tools.loadProjects() } catch { if !Task.isCancelled { loadError = MacTools.message(error) } }
        await options
        // Cancelled when another computer is picked: what follows is that computer's load to do.
        guard !Task.isCancelled else { return }
        loading = false
        if project == nil { project = recent.first }
        if noFolders { focused = false }
        chooseAvailableProvider()
        keepOffered()
    }

    private func seed() {
        guard form.seeded != model.macID else { return }
        let opening = form.seeded == nil
        if project == nil || !opening { project = tools.recentProjects.first }
        form.seeded = model.macID
        form.choices = NewSessionChoices.seeded(ListPrefsStore.newSession(mac: model.macID), opening: opening, agent: agent,
                                                agents: tools.options?.agents ?? [], providerID: form.provider.instanceID)
        chooseAvailableProvider()
        keepOffered()
    }

    private func chooseAvailableProvider() {
        guard form.provider.instanceID == nil, tools.options != nil || !tools.can(.providers) else { return }
        let providers = tools.launchProviders
        guard !providers.contains(where: { $0.id == form.provider && $0.installed }),
              let first = providers.first(where: \.installed) else { return }
        form.provider = first.id
    }

    private func keepOffered() {
        let offered = form.choices.offered(models: tools.options == nil ? nil : models, accounts: accounts.map(\.id))
        if offered != form.choices { form.choices = offered }
    }

    private func leave() {
        startTask?.cancel()
        // Thrown away, not finished: closing the sheet would otherwise send what's being said.
        dictation.cancel()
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
        if !agent.supportsLegacyActions, !attachments.items(draft).isEmpty {
            error = agent.photosUnavailable + " Remove the photos to start."
            return
        }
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
        // Preserve this turn ID when the session arrives so its bubble and photos keep their identity.
        let shown = Launch(turn: TranscriptStore.Outgoing(id: UUID().uuidString.lowercased(), text: text, at: tapped, state: .sending), draft: draft,
                           title: NewSessionStart.title(prompt: text, folder: project.path), project: project.name, agent: request.agent, chip: chip)
        attachments.preview(draft, as: shown.turn.id)
        starts += 1
        error = nil
        form.hidden = false
        risingFrom = reduceMotion || composed.isEmpty ? nil
            : CGRect(x: composed.minX, y: composed.minY, width: composed.width, height: max(0, composed.height - StartingComposerContent.fieldHeight))
        settling = nil
        // The keyboard goes down as the prompt rises: the session's page has none. Down before the field goes, or it
        // vanishes rather than slides.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        focused = false
        if reduceMotion { withAnimation(Motion.smooth(true)) { launch = shown } } else { launch = shown }
        startTask = Task {
            defer { waitingForMac = false }
            do {
                #if DEBUG
                try await NewSessionDebug.pace(tools)
                #endif
                let hosted = try await tools.start(request, key: key) { waitingForMac = true }
                let shouldLaunchCompanion = form.choices.launchBoth
                    && form.provider.instanceID == nil
                    && (request.agent == .claude || request.agent == .codex)
                    && project.gitRoot != nil
                let companionBase = form.choices.baseBranch
                let companionKey = "\(key)-companion"
                model.transcripts.started(hosted.name, prompt: text, at: tapped, id: shown.turn.id)
                _ = attachments.take(draft, for: shown.turn.id)
                NewSessionStart.chips[hosted.name] = shown.chip
                dictation.cancel()
                ListPrefsStore.recordNewSession(agent: request.agent, modelID: choice.modelID, effort: choice.effort, worktree: worktree,
                                                mac: model.macID, providerID: request.providerID)
                ListPrefsStore.setLastHost(model.macID)
                onStarted(hosted, model)
                root.newSession = NewSessionForm()
                if shouldLaunchCompanion {
                    let companion: AgentProvider = request.agent == .claude ? .codex : .claude
                    let companionRequest = StartHosted(
                        cwd: project.path,
                        agent: companion,
                        worktree: true,
                        prompt: text,
                        attachments: companion.supportsLegacyActions ? photos : [],
                        openOnMac: canOpenTab && openOnMac ? true : nil,
                        baseBranch: companionBase
                    )
                    Task {
                        do {
                            _ = try await tools.start(companionRequest, key: companionKey)
                        } catch {
                            model.transcripts.notices[hosted.name] = "\(companion.title) companion didn't start: \(MacTools.message(error))"
                        }
                    }
                }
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
            var swap = Transaction()
            swap.disablesAnimations = true
            withTransaction(swap, returned)
            form.error = reason
        }
    }

    #if DEBUG
    private func debugLaunch() async {
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? { arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } }
        guard arguments.contains("--new-session") else { return }
        try? await Task.sleep(for: .milliseconds(1200))
        if let text = value("--prompt-text") {
            prompt = text
            promptSelection = NSRange(location: text.utf16.count, length: 0)
        }
        if value("--demo-agent") == "codex" { form.provider = RemoteProvider(.codex) }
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
            if mode == "camera" { attach.openCamera(key: draft, tools: tools) } else { attach.openPhotos(key: draft, tools: tools) }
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
    var provider: RemoteProvider { get { choices.provider } set { choices.provider = newValue } }
    var modelID: String? { get { choices.current.modelID } set { choices.current.modelID = newValue } }
    var effort: Effort? { get { choices.current.effort } set { choices.current.effort = newValue } }
    var worktree: Bool { get { choices.worktree } set { choices.worktree = newValue } }
    var accountID: String? { get { choices.current.accountID } set { choices.current.accountID = newValue } }
    var seeded: String?
    var key = UUID().uuidString.lowercased()
    let draft = "new-session-" + UUID().uuidString.lowercased()
    var error: String?
    var hidden = false
}
