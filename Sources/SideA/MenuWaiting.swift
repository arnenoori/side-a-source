import SideACore
import SwiftUI

/// The sessions waiting for an answer, as the menu lists them: one row each, oldest first.
struct MenuWaiting: Equatable {
    struct Row: Identifiable, Equatable {
        /// The request the row shows and its buttons answer: the session's oldest.
        let id: Island.Pending.ID
        let sessionID: String?
        let title: String
        let ask: String
        let answerable: Bool
    }
    static let limit = 3

    var rows: [Row] = []
    var more = 0
    var count: Int { rows.count + more }

    /// A session's requests share a row. Answering one brings up its next.
    init(_ pending: [Island.Pending], title: (String) -> String? = { _ in nil }) {
        var seen: Set<String> = []
        for item in pending where item.request.sessionID.map({ seen.insert($0).inserted }) ?? true {
            guard rows.count < Self.limit else { more += 1; continue }
            rows.append(Row(id: item.id, sessionID: item.request.sessionID,
                            title: item.request.sessionID.flatMap(title) ?? item.title,
                            ask: item.request.ask, answerable: item.request.answerableAtAGlance))
        }
    }
}

extension IslandRequest {
    /// What a session wants, to read after its name: "wants to run npm test".
    var ask: String {
        switch action {
        case .command: "wants to run \(actionDetail.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .question(let questions): questions.count == 1 ? "asks: \(headline)" : "has \(questions.count) questions for you"
        case .plan: "has a plan for you to approve"
        case .search: "wants to search for \(actionDetail)"
        default: "wants to \(headline.prefix(1).lowercased() + headline.dropFirst())"
        }
    }

    /// Whether Allow may sit in a menu: a command short enough to be read there in full, that does what it says and
    /// destroys nothing, with nothing more to say about it. Everything else is answered where all of it shows.
    var answerableAtAGlance: Bool {
        guard case .command(let command) = action, risk != .destructive, notes.isEmpty, !hidesText, !IslandRisk.opaque(command) else { return false }
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text.count <= 80 && !text.contains(where: \.isNewline)
    }
}

struct MenuWaitingRow: View {
    let island: Island
    let row: MenuWaiting.Row
    /// When the rows last moved. Until they've been still for a moment, a click may have been meant for another one.
    let moved: Date
    let open: () -> Void
    @State private var hovering = false
    /// When Allow and Deny last came up. They can come up right under a pointer on its way to open the session.
    @State private var revealed = Date.distantPast
    @FocusState private var focus: Part?
    private enum Part { case row, deny, allow }

    private var answers: Bool { row.answerable && (hovering || focus != nil) }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(Ink.amber).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 0.5 }
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        .padding(.trailing, answers ? 104 : 0)
                    // What Allow would run is never cut short.
                    Text(row.ask).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(row.answerable ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focused($focus, equals: .row)
        .help("Open \(row.title)")
        .accessibilityLabel("\(row.title), \(row.ask)")
        .accessibilityHint("Opens the session")
        .accessibilityActions {
            if row.answerable {
                Button("Allow") { answer(.allow) }
                Button("Deny") { answer(.deny(nil)) }
            }
        }
        .overlay(alignment: .topTrailing) {
            if answers {
                HStack(spacing: 6) {
                    Button("Deny") { answer(.deny(nil)) }.focused($focus, equals: .deny)
                    Button("Allow") { answer(.allow) }.focused($focus, equals: .allow)
                }
                .controlSize(.small).font(.system(size: 11)).fixedSize()
                .offset(y: -3)
                .accessibilityHidden(true)
            }
        }
        .onHover { hovering = $0 }
        .onChange(of: answers) { if answers { revealed = Date() } }
    }

    private func answer(_ answer: IslandAnswer) {
        guard -max(moved, revealed).timeIntervalSinceNow >= Island.arrivalGuard else { return Sounds.beep() }
        island.answer(answer, row.id)
    }
}
