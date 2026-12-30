import SwiftUI

struct SettingsEntry: Hashable {
    let title: String
    /// Where the setting lives, which search selects, scrolls to and marks.
    let row: SettingsRow
    var words = ""
    var tab: SettingsTab { row.tab }

    /// The entries for a query, best first. Forgiving the way a search field should be: a term matches the start of a
    /// word as it's typed, the middle of one, two words run together ("menubar"), or a word a letter or two off
    /// ("notifcation"). Every term has to match; when no entry has them all, the ones with the most still show, since
    /// a near miss beats an empty window.
    static func matching(_ query: String, in entries: [SettingsEntry] = all) -> [SettingsEntry] {
        let terms = words(query)
        guard !terms.isEmpty else { return [] }
        let scored = entries.enumerated().compactMap { index, entry -> (entry: SettingsEntry, matched: Int, score: Int, index: Int)? in
            let scores = terms.compactMap { entry.score($0) }
            return scores.isEmpty ? nil : (entry, scores.count, scores.reduce(0, +), index)
        }
        let most = scored.map(\.matched).max() ?? 0
        let full = scored.filter { $0.matched == most }
        let exact = full.filter { candidate in terms.allSatisfy { candidate.entry.score($0, allowingTypos: false) != nil } }
        return (exact.isEmpty ? full : exact)
            .sorted { ($0.score, -$0.index) > ($1.score, -$1.index) }
            .map(\.entry)
    }

    static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// How well one term matches this entry, nil when it doesn't. The title counts for most, then the tab, then the
    /// other words someone might type for it.
    func score(_ term: String, allowingTypos: Bool = true) -> Int? {
        let title = Self.words(title)
        let fields = [(title, 30), (Self.words(tab.title), 10), (Self.words(words), 0)]
        var best = fields.compactMap { field, bonus in field.compactMap { Self.quality(term, $0, allowingTypos: allowingTypos) }.max().map { $0 + bonus } }.max()
        if term.count >= 4, title.count > 1, title.joined().contains(term) { best = max(best ?? 0, 50 + 30) }
        return best
    }

    static func quality(_ term: String, _ word: String, allowingTypos: Bool = true) -> Int? {
        if word == term { return 100 }
        if word.hasPrefix(term) { return 80 }
        if term.count >= 3, word.contains(term) { return 50 }
        let allowed = term.count >= 8 ? 2 : term.count >= 4 ? 1 : 0
        guard allowingTypos, allowed > 0, word.first == term.first else { return nil }
        if abs(word.count - term.count) <= allowed, distance(term, word, within: allowed) { return 30 }
        if word.count > term.count, distance(term, String(word.prefix(term.count)), within: allowed) { return 25 }
        return nil
    }

    /// Whether two words are within `limit` edits, where swapping two neighbouring letters is one edit.
    static func distance(_ a: String, _ b: String, within limit: Int) -> Bool {
        let a = Array(a), b = Array(b)
        guard abs(a.count - b.count) <= limit else { return false }
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) <= limit }
        var before = [Int](), last = Array(0...b.count)
        for i in 1...a.count {
            var row = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                row[j] = min(last[j] + 1, row[j - 1] + 1, last[j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { row[j] = min(row[j], before[j - 2] + 1) }
            }
            before = last
            last = row
        }
        return last[b.count] <= limit
    }

    func highlighted(_ query: String) -> AttributedString { Self.highlighted(title, query) }

    /// The title with each term of the query in it in bold.
    static func highlighted(_ title: String, _ query: String) -> AttributedString {
        var text = AttributedString(title)
        let terms = words(query)
        var ranges: [Range<String.Index>] = []
        var start: String.Index?
        for index in title.indices {
            if title[index].isLetter || title[index].isNumber {
                if start == nil { start = index }
            } else if let lower = start { ranges.append(lower..<index); start = nil }
        }
        if let start { ranges.append(start..<title.endIndex) }
        for term in terms {
            var matched = false
            for wordRange in ranges {
                let word = String(title[wordRange])
                guard words(word).contains(where: { quality(term, $0) != nil }) else { continue }
                matched = true
                let match = word.range(of: term, options: [.caseInsensitive, .diacriticInsensitive])
                let start = match.map { word.distance(from: word.startIndex, to: $0.lowerBound) } ?? 0
                let count = match.map { word.distance(from: $0.lowerBound, to: $0.upperBound) } ?? word.count
                let lower = title.index(wordRange.lowerBound, offsetBy: start)
                let upper = title.index(lower, offsetBy: count)
                if let range = Range(lower..<upper, in: text) { text[range].inlinePresentationIntent = .stronglyEmphasized }
            }
            if !matched, term.count >= 4 {
                let indices = ranges.flatMap { Array(title[$0].indices) }
                let joined = String(indices.map { title[$0] }).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                if let match = joined.range(of: term) {
                    let start = joined.distance(from: joined.startIndex, to: match.lowerBound)
                    let end = joined.distance(from: joined.startIndex, to: match.upperBound) - 1
                    if indices.indices.contains(start), indices.indices.contains(end),
                       let range = Range(indices[start]..<title.index(after: indices[end]), in: text) {
                        text[range].inlinePresentationIntent = .stronglyEmphasized
                    }
                }
            }
        }
        return text
    }

    static let all: [SettingsEntry] = [
        .init(title: "Clear finished sessions", row: .clearFinished, words: "notch done dismiss"),
        .init(title: "Volume", row: .volume, words: "sound audio loud"),
        .init(title: "Allow clicks and typing from iPhone", row: .screenControl, words: "screen control accessibility"),
        .init(title: "OpenAI key", row: .openAIKey, words: "transcribe transcription dictation openai key voice"),
        .init(title: "Also on this Wi-Fi", row: .wifi, words: "wifi wireless lan network"),
        .init(title: "Copy Diagnostics", row: .remoteDiagnostics, words: "remote iphone troubleshooting"),
        .init(title: "Include ignored .env files", row: .includeEnv, words: "computer environment secrets"),
        .init(title: "Standby", row: .standby, words: "computer backup checkpoint"),
        .init(title: "Also with the lid closed", row: .lidClosed, words: "sleep macbook"),
        .init(title: "Also on battery", row: .onBattery, words: "power sleep"),
        .init(title: "Totals", row: .totals, words: "tokens today 7 days 30 days"),
        .init(title: "Add Account", row: .addAccount, words: "sign in login new claude codex"),
        .init(title: "Add Provider", row: .addProvider, words: "providers acp custom agent env registry"),
        .init(title: "Antigravity", row: .antigravityProvider, words: "providers agy configure env"),
        .init(title: "Claude Code provider", row: .builtInProviders(.claude), words: "binary profile configure env"),
        .init(title: "Codex CLI provider", row: .builtInProviders(.codex), words: "binary profile configure env"),
        .init(title: "Sign in again", row: .accountList, words: "login expired renew remove rename details"),
        .init(title: "Accounts on your other Macs", row: .otherMacs, words: "sync sign in here"),
        .init(title: "Autopilot", row: .autopilot, words: "smart switch move rotate automatic"),
        .init(title: "Move at", row: .moveAt, words: "threshold percent limit switch 5-hour weekly"),
        .init(title: "Follow Fable", row: .followFable, words: "model fable"),
        .init(title: "Answer with recommended after 1 minute", row: .answerRecommended, words: "auto answer question"),
        .init(title: "Continue sessions once a limit lifts", row: .continueStopped, words: "resume please continue stopped rate limit 429"),
        .init(title: "Up Next", row: .upNext, words: "schedule order queue"),
        .init(title: "Your Day", row: .yourDay, words: "timeline hours warm up"),
        .init(title: "Pool mode", row: .poolMode, words: "proxy route conversation accounts base url codex"),
        .init(title: "Test Pool", row: .testPool, words: "pool health check logins reachable combined limits room"),
        .init(title: "Share with my other Macs", row: .poolShare, words: "pool tailscale hub join remote mac"),
        .init(title: "This Week", row: .thisWeek, words: "limits percent tokens"),
        .init(title: "Paid Usage", row: .paidUsage, words: "extra credits billing cost money spend"),
        .init(title: "Tokens per Day", row: .tokensPerDay, words: "chart history"),
        .init(title: "When You Work", row: .whenYouWork, words: "hours activity"),
        .init(title: "MCP access", row: .mcpAccess, words: "agent model context protocol sessions launch linked computers"),
        .init(title: "Keep Terminal sessions running when their window closes", row: .hostTerminal, words: "host hosting tmux shell"),
        .init(title: "Search index", row: .searchIndex, words: "session rebuild"),
        .init(title: "Old conversations and worktrees", row: .storage, words: "storage disk cleanup archive space"),
        .init(title: "Switch in Terminal", row: .switchInTerminal, words: "shell zshrc sidea use cli"),
        .init(title: "Live limits from Claude Code", row: .liveLimits, words: "statusline"),
        .init(title: "React the moment a limit hits", row: .limitHook, words: "hook rate limit"),
        .init(title: "Messages to Claude in a terminal", row: .terminalMessages, words: "inbox type phone continue"),
        .init(title: "Tools", row: .tools, words: "install python claude code codex cli version"),
        .init(title: "Claude Code setup", row: .claudeSetup, words: "mcp servers hooks skills agents"),
        .init(title: "Notch", row: .island, words: "dynamic island"),
        .init(title: "Answer Claude Code in Side A", row: .claudeRequests, words: "requests notch permission allow deny hook connect"),
        .init(title: "Answer Antigravity in Side A", row: .antigravityRequests, words: "cli requests notch permission allow deny hook connect"),
        .init(title: "Mad Max", row: .madMax, words: "notch accept approve all requests automatic yolo bypass dangerously skip permissions guard block rm -rf"),
        .init(title: "Answer Codex in Side A", row: .codexRequests, words: "requests notch permission allow deny hook connect"),
        .init(title: "Sessions that finish", row: .sessionsFinish, words: "notch done chime ready clear"),
        .init(title: "Include automated runs", row: .automatedRuns, words: "notch done claude -p script sdk pipeline headless"),
        .init(title: "Account changes and limits", row: .islandEvents, words: "notch switch moved"),
        .init(title: "Sessions waiting for you", row: .islandWaiting, words: "notch input"),
        .init(title: "Show on", row: .showOn, words: "notch screen monitor pointer"),
        .init(title: "Keyboard shortcuts", row: .islandShortcuts, words: "notch island hotkey keys"),
        .init(title: "Sample request", row: .islandSample, words: "notch island try test demo"),
        .init(title: "A session needs you", row: .sessionNeedsYou, words: "banner alert waiting input"),
        .init(title: "An account's week passes", row: .weeklyAlert, words: "banner alert weekly limit"),
        .init(title: "Sound effects", row: .soundEffects, words: "volume audio click chime"),
        .init(title: "Side A Remote", row: .remote, words: "iphone phone mobile"),
        .init(title: "Pair iPhone or iPad", row: .pairIPhone, words: "remote phone tablet mobile qr scan name rename unpair revoke remove"),
        .init(title: "Show this Mac's screen on iPhone", row: .screenShare, words: "remote screen share watch control"),
        .init(title: "Call sessions from iPhone", row: .calls, words: "call voice phone talk openai live agent dictation key"),
        .init(title: "Reach this Mac from anywhere", row: .reachAnywhere, words: "relay remote tailscale connection"),
        .init(title: "Link a Computer", row: .linkComputer, words: "computers mac linux sidead move sessions"),
        .init(title: "Accept sessions", row: .acceptSessions, words: "computers move receive"),
        .init(title: "Open at login", row: .openAtLogin, words: "startup launch"),
        .init(title: "Keep in the Dock with no window open", row: .menuBarOnly, words: "show only in the menu bar icon"),
        .init(title: "3D player", row: .player, words: "disc"),
        .init(title: "App Icon", row: .appIcon, words: "dock appearance midnight cobalt gold glass chrome pixel"),
        .init(title: "Keep awake while agents work", row: .keepAwake, words: "sleep caffeinate lid battery"),
        .init(title: "Sync with your other Macs", row: .sync, words: "icloud drive"),
        .init(title: "Updates", row: .updates, words: "version upgrade automatic install"),
        .init(title: "Privacy", row: .privacy, words: "analytics diagnostics"),
    ]
}
