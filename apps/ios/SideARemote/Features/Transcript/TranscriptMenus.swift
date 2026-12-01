import SideAProtocol
import SwiftUI

/// The title's menu: what the session is. Its name, pin and details; the sessions that start from it and where it runs;
/// its words; and Quit, last and apart. What acts on the running turn is under More, and the model, mode and effort are
/// on the composer's chip.
struct TranscriptTitleMenu: View {
    let sessionID: SessionKey
    let session: RemoteSession?
    @Binding var showsInfo: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            RenameButton(session: session)
            PinButton(session: session)
            Button("Session Info", systemImage: "info.circle") { showsInfo = true }
        }
        Section {
            ForkButton(session: session)
            MoveButton(session: session)
            RestartButton(session: session)
            ContinueButton(session: session)
            ShowOnMacButton(name: session?.hosted)
        }
        // Markdown, as before; a page with nothing loaded has nothing to copy.
        if model.transcripts.messages[sessionID]?.isEmpty == false {
            Section {
                Button("Copy Transcript", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = TranscriptView.markdown(model.transcripts.wholeMessages(sessionID), agent: session?.agent)
                }
            }
        }
        Section {
            QuitButton(session: session, asks: true)
        }
    }
}

/// The ⋯ menu: what acts on the running turn. Steering it, what it changed, a review or a compact, and the servers it
/// started; Terminal too where the bar has no room for it.
struct TranscriptMoreMenu: View {
    let sessionID: SessionKey
    let session: RemoteSession?
    let terminalInMore: Bool
    @Environment(AppModel.self) private var model
    @Environment(ApprovalPresenter.self) private var presenter

    /// Whether the menu holds anything. With nothing to act on the ⋯ is dimmed rather than gone, so the bar doesn't shift
    /// each time a turn starts or ends.
    static func offers(_ session: RemoteSession?, tools: MacTools, terminalInMore: Bool) -> Bool {
        guard let session else { return false }
        let terminal = terminalInMore && session.hosted != nil && tools.can(.terminal)
        let steers = !Steer.available(for: session).isEmpty || session.mail != nil
        let turn = (session.turnID != nil && session.abilities.contains(.turnDiff)) || session.abilities.contains(.review)
            || session.abilities.contains(.compact)
        let ports = session.ports?.isEmpty == false && tools.can(.ports)
        return terminal || steers || turn || ports
    }

    var body: some View {
        Menu("More", systemImage: "ellipsis") {
            if terminalInMore { Section { TerminalButton(session: session) } }
            let steers = Steer.available(for: session)
            if !steers.isEmpty || session?.mail != nil {
                Section("Steer") {
                    ForEach([Steer.note, .stopBeforeNextStep].filter(steers.contains), id: \.self) { steer in
                        Button(steer.title, systemImage: steer.symbol) { self.steer(steer) }
                    }
                    if steers.contains(.interruptNow) {
                        // The role alone left its filled symbol in the accent colour; a tint on the others, even nil, turns theirs black.
                        Button(Steer.interruptNow.title, systemImage: Steer.interruptNow.symbol, role: .destructive) { steer(.interruptNow) }
                            .tint(.red)
                    }
                    if session?.mail != nil {
                        Button("Take Back", systemImage: "arrow.uturn.backward") { model.takeBack(sessionID) }
                    }
                }
            }
            Section {
                if let session, let turn = session.turnID, session.abilities.contains(.turnDiff) {
                    NavigationLink(value: Route.turnDiff(session.id, turn: turn)) {
                        Label("Changes", systemImage: "plus.forwardslash.minus")
                    }
                }
                ReviewButton(session: session)
                CompactButton(session: session)
            }
            if session?.ports?.isEmpty == false, model.tools.can(.ports) {
                Section("Ports") { PortButtons(session: session) }
            }
        }
        .disabled(!Self.offers(session, tools: model.tools, terminalInMore: terminalInMore))
    }

    private func steer(_ steer: Steer) {
        model.steer(steer, sessionID) { presenter.note = NoteTarget(session: sessionID) }
    }
}
