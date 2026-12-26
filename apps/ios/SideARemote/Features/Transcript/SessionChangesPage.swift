import SideAProtocol
import SwiftUI

/// Full 4-scope Git & Turn Diff Review on iPhone (#1):
/// `This Turn` / `Uncommitted` / `Branch` / `Commits`, synced `Viewed` checkboxes,
/// tap-a-line inline review annotations (with line range), and 1-tap "Send N Notes to Agent".
struct SessionChangesPage: View {
    let sessionID: SessionKey
    let turnID: String?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var scope: DiffScope
    @State private var selectedCommit: String?
    @State private var changes: SessionChanges?
    @State private var review = DiffReviewState()
    @State private var failure: String?
    @State private var pendingSaves = 0
    @State private var annotating: LineTarget?
    @State private var endLineDraft = 0
    @State private var noteDraft = ""

    private struct LineTarget: Identifiable, Hashable {
        let path: String
        let startLine: Int
        let side: WireDiffComment.Side
        let quote: String
        var id: String { "\(path)|\(side.rawValue)|\(startLine)" }
    }

    init(sessionID: SessionKey, turnID: String?) {
        self.sessionID = sessionID
        self.turnID = turnID
        _scope = State(initialValue: turnID == nil ? .uncommitted : .turn)
    }

    private var session: RemoteSession? { model.sessions.session(sessionID) }
    private var viewedSet: Set<String> { Set(review.viewed) }

    var body: some View {
        VStack(spacing: 0) {
            scopeBar
            Divider().opacity(0.5)
            content
            if !review.comments.isEmpty {
                Divider().opacity(0.5)
                sendNotesBar
            }
        }
        .navigationTitle("Changes")
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .hidesTabBar()
        .refreshable { await load() }
        .task(id: "\(scope.rawValue)|\(selectedCommit ?? "")|\(session?.statusAt ?? 0)") { await load() }
        .sheet(item: $annotating) { target in
            annotationSheet(target)
        }
    }

    private var scopeBar: some View {
        VStack(spacing: Space.xs) {
            Picker("Scope", selection: $scope) {
                if turnID != nil { Text("Turn").tag(DiffScope.turn) }
                Text("Uncommitted").tag(DiffScope.uncommitted)
                Text("Branch").tag(DiffScope.branch)
                Text("Commits").tag(DiffScope.commit)
            }
            .pickerStyle(.segmented)
            if scope == .commit, let commits = changes?.commits, !commits.isEmpty {
                Picker("Commit", selection: Binding(
                    get: { selectedCommit ?? commits.first?.id ?? "" },
                    set: { selectedCommit = $0 }
                )) {
                    ForEach(commits) { commit in
                        Text(commit.subject.isEmpty ? String(commit.id.prefix(7)) : commit.subject)
                            .lineLimit(1)
                            .tag(commit.id)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
    }

    @ViewBuilder private var content: some View {
        if let changes {
            if changes.files.isEmpty {
                ContentUnavailableView {
                    Label(changes.running ? "No Changes Yet" : "No Changes", systemImage: "doc.text.magnifyingglass")
                } description: {
                    if let note = changes.note { Text(note) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Space.m) {
                        if let note = changes.note {
                            Label(note, systemImage: "info.circle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(changes.files, id: \.path) { file in
                            fileCard(file)
                        }
                    }
                    .padding(Space.m)
                }
            }
        } else if let failure {
            ContentUnavailableView {
                Label("Couldn't Load Changes", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure)
            } actions: {
                Button("Try Again") { Task { await load() } }.buttonStyle(.glass)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView().controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fileCard(_ file: FileDiff) -> some View {
        let isViewed = viewedSet.contains(file.path)
        let notes = review.comments.filter { $0.path == file.path && $0.scope == scope }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.xs) {
                Button {
                    toggleViewed(file.path)
                } label: {
                    Image(systemName: isViewed ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isViewed ? Color.done : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isViewed ? "Mark \(file.path) not viewed" : "Mark \(file.path) viewed")

                VStack(alignment: .leading, spacing: 1) {
                    Text((file.path as NSString).lastPathComponent)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(DiffHeader.parent(file.path))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: Space.xs)
                HStack(spacing: 4) {
                    Text("+\(file.additions)").foregroundStyle(.green)
                    Text("−\(file.deletions)").foregroundStyle(.red)
                }
                .font(.footnote.monospaced())
            }
            .padding(.horizontal, Space.s)
            .frame(minHeight: 46)

            if !isViewed {
                Divider().opacity(0.5)
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(file.hunks.enumerated()), id: \.offset) { _, hunk in
                            hunkView(file: file, hunk: hunk)
                        }
                    }
                    .padding(.vertical, Space.xxs)
                }
            }

            if !notes.isEmpty {
                Divider().opacity(0.5)
                VStack(alignment: .leading, spacing: Space.xs) {
                    ForEach(notes) { note in
                        HStack(alignment: .top, spacing: Space.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(note.startLine == note.endLine ? "L\(note.startLine)" : "L\(note.startLine)–L\(note.endLine)")
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .foregroundStyle(Color.amberText)
                                Text(note.body).font(.footnote)
                            }
                            Spacer()
                            Button {
                                removeComment(note.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(Space.xs)
                        .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 8))
                    }
                }
                .padding(Space.xs)
            }
        }
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: Radius.block, style: .continuous))
        .clipShape(.rect(cornerRadius: Radius.block, style: .continuous))
        .opacity(isViewed ? 0.65 : 1)
    }

    private func hunkView(file: FileDiff, hunk: DiffHunk) -> some View {
        let numbered = Self.numberedLines(hunk)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(numbered.enumerated()), id: \.offset) { _, entry in
                Button {
                    let lineNo = entry.newLine ?? entry.oldLine ?? 1
                    let side: WireDiffComment.Side = entry.kind == .removed ? .old : .new
                    endLineDraft = lineNo
                    noteDraft = ""
                    annotating = LineTarget(path: file.path, startLine: lineNo, side: side, quote: entry.text)
                } label: {
                    HStack(spacing: 6) {
                        Text(entry.oldLine.map(String.init) ?? "")
                            .frame(width: 28, alignment: .trailing)
                            .foregroundStyle(.tertiary)
                        Text(entry.newLine.map(String.init) ?? "")
                            .frame(width: 28, alignment: .trailing)
                            .foregroundStyle(.tertiary)
                        Text(entry.prefix)
                            .frame(width: 10, alignment: .center)
                        Text(entry.text)
                    }
                    .font(.caption.monospaced())
                    .padding(.horizontal, Space.xs)
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(entry.background)
                    .foregroundStyle(entry.foreground)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var sendNotesBar: some View {
        HStack {
            Text(review.comments.count == 1 ? "1 review note" : "\(review.comments.count) review notes")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            Button("Clear") {
                review.comments = []
                persistReview()
            }
            .font(.footnote)
            Spacer()
            Button("Send to Agent") {
                handNotesToComposer()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
        .background(.bar)
    }

    private func annotationSheet(_ target: LineTarget) -> some View {
        NavigationStack {
            Form {
                Section("\((target.path as NSString).lastPathComponent)") {
                    Stepper(
                        endLineDraft <= target.startLine
                            ? "Line \(target.startLine)"
                            : "Lines \(target.startLine)–\(endLineDraft)",
                        value: $endLineDraft,
                        in: target.startLine...(target.startLine + 50)
                    )
                    Text(target.quote)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                Section("Note for Agent") {
                    TextEditor(text: $noteDraft)
                        .frame(minHeight: 100)
                }
            }
            .navigationTitle("Add Review Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { annotating = nil }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add") {
                        let body = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !body.isEmpty else { return }
                        let comment = WireDiffComment(
                            id: UUID().uuidString.lowercased(),
                            path: target.path,
                            scope: scope,
                            startLine: target.startLine,
                            endLine: max(target.startLine, endLineDraft),
                            side: target.side,
                            body: body,
                            quote: String(target.quote.prefix(200)),
                            at: Date().timeIntervalSince1970
                        )
                        review.comments.append(comment)
                        persistReview()
                        annotating = nil
                    }
                    .disabled(noteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var subtitle: String {
        guard let changes, !changes.files.isEmpty else { return "" }
        let added = changes.files.reduce(0) { $0 + $1.additions }
        let removed = changes.files.reduce(0) { $0 + $1.deletions }
        let viewed = changes.files.filter { viewedSet.contains($0.path) }.count
        let count = changes.files.count == 1 ? "1 file" : "\(changes.files.count) files"
        return "\(count) · \(viewed)/\(changes.files.count) viewed · +\(added) −\(removed)"
    }

    private func toggleViewed(_ path: String) {
        if let idx = review.viewed.firstIndex(of: path) {
            review.viewed.remove(at: idx)
        } else {
            review.viewed.append(path)
        }
        persistReview()
    }

    private func removeComment(_ id: String) {
        review.comments.removeAll { $0.id == id }
        persistReview()
    }

    private func persistReview() {
        let snapshot = review
        pendingSaves += 1
        Task {
            defer { pendingSaves = max(0, pendingSaves - 1) }
            // swiftlint:disable:next swallowed_try -- best-effort review sync; local state remains visible
            _ = try? await model.tools.saveDiffReview(sessionID, state: snapshot)
        }
    }

    private func handNotesToComposer() {
        let lines = ["Please address these diff review notes:", ""] + review.comments.map { note -> String in
            let range = note.startLine == note.endLine ? "L\(note.startLine)" : "L\(note.startLine)-L\(note.endLine)"
            return "- `\(note.path):\(range)`: \(note.body)"
        }
        let message = lines.joined(separator: "\n")
        let existing = model.transcripts.drafts[sessionID] ?? ""
        model.transcripts.drafts[sessionID] = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? message
            : existing + "\n\n" + message
        review.comments = []
        persistReview()
        dismiss()
    }

    private func load() async {
        do {
            let loaded = try await model.tools.sessionChanges(
                sessionID,
                scope: scope,
                commit: scope == .commit ? selectedCommit : nil,
                demo: model.transcripts.messages[sessionID] ?? []
            )
            changes = loaded
            if pendingSaves == 0, let synced = loaded.review { review = synced }
            if scope == .commit, selectedCommit == nil { selectedCommit = loaded.commitID ?? loaded.commits?.first?.id }
            failure = nil
        } catch {
            if changes == nil { failure = MacTools.message(error) }
        }
    }

    private struct NumberedLine {
        enum Kind { case added, removed, context }
        let kind: Kind
        let oldLine: Int?
        let newLine: Int?
        let prefix: String
        let text: String
        var background: Color {
            switch kind {
            case .added: Color.green.opacity(0.14)
            case .removed: Color.red.opacity(0.14)
            case .context: .clear
            }
        }
        var foreground: Color {
            switch kind {
            case .added: .green
            case .removed: .red
            case .context: .primary
            }
        }
    }

    private static func numberedLines(_ hunk: DiffHunk) -> [NumberedLine] {
        var oldNum = hunk.oldStart
        var newNum = hunk.newStart
        return hunk.lines.map { raw in
            if raw.hasPrefix("+") {
                defer { newNum += 1 }
                return NumberedLine(kind: .added, oldLine: nil, newLine: newNum, prefix: "+", text: String(raw.dropFirst()))
            } else if raw.hasPrefix("-") {
                defer { oldNum += 1 }
                return NumberedLine(kind: .removed, oldLine: oldNum, newLine: nil, prefix: "−", text: String(raw.dropFirst()))
            } else {
                defer { oldNum += 1; newNum += 1 }
                let text = raw.hasPrefix(" ") ? String(raw.dropFirst()) : raw
                return NumberedLine(kind: .context, oldLine: oldNum, newLine: newNum, prefix: " ", text: text)
            }
        }
    }
}
