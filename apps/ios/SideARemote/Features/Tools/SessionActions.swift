import Observation
import SideAProtocol
import SideASessionKit
import SideARemoteShared
import SwiftUI

@Observable
final class SessionActions {
    nonisolated deinit {}

    struct Port: Identifiable, Hashable {
        let session: SessionKey
        let port: Int
        var id: String { "\(session):\(port)" }
    }

    struct Terminal: Identifiable {
        let model: TerminalModel
        var id: String { model.name }
    }

    enum BusyKey: Hashable {
        case session(SessionKey)
        case show(String)
        case quitIdle
        case pin(SessionKey)
        case snooze(SessionKey)
        case archive(SessionKey)
        case compact(SessionKey)
        case review(SessionKey)
        case settings(SessionKey)
        case rename(SessionKey)
        case stopPort(Port)
        case fork(SessionKey)
        case resume(String)
        case cancelMove(String)
        case checkMove(String)
        case copy(String)
    }

    var terminal: Terminal?
    var restarting: RemoteSession?
    var continuing: RemoteSession?
    var moving: RemoteSession?
    var quitting: QuitAsk?
    var quittingIdle: QuitIdleAsk?
    var replying: RemoteSession?
    var renaming: RemoteSession?
    var newTitle = ""
    var stopping: Port?
    var previewing: Port?
    var started: HostedSession?
    private(set) var successes = 0
    var failure: String? { didSet { if failure != nil { failures += 1 } } }
    private(set) var failureTitle = ""
    private(set) var failures = 0
    private(set) var busy: Set<BusyKey> = []

    @ObservationIgnored weak var host: AppModel?
    @ObservationIgnored private(set) weak var mac: AppModel?

    var tools: MacTools? { (mac ?? host)?.tools }
    var model: AppModel? { mac ?? host }

    func on(_ model: AppModel) -> SessionActions {
        if mac !== model { mac = model }
        return self
    }

    func openTerminal(_ name: String) {
        guard let tools else { return }
        Task {
            let model = await tools.terminal(name)
            terminal = Terminal(model: model)
        }
    }

    func run(_ key: BusyKey, on target: AppModel? = nil, working: String? = nil, failed: String,
             _ work: @escaping (MacTools, AppModel) async throws -> Void) {
        guard let target = target ?? model, !busy.contains(key) else { return }
        let tools = target.tools
        busy.insert(key)
        let pill = working.map { Pill.working($0) }
        Task {
            defer {
                busy.remove(key)
                if let pill { Pill.end(pill) }
            }
            do { try await work(tools, target) } catch ToolError.cancelled {} catch {
                failureTitle = failed
                failure = MacTools.message(error, host: target.mac.kind)
            }
        }
    }

    func isBusy(_ key: BusyKey) -> Bool { busy.contains(key) }

    func continueOnPhone(_ session: RemoteSession) {
        run(.session(session.id), failed: "Couldn't Continue on \(ThisDevice.kind)") { tools, _ in
            let hosted = try await tools.continueOnPhone(session.id)
            self.successes += 1
            self.started = hosted
        }
    }

    func showOnMac(_ name: String) {
        run(.show(name), failed: "Couldn't Open It\(model.map { " on \($0.mac.name)" } ?? "")") { tools, model in
            try await tools.showOnMac(name)
            self.successes += 1
            Pill.show("Opened on \(model.mac.name)")
        }
    }

    static func stopAsks(_ session: RemoteSession) -> Bool {
        [.working, .needsYou].contains(SessionPhase(session)) || (session.backgroundTasks ?? 0) > 0
    }

    /// A Quit waiting on its answer. One a row asked opens from that row; any other, from the page.
    struct QuitAsk: Identifiable {
        let session: RemoteSession
        let title: String
        let fromRow: Bool
        var id: SessionKey { session.id }
    }

    /// Every Quit asks first, idle or not, from a row's swipe and menu as from the session's title: one path and one
    /// dialog (`QuitConfirmation`), so they can't come to differ.
    func requestQuit(_ session: RemoteSession, fromRow: Bool = false) {
        quitting = QuitAsk(session: session, title: model?.tools.title(for: session) ?? session.title, fromRow: fromRow)
    }

    func requestStop(_ port: Port) {
        if model?.sessions.session(port.session).map(Self.stopAsks) ?? true { stopping = port } else { stopServer(port) }
    }

    func quit(_ session: RemoteSession) {
        run(.session(session.id), failed: "Couldn't Quit the Session") { tools, model in
            let wasEnded = model.sessions.ended.contains(session.id)
            model.sessions.markEnded([session.id])
            do { try await tools.quit(session.id) } catch {
                model.sessions.restoreEnded(session.id, wasEnded: wasEnded)
                throw error
            }
            self.successes += 1
            Pill.show("Session quit")
        }
    }

    /// A row's ask quits exactly its own sessions, each as its own Quit does; the Mac page's asks the Mac to quit by its rule.
    func quitIdle(_ ask: QuitIdleAsk) {
        switch ask.scope {
        case .listed(let sessions, _):
            run(.quitIdle, working: sessions.count > 1 ? "Quitting" : nil,
                failed: sessions.count > 1 ? "Couldn't Quit Every Session" : "Couldn't Quit the Session") { tools, model in
                let done = await Self.quitEach(sessions, current: { model.sessions.session($0) }, quit: { try await tools.quit($0) })
                if !done.quit.isEmpty {
                    self.successes += 1
                    model.sessions.markEnded(done.quit)
                    Pill.show(Self.quitIdleDone(done.quit.count))
                }
                if let failure = done.failure { throw failure }
            }
        case .mac:
            run(.quitIdle, failed: "Couldn't Quit Idle Sessions") { tools, model in
                let quit = try await tools.quitIdle(olderThanMinutes: Self.idleMinutes)
                self.successes += 1
                model.sessions.markEnded(quit)
                Pill.show(Self.quitIdleDone(quit.count))
            }
        }
    }

    func setPinned(_ session: RemoteSession, _ pinned: Bool, undoable: Bool = true, on target: AppModel? = nil) {
        guard let conversation = session.conversationID else { return }
        run(.pin(session.id), on: target, failed: pinned ? "Couldn't Pin It" : "Couldn't Unpin It") { tools, model in
            _ = try await tools.change(conversation, HistoryChange(pinned: pinned), seed: session.historySeed)
            guard undoable else { return }
            Pill.undoable(pinned ? "Pinned" : "Unpinned") { self.setPinned(session, !pinned, undoable: false, on: model) }
        }
    }

    func snooze(_ session: RemoteSession, _ choice: SessionSnooze.Choice?, until: Date? = nil, undoable: Bool = true, on target: AppModel? = nil) {
        guard let target = target ?? model else { return }
        let before = target.tools.snooze(of: session)
        run(.snooze(session.id), on: target, failed: choice == nil ? "Couldn't Wake It" : "Couldn't Snooze It") { tools, model in
            try await tools.snooze(session, choice, until: until ?? choice?.until())
            guard undoable else { return }
            // An older Mac answers a snooze it drops at once with none; there is nothing to undo then.
            let snoozed = tools.snooze(of: session)
            if choice != nil, snoozed == nil { return }
            let text = snoozed.map { "Snoozed · \($0.untilText)" } ?? "Woken"
            Pill.undoable(text) {
                self.snooze(session, before?.choice, until: before?.until.map { Date(timeIntervalSince1970: $0) }, undoable: false, on: model)
            }
        }
    }

    /// Out of History, as there; the Mac unpins what it archives, so Undo pins it again when it was pinned.
    func archive(_ session: RemoteSession) {
        guard let conversation = session.conversationID, let tools else { return }
        let wasPinned = tools.isPinned(session)
        run(.archive(session.id), failed: "Couldn't Archive It") { tools, model in
            _ = try await tools.change(conversation, HistoryChange(archived: true), seed: session.historySeed)
            Pill.undoable("Archived") {
                self.run(.archive(session.id), on: model, failed: "Couldn't Unarchive It") { tools, _ in
                    _ = try await tools.change(conversation, wasPinned ? HistoryChange(pinned: true) : HistoryChange(archived: false), seed: session.historySeed)
                }
            }
        }
    }

    func compact(_ session: RemoteSession) {
        run(.compact(session.id), working: "Compacting", failed: "Couldn't Compact") { tools, _ in
            try await tools.compact(session.id)
            self.successes += 1
            Pill.show("Compacted")
        }
    }

    func review(_ session: RemoteSession) {
        run(.review(session.id), working: "Starting review", failed: "Couldn't Start the Review") { tools, _ in
            try await tools.review(session.id)
            self.successes += 1
            Pill.show("Review started")
        }
    }

    func change(_ session: RemoteSession, _ change: SettingsChange, title: String) {
        // Asked for together they are made one after another, and one that fails leaves those before it changed.
        let several = [change.model != nil, change.effort != nil, change.mode != nil, change.fast != nil].count(where: \.self) > 1
        run(.settings(session.id), failed: several ? "Couldn't Change Every Setting" : "Couldn't Change Its Settings") { tools, model in
            let result = try await tools.change(session, change, title: title)
            self.successes += 1
            if result.nextTurn { model.transcripts.notice("\(title.prefix(1).uppercased() + title.dropFirst()) from its next turn.", in: session.id) }
        }
    }

    func rename(_ session: RemoteSession, to title: String) {
        guard let conversation = session.conversationID else { return }
        run(.rename(session.id), failed: "Couldn't Rename It") { tools, _ in
            _ = try await tools.change(conversation, HistoryChange(title: title.trimmingCharacters(in: .whitespacesAndNewlines)), seed: session.historySeed)
            self.successes += 1
        }
    }

    func stopServer(_ port: Port) {
        run(.stopPort(port), failed: "Couldn't Stop :\(String(port.port))") { tools, _ in
            try await tools.stopServer(port.session, port: port.port)
            self.successes += 1
            Pill.show("Stopped :\(String(port.port))")
        }
    }

    func fork(_ session: RemoteSession) {
        run(.fork(session.id), working: "Forking", failed: "Couldn't Fork") { tools, _ in
            let hosted = try await tools.fork(session)
            self.successes += 1
            Pill.show("Forked")
            self.started = hosted
        }
    }

    /// Forks by `fork(_:)` can start here: Claude forks a live conversation; Codex only one that isn't running,
    /// and a live row's always is.
    static func canFork(_ session: RemoteSession, tools: MacTools) -> Bool {
        tools.can(.hosted) && !session.headless && session.conversationID != nil && session.cwd != nil && session.agent == .claude
    }

    struct Resume: Hashable {
        var fork = false
        var worktree = false
        var model: String?
        var accountID: String?
    }

    func resume(_ past: PastSession, _ choice: Resume = Resume(), then: ((HostedSession) -> Void)? = nil) {
        guard let cwd = past.cwd else { return }
        let start = StartHosted(cwd: cwd, agent: past.agent, model: choice.model, worktree: choice.worktree,
                                accountID: choice.accountID, resume: past.id, fork: choice.fork)
        run(.resume(past.id), failed: choice.fork ? "Couldn't Fork" : "Couldn't Resume It") { tools, _ in
            let hosted = try await tools.start(start, key: UUID().uuidString.lowercased())
            self.successes += 1
            if let then { then(hosted) } else { self.started = hosted }
        }
    }
}

extension EnvironmentValues {
    @Entry var onResumed: ((HostedSession) -> Void)?
}

private func present<T>(_ binding: Binding<T?>) -> Binding<Bool> {
    Binding { binding.wrappedValue != nil } set: { if !$0 { binding.wrappedValue = nil } }
}

extension View {
    func sessionActions() -> some View { modifier(SessionActionsHost()) }
}

private struct SessionActionsHost: ViewModifier {
    @Environment(AppModel.self) private var hostModel
    @State private var actions = SessionActions()
    @Environment(\.sidebarSelection) private var sidebarSelection

    private var model: AppModel { actions.model ?? hostModel }

    func body(content: Content) -> some View {
        @Bindable var actions = actions
        content
            .environment(actions)
            .onAppear { actions.host = hostModel }
            .sheet(item: $actions.restarting) { session in
                RestartSheet(session: session) { actions.started = $0 }
                    .environment(model)
            }
            .sheet(item: $actions.moving) { session in
                MoveSheet(session: session)
                    .environment(model)
            }
            .confirmationDialog("Continue on \(ThisDevice.kind)?", isPresented: Binding { actions.continuing != nil } set: { if !$0 { actions.continuing = nil } },
                                titleVisibility: .visible, presenting: actions.continuing) { session in
                Button("Continue on \(ThisDevice.kind)") { actions.continueOnPhone(session) }
            } message: { _ in
                Text("It closes on \(model.mac.name) and picks up here, in a terminal Side A keeps.")
            }
            .modifier(QuitConfirmation(actions: actions, model: model))
            .modifier(QuitIdleConfirmation(actions: actions, model: model))
            .confirmationDialog("Stop the server on :\(String(actions.stopping?.port ?? 0))?", isPresented: present($actions.stopping),
                                titleVisibility: .visible, presenting: actions.stopping) { port in
                Button("Stop Server", role: .destructive) { actions.stopServer(port) }
            }
            .sheet(item: $actions.replying) { session in
                ComposerSheet(sessionID: session.id)
                    .environment(model)
            }
            .alert("Rename", isPresented: present($actions.renaming), presenting: actions.renaming) { session in
                TextField("Title", text: $actions.newTitle)
                Button("Rename") { actions.rename(session, to: actions.newTitle) }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $actions.previewing) { port in
                PreviewSheet(port: port)
                    .environment(model)
            }
            .navigationDestination(item: sidebarSelection == nil ? $actions.started : .constant(nil)) { StartingSessionView(started: $0).environment(model) }
            .onChange(of: actions.started) { _, started in
                guard let started, let sidebarSelection else { return }
                sidebarSelection.wrappedValue = .starting(started.name, mac: model.macID)
                actions.started = nil
            }
            .sensoryFeedback(.success, trigger: actions.successes)
            .sensoryFeedback(.error, trigger: actions.failures)
            .fullScreenCover(item: $actions.terminal) { terminal in
                TerminalScreen(name: terminal.model.name, model: terminal.model)
                    .environment(model)
            }
            .alert(actions.failureTitle, isPresented: Binding { actions.failure != nil } set: { if !$0 { actions.failure = nil } }) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(actions.failure ?? "")
            }
    }
}
