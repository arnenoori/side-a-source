import SideAProtocol
import SideARemoteShared
import SwiftUI

enum RotationText {
    /// "5x" for a plan bigger than Pro; Codex reports no plan size.
    static func plan(_ account: RemoteAccount) -> String? {
        guard account.provider == .claude, let capacity = account.usage?.capacity, capacity > 1, capacity.rounded() == capacity else { return nil }
        return "\(Int(capacity))x"
    }

    static func issue(_ issue: AccountIssue, now: Date) -> (text: String, alarm: Bool)? {
        switch issue.kind {
        case .signedOut: return ("Signed out", true)
        case .signIn: return ("Sign in again", true)
        case .replaced: return (issue.replacedBy.map { "Login replaced by \($0)" } ?? "Sign in again", true)
        case .verifying: return ("Checking whose login this is", false)
        case .offline: return ("Couldn't read its limits", false)
        case .signInEnds:
            guard let ends = issue.endsAt else { return nil }
            let date = Date(timeIntervalSince1970: ends)
            if date <= now { return ("Sign-in ended", true) }
            let today = Calendar.current.isDate(date, inSameDayAs: now)
            return ("Sign-in ends \(today ? "today" : date.formatted(.dateTime.weekday(.abbreviated)))", false)
        default: return nil
        }
    }

    static func priority(_ level: PriorityLevel) -> String {
        switch level {
        case .first: "First"
        case .last: "Last"
        default: "Normal"
        }
    }
}

extension RemoteSession {
    func waitingOnLimit(at now: Date) -> Bool {
        guard let limit else { return false }
        return (limit.until ?? .infinity) > now.timeIntervalSince1970
    }
}

struct WaitingSessionsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let waiting = model.sessions.sessions.filter { $0.waitingOnLimit(at: context.date) }
            List(waiting) { session in
                NavigationLink(value: Route.session(session.id, mac: model.macID)) { SessionRow(session: session) }
            }
            .overlay {
                if waiting.isEmpty { ContentUnavailableView("No Sessions Waiting", systemImage: "checkmark.circle") }
            }
        }
        .navigationTitle("Waiting")
        .sessionActions()
    }
}

struct PlanBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary, in: .capsule)
            .accessibilityLabel("\(text) plan")
    }
}

struct RotationControls: View {
    @Environment(AppModel.self) private var model
    let account: RemoteAccount
    @State private var pending: RemoteAccount?
    @State private var changing = false
    @State private var failure: String?
    @State private var changed = 0

    var body: some View {
        let current = pending ?? model.accounts.accounts.first { $0.id == account.id } ?? account
        if current.provider.supportsLegacyActions, model.tools.can(.rotation), let priority = current.priority, let auto = current.allowAuto {
            Section("Rotation") {
                Toggle("Autopilot", isOn: Binding(get: { auto }, set: { enabled in
                    change(optimistic: current.copy(allowAuto: enabled)) {
                        if model.isDemo { demo { $0.copy(allowAuto: enabled) } } else { try await model.tools.setAuto(account, enabled) }
                    }
                }))
                Picker("Priority", selection: Binding(get: { priority }, set: { level in
                    change(optimistic: current.copy(priority: level)) {
                        if model.isDemo { demo { $0.copy(priority: level) } } else { try await model.tools.setPriority(account, level) }
                    }
                })) {
                    ForEach(PriorityLevel.all, id: \.self) { Text(RotationText.priority($0)).tag($0) }
                }
            }
            .disabled(changing)
            .sensoryFeedback(.success, trigger: changed)
            .alert("Couldn't Change", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
        }
    }

    private func demo(_ edit: (RemoteAccount) -> RemoteAccount) {
        model.accounts.replace(model.accounts.accounts.map { $0.id == account.id ? edit($0) : $0 })
    }

    private func change(optimistic: RemoteAccount, _ call: @escaping () async throws -> Void) {
        guard !changing else { return }
        pending = optimistic
        changing = true
        Task {
            defer { changing = false; pending = nil }
            do {
                try await call()
                demo { $0.copy(priority: optimistic.priority, allowAuto: optimistic.allowAuto) }
                changed += 1
            } catch ToolError.cancelled {
            } catch {
                failure = MacTools.message(error)
            }
        }
    }
}
