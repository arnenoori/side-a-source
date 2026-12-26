import Foundation
import SideACore
import SideAProtocol

/// Quit on the phone, by the Mac's rules (`SessionCommands.quit`, `quitIdle`): a hosted session ends with its tmux session,
/// any other gets SIGTERM, on which Claude Code saves, and an automated run is left alone. The phone offers Quit only to a
/// host with the `quit` capability; `DELETE /v1/hosted/{name}` alone is what a linked computer calls.
extension SessionEngine {
    static let stillRunning = HTTPResponse.apiError(502, .cannotDeliver, "That session didn't quit, so it's still running.")
    /// How long a session has to leave before Quit says it didn't.
    static let quitPatience = Duration.seconds(5)

    func quit(_ context: RouteContext) async -> HTTPResponse {
        let id = context.params["id"] ?? ""
        if let refused = await context.daemon.confirm(context.request, device: context.device, purpose: .action,
                                                      subject: ConfirmMessage.subject(action: .quit, target: id), needs: .unlock) { return refused }
        guard let rows = await freshLive() else { return .notReady }
        let row = Self.row(id, in: rows)
        if row?.headless == true { return .apiError(409, .cannotDeliver, "That's an automated run, so Side A doesn't quit it.") }
        // One that is still starting has no row yet, only its pane.
        let pane = row == nil && id.hasPrefix("tmux-") ? String(id.dropFirst(5)) : nil
        if let pane {
            guard await tmux.list().contains(where: { $0.name == pane }) else { return .noSession }
            guard await tmux.end(pane) else { return Self.stillRunning }
        } else {
            guard let row else { return .noSession }
            guard await end(row) else { return Self.stillRunning }
        }
        await lookAgain()
        return HTTPResponse(status: 204)
    }

    func quitIdle(_ context: RouteContext) async -> HTTPResponse {
        guard let body = context.body(QuitIdleRequest.self), body.olderThanMinutes >= 0,
              let subject = try? ConfirmMessage.subject(action: .quitIdle, body: body) else { return .badJSON }
        if let refused = await context.daemon.confirm(context.request, device: context.device, purpose: .action, subject: subject, needs: .unlock) { return refused }
        let cutoff = Date().timeIntervalSince1970 - Double(body.olderThanMinutes) * 60
        guard let rows = await freshLive() else { return .notReady }
        let idle = rows.filter { Self.quitsAsIdle($0, since: cutoff) }
        let quit = await withTaskGroup(of: SessionKey?.self) { group in
            for row in idle { group.addTask { await self.end(row) ? row.key : nil } }
            var quit: [SessionKey] = []
            for await key in group { if let key { quit.append(key) } }
            return quit
        }
        if !quit.isEmpty { await lookAgain() }
        return Wire.json(200, QuitIdleResult(quit: quit.sorted()))
    }

    static func quitsAsIdle(_ row: LiveRow, since cutoff: Double) -> Bool {
        guard !row.headless, row.status.isIdle, let since = row.since else { return false }
        return (since > 1e11 ? since / 1000 : since) <= cutoff
    }

    /// Whether the session's process is gone, which is what "quit" says to the phone.
    private func end(_ row: LiveRow) async -> Bool {
        if let name = row.hosted {
            guard await tmux.end(name) else { return false }
            // Its terminal went, which ends an agent; one that stays anyway is asked as any other session is.
            if await Self.left(row.pid, within: .seconds(2)) { return true }
        }
        if ProcessCheck.maySignal(pid: row.pid, started: row.started) { kill(pid_t(row.pid), SIGTERM) }
        return await Self.left(row.pid, within: Self.quitPatience)
    }

    private static func left(_ pid: Int, within patience: Duration) async -> Bool {
        let end = ContinuousClock.now + patience
        while Run.running(pid) {
            guard ContinuousClock.now < end else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
}
