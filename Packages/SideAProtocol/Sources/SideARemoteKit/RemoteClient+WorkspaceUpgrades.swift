import Foundation
import SideAProtocol

extension RemoteClient {
    /// Full Git/turn changes for a session (`scope`: `turn`, `uncommitted`, `branch`, `commit`).
    public func sessionChanges(_ session: SessionKey, scope: DiffScope, commit: String? = nil) async throws -> SessionChanges {
        var items = [URLQueryItem(name: "scope", value: scope.rawValue)]
        if let commit, !commit.isEmpty { items.append(URLQueryItem(name: "commit", value: commit)) }
        return try await get("/v1/sessions/\(session)/changes", query: items)
    }

    /// Persist synced diff review state (viewed files + line/range annotations) on the Mac.
    public func saveDiffReview(_ session: SessionKey, state: DiffReviewState) async throws -> DiffReviewState {
        try await post("/v1/sessions/\(session)/review-state", json: state)
    }

    /// On-demand PR check runs, unresolved review comments and structured fix prompt.
    public func pullRequestDetails(_ session: SessionKey) async throws -> PullRequestDetails {
        try await get("/v1/sessions/\(session)/pr")
    }

    /// Synced Quick Commands plus optional project actions (`side-a.json` / `package.json`) for a session.
    public func quickCommands(session: SessionKey? = nil) async throws -> QuickCommandsList {
        let query = session.map { [URLQueryItem(name: "session", value: $0)] } ?? []
        return try await get("/v1/quick-commands", query: query)
    }

    /// Replace synced Quick Commands on the Mac.
    public func saveQuickCommands(_ list: QuickCommandsList, confirm: String? = nil) async throws -> QuickCommandsList {
        try await post("/v1/quick-commands", json: list, confirm: confirm)
    }

    /// Browse a directory inside a session's project folder (relative `dir`, empty for project root).
    public func directoryListing(_ session: SessionKey, dir: String = "") async throws -> DirectoryListing {
        let query = dir.isEmpty ? [] : [URLQueryItem(name: "dir", value: dir)]
        return try await get("/v1/sessions/\(session)/tree", query: query)
    }

    /// Set or clear an agent/user status checkpoint shown on the session card.
    public func setCheckpoint(_ session: SessionKey, text: String?, confirm: String? = nil) async throws -> RemoteSession {
        try await post("/v1/sessions/\(session)/checkpoint", json: CheckpointRequest(text: text), confirm: confirm)
    }

    /// Acknowledge unread state for a session when visibly viewed on-screen.
    public func acknowledgeRead(_ session: SessionKey, at: Timestamp = Date().timeIntervalSince1970) async throws {
        let body = try Self.encoder.encode(ReadAckRequest(viewedAt: at))
        _ = try await send(try await request("POST", "/v1/sessions/\(session)/read", body: body,
                                             idempotencyKey: UUID().uuidString.lowercased()))
    }

    /// Mute or unmute notifications for a session across Mac, Notch, and iPhone.
    public func setMuted(_ session: SessionKey, muted: Bool) async throws {
        let body = try Self.encoder.encode(MuteRequest(muted: muted))
        _ = try await send(try await request("POST", "/v1/sessions/\(session)/mute", body: body,
                                             idempotencyKey: UUID().uuidString.lowercased()))
    }

    /// Run Mac Environment Doctor diagnostics.
    public func doctor() async throws -> DoctorReport {
        try await get("/v1/doctor")
    }
}
