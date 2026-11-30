#if DEBUG
import Foundation
import SideAProtocol

/// Two ways a session used to open badly, to look at without a Mac.
enum DemoTranscriptOpen {
    /// `--demo-long-turn [seconds]`: the Postgres session opens on the newest page of a long turn, all steps, and after `seconds`
    /// (2 by default) the rows the feed reaches back for (`TranscriptFeed.openingPrompts`) join above them, as its one extra
    /// window does.
    static func longTurn(_ model: AppModel, arguments: [String], session: SessionKey = DemoData.ID.postgres) {
        let t = Date.now.timeIntervalSince1970
        let all = rows(t)
        let newest = Array(all.drop { $0.seq < 346 })
        model.transcripts.set(newest, hasEarlier: true, for: session)
        let wait = arguments.firstIndex(of: "--demo-long-turn").flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil } ?? 2
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            model.transcripts.set(Array(all.drop { $0.seq < 300 }), hasEarlier: true, for: session)
        }
    }

    /// `--demo-context`: the Postgres session opens as a Mac with `transcript.context` sends it, the newest page of a long turn
    /// with the prompts and replies before it and the steps between left out; opening a turn's steps loads them after a moment.
    static func context(_ model: AppModel, session: SessionKey = DemoData.ID.postgres) {
        let all = rows(Date.now.timeIntervalSince1970)
        let shown = all.filter { $0.seq >= 346 || $0.role != .tools }
        model.transcripts.set(shown, hasEarlier: false, for: session)
        model.transcripts.onLoadSteps = { [weak model] _, _ in
            try await Task.sleep(for: .seconds(1.5))
            model?.transcripts.set(all, hasEarlier: false, for: session)
        }
    }

    /// `--demo-pasted`: a reply of several lines sent from the phone to the Ship session, and the session's copy of it as
    /// Claude Code logs a paste, between `<pasted_content>` tags.
    static func pasted(_ model: AppModel, session: SessionKey = DemoData.ID.ship) {
        let text = "Also merge these two, then prune the branches:\n\n- https://example.com/api/pull/5177\n- https://example.com/api/pull/5160"
        let sentAt = Date.now.addingTimeInterval(-70)
        let turn = model.transcripts.send(text, to: session, at: sentAt)
        model.transcripts.mark(turn.id, in: session, .sent)
        var list = model.transcripts.messages[session] ?? []
        list.removeAll { $0.role == .tools }
        let seq = (list.last?.seq ?? -1) + 1
        list.append(TranscriptMessage(seq: seq, uuid: "demo-pasted", role: .user, at: sentAt.timeIntervalSince1970 + 4,
                                      text: "<pasted_content id=\"d05e\">\n\(text)\n</pasted_content id=\"d05e\">"))
        model.transcripts.set(list, hasEarlier: false, for: session)
    }

    private static func rows(_ t: Double) -> [TranscriptMessage] {
        var rows: [TranscriptMessage] = []
        func add(_ role: TranscriptRole, at: Double, text: String? = nil, tool: (String, IslandAction)? = nil, running: Bool = false) {
            let seq = 300 + rows.count
            let tools = tool.map { [TranscriptTool(id: "lt\(seq)", name: "Bash", summary: $0.0, action: $0.1, status: running ? .running : .ok,
                                                   startedAt: at, endedAt: running ? nil : at + 3)] } ?? []
            rows.append(TranscriptMessage(seq: seq, uuid: "lt\(seq)", role: role, at: at, model: role == .assistant ? "opus" : nil, text: text, tools: tools))
        }
        func step(_ command: String, at: Double, running: Bool = false) { add(.tools, at: at, tool: (command, .command(command)), running: running) }

        add(.user, at: t - 52 * 60, text: "Move storefront to Postgres 17 and run the migrations.")
        for index in 0..<14 { step("pnpm db:migrate --step \(index + 1)", at: t - 51 * 60 + Double(index) * 60) }
        add(.assistant, at: t - 36 * 60, text: "All fourteen migrations ran on Postgres 17. The orders table kept its 2.1 million rows, and the slow "
            + "checkout query now uses the new index (38 ms, was 410 ms).")
        add(.user, at: t - 31 * 60, text: "Now point staging at it, run the full test suite there, and keep going until it's green.")
        add(.assistant, at: t - 30 * 60, text: "Pointing staging at the new database first.")
        for index in 0..<23 { step("pnpm test --shard \(index + 1)/40", at: t - 29 * 60 + Double(index) * 60) }
        // The newest page starts here: an hour of a turn is steps.
        for index in 23..<39 { step("pnpm test --shard \(index + 1)/40", at: t - 29 * 60 + Double(index) * 50) }
        step("pnpm test --shard 40/40 --watch", at: t - 40, running: true)
        return rows
    }
}
#endif
