import SideACore
import SideAProtocol
import SwiftUI

struct AutopilotSettings: View {
    @Bindable var store: AccountStore
    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { store.config.smartMode }, set: { _ in store.toggleSmart() })) {
                    Text("Autopilot").font(.headline)
                    // Counted on the sidebar's Autopilot badge when Terminal can't switch, so marked the same way.
                    if !store.shellSwitching && store.config.smartMode {
                        Text("\(Text(Image(systemName: "exclamationmark.triangle.fill")).foregroundStyle(.yellow)) Can't move Terminal to another account")
                    } else if let status {
                        Text(status)
                    }
                }
                .settingsRow(.autopilot)
                Picker(selection: Binding(get: { store.config.moveAt }, set: { store.setSwapAt($0) })) {
                    ForEach(SwapAtChange.choices.map { Double($0) }, id: \.self) { Text("\(Int($0))%").tag($0) }
                } label: {
                    Text("Move at")
                }
                .settingsRow(.moveAt)
                Toggle("Follow Fable", isOn: Binding(get: { store.config.followFable != false }, set: { store.setFollowFable($0) }))
                    .settingsRow(.followFable)
                if store.config.smartMode {
                    SwitchInTerminalToggle(store: store).settingsMirror(.switchInTerminal)
                }
            }
            Section {
                Toggle("Answer with recommended after 1 minute",
                       isOn: Binding(get: { store.config.answerRecommended == true }, set: { store.setAnswerRecommended($0) }))
                    .settingsRow(.answerRecommended)
                Toggle("Continue sessions once a limit lifts",
                       isOn: Binding(get: { store.config.continueStopped != false }, set: { store.setContinueStopped($0) }))
                    .task { await store.remote.inbox.refresh() }
                    .settingsRow(.continueStopped)
                if store.config.continueStopped != false {
                    TerminalMessagesToggle(store: store).settingsMirror(.terminalMessages)
                }
            }
            Section {
                UpNext(store: store).settingsRow(.upNext)
            } header: {
                Text(store.fableMode ? "Up Next for Fable" : "Up Next")
            }
            Section("Your Day") {
                DayTimeline(store: store).settingsRow(.yourDay)
            }
        }.formStyle(.grouped)
    }

    /// What Autopilot is doing, when it's on.
    private var status: String? {
        guard store.config.smartMode else { return nil }
        return store.active.map { "Using \($0.name)\(store.fableMode ? " for Fable" : "")" } ?? "Watching your accounts"
    }
}

struct UpNext: View {
    @Bindable var store: AccountStore
    var body: some View {
        let now = Date().timeIntervalSince1970
        let usage = store.planning(store.usage)
        let ranked = store.config.accounts.filter { $0.provider == .claude && $0.ready && $0.allowAuto }
            .compactMap { account in usage[account.id].map { (account, $0, Planner.urgency($0, now: now)) } }
            .sorted { $0.2 > $1.2 }
        let top = max(ranked.first?.2 ?? 1, 0.01)
        let pick = Planner.best(store.config.accounts.filter { $0.provider == .claude }, usage: usage, health: store.health, active: store.activeIDs[.claude], full: store.config.moveAt, now: now)
        if ranked.isEmpty {
            Text("Add Claude accounts to see how Autopilot ranks them.").foregroundStyle(.secondary)
        }
        ForEach(ranked, id: \.0.id) { account, usage, score in
            HStack(spacing: 10) {
                Text(account.name).font(.body.weight(account.id == pick ? .semibold : .regular)).frame(width: 110, alignment: .leading).lineLimit(1)
                GeometryReader { proxy in
                    Capsule().fill(account.id == pick ? Color.accentColor : Color.secondary.opacity(0.35))
                        .frame(width: max(proxy.size.width * score / top, 4))
                }.frame(height: 8)
                Text(score < 0.05 ? "–" : String(format: "%.1f/h", score)).monospacedDigit().frame(width: 52, alignment: .trailing)
                Text(account.id == pick ? (store.activeIDs[.claude] == account.id ? "In use" : "Next") : Planner.hasHeadroom(usage, full: store.config.moveAt, now: now) ? "" : "Limited")
                    .font(.caption.weight(.medium)).foregroundStyle(account.id == pick ? .green : .secondary).frame(width: 48, alignment: .trailing)
            }
        }
    }
}

struct DayTimeline: View {
    @Bindable var store: AccountStore
    var body: some View {
        let activity = store.report?.activity ?? []
        let hours = (0..<24).map { hour in activity.reduce(0) { $0 + ($1.hours.indices.contains(hour) ? $1.hours[hour] : 0) } }
        let peak = Double(max(hours.max() ?? 0, 1))
        let schedule = store.schedule
        let calendar = Calendar.current
        let nowMinute = calendar.component(.hour, from: Date()) * 60 + calendar.component(.minute, from: Date())
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                let x = { (minute: Int) in proxy.size.width * CGFloat(((minute % 1440) + 1440) % 1440) / 1440 }
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 1.5) {
                        ForEach(0..<24, id: \.self) { hour in
                            RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.08 + 0.7 * Double(hours[hour]) / peak))
                        }
                    }
                    if let schedule {
                        // Working hours, outlined; may wrap past midnight.
                        let start = x(schedule.start), end = x(schedule.end)
                        Group {
                            if end > start {
                                RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 1.5).frame(width: end - start).offset(x: start)
                            } else {
                                RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 1.5).frame(width: proxy.size.width - start).offset(x: start)
                                RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 1.5).frame(width: end)
                            }
                        }
                        Image(systemName: "sunrise.fill").font(.system(size: 11)).foregroundStyle(.orange)
                            .help("Idle 5-hour windows start from \(TokenCount.clock(schedule.start - WorkSchedule.lead))")
                            .accessibilityLabel("Idle 5-hour windows start from \(TokenCount.clock(schedule.start - WorkSchedule.lead))")
                            .position(x: x(schedule.start - WorkSchedule.lead), y: -9)
                    }
                    Rectangle().fill(.primary).frame(width: 1.5, height: proxy.size.height + 6).offset(x: x(nowMinute), y: -3)
                }
            }
            .frame(height: 26).padding(.top, 14)
            HStack {
                ForEach([0, 6, 12, 18], id: \.self) { hour in
                    Text(TokenCount.clock(hour * 60)).font(.caption2).foregroundStyle(.secondary)
                    if hour != 18 { Spacer() }
                }
                Spacer()
            }
            Text(schedule.map { "You usually work \(TokenCount.clock($0.start))–\(TokenCount.clock($0.end))." } ?? "Learning your hours.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
