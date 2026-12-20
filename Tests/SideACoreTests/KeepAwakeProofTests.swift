import Foundation
import SideACore
import Testing
#if os(macOS)
import Security
import SideAKeepAwakeCore
#endif

@Test func powerPolicyMatchesTheSettingAndClockMatrix() {
    for mask in 0..<32 {
        let settings = KeepAwake.Settings(enabled: mask & 1 != 0, lidClosed: mask & 2 != 0, onBattery: mask & 4 != 0)
        let onAC = mask & 8 != 0, phone = mask & 16 != 0
        for battery in [nil, 19, 20, 21] as [Int?] {
            for time in [0.0, 119, 120, 1799, 1800] {
                var awake = KeepAwake()
                awake.observe(working: 1, now: 0)
                awake.observe(working: 0, now: 0)
                if phone { awake.phone(now: 0) }
                let assertion = settings.enabled && (time < 120 || phone && time < 1800)
                let lid = settings.lidClosed && assertion && (onAC || settings.onBattery && time < 120 && (battery ?? 0) >= 20)
                #expect(awake.holdsAssertion(settings, now: time) == assertion)
                #expect(awake.disablesSleep(settings, power: .init(onAC: onAC, battery: battery), now: time) == lid)
            }
        }
    }
}

#if os(macOS)
private struct SleepTrace {
    enum Event: CaseIterable { case connect, disconnect, ask, release, beforeDeadline, atDeadline }
    var helper: LidSleepState
    var disabled: Bool
    let userDisabled: Bool

    var key: [Int] {
        [disabled ? 1 : 0, helper.owned ? 1 : 0, helper.restoreAt == nil ? 0 : 1]
            + helper.connected.sorted() + [-1] + helper.asking.sorted()
    }

    mutating func apply(_ event: Event, client: Int, success: Bool, trace: Comment) {
        var action: LidSleepState.Action?
        switch event {
        case .connect: helper.connect(client)
        case .disconnect: helper.disconnect(client, now: 0)
        case .ask, .release:
            guard helper.connected.contains(client) else { return }
            action = helper.request(client, disabled: event == .ask, systemDisabled: disabled)
        case .beforeDeadline: action = helper.tick(now: 29)
        case .atDeadline: action = helper.tick(now: 30)
        }
        if let action {
            #expect(!userDisabled, trace)
            if action == .restore { #expect(helper.asking.isEmpty && helper.owned, trace) }
            helper.applied(action, success: success)
            if success { disabled = action == .disable }
            if action == .disable && !success { #expect(!helper.owned, trace) }
        }
        #expect(!disabled || userDisabled || helper.owned, trace)
        #expect(helper.asking.isSubset(of: helper.connected), trace)
        if helper.asking.isEmpty && helper.owned {
            #expect(helper.tick(now: 30) == .restore, trace)
            if helper.restoreAt != nil { #expect(helper.tick(now: 29) == nil, trace) }
        }
    }
}

@Test func helperOwnershipIsSafeAcrossBothClientsAndCommandFailures() {
    let events = SleepTrace.Event.allCases.flatMap { event in
        [1, 2].flatMap { client in [false, true].map { (event, client, $0) } }
    }
    for (owned, disabled) in [(false, false), (false, true), (true, true)] {
        let initial = SleepTrace(helper: LidSleepState(owned: owned, now: 0), disabled: disabled, userDisabled: disabled && !owned)
        let count = StateExplorer.bfs(initial, key: \.key, events: events) { state, input, trace in
            var next = state
            next.apply(input.0, client: input.1, success: input.2, trace: trace)
            return next
        }
        #expect(count >= 9)
    }
}
@Test func pmsetShowsSleepDisabledOnlyWhileSet() {
    #expect(KeepAwakeHelper.sleepDisabled(pmsetOutput: "System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n sleep 1\n"))
    #expect(!KeepAwakeHelper.sleepDisabled(pmsetOutput: "System-wide power settings:\n SleepDisabled\t\t0\n"))
    #expect(!KeepAwakeHelper.sleepDisabled(pmsetOutput: "System-wide power settings:\nCurrently in use:\n standby 1\n sleep 1 (sleep prevented by caffeinate)\n"))
    #expect(KeepAwakeHelper.command(true) == ["-a", "disablesleep", "1"] && KeepAwakeHelper.command(false) == ["-a", "disablesleep", "0"])
}

private func compiles(_ requirement: String) -> Bool {
    var compiled: SecRequirement?
    return SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess && compiled != nil
}

@Test func onlySideASignedByTheHelpersOwnTeamMayCall() throws {
    let client = try #require(KeepAwakeHelper.clientRequirement(team: "ABCDE12345"))
    #expect(client == #"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "ABCDE12345" and (identifier "com.arnenoori.sidea" or identifier "com.arnenoori.sidea.dev")"#)
    let helper = try #require(KeepAwakeHelper.helperRequirement(team: "ABCDE12345"))
    #expect(helper == #"anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345" and identifier "com.sidea.keepawake""#)
    #expect(compiles(client) && compiles(helper))
    for team in [nil, "", "abcde12345", "ABCDE1234", "ABCDE123456", #"ABCDE"1234"#, "ABCDE 1234"] as [String?] {
        #expect(KeepAwakeHelper.clientRequirement(team: team) == nil, "\(team ?? "nil")")
        #expect(KeepAwakeHelper.helperRequirement(team: team) == nil)
    }
}

@Test func theBundledDaemonRunsTheHelperForSideAOnly() throws {
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../scripts/" + KeepAwakeHelper.plistName)
    let plist = try #require(NSDictionary(contentsOf: source) as? [String: Any])
    #expect(Set(plist.keys) == ["Label", "BundleProgram", "MachServices", "AssociatedBundleIdentifiers", "RunAtLoad", "KeepAlive"])
    #expect(plist["Label"] as? String == KeepAwakeHelper.label)
    #expect(plist["BundleProgram"] as? String == "Contents/MacOS/SideAKeepAwake")
    #expect(plist["MachServices"] as? [String: Bool] == [KeepAwakeHelper.label: true])
    #expect(plist["AssociatedBundleIdentifiers"] as? [String] == ["com.arnenoori.sidea"])
    #expect(plist["RunAtLoad"] as? Bool == true)
    let keepAlive = plist["KeepAlive"] as? [String: [String: Bool]]
    #expect(keepAlive == ["PathState": [KeepAwakeHelper.stateFile: true]], "relaunched while it owns sleep, even after a crash")
}

#endif
