import SideACore
import SideAProtocol
import SwiftUI

/// Whisper-quiet monospaced Prompt-Cache TTL countdown chip for Mac sessions (#5).
struct MacCacheTimerChip: View {
    let cache: PromptCacheInfo

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = Int(ceil(cache.expiresAt - context.date.timeIntervalSince1970))
            if remaining > 0 {
                let warning = remaining <= PromptCache.warningThresholdSeconds
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                        .font(.system(size: 10.5))
                    Text(PromptCache.countdownText(remainingSeconds: remaining))
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                }
                .foregroundStyle(warning ? Color.orange : Color.secondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Ink.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(warning ? Color.orange.opacity(0.4) : Ink.line))
                .help(cache.poolExtended
                      ? "Pool 1h prompt cache expires in \(PromptCache.countdownText(remainingSeconds: remaining))"
                      : "Prompt cache expires in \(PromptCache.countdownText(remainingSeconds: remaining)) — next reply re-sends full context if cold")
                .accessibilityLabel("Prompt cache expires in \(PromptCache.countdownText(remainingSeconds: remaining))")
            }
        }
    }
}

/// Live PR & CI status chip in the Mac SessionViewer header with on-demand checks popover & 1-click "Fix Failing Checks" (#2).
struct MacPullRequestChip: View {
    let model: SessionStore
    let live: LiveSession
    let pull: PullRequest
    @State private var open = false
    @State private var details: PullRequestDetails?
    @State private var loading = false

    private var tint: Color {
        switch (pull.state, pull.checks) {
        case (.merged?, _): .purple
        case (_, .failing?): .red
        case (_, .passing?): .green
        case (_, .pending?): .orange
        default: .secondary
        }
    }

    private var symbol: String {
        switch (pull.state, pull.checks) {
        case (.merged?, _): "arrow.triangle.merge"
        case (_, .failing?): "xmark.circle.fill"
        case (_, .passing?): "checkmark.circle.fill"
        case (_, .pending?): "clock"
        default: "arrow.triangle.pull"
        }
    }

    private var label: String {
        let num = pull.number.map { "#\($0)" } ?? "PR"
        switch (pull.state, pull.checks) {
        case (.merged?, _): return "\(num) · Merged"
        case (.closed?, _): return "\(num) · Closed"
        case (_, .failing?): return "\(num) · Failing"
        case (_, .pending?): return "\(num) · Running"
        case (_, .passing?): return "\(num) · Passing"
        case (.draft?, _): return "\(num) · Draft"
        default: return num
        }
    }

    var body: some View {
        Button {
            open.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 10.5)).foregroundStyle(tint)
                Text(label).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.primary)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Ink.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(pull.checks == .failing ? Color.red.opacity(0.4) : Ink.line))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            popoverBody
                .frame(width: 360)
                .task { await loadDetails() }
        }
        .accessibilityLabel("Pull request \(label)")
    }

    private var popoverBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(pull.title ?? label).font(.headline).lineLimit(2)
                Spacer()
                if let url = URL(string: pull.url) {
                    Link(destination: url) {
                        Image(systemName: "arrow.up.forward.square").foregroundStyle(.secondary)
                    }
                    .help("Open on GitHub")
                }
            }
            if loading && details == nil {
                ProgressView("Loading checks & comments…").controlSize(.small)
            } else if let details {
                if let fixPrompt = details.fixChecksPrompt {
                    Button {
                        insertPrompt(fixPrompt)
                    } label: {
                        Label("Fix Failing Checks", systemImage: "wrench.and.screwdriver.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                if !details.checks.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(details.checks.prefix(8)) { check in
                            HStack(spacing: 6) {
                                Image(systemName: check.state == .failing ? "xmark.circle.fill" : check.state == .passing ? "checkmark.circle.fill" : "clock")
                                    .foregroundStyle(check.state == .failing ? .red : check.state == .passing ? .green : .orange)
                                    .font(.system(size: 11))
                                Text(check.name).font(.caption).lineLimit(1)
                                Spacer()
                            }
                        }
                    }
                }
                if !details.comments.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(details.comments.prefix(3)) { comment in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("@\(comment.author)").font(.caption.weight(.semibold))
                                Text(comment.body).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                Button("Send to Composer") {
                                    insertPrompt(PullRequestPrompts.reviewCommentPrompt(pull: details.pull, comment: comment))
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
    }

    private func loadDetails() async {
        loading = true
        details = await model.store.remote.pulls.details(pull.url)
        loading = false
    }

    private func insertPrompt(_ text: String) {
        guard let id = live.sessionID else { return }
        let existing = model.drafts[id] ?? ""
        model.drafts[id] = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : existing + "\n\n" + text
        model.desk.composerFocus += 1
        open = false
    }
}

/// Synced Quick Commands dropdown chip on Mac (#6).
struct MacQuickCommandsChip: View {
    let model: SessionStore
    let live: LiveSession
    @State private var adding = false
    @State private var label = ""
    @State private var promptText = ""

    private var commands: [QuickCommand] {
        let project = model.project(of: live.cwd)
        return QuickCommandsStore.matching(model.store.remote.upgrades.quickCommands.list(),
                                           project: project, agent: live.provider)
    }

    var body: some View {
        Menu {
            if commands.isEmpty {
                Text("No saved quick commands yet")
            } else {
                ForEach(commands) { cmd in
                    Button {
                        insert(cmd.text)
                    } label: {
                        Text(cmd.label)
                        Text(cmd.text)
                    }
                }
            }
            Divider()
            Button("New Quick Command…") { adding = true }
        } label: {
            OptionChip(symbol: "bolt", text: "Quick", quiet: true)
        }
        .chipMenu("Quick commands", value: "", help: "Insert a saved quick command (synced with iPhone)")
        .sheet(isPresented: $adding) {
            VStack(alignment: .leading, spacing: 12) {
                Text("New Quick Command").font(.headline)
                TextField("Label (e.g. Audit uncommitted diff)", text: $label)
                TextEditor(text: $promptText)
                    .font(.body)
                    .frame(height: 110)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Ink.line))
                HStack {
                    Spacer()
                    Button("Cancel") { adding = false }
                    Button("Save") { save() }
                        .buttonStyle(.borderedProminent)
                        .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty || promptText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(18)
            .frame(width: 400)
        }
    }

    private func insert(_ text: String) {
        guard let id = live.sessionID else { return }
        let existing = model.drafts[id] ?? ""
        model.drafts[id] = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : existing + "\n\n" + text
        model.desk.composerFocus += 1
    }

    private func save() {
        let store = model.store.remote.upgrades.quickCommands
        let item = QuickCommand(
            id: UUID().uuidString.lowercased(),
            label: label.trimmingCharacters(in: .whitespacesAndNewlines),
            text: promptText.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: .prompt,
            scope: .global
        )
        do {
            try store.replace(store.list() + [item])
        } catch {
            model.error = "Couldn't save quick command."
        }
        label = ""
        promptText = ""
        adding = false
    }
}

/// Environment Doctor popover/sheet (#10) showing Side A toolchain, hook, Pool, and Remote health.
struct MacDoctorSheet: View {
    let store: AccountStore
    @Environment(\.dismiss) private var dismiss
    @State private var report: DoctorReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Side A Doctor", systemImage: "stethoscope").font(.headline)
                Spacer()
                Button("Re-check") { report = EnvironmentDoctor.run(store: store) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(report?.checks ?? []) { check in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: check.status == .ok ? "checkmark.circle.fill" : check.status == .warning ? "exclamationmark.triangle.fill" : "xmark.circle.fill")
                                .foregroundStyle(check.status == .ok ? .green : check.status == .warning ? .orange : .red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(check.title).font(.subheadline.weight(.semibold))
                                Text(check.detail).font(.caption).foregroundStyle(.secondary)
                                if let hint = check.fixHint {
                                    Text(hint).font(.caption).foregroundStyle(.primary)
                                }
                            }
                            Spacer()
                        }
                        .padding(10)
                        .background(Ink.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 460, height: 380)
        .onAppear { report = EnvironmentDoctor.run(store: store) }
    }
}

/// Mac code block with an unobtrusive Copy button and checkmark confirmation.
struct MacCodeBlockView: View {
    let text: AttributedString
    @State private var copied = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text).font(.callout.monospaced()).lineSpacing(3).fixedSize()
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                SessionStore.copy(String(text.characters))
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                    .frame(width: 24, height: 24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Ink.line))
            }
            .buttonStyle(.plain)
            .padding(6)
            .help(copied ? "Copied" : "Copy code")
            .accessibilityLabel(copied ? "Copied code" : "Copy code")
        }
        .background(Ink.field.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Ink.line))
    }
}
