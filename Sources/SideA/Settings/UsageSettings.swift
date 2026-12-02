import SideACore
import SideAProtocol
import SwiftUI

struct UsageSettings: View {
    @Bindable var store: AccountStore
    var body: some View {
        Form {
            let weekly = store.config.accounts.filter { $0.ready && store.usage[$0.id]?.weekly != nil }
            if !weekly.isEmpty {
                let rhythm = store.report.flatMap { WeekRhythm($0.activity) }
                Section {
                    ForEach(weekly) { account in
                        // The rows are built after the filter above ran, so an account's usage may have changed since.
                        if let usage = store.usage[account.id], usage.weekly != nil { PaceRow(account: account, usage: usage, rhythm: rhythm) }
                    }
                } header: {
                    Text("This Week")
                } footer: {
                    Text(outlook(weekly, rhythm: rhythm))
                }
                .settingsRow(.thisWeek)
            }
            let paying = store.config.accounts.filter { ($0.provider == .claude) && (store.usage[$0.id]?.extra.map { $0.enabled || $0.used > 0 } ?? false) }
            if !paying.isEmpty {
                Section {
                    ForEach(paying) { account in
                        if let extra = store.usage[account.id]?.extra {
                            LabeledContent(account.name) {
                                Text(extra.enabled ? extra.summary : "Off · \(extra.summary)").monospacedDigit()
                            }
                        }
                    }
                } header: {
                    Text("Paid Usage")
                }
                .settingsRow(.paidUsage)
            }
            if let report = store.report {
                Section {
                    HStack(spacing: 10) {
                        let days = Dictionary(report.days.map { ($0.date ?? "", $0.total) }, uniquingKeysWith: +)
                        let sum = { (range: ClosedRange<Int>) in range.reduce(0) { $0 + (days[MenuPlayer.day(-$1)] ?? 0) } }
                        StatTile(title: "Today", value: sum(0...0), baseline: Double(sum(1...29)) / 29 * Self.shareOfDayByNow(report.activity),
                                 comparison: "usual by \(Date().formatted(.dateTime.hour()))")
                        StatTile(title: "7 days", value: sum(0...6), baseline: Double(sum(7...13)), comparison: "the week before")
                        StatTile(title: "30 days", value: sum(0...29))
                    }
                    .settingsRow(.totals)
                }
                Section("Tokens per Day") {
                    TokensChart(rows: report.dayModels ?? report.days).settingsRow(.tokensPerDay)
                }
                Section("When You Work") { HourStrip(activity: report.activity).settingsRow(.whenYouWork) }
                if let machines = report.machines, machines.count > 1 {
                    Section("Your Macs, Last 7 Days") {
                        let top = Double(max(machines.map(\.tokens).max() ?? 1, 1))
                        ForEach(machines, id: \.self) { machine in
                            HStack(spacing: 10) {
                                Text(machine.name + (machine.current ? " (this Mac)" : "")).lineLimit(1).frame(width: 170, alignment: .leading)
                                GeometryReader { proxy in
                                    Capsule().fill(machine.current ? Color.accentColor : Color.secondary.opacity(0.35))
                                        .frame(width: max(proxy.size.width * Double(machine.tokens) / top, 4))
                                }.frame(height: 8)
                                Text(TokenCount.short(machine.tokens)).monospacedDigit().frame(width: 56, alignment: .trailing)
                            }
                        }
                    }
                }
                let rows = report.dayModels ?? []
                Section {
                    DisclosureGroup("Projects") { shares(report.projects.prefix(6).map { (URL(fileURLWithPath: $0.project ?? "").lastPathComponent, $0.total) }) }
                    ForEach(AgentProvider.allCases) { provider in
                        let models = report.models.filter { ModelName.provider($0.model) == provider }
                        if !models.isEmpty {
                            DisclosureGroup("\(provider.title) models") { shares(models.prefix(5).map { (ModelName.short($0.model), $0.total) }) }
                        }
                    }
                    if !rows.isEmpty {
                        DisclosureGroup("Worth at API prices") {
                            let week = rows.filter { ($0.date ?? "") >= MenuPlayer.day(-6) }
                            LabeledContent("Last 7 days") { Text(APIPrice.dollars(week), format: .currency(code: "USD").precision(.fractionLength(0))).monospacedDigit() }
                            LabeledContent("Last 30 days") { Text(APIPrice.dollars(rows), format: .currency(code: "USD").precision(.fractionLength(0))).monospacedDigit() }
                            let byModel = Dictionary(grouping: rows.filter { APIPrice.of($0.model) != nil }, by: { ModelName.short($0.model) })
                                .mapValues(APIPrice.dollars).sorted { $0.value > $1.value }.prefix(4)
                            ForEach(byModel, id: \.key) { model, dollars in
                                LabeledContent(model) { Text(dollars, format: .currency(code: "USD").precision(.fractionLength(0))).monospacedDigit().foregroundStyle(.secondary) }
                            }
                        }
                    }
                } header: {
                    Text("Details")
                }
            } else {
                Section {
                    HStack { ProgressView().controlSize(.small); Text("Reading transcripts…") }
                }
            }
        }
        .formStyle(.grouped)
        .task { await store.refreshReport() }
    }
    /// The week ahead across Claude accounts, each weighted by plan size and projected to its own reset.
    private func outlook(_ accounts: [Account], rhythm: WeekRhythm?) -> String {
        let now = Date().timeIntervalSince1970
        let claude = accounts.filter { $0.provider == .claude }.compactMap { account -> (Double, Double)? in
            guard let usage = store.usage[account.id], let weekly = usage.weekly else { return nil }
            let projected = WeekForecast(weekly, rhythm: rhythm, now: now)?.projected ?? weekly.percent
            return (min(projected, 100), usage.capacity ?? 1)
        }
        let capacity = claude.reduce(0) { $0 + $1.1 }
        guard capacity > 0 else { return "" }
        let share = claude.reduce(0) { $0 + $1.0 * $1.1 } / capacity
        let basis = rhythm == nil ? "at this week's pace" : "at your usual weekly rhythm"
        let pace = share >= 99.5 ? "on pace to use all of your combined Claude limits before they reset" : "on pace to use \(Int(share))% of your combined Claude limits"
        return "Week ahead: \(pace), \(basis)."
    }
    /// Share of a typical day's activity that happens before this moment, from past days' hourly counts.
    static func shareOfDayByNow(_ activity: [ActivitySpan]) -> Double {
        let now = Calendar.current.dateComponents([.hour, .minute], from: Date())
        let hour = now.hour ?? 0, part = Double(now.minute ?? 0) / 60
        let past = activity.filter { $0.date != MenuPlayer.day(0) }
        let total = past.reduce(0.0) { $0 + Double($1.hours.reduce(0, +)) }
        guard total > 0 else { return 1 }
        let done = past.reduce(0.0) { sum, span in
            sum + Double(span.hours.prefix(hour).reduce(0, +)) + (span.hours.indices.contains(hour) ? Double(span.hours[hour]) * part : 0)
        }
        return max(done / total, 0.02)
    }
    static func day(_ text: String?) -> Date {
        // The report's days are local ones: read as UTC, each bar would land on the day before west of Greenwich.
        (try? Date(text ?? "", strategy: Date.ISO8601FormatStyle(timeZone: .current).year().month().day())) ?? .distantPast
    }
    private func shares(_ items: [(String, Int)]) -> some View {
        let all = Double(max(items.map(\.1).reduce(0, +), 1))
        return ForEach(items, id: \.0) { name, total in
            LabeledContent {
                Text("\(TokenCount.short(total))  \(Int((Double(total) / all * 100).rounded()))%").monospacedDigit()
            } label: {
                Text(name).lineLimit(1).truncationMode(.middle)
                ProgressView(value: Double(total), total: all).progressViewStyle(.linear)
            }
        }
    }
}

struct StatTile: View {
    let title: String
    let value: Int
    var baseline: Double? = nil
    var comparison = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(TokenCount.short(value)).font(.title2.weight(.semibold)).monospacedDigit()
            if let baseline, baseline > 0 {
                let change = (Double(value) - baseline) / baseline * 100
                Text("\(change >= 0 ? "+" : "")\(Int(change.rounded()))% vs \(comparison)")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("tokens").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HourStrip: View {
    let activity: [ActivitySpan]
    var body: some View {
        let hours = (0..<24).map { hour in activity.reduce(0) { $0 + ($1.hours.indices.contains(hour) ? $1.hours[hour] : 0) } }
        let peak = Double(max(hours.max() ?? 0, 1))
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                ForEach(0..<24, id: \.self) { hour in
                    RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.08 + 0.92 * Double(hours[hour]) / peak))
                        .frame(height: 22).help("\(TokenCount.clock(hour * 60)): \(hours[hour]) responses")
                }
            }
            HStack {
                ForEach([0, 6, 12, 18], id: \.self) { hour in
                    Text(TokenCount.clock(hour * 60)).font(.caption2).foregroundStyle(.secondary)
                    if hour != 18 { Spacer() }
                }
                Spacer()
            }
            if let busiest = hours.indices.max(by: { hours[$0] < hours[$1] }), hours[busiest] > 0 {
                Text("Busiest around \(TokenCount.clock(busiest * 60))").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
