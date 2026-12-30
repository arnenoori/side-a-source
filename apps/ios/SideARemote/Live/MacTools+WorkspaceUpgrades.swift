import Foundation
import SideAProtocol
import SideARemoteKit

extension MacTools {
    func sessionChanges(_ session: SessionKey, scope: DiffScope, commit: String? = nil,
                        demo: [TranscriptMessage] = []) async throws -> SessionChanges {
        if isDemo {
            let files = demo.flatMap { $0.tools.flatMap(\.diffs) }
            return SessionChanges(scope: scope, files: files, running: false,
                                  note: files.isEmpty ? "No changes in demo mode." : nil,
                                  review: DiffReviewState())
        }
        let live = try connection()
        return try await signed {
            try await live.engine.client.sessionChanges(session, scope: scope, commit: commit)
        }
    }

    func saveDiffReview(_ session: SessionKey, state: DiffReviewState) async throws -> DiffReviewState {
        if isDemo { return state }
        let live = try connection()
        return try await signed {
            try await live.engine.client.saveDiffReview(session, state: state)
        }
    }

    func pullRequestDetails(_ session: SessionKey, fallback: PullRequest) async throws -> PullRequestDetails {
        if isDemo {
            let checks = [
                PullRequestCheck(name: "SideATests", state: .passing, conclusion: "SUCCESS"),
                PullRequestCheck(name: "PullRequestsTests", state: .failing, conclusion: "FAILURE"),
            ]
            return PullRequestDetails(
                pull: fallback,
                checks: checks,
                comments: [],
                fixChecksPrompt: "Fix the failing CI check `PullRequestsTests` on PR #\(fallback.number ?? 1)."
            )
        }
        let live = try connection()
        return try await signed {
            try await live.engine.client.pullRequestDetails(session)
        }
    }

    func quickCommands(session: SessionKey? = nil) async throws -> QuickCommandsList {
        if isDemo {
            return QuickCommandsList(commands: [
                QuickCommand(id: "demo-check", label: "Run check gate", text: "Run scripts/check.sh origin/main and fix any failures.", scope: .global),
                QuickCommand(id: "demo-audit", label: "Audit uncommitted diff", text: "Review my uncommitted diff for edge cases and missing tests.", scope: .global),
            ])
        }
        let live = try connection()
        return try await signed {
            try await live.engine.client.quickCommands(session: session)
        }
    }

    func saveQuickCommands(_ commands: [QuickCommand]) async throws -> QuickCommandsList {
        let list = QuickCommandsList(commands: commands)
        if isDemo { return list }
        return try await guarded(subject: ConfirmMessage.subject(action: .quickCommands, body: list), reason: "Change Quick Commands") {
            try await client().saveQuickCommands(list, confirm: $0)
        }
    }

    func directoryListing(_ session: SessionKey, dir: String = "") async throws -> DirectoryListing {
        if isDemo {
            return DirectoryListing(dir: dir, entries: [
                DirectoryEntry(name: "Sources", path: "Sources", isDirectory: true),
                DirectoryEntry(name: "README.md", path: "README.md", isDirectory: false, bytes: 2048),
            ])
        }
        let live = try connection()
        return try await signed {
            try await live.engine.client.directoryListing(session, dir: dir)
        }
    }

    func acknowledgeRead(_ session: SessionKey) {
        guard can(.attentionSync), !isDemo else { return }
        Task {
            guard let live = try? connection() else { return }
            // swiftlint:disable:next swallowed_try -- fire-and-forget read sync; reconnect resyncs snapshot state
            try? await live.engine.client.acknowledgeRead(session)
        }
    }

    func setMuted(_ session: SessionKey, muted: Bool) {
        guard can(.attentionSync), !isDemo else { return }
        Task {
            guard let live = try? connection() else { return }
            // swiftlint:disable:next swallowed_try -- fire-and-forget mute toggle; next snapshot updates row state
            try? await live.engine.client.setMuted(session, muted: muted)
        }
    }

    func doctor() async throws -> DoctorReport {
        if isDemo {
            return DoctorReport(checkedAt: Date().timeIntervalSince1970, checks: [
                DoctorCheck(id: "demo", title: "Demo Mac", status: .ok, detail: "All checks simulated.")
            ])
        }
        let live = try connection()
        return try await signed {
            try await live.engine.client.doctor()
        }
    }
}
