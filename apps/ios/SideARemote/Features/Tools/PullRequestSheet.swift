import SideAProtocol
import SwiftUI

/// Actionable PR & CI Hub sheet on iPhone: displays individual check runs, recent review comments,
/// and 1-tap dispatch for "Fix Failing Checks" or "Address Comment" straight into the session composer.
struct PullRequestSheet: View {
    let sessionID: SessionKey
    let pull: PullRequest
    let onInsertPrompt: (String) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var details: PullRequestDetails?
    @State private var failure: String?
    @State private var loading = true

    var body: some View {
        NavigationStack {
            List {
                headerSection
                if loading && details == nil {
                    Section {
                        HStack {
                            Spacer()
                            ProgressView("Loading checks & comments…")
                            Spacer()
                        }
                    }
                } else if let failure, details == nil {
                    Section {
                        Label(failure, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        Button("Try Again") { Task { await load() } }
                    }
                } else if let details {
                    if let fixPrompt = details.fixChecksPrompt {
                        Section {
                            Button {
                                onInsertPrompt(fixPrompt)
                                dismiss()
                            } label: {
                                Label("Fix Failing Checks in Session", systemImage: "wrench.and.screwdriver.fill")
                                    .font(.body.weight(.semibold))
                            }
                            .tint(.red)
                        }
                    }
                    if !details.checks.isEmpty {
                        Section("Checks (\(details.checks.count))") {
                            ForEach(details.checks) { check in
                                HStack(spacing: Space.xs) {
                                    Image(systemName: icon(for: check.state))
                                        .foregroundStyle(color(for: check.state))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(check.name).font(.subheadline)
                                        if let conclusion = check.conclusion, !conclusion.isEmpty {
                                            Text(conclusion.lowercased()).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if let url = check.detailsURL.flatMap(URL.init(string:)) {
                                        Button("Logs", systemImage: "arrow.up.forward.square") { openURL(url) }
                                            .labelStyle(.iconOnly)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    if !details.comments.isEmpty {
                        Section("Recent Review Comments") {
                            ForEach(details.comments) { comment in
                                VStack(alignment: .leading, spacing: Space.xs) {
                                    HStack {
                                        Text("@\(comment.author)").font(.caption.weight(.semibold))
                                        if let path = comment.path {
                                            Text(comment.line.map { "\(path):L\($0)" } ?? path)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Text(comment.body)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(5)
                                    Button("Send to Agent", systemImage: "arrow.uturn.left") {
                                        let prompt = "Address this review comment from @\(comment.author) on PR #\(pull.number ?? 0):\n\n> \(comment.body)"
                                        onInsertPrompt(prompt)
                                        dismiss()
                                    }
                                    .font(.footnote.weight(.medium))
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
            .navigationTitle(pull.number.map { "PR #\($0)" } ?? "Pull Request")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let link = pull.link {
                        Button("GitHub", systemImage: "arrow.up.forward.square") { openURL(link) }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .refreshable { await load() }
            .task { await load() }
        }
    }

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.xs) {
                    Image(systemName: pull.symbol).foregroundStyle(pull.tint)
                    Text(pull.summary).font(.subheadline.weight(.semibold))
                }
                if let title = (details?.pull.title ?? pull.title), !title.isEmpty {
                    Text(title).font(.body)
                }
            }
        }
    }

    private func load() async {
        loading = true
        do {
            details = try await model.tools.pullRequestDetails(sessionID, fallback: pull)
            failure = nil
        } catch {
            failure = MacTools.message(error)
        }
        loading = false
    }

    private func icon(for state: PullRequest.Checks) -> String {
        switch state {
        case .failing: "xmark.circle.fill"
        case .passing: "checkmark.circle.fill"
        default: "clock.fill"
        }
    }

    private func color(for state: PullRequest.Checks) -> Color {
        switch state {
        case .failing: .destructive
        case .passing: .done
        default: .amber
        }
    }
}
