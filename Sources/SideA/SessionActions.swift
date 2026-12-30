import SideACore
import SideAProtocol
import SwiftUI

/// Answers the same hook connections the island holds, so whichever answers first wins.
struct SessionActions: View {
    let model: SessionStore
    let sessionID: String
    private var island: Island { model.store.island }

    var body: some View {
        let request = island.pending.first { $0.request.sessionID == sessionID }
        let target = ComposerTarget(sessionID, store: model.store)
        let connection = target.live.flatMap(model.connection)
        let commenting = model.desk.changesInspectorOpen && model.desk.comments[target.live.map(WireBuilders.key) ?? sessionID]?.isEmpty == false
        let plan = target.live.flatMap { model.store.remote.codex.row($0)?.plan ?? $0.plan }
        VStack(spacing: 0) {
            if let plan, !plan.steps.isEmpty {
                PlanCard(plan: plan).padding(.horizontal, 14).padding(.bottom, 8)
                    .transition(.opacity)
            }
            if let live = target.live { LimitBanner(model: model, session: live) }
            if let request {
                Rectangle().fill(Ink.line).frame(height: 1)
                RequestPanel(island: island, item: request, commenting: commenting, isOpen: { model.selectedID == sessionID && !model.desk.switching }).id(request.id)
                    .transition(Ink.rise(8))
            } else if let live = target.live, let connection {
                Rectangle().fill(Ink.line).frame(height: 1)
                ConnectPanel(model: model, live: live, connection: connection).id(sessionID)
                    .transition(Ink.rise(8))
            } else if target.canReply {
                Rectangle().fill(Ink.line).frame(height: 1)
                SessionComposer(model: model, target: target).id(sessionID)
                    .transition(Ink.rise(8))
            } else if let session = model.openSession, session.id == sessionID, model.canContinue(session) {
                Rectangle().fill(Ink.line).frame(height: 1)
                ContinueComposer(model: model, session: session).id(sessionID)
                    .transition(Ink.rise(8))
            }
        }
        .animation(Ink.ease, value: request?.id)
        .animation(Ink.ease, value: connection)
        .animation(Ink.ease, value: target.canReply)
        .animation(Ink.ease, value: plan == nil)
    }
}

extension IslandRequest {
    /// The line above a request's details. One question has none: its form starts with the question.
    var panelHeading: String? {
        if case .question(let questions) = action, questions.count == 1 { return nil }
        return headline
    }

    /// The text in the box: a command, or a file and what changes in it. A question has none; its form lists the options.
    var panelDetail: String? {
        switch action {
        case .question: return nil
        // ⌘↩ allows an edit, so what it changes is here to read, not only where.
        case .edit(_, let removed, let added): return [actionDetail, Self.lines(removed, "−"), Self.lines(added, "+")].filter { !$0.isEmpty }.joined(separator: "\n")
        case .write(_, let content): return [actionDetail, Self.lines(content, "+")].filter { !$0.isEmpty }.joined(separator: "\n")
        case .patch(_, let text): return text.isEmpty ? actionDetail : Self.lines(text, nil)
        default: return actionDetail.isEmpty ? nil : actionDetail
        }
    }

    private static func lines(_ text: String, _ sign: String?) -> String {
        guard !text.isEmpty else { return "" }
        let all = DisplayText.escaped(text).split(separator: "\n", omittingEmptySubsequences: false), shown = all.prefix(200)
        // One line of a minified file can be the whole file.
        let rows = shown.map { line in (sign.map { "\($0) " } ?? "") + (line.count > 400 ? "\(line.prefix(400))…" : String(line)) }
        return (rows + (all.count > shown.count ? ["\(all.count - shown.count) more lines"] : [])).joined(separator: "\n")
    }
}

private struct RequestPanel: View {
    let island: Island
    let item: Island.Pending
    /// Comments on its changes are waiting to be added to a message.
    let commenting: Bool
    /// Asked at each key: the last session stays on screen, dimmed, while the next one loads, and as it fades.
    let isOpen: @MainActor () -> Bool
    @State private var revising = false
    @State private var note = ""
    @State private var answers = QuestionAnswers()
    /// The question the number keys answer.
    @State private var asking = 0
    private var request: IslandRequest { item.request }
    private var destructive: Bool { request.risk == .destructive }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Beacon(tint: Ink.amber)
                Text("\(request.agent.title) is waiting for you").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Ink.amberText)
                if let reason = request.riskReason, destructive {
                    Label(reason, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(.red)
                }
                Spacer()
                if let back = item.handBackAt {
                    Text("Back to its prompt \(back, style: .relative)").font(.system(size: 11)).foregroundStyle(.tertiary)
                }
            }
            if let heading = request.panelHeading { Text(heading).font(.system(size: 14, weight: .semibold)) }
            if let detail = request.panelDetail {
                ScrollView {
                    Text(detail).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                .padding(8)
                .background(Ink.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            RequestNotes(notes: request.shownNotes).font(.system(size: 12, weight: .medium))
            controls
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background { AnswerKeys(commenting: commenting, take: take) }
        .background(Ink.amber.opacity(0.05))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(request.agent.title) is waiting for you: \(request.headline)")
    }

    @ViewBuilder private var controls: some View {
        switch request.action {
        case .question(let questions):
            VStack(alignment: .leading, spacing: 10) {
                QuestionsForm(questions: questions, answers: $answers, asking: $asking, shortcut: commenting || request.hidesText ? "" : "(⌘↩)") { accept(clicked: true) }
                terminalLink
            }
        case .plan:
            if revising {
                HStack {
                    TextField("What should change?", text: $note).textFieldStyle(.roundedBorder).onSubmit(revise)
                    Button("Send", action: revise).help(hint("Send", "⌘↩")).disabled(note.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Cancel") { revising = false }
                }
            } else {
                HStack {
                    terminalLink
                    Spacer()
                    Button("Keep Planning…") { revising = true }
                    Button("Accept Edits") { island.answer(.approvePlan(input: request.input, acceptEdits: true), item.id) }
                    Button("Approve") { accept(clicked: true) }.help(request.hidesText ? Self.needsClick : hint("Approve", "⌘↩"))
                        .buttonStyle(.borderedProminent)
                }
            }
        default:
            // Beside the changes a long rule doesn't fit one row with the rest, so it takes a row of its own.
            ViewThatFits(in: .horizontal) {
                HStack { terminalLink; Spacer(minLength: 12); deny; forNextTime; allow }
                VStack(alignment: .trailing, spacing: 8) {
                    HStack { forNextTime }
                    HStack { terminalLink; Spacer(minLength: 12); deny; allow }
                }
            }
        }
    }

    private var deny: some View {
        Button("Deny") { island.answer(.deny(nil), item.id) }.fixedSize().help("Deny (⌘⌫)")
    }

    private var allow: some View {
        Button(destructive ? "Allow Anyway" : "Allow") { island.answer(.allow, item.id, confirmed: true) }
            .buttonStyle(.borderedProminent).tint(destructive ? .red : .accentColor).fixedSize()
            .help(destructive || request.hidesText ? Self.needsClick : hint("Allow", "⌘↩"))
    }

    private static let needsClick = "Needs a click; no shortcut approves this."
    /// ⌘↩ answers nothing while comments on the changes wait for it.
    private func hint(_ name: String, _ key: String) -> String { commenting ? name : "\(name) (\(key))" }

    @ViewBuilder private var forNextTime: some View {
        if request.offersAlways, let suggestion = request.suggestions.first {
            Button(request.alwaysLabel(suggestion)) { island.answer(.always(suggestion), item.id) }.lineLimit(1)
                .help(suggestion.title).accessibilityLabel(suggestion.title)
        }
        if RemoteAnswers.modes(request).contains(.acceptEdits) {
            Button("Allow + Accept Edits") { island.answer(.allowMode(PermissionMode.acceptEdits.rawValue), item.id) }.lineLimit(1)
                .help("Allow this, and let it make the rest of its edits without asking")
        }
    }

    @ViewBuilder private var terminalLink: some View {
        if item.origin == nil {
            Button("Show in \(island.hostName(pid: request.pid) ?? "Terminal")") { island.showTerminal(item) }.buttonStyle(.link).font(.system(size: 12))
        }
    }

    private func take(_ key: AnswerKey) -> Bool {
        guard isOpen() else { return false }
        switch (key, request.action) {
        case (.accept, _): accept(clicked: false)
        case (.pick(let number), .question(let questions)): return pick(number, of: questions)
        case (.pick, _), (.deny, .question), (.deny, .plan): return false
        case (.deny, _): island.answer(.deny(nil), item.id)
        }
        return true
    }

    private func accept(clicked: Bool) {
        if revising { return revise() }
        // The question still open becomes the one the numbers answer.
        if case .question(let questions) = request.action, let open = questions.firstIndex(where: { !answers.complete([$0]) }) { asking = open }
        island.accept(item, answers, clicked: clicked)
    }

    private func pick(_ number: Int, of questions: [IslandQuestion]) -> Bool {
        guard questions.indices.contains(asking), questions[asking].options.indices.contains(number) else { return false }
        answers.pick(questions[asking].options[number].label, in: questions[asking])
        if !questions[asking].multiSelect, asking < questions.count - 1 { asking += 1 }
        return true
    }

    private func revise() {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        island.answer(.revisePlan(text), item.id)
    }
}

private struct QuestionsForm: View {
    let questions: [IslandQuestion]
    @Binding var answers: QuestionAnswers
    /// The question whose options show the number keys.
    @Binding var asking: Int
    /// "(⌘↩)", or nothing while the key belongs to something else.
    let shortcut: String
    let send: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Three or four questions are taller than a small window, and would push Send out of it.
            ScrollViewReader { proxy in
                ScrollView { list }
                    .scrollBounceBehavior(.basedOnSize)
                    // A number must never answer a question that is out of sight.
                    .onChange(of: asking) { proxy.scrollTo("question-\(asking)") }
            }
            .frame(maxHeight: 300)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(answers.recommendedOnly(questions) ? "Send Recommended Answers" : "Send Answers", action: send)
                    .help(shortcut.isEmpty ? "" : "Send \(shortcut)")
                    .buttonStyle(.borderedProminent).disabled(!answers.complete(questions))
            }
        }
        .onAppear { answers.preselect(questions) }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(questions.enumerated()), id: \.offset) { index, question in
                VStack(alignment: .leading, spacing: 6) {
                    Text(DisplayText.escaped(question.question)).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(question.options.enumerated()), id: \.offset) { number, option in
                        let on = answers.isPicked(option.label, in: question)
                        Button { answers.pick(option.label, in: question); asking = index } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: question.multiSelect ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                                    .foregroundStyle(on ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(DisplayText.escaped(option.title)).font(.system(size: 13))
                                        if option.recommended {
                                            Chip(text: "Recommended", tint: .accentColor)
                                        }
                                    }
                                    if let description = QuestionAnswers.description(of: option) {
                                        Text(description).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                if index == asking, number < 9 {
                                    Spacer(minLength: 8)
                                    Text("\(number + 1)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary).accessibilityHidden(true)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                    TextField("Something else…", text: Binding(get: { answers.other[question.question] ?? "" }, set: { answers.other[question.question] = $0 }))
                        .textFieldStyle(.roundedBorder).font(.system(size: 12.5))
                }
                .id("question-\(index)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
