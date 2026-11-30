import SideAProtocol
import SideARemoteShared
import XCTest
@testable import SideARemote

/// The Accounts tab says every limit as what is left. The wire carries used percentages (and the outlook's left ones), so
/// these pin down each conversion and how account and Autopilot state turn into what the tab shows.
@MainActor
final class AccountsBoardTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var t: Double { now.timeIntervalSince1970 }

    private func time(_ offset: Double) -> String { Formatting.at(Date(timeIntervalSince1970: t + offset), now: now) }

    // swiftlint:disable discouraged_optional_boolean -- nil is what a Mac without the planner sends, which these tests cover
    private func account(id: String = "work", name: String = "Work", provider: AgentProvider = .claude, active: Bool = false, ready: Bool = true,
                         _ windows: [(String, Double, Double?)], stale: Bool = false, readAt: Double? = nil, limited: Bool? = false,
                         fableOut: Bool? = false, backAt: Double? = nil, issue: AccountIssue? = nil) -> RemoteAccount {
        let labels = ["five_hour": "5-hour", "seven_day": "Weekly", "model:fable": "Weekly Fable"]
        let usage = windows.isEmpty ? nil : AccountUsage(windows: windows.map { UsageWindow(id: $0.0, label: labels[$0.0] ?? $0.0, percent: $0.1, resetsAt: $0.2) },
                                                         stale: stale)
        return RemoteAccount(id: id, name: name, provider: provider, ready: ready, active: active, usage: usage, readAt: readAt ?? t - 60,
                             limited: limited, fableOut: fableOut, backAt: backAt, issue: issue)
    }
    // swiftlint:enable discouraged_optional_boolean

    // MARK: The unit

    func testLeftIsWhatUsedLeavesRoundedTheMacsWay() {
        XCTAssertEqual(Remaining.left(used: 82), 18)
        XCTAssertEqual(Remaining.left(used: 41), 59)
        // The Mac shows 82.5 as "83% used", so the phone must say 17, not 18: the two always add up to 100.
        XCTAssertEqual(Remaining.left(used: 82.5), 17)
        XCTAssertEqual(Remaining.left(used: 0), 100)
        XCTAssertEqual(Remaining.left(used: 100), 0)
        XCTAssertEqual(Remaining.left(used: 101), 0)
        XCTAssertEqual(Remaining.left(used: -3), 100)
        XCTAssertEqual(Remaining.left(used: .nan), 100)
        XCTAssertEqual(Remaining.left(usedThreshold: 95), 5)
        XCTAssertEqual(Remaining.left(usedThreshold: 80), 20)
        XCTAssertEqual(Remaining.text(18), "18% left")
    }

    func testLevelsTurnAmberThenRedAsRoomRunsOut() {
        XCTAssertEqual(LimitLevel(left: 100), .normal)
        XCTAssertEqual(LimitLevel(left: 26), .normal)
        XCTAssertEqual(LimitLevel(left: 25), .near)
        XCTAssertEqual(LimitLevel(left: 4), .near)
        XCTAssertEqual(LimitLevel(left: 3), .out)
        XCTAssertEqual(LimitLevel(left: 0), .out)
        XCTAssertEqual(LimitLevel(left: nil), .unknown)
        // The widget's rings read the snapshot's used percentages the same way.
        let ring = LimitRings.Ring(id: "five_hour", used: 82)
        XCTAssertEqual(ring.left, 18)
        XCTAssertEqual(ring.level, .near)
        XCTAssertEqual(LimitRings.Ring(id: "seven_day", used: nil).level, .unknown)
        XCTAssertNil(LimitRings.Ring(id: "seven_day", used: nil).left)
    }

    func testEveryWindowReadsAsWhatIsLeftWeekOutsideFiveHoursInsideThenTheModel() {
        let work = account(active: true, [("five_hour", 82, t + 2 * 3600 + 14 * 60), ("model:fable", 63, t + 4 * 86_400), ("seven_day", 41, t + 4 * 86_400)])
        let readings = work.readings(at: now)
        XCTAssertEqual(readings.map(\.id), ["seven_day", "five_hour", "model:fable"])
        XCTAssertEqual(readings.map(\.name), ["Week", "5 hours", "Fable"])
        XCTAssertEqual(readings.map(\.left), [59, 18, 37])
        XCTAssertEqual(readings.map(\.level), [.normal, .near, .normal])
        XCTAssertEqual(readings.map(\.value), ["59% left", "18% left", "37% left"])
        let gauge = AccountGauge(work, now: now)
        XCTAssertEqual(gauge.tightest?.id, "five_hour")
        XCTAssertEqual(gauge.headline.text, "18% left")
        XCTAssertEqual(gauge.leadDetail(now: now), "Resets in 2h 14m")
        XCTAssertEqual(gauge.resetLine(now: now), "5 hours resets in 2h 14m")
        XCTAssertEqual(gauge.rings.map(\.left), [59, 18, 37])
        // The legend leads with what binds and goes on by how little is left; each line keeps its ring's place.
        XCTAssertEqual(gauge.ordered.map(\.id), ["five_hour", "model:fable", "seven_day"])
        XCTAssertEqual(gauge.ordered.map { gauge.ring(of: $0) }, [1, 2, 0])
    }

    func testAWindowThatResetIsFullAgain() {
        let work = account([("five_hour", 90, t - 1), ("seven_day", 30, t + 86_400 * 3)])
        XCTAssertEqual(work.readings(at: now).map(\.left), [70, 100])
        XCTAssertNil(work.readings(at: now)[1].resets(now: now))
    }

    func testOutIsTheMacsWordWhereItGivesOne() {
        let notYet = AccountGauge(account([("five_hour", 98, t + 600)], limited: false), now: now)
        XCTAssertFalse(notYet.out)
        XCTAssertEqual(notYet.readings[0].level, .near)
        XCTAssertEqual(notYet.headline.text, "2% left")

        let out = AccountGauge(account([("five_hour", 90, t + 2400), ("seven_day", 40, t + 86_400)], limited: true, backAt: t + 2400), now: now)
        XCTAssertTrue(out.out)
        XCTAssertEqual(out.readings.first { $0.id == "five_hour" }?.value, "Out")
        XCTAssertEqual(out.readings.first { $0.id == "seven_day" }?.value, "60% left")
        XCTAssertEqual(out.headline.text, "Out")
        XCTAssertEqual(out.headline.level, .out)
        XCTAssertEqual(out.status, AccountStatus(text: "Back in 40m", tone: .plain))
        XCTAssertEqual(out.leadDetail(now: now), "Back in 40m", "the row and the card say the same moment the same way")
        XCTAssertEqual(out.ordered.first?.id, "five_hour")

        let older = AccountGauge(account([("five_hour", 97, t + 600)], limited: nil), now: now)
        XCTAssertTrue(older.out)
        XCTAssertEqual(older.readings[0].level, .out)
    }

    func testFableOutCountsAgainstTheAccountOnlyWhileAutopilotFollowsIt() {
        let capped = account([("five_hour", 10, t + 3600), ("model:fable", 100, t + 86_400)], fableOut: true, backAt: t + 3600)
        let plain = AccountGauge(capped, now: now)
        XCTAssertFalse(plain.out)
        XCTAssertEqual(plain.readings.first { $0.id == "model:fable" }?.value, "Out")
        XCTAssertEqual(plain.status, AccountStatus(text: "Fable out, back in 1h", tone: .plain))
        XCTAssertEqual(plain.headline.text, "90% left", "other models still have room")

        let following = AccountGauge(capped, now: now, fableMode: true)
        XCTAssertTrue(following.out)
        XCTAssertEqual(following.status?.tone, .warning)
        XCTAssertEqual(following.headline.text, "Out")
        XCTAssertEqual(following.tightest?.id, "model:fable")

        // The widgets pick the same limit, so the lock screen and the tab agree.
        let store = AccountsStore([capped])
        XCTAssertEqual(store.tightest(capped, now: now)?.id, "five_hour")
        XCTAssertEqual(store.tightest(capped, now: now, fableMode: true)?.id, "model:fable")
        let onlyFable = account([("model:fable", 40, t + 86_400)])
        XCTAssertEqual(store.tightest(onlyFable, now: now)?.id, "model:fable", "a model's week is still better than nothing")
    }

    func testUnreadLimitsKeepTheirRingsAndSaySo() {
        let unread = AccountGauge(account(provider: .codex, [], issue: AccountIssue(kind: .offline)), now: now)
        XCTAssertFalse(unread.read)
        XCTAssertEqual(unread.readings.map(\.level), [.unknown, .unknown])
        XCTAssertEqual(unread.readings.map(\.value), ["–", "–"])
        XCTAssertEqual(unread.rings.count, 2)
        XCTAssertNil(unread.tightest)
        XCTAssertEqual(unread.headline.text, "–")
        XCTAssertEqual(unread.status, AccountStatus(text: "Couldn't read its limits", tone: .warning))
        XCTAssertTrue(unread.spoken(now: now, hero: false).hasSuffix("limits not read"))
    }

    func testAStaleReadingSaysWhenItWasTaken() {
        let stale = AccountGauge(account([("five_hour", 20, t + 3600)], stale: true, readAt: t - 50 * 60), now: now)
        XCTAssertEqual(stale.asOf, Date(timeIntervalSince1970: t - 50 * 60))
        XCTAssertEqual(stale.status, AccountStatus(text: "As of \(time(-50 * 60))", tone: .plain))
        XCTAssertNil(AccountGauge(account([("five_hour", 20, t + 3600)]), now: now).asOf)
    }

    func testVoiceOverSaysLeftAndWhenEachLimitResets() {
        let work = account(active: true, [("seven_day", 41, t + 4 * 86_400), ("five_hour", 82, t + 2 * 3600 + 14 * 60)])
        let readings = work.readings(at: now)
        let day = Date(timeIntervalSince1970: t + 4 * 86_400).formatted(.dateTime.weekday(.wide))
        XCTAssertEqual(readings[0].spoken(now: now), "Week, 59 percent left, resets \(day)")
        XCTAssertEqual(readings[1].spoken(now: now), "5 hours, 18 percent left, resets in 2 hours, 14 minutes")
        XCTAssertEqual(AccountGauge(work, now: now).spoken(now: now, hero: true),
                       "Work, in use, 5 hours, 18 percent left, resets in 2 hours, 14 minutes, Week, 59 percent left, resets \(day)",
                       "the limit that binds is read first, as it is shown first")
    }

    // MARK: The board

    func testTheAccountInUseLeadsThenProblemsThenMostRoom() {
        let accounts = [
            account(id: "work", name: "Work", active: true, [("five_hour", 82, t + 3600), ("seven_day", 41, t + 86_400)]),
            account(id: "studio", name: "Studio", [("five_hour", 97, t + 2400), ("seven_day", 76, t + 86_400)], limited: true, backAt: t + 2400),
            account(id: "client", name: "Client", [("five_hour", 20, t + 3600), ("seven_day", 88, t + 86_400)]),
            account(id: "research", name: "Research", ready: false, [], issue: AccountIssue(kind: .signIn)),
            account(id: "personal", name: "Personal", [("five_hour", 12, t + 3600), ("seven_day", 8, t + 86_400)]),
            account(id: "team", name: "Team", provider: .codex, active: true, [("five_hour", 30, t + 3600), ("seven_day", 55, t + 86_400)]),
        ]
        let rooms = [UsageOutlook.Room(provider: .claude, accounts: 4, weeklyLeft: 52), UsageOutlook.Room(provider: .codex, accounts: 1, weeklyLeft: 45)]
        let boards = ProviderBoard.boards(accounts, rooms: rooms, now: now)
        XCTAssertEqual(boards.map(\.provider), [.claude, .codex])
        XCTAssertEqual(boards[0].hero?.id, "work")
        XCTAssertEqual(boards[0].others.map(\.id), ["research", "personal", "client", "studio"], "a problem is never below the fold")
        XCTAssertEqual(boards[0].room?.weeklyLeft, 52)
        XCTAssertEqual(boards[1].hero?.id, "team")
        XCTAssertTrue(boards[1].others.isEmpty)
        XCTAssertNil(boards[1].room, "one account has no pool to speak of")
    }

    func testAProviderWithNothingInUseListsEveryAccount() {
        let boards = ProviderBoard.boards([account(id: "a", name: "A", [("five_hour", 10, nil)]), account(id: "b", name: "B", [("five_hour", 50, nil)])], now: now)
        XCTAssertNil(boards[0].hero)
        XCTAssertEqual(boards[0].others.map(\.id), ["a", "b"])
    }

    func testThePoolIsAlreadyLeftAndIsNotInverted() {
        let room = UsageOutlook.Room(provider: .claude, accounts: 3, weeklyLeft: 59, runsOut: t + 3 * 86_400)
        let day = Date(timeIntervalSince1970: t + 3 * 86_400).formatted(.dateTime.weekday(.wide))
        XCTAssertEqual(ProviderBoard.pool(room, now: now),
                       ProviderBoard.Pool(left: 59, level: .normal, title: "Week across 3 accounts", detail: "Runs out \(day)"))
        XCTAssertNil(ProviderBoard.pool(.init(provider: .claude, accounts: 2, weeklyLeft: 41), now: now).detail)
        let empty = ProviderBoard.pool(.init(provider: .claude, accounts: 2, weeklyLeft: 0, runsOut: t - 1), now: now)
        XCTAssertEqual(empty.level, .out)
        XCTAssertNil(empty.detail)
    }

    func testTheDemoPoolIsTheMacsPlanWeightedSum() {
        // Work is 20x, Personal and Studio 5x each, so Work counts four times as much: (20×59 + 5×92 + 5×24) / 30 = 58.7.
        let data = DemoData(now: now)
        let room = DemoAccounts.room(.claude, data.accounts, now: now)
        XCTAssertEqual(room.weeklyLeft, 59)
        XCTAssertEqual(room.weeklyLeft, data.outlook.rooms.first?.weeklyLeft)
        XCTAssertEqual(room.fiveHourLeft, data.outlook.rooms.first?.fiveHourLeft)
        XCTAssertEqual(room.accounts, 3)
        XCTAssertEqual(room.limited, 1)
    }

    // MARK: Autopilot

    func testTheNextMoveIsSaidInWhatIsLeft() {
        let next = AutopilotSummary.next(NextMove(id: "w", from: "Work", to: "Personal", atPercent: 95, minutes: 40), several: false)
        XCTAssertEqual(next.title, "Next: Personal")
        XCTAssertEqual(next.detail, "At 5% left, in about 40m")
        XCTAssertEqual(next.kind, .next)
        XCTAssertEqual(AutopilotSummary.next(NextMove(id: "w", from: "Work", to: "Personal", atPercent: 80), several: false).detail, "At 20% left")
        let several = AutopilotSummary.next(NextMove(id: "w", from: "Work", to: "Personal", atPercent: 95, minutes: 80), several: true)
        XCTAssertEqual(several.title, "Work → Personal")
        XCTAssertEqual(several.detail, "At 5% left, in about 1h 20m")
        XCTAssertEqual(AutopilotSummary.next(NextMove(id: "w", from: "Work", to: "Personal", atPercent: 95, held: true), several: false).detail, "After a pause")
        let stuck = AutopilotSummary.next(NextMove(id: "w", from: "Work", to: nil, atPercent: 95, minutes: 40), several: false)
        XCTAssertEqual(stuck.kind, .stuck)
        XCTAssertEqual(stuck.title, "No free account to move to")
        XCTAssertEqual(AutopilotSummary.next(NextMove(id: "w", from: "Work", to: nil, atPercent: 95), several: true).title, "No free account after Work")
        XCTAssertEqual(AutopilotSummary.estimate(120), "2h")
        XCTAssertEqual(Formatting.until(Date(timeIntervalSince1970: t + 7200), now: now), "in 2h", "one duration style everywhere")
    }

    func testAHeldMoveLeadsWithMoveNowAndIsNotRepeatedAsTheNextMove() {
        let hold = AutopilotDecision(id: "h", at: t - 600, kind: .waiting, title: "Waiting for a pause", reason: "Fix the flaky sync test is mid-step",
                                     from: "Work", to: "Personal")
        let state = AutopilotState(enabled: true, pending: hold, held: [hold],
                                   next: [NextMove(id: "work", from: "Work", to: "Personal", atPercent: 95, minutes: 40),
                                          NextMove(id: "team", from: "Team", to: "Lab", atPercent: 95)],
                                   waiting: WaitingSummary(account: "Studio", at: t + 2400))
        let summary = AutopilotSummary(state, waiting: 2, now: now)
        XCTAssertEqual(summary.pending, hold)
        XCTAssertEqual(summary.lines.map(\.kind), [.held, .waiting, .next])
        XCTAssertEqual(summary.lines[0].title, "Work → Personal")
        XCTAssertEqual(summary.lines[0].detail, "Waits for a pause")
        XCTAssertEqual(summary.lines[1].title, "2 sessions waiting")
        XCTAssertEqual(summary.lines[1].detail, "Studio back in 40m")
        XCTAssertEqual(summary.lines[2].title, "Team → Lab")

        let mac = AutopilotDecision(id: "h", at: t - 600, kind: .waiting, title: "Waiting to move Work → Personal",
                                    reason: "Waiting for its sessions to pause, so they keep their cache.", from: "Work", to: "Personal")
        let line = AutopilotSummary(AutopilotState(enabled: true, pending: mac, held: [mac]), waiting: 0, now: now).lines[0]
        XCTAssertEqual(line.title, "Work → Personal")
        XCTAssertEqual(line.detail, "Waits for a pause", "one line, so Move Now fits beside it")
    }

    func testWaitingSaysWhoIsBackAndWhen() {
        func waiting(_ count: Int, _ summary: WaitingSummary?) -> AutopilotSummary.Line? {
            AutopilotSummary(AutopilotState(enabled: true, waiting: summary), waiting: count, now: now).lines.first
        }
        XCTAssertEqual(waiting(1, WaitingSummary(account: "Work", at: t + 600))?.title, "1 session waiting")
        XCTAssertEqual(waiting(3, WaitingSummary(account: "Work", at: t + 600, worstCase: true))?.detail, "Work back within 10m")
        XCTAssertNil(waiting(2, nil)?.detail)
        XCTAssertNil(waiting(2, WaitingSummary(account: "Work", at: t - 1))?.detail)
        XCTAssertNil(waiting(0, WaitingSummary(account: "Work", at: t + 600)))
    }

    func testOffShowsNoNextMovesButStillWhoIsWaitingAndWhen() {
        let state = AutopilotState(enabled: false, next: [NextMove(id: "w", from: "Work", to: "Personal", atPercent: 95)])
        let summary = AutopilotSummary(state, waiting: 1, now: now)
        XCTAssertFalse(summary.enabled)
        XCTAssertEqual(summary.lines.map(\.kind), [.waiting])
        XCTAssertNil(summary.pending)
        // A Mac with Autopilot off sends no summary; the sessions themselves say whose limit they wait on.
        var studio = DemoData(now: now).sessions[0]
        studio.limit = SessionLimit(window: "five_hour", accountID: "studio", until: t + 2400)
        var work = studio
        work.limit = SessionLimit(window: "five_hour", accountID: "work", until: t + 4000)
        let soonest = AutopilotSummary.soonest([work, studio], accounts: [account(id: "studio", name: "Studio", [])], now: now)
        XCTAssertEqual(soonest, WaitingSummary(account: "Studio", at: t + 2400))
        XCTAssertEqual(AutopilotSummary(state, waiting: 2, soonest: soonest, now: now).lines.first?.detail, "Studio back in 40m")
    }

    func testTheMacsMoveReasonIsSaidAsWhatIsLeft() {
        XCTAssertEqual(AutopilotSummary.reason("5-hour 96%"), "5 hours had 4% left")
        XCTAssertEqual(AutopilotSummary.reason("Weekly 100%"), "Week had 0% left")
        XCTAssertEqual(AutopilotSummary.reason("Weekly Fable 97%"), "Fable had 3% left")
        XCTAssertEqual(AutopilotSummary.reason("1-hour 90%"), "1 hour had 10% left")
        XCTAssertEqual(AutopilotSummary.reason("Personal goes first"), "Personal goes first")
        XCTAssertEqual(AutopilotSummary.reason("Personal's week runs out sooner"), "Personal's week runs out sooner")
        XCTAssertEqual(AutopilotSummary.reason("reached 95%"), "reached 95%", "only the Mac's window form is rewritten")
        XCTAssertEqual(AutopilotSummary.reason(""), "")
    }

    func testMoveNowSaysWhatMovesAndWhatItCosts() {
        let hold = AutopilotDecision(id: "h", at: t, kind: .waiting, title: "Waiting for a pause", reason: "", from: "Work", to: "Personal",
                                     sessions: [.init(sessionID: "s", title: "Fix the flaky sync test")], recacheTokens: 48_000)
        XCTAssertEqual(AutopilotSummary.moveMessage(hold),
                       "“Fix the flaky sync test” moves from Work to Personal. It loses its prompt cache, about 48K tokens to write again.")
        let two = AutopilotDecision(id: "h", at: t, kind: .waiting, title: "", reason: "", from: "Work", to: "Personal",
                                    sessions: [.init(sessionID: "a", title: "Ship 0.5.37"), .init(sessionID: "b", title: "Add LAN mode")])
        XCTAssertEqual(AutopilotSummary.moveMessage(two), "“Ship 0.5.37” and “Add LAN mode” move from Work to Personal. They lose their prompt cache.")
    }

    // MARK: Problems, colour, formatting

    func testAnAccountThatNeedsSigningInSaysWhereToDoIt() {
        let research = AccountGauge(account(id: "research", name: "Research", ready: false, [], issue: AccountIssue(kind: .signIn)), now: now)
        XCTAssertEqual(research.status?.tone, .alarm)
        XCTAssertEqual(research.status?.row(mac: "MacBook Pro"), "Sign in on MacBook Pro")
        let ending = AccountGauge(account([("five_hour", 10, t + 3600)], issue: AccountIssue(kind: .signInEnds, endsAt: t + 3 * 86_400)), now: now)
        XCTAssertEqual(ending.status?.tone, .warning)
        XCTAssertEqual(ending.status?.row(mac: "MacBook Pro"), ending.status?.text, "a warning has nothing to do yet")
    }

    func testFiguresAreReadableTextInEveryAccentAndAppearance() {
        let colors = Accent.allCases.map(\.uiColor) + [UIColor(named: "Amber") ?? .systemOrange, .systemRed]
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let background = UIColor.secondarySystemGroupedBackground.resolvedColor(with: traits)
            for color in colors {
                XCTAssertGreaterThanOrEqual(color.readable.resolvedColor(with: traits).contrast(with: background), 4.5, "\(color) in \(style.rawValue)")
                XCTAssertGreaterThanOrEqual(color.underWhiteText.resolvedColor(with: traits).contrast(with: .white), 4.5, "Move Now's fill")
            }
        }
        // The plain system green on white is the 2.2:1 the review measured.
        XCTAssertLessThan(UIColor.systemGreen.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)).contrast(with: .white), 2.5)
    }

    func testAResetWithinHalfADayIsATimeNotTomorrowsWeekday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let lateEvening = Date(timeIntervalSince1970: t + 14 * 3600)  // 22:00 UTC
        let afterMidnight = lateEvening.addingTimeInterval(2 * 3600 + 14 * 60)
        XCTAssertFalse(Formatting.reset(afterMidnight, now: lateEvening, calendar: calendar).contains(where: \.isLetter))
        XCTAssertEqual(Formatting.reset(lateEvening.addingTimeInterval(2 * 86_400), now: lateEvening, calendar: calendar),
                       lateEvening.addingTimeInterval(2 * 86_400).formatted(.dateTime.weekday(.abbreviated)))
    }

    func testTheTimelineLeadsWithHeldMovesAndGroupsByDay() {
        let hold = AutopilotDecision(id: "h", at: t - 600, kind: .waiting, title: "Waiting for a pause", reason: "", from: "Work", to: "Personal")
        let echo = AutopilotDecision(id: "e", at: t - 700, kind: .waiting, title: "Waiting for a pause", reason: "", from: "Work", to: "Personal")
        let moved = AutopilotDecision(id: "m", at: t - 1200, kind: .moved, title: "Work → Personal", reason: "5-hour 96%", from: "Work", to: "Personal")
        let old = AutopilotDecision(id: "o", at: t - 86_400 - 60, kind: .moved, title: "Personal → Work", reason: "", from: "Personal", to: "Work")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let days = AutopilotTimeline.days(AutopilotState(enabled: true, pending: hold, decisions: [echo, moved, old], held: [hold]), now: now,
                                          calendar: calendar)
        XCTAssertEqual(days.map(\.title), ["Today", "Yesterday"])
        XCTAssertEqual(days[0].events.map(\.id), ["h", "m"])
        XCTAssertEqual(days[1].events.map(\.id), ["o"])
    }

    func testAMoveHeldSinceYesterdaySitsInYesterdayNotAheadOfToday() {
        // `now` is 08:00 UTC: the hold began at 23:40 yesterday, between a move this morning and one last evening.
        let hold = AutopilotDecision(id: "h", at: t - 30_000, kind: .waiting, title: "Waiting to move Work → Personal", reason: "", from: "Work", to: "Personal")
        let today = AutopilotDecision(id: "m", at: t - 1200, kind: .moved, title: "Team → Lab", reason: "", from: "Team", to: "Lab")
        let evening = AutopilotDecision(id: "o", at: t - 43_200, kind: .moved, title: "Personal → Work", reason: "", from: "Personal", to: "Work")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let days = AutopilotTimeline.days(AutopilotState(enabled: true, pending: hold, decisions: [today, evening], held: [hold]), now: now,
                                          calendar: calendar)
        XCTAssertEqual(days.map(\.title), ["Today", "Yesterday"])
        XCTAssertEqual(days.map { $0.events.map(\.id) }, [["m"], ["h", "o"]])
    }
}
