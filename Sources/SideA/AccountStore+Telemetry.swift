import Foundation
import SideACore

struct TelemetryChecks {
    var statusAt = Date.distantPast
    var pricesAt = Date.distantPast
    var memoryAt = Date.distantPast
    var memoryNotifiedAt: Date?
    var outageNotified = UserDefaults.standard.string(forKey: "outageNotified")
}

extension AccountStore {
    static let statusPage = URL(string: "https://status.claude.com")!
    static let priceList = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    static let weeklyAlertKey = "weeklyAlert"
    static let weeklyAlertDefault = 80.0

    func checkTelemetry() {
        if Date().timeIntervalSince(telemetry.pricesAt) > 86400 {
            telemetry.pricesAt = Date()
            Task { await refreshPrices() }
        }
        if Date().timeIntervalSince(telemetry.statusAt) > 300 {
            telemetry.statusAt = Date()
            Task { await checkStatus() }
        }
        alertWeekly()
    }

    private func checkStatus() async {
        var request = URLRequest(url: Self.statusPage.appendingPathComponent("api/v2/summary.json"), timeoutInterval: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return }
        let found = Outage.parse(data)
        if found != outage { outage = found }
        guard let found, telemetry.outageNotified != found.id else { return }
        telemetry.outageNotified = found.id
        UserDefaults.standard.set(found.id, forKey: "outageNotified")
        notify("Claude is having trouble", "\(found.name). Errors in your sessions may be Anthropic's, not your accounts'.")
        island.show(.warning, "Claude is having trouble", found.name)
    }

    private var pricesURL: URL { root.appendingPathComponent("runtime/prices.json") }

    private func refreshPrices() async {
        let url = pricesURL
        if APIPrice.published.isEmpty {
            let saved = await Task.detached(priority: .utility) { PublishedPriceCache.read(url) }.value
            if APIPrice.published.isEmpty, let saved {
                APIPrice.published = saved.prices
                pricesUpdated = saved.modifiedAt
            }
        }
        var request = URLRequest(url: Self.priceList, timeoutInterval: 30)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return }
        let prices = await Task.detached(priority: .utility) { PublishedPriceCache.update(from: data, at: url) }.value
        guard let prices else { return }
        APIPrice.published = prices
        pricesUpdated = Date()
    }

    /// Whether the week just passed the line. `sent` is the reset of the week last alerted for. Below the line it is
    /// forgotten: the week was reset early or that alert's reading was wrong, so passing the line later is news again.
    nonisolated static func passesWeekly(_ weekly: UsageWindow, threshold: Double, sent: inout Double?, now: Double) -> Bool {
        guard let reset = weekly.resetsAt, reset > now else { return false }
        guard weekly.percent >= threshold else { sent = nil; return false }
        guard sent != reset else { return false }
        sent = reset
        return true
    }

    /// The user's own line: one notification per account and week when weekly use passes it.
    private func alertWeekly() {
        let threshold: Double = PreferencesMirror.value(Self.weeklyAlertKey)
        guard threshold > 0 else { return }
        let before = UserDefaults.standard.dictionary(forKey: "weeklyAlerted") as? [String: Double] ?? [:]
        var sent = before
        let now = Date().timeIntervalSince1970
        for account in config.accounts where account.ready {
            guard let weekly = usage[account.id]?.weekly, let reset = weekly.resetsAt,
                  Self.passesWeekly(weekly, threshold: threshold, sent: &sent[account.id], now: now) else { continue }
            notify("\(account.name) passed \(Int(threshold))% of its week", "\(weekly.text(at: now)) used; it resets \(UsageBar.format(reset)).")
        }
        if sent != before { UserDefaults.standard.set(sent, forKey: "weeklyAlerted") }
    }

    func checkMemory() async {
        guard let level = MemoryPressure.currentLevel(), MemoryPressure.levelTight(level) else { memoryWarning = nil; return }
        struct Live: Decodable { struct Session: Decodable { let memory: Int? }; let sessions: [Session] }
        let memory: Int
        if !sessions.liveOwners.isEmpty {
            memory = sessions.liveMemory
        } else {
            guard let data = try? await bridgeOutput(["sessions", "live"], timeout: 30, priority: .utility),
                  let live = try? JSONDecoder().decode(Live.self, from: data) else { return }
            memory = live.sessions.compactMap(\.memory).reduce(0, +)
        }
        let pressure = MemoryPressure(sessionsMB: memory, level: level)
        memoryWarning = pressure.tight ? pressure.line : nil
        guard pressure.tight, MemoryPressure.shouldNotify(now: Date(), last: telemetry.memoryNotifiedAt) else { return }
        telemetry.memoryNotifiedAt = Date()
        notify("Memory is tight", pressure.notification)
    }
}
