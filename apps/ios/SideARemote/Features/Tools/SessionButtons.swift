import SideAProtocol
import SideARemoteShared
import SwiftUI

struct TerminalButton: View {
    let session: RemoteSession?
    var title = "Terminal"
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let name = session?.hosted, model.tools.can(.terminal) {
            Button(title, systemImage: "terminal") { actions.on(model).openTerminal(name) }
        }
    }
}

struct ShowOnMacButton: View {
    let name: String?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let name, model.tools.can(.hostedShow) {
            Button(model.tools.onMac(name) ? "Show on \(model.mac.name)" : "Open on \(model.mac.name)", systemImage: "macwindow") {
                actions.on(model).showOnMac(name)
            }
            .disabled(actions.isBusy("show-\(name)"))
        }
    }
}

struct ContinueButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, session.hosted == nil, session.abilities.contains(.continueOnPhone), model.tools.can(.continueOnPhone) {
            Button("Continue on \(ThisDevice.kind)", systemImage: ThisDevice.symbol) { actions.on(model).continuing = session }
                .disabled(actions.isBusy(session.id))
        }
    }
}

struct RestartButton: View {
    let session: RemoteSession?
    var title = "Restart Fresh…"
    var symbol: String? = "arrow.trianglehead.counterclockwise"
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, !session.headless, model.tools.can(.restart) {
            Button { actions.on(model).restarting = session } label: {
                if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
            }
        }
    }
}

struct QuitButton: View {
    let session: RemoteSession?
    var title = "Quit Session…"
    /// In a swipe action the button is red but not `.destructive`: UIKit takes that role as "this row is deleted" and
    /// removes the cell at once, and a quit that asks first (or fails) leaves the row in the data, so the next list
    /// update trips "invalid number of items in section" and aborts the app.
    var swipe = false
    /// In a row's swipe or menu: the dialog opens from the row (`QuitConfirmation`).
    var inRow = false
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    static func role(swipe: Bool) -> ButtonRole? { swipe ? nil : .destructive }

    var body: some View {
        if let session, !session.headless, model.tools.can(.quit) {
            Button(title, systemImage: "xmark.circle", role: Self.role(swipe: swipe)) { actions.on(model).requestQuit(session, fromRow: inRow) }
                .tint(swipe ? .red : nil)
                .disabled(actions.isBusy(session.id))
        }
    }
}

/// The one Quit dialog. On a row (`row` set) it opens from that row for the quit the row asked, as Mail's do; on the page
/// (`row` nil) it takes every other, as the title menu's.
struct QuitConfirmation: ViewModifier {
    let actions: SessionActions
    let model: AppModel
    var row: SessionKey?

    static func title(_ name: String) -> String { "Quit \u{201C}\(name)\u{201D}?" }

    static func shows(_ ask: SessionActions.QuitAsk?, row: SessionKey?) -> Bool {
        guard let ask else { return false }
        return row.map { ask.fromRow && ask.id == $0 } ?? !ask.fromRow
    }

    func body(content: Content) -> some View {
        if row == nil {
            // The title's menu has closed by the time this asks: it opens from the top of the page, under the title, rather
            // than from wherever the middle of the page happens to be.
            content.overlay(alignment: .top) { dialog(Color.clear.frame(width: 1, height: 1).allowsHitTesting(false)) }
        } else {
            dialog(content)
        }
    }

    private func dialog(_ source: some View) -> some View {
        let shown = Self.shows(actions.quitting, row: row)
        return source.confirmationDialog(Self.title(actions.quitting?.title ?? ""), isPresented: Binding { shown } set: { if !$0, shown { actions.quitting = nil } },
                                         titleVisibility: .visible, presenting: shown ? actions.quitting : nil) { ask in
            Button("Quit Session", role: .destructive) { actions.on(model).quit(ask.session) }
        }
    }
}

struct PortButtons: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, model.tools.can(.ports) {
            ForEach(session.ports ?? [], id: \.port) { port in
                Button("Preview :\(String(port.port))", systemImage: "safari") {
                    actions.on(model).previewing = SessionActions.Port(session: session.id, port: port.port)
                }
                Button(SessionActions.stopAsks(session) ? "Stop Server on :\(String(port.port))…" : "Stop Server on :\(String(port.port))", systemImage: "stop.circle") {
                    actions.on(model).requestStop(SessionActions.Port(session: session.id, port: port.port))
                }
            }
        }
    }
}

struct QuitIdleButton: View {
    var title = "Quit Idle Sessions…"
    var swipe = false
    /// The sessions of the row it belongs to: it quits exactly those of them that are idle. Nil on the Mac's page, where
    /// the Mac's own rule picks them.
    var listed: [RemoteSession]?
    /// In a row's swipe or menu: the dialog opens from that row, which carries `QuitIdleConfirmation`.
    var inRow = false
    /// The button is the row: the dialog opens from it.
    var isRow = false
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    private var scope: SessionActions.QuitIdleAsk.Scope? {
        if let listed { return SessionActions.quitIdleScope(listed: listed) }
        return SessionActions.quitIdleScope(mac: model.sessions.sessions, pinned: model.tools.isPinned) { model.tools.snooze(of: $0) != nil }
    }

    var body: some View {
        if model.tools.can(.quit), let scope {
            // In a form row the role reddens only the words; the row's icon takes the list item tint, the accent unless named.
            let button = Button(title, systemImage: "xmark.circle", role: QuitButton.role(swipe: swipe)) {
                actions.on(model).requestQuitIdle(scope, fromRow: inRow || isRow)
            }
            .tint(swipe ? .red : nil)
            .listItemTint(Color.destructive)
            .disabled(actions.isBusy(SessionActions.quitIdleKey))
            if isRow { button.modifier(QuitIdleConfirmation(actions: actions, model: model, row: model.macID)) } else { button }
        }
    }
}

/// The one Quit Idle dialog, as `QuitConfirmation` is Quit's. On a Mac's row (`row`, that Mac's id) it opens from the row
/// for the ask the row made; on the page (`row` nil) it takes any other.
struct QuitIdleConfirmation: ViewModifier {
    let actions: SessionActions
    let model: AppModel
    var row: String?

    static func shows(_ ask: SessionActions.QuitIdleAsk?, row: String?) -> Bool {
        guard let ask else { return false }
        return row.map { ask.fromRow && ask.mac == $0 } ?? !ask.fromRow
    }

    func body(content: Content) -> some View {
        if row == nil {
            content.overlay(alignment: .top) { dialog(Color.clear.frame(width: 1, height: 1).allowsHitTesting(false)) }
        } else {
            // A row that goes while it asks takes the question with it, so it doesn't come back with the row.
            dialog(content).onDisappear { if Self.shows(actions.quittingIdle, row: row) { actions.quittingIdle = nil } }
        }
    }

    private func dialog(_ source: some View) -> some View {
        let shown = Self.shows(actions.quittingIdle, row: row)
        return source.confirmationDialog(actions.quittingIdle?.title ?? "", isPresented: Binding { shown } set: { if !$0, shown { actions.quittingIdle = nil } },
                                         titleVisibility: .visible, presenting: shown ? actions.quittingIdle : nil) { ask in
            Button("Quit Idle Sessions", role: .destructive) { actions.on(model).quitIdle(ask) }
        } message: { ask in
            if let message = ask.message { Text(message) }
        }
    }
}

struct ForkButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, SessionActions.canFork(session, tools: model.tools) {
            Button("Fork", systemImage: "arrow.triangle.branch") { actions.on(model).fork(session) }
                .disabled(actions.isBusy("fork-\(session.id)"))
        }
    }
}

struct ForkFromHereButton: View {
    let sessionID: SessionKey
    let message: TranscriptMessage
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session = model.sessions.session(sessionID), SessionActions.canFork(session, tools: model.tools),
           model.transcripts.messages[sessionID]?.last?.seq == message.seq {
            Button("Fork from Here", systemImage: "arrow.triangle.branch") { actions.on(model).fork(session) }
                .disabled(actions.isBusy("fork-\(session.id)"))
        }
    }
}

struct ReplyButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, session.abilities.contains(.followUp) || session.abilities.contains(.type) {
            Button("Reply", systemImage: "arrowshape.turn.up.left") { actions.on(model).replying = session }
        }
    }
}

struct PinButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, session.conversationID != nil, model.tools.can(.history) {
            let pinned = model.tools.isPinned(session)
            Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") { actions.on(model).setPinned(session, !pinned) }
                .disabled(actions.isBusy("pin-\(session.id)"))
        }
    }
}

struct RenameButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, session.conversationID != nil, model.tools.can(.history) {
            Button("Rename…", systemImage: "pencil") {
                actions.on(model).newTitle = model.tools.title(for: session)
                actions.on(model).renaming = session
            }
        }
    }
}

struct ReviewButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, session.abilities.contains(.review) {
            Button("Review Changes", systemImage: "text.magnifyingglass") { actions.on(model).review(session) }
                .disabled(actions.isBusy("review-\(session.id)"))
        }
    }
}

struct CompactButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        if let session, session.abilities.contains(.compact) {
            Button("Compact", systemImage: "arrow.down.right.and.arrow.up.left") { actions.on(model).compact(session) }
                .disabled(actions.isBusy("compact-\(session.id)"))
        }
    }
}
