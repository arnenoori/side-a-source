import SideASessionKit
import AppKit
import CoreGraphics
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import os
import ServiceManagement
import SideACore
import SideAKeepAwakeCore

enum HelperStatus: Equatable {
    case off, needsApproval, ready, unavailable
}

@MainActor
protocol SleepSystem: AnyObject {
    func workingAgents() -> Int
    func refreshWorkingAgents() async
    func power() -> KeepAwake.Power
    func hold(_ reason: String) -> Bool
    func release()
    var helper: HelperStatus { get }
    func registerHelper() -> HelperStatus
    func unregisterHelper() async
    func openLoginItems()
    /// Replies whether sleep is disabled afterwards, or nil when the helper can't be reached.
    func requestLidSleep(_ disabled: Bool, completion: @escaping @MainActor @Sendable (Bool?) -> Void)
    func restoreBeforeQuit()
    func lidClosed() -> Bool
    func externalDisplay() -> Bool
    func sleepNow()
}

extension SleepSystem {
    func refreshWorkingAgents() async {}
}

@MainActor @Observable
final class KeepAwakeController {
    static let enabledKey = "keepAwake"
    static let lidClosedKey = "keepAwakeLidClosed"
    static let onBatteryKey = "keepAwakeOnBattery"
    static let interval: Duration = .seconds(30)

    private(set) var settings: KeepAwake.Settings
    private(set) var state = KeepAwake()
    private(set) var holding = false
    private(set) var sleepDisabled = false
    private(set) var offersLid: Bool
    private(set) var helper: HelperStatus = .off
    private(set) var busy = false
    /// Sleep came back on with the lid closed, so the idle assertion stays released until the lid opens.
    private(set) var lidSleepPending = false
    var error: String?
    @ObservationIgnored private let system: SleepSystem?
    /// Whether the Mac runs on its adapter (a desktop always does); nil in the demo.
    var onPower: Bool? { system?.power().onAC }
    /// The adapter and the battery's charge; nil in the demo.
    var power: KeepAwake.Power? { system?.power() }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var lidCheck: Task<Void, Never>?
    @ObservationIgnored private let observers = NotificationBag()
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var handingOff = false
    @ObservationIgnored var phoneConnected: (() -> Bool)?

    init(system: SleepSystem?, defaults: UserDefaults = .standard) {
        self.system = system
        self.defaults = defaults
        settings = KeepAwake.Settings(enabled: defaults.bool(forKey: Self.enabledKey),
                                      lidClosed: defaults.bool(forKey: Self.lidClosedKey),
                                      onBattery: defaults.bool(forKey: Self.onBatteryKey))
        offersLid = system == nil
    }

    /// The demo shares the real app's defaults, so its toggles stay on screen only.
    private func save(_ value: Bool, _ key: String) {
        if system != nil { defaults.set(value, forKey: key) }
    }

    func start() {
        guard let system else { return }
        // An unsigned build's helper accepts no caller, so the lid option couldn't work there.
        offersLid = system.power().battery != nil && KeepAwakeHelper.teamID() != nil
        helper = system.helper
        observers.clear()
        observers.observe(NSApplication.willTerminateNotification, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        restartLoop()
    }

    /// Releases everything synchronously; macOS ends the process right after willTerminate.
    func stop() {
        loop?.cancel(); loop = nil
        cancelLidCheck()
        guard let system else { return }
        if holding { system.release(); holding = false }
        // An update's relaunch asks again within the helper's handover; anything else gives sleep back now.
        if asked, !handingOff { system.restoreBeforeQuit() }
        asked = false
    }

    func handOff() { handingOff = true }

    /// Reverts `handOff()` when an update apply aborts or fails before Side A terminates.
    func cancelHandOff() { handingOff = false }

    func check(now: Double = Date().timeIntervalSince1970) {
        guard let system else { return }
        state.observe(working: settings.enabled ? system.workingAgents() : 0, now: now)
        if phoneConnected?() == true { state.phone(now: now) }
        if lidSleepPending, !system.lidClosed() { cancelLidCheck() }
        if settings.lidClosed { helper = system.helper }
        let power = settings.lidClosed ? system.power() : KeepAwake.Power(onAC: false, battery: nil)
        if state.disablesSleep(settings, power: power, now: now), helper == .ready {
            cancelLidCheck()
            asked = true
            system.requestLidSleep(true) { [weak self] disabled in
                guard let self else { return }
                sleepDisabled = disabled == true
                error = disabled == true ? nil : "Side A's helper couldn't keep the Mac awake with the lid closed. Turn the option off and on again."
            }
        } else if asked {
            restoreSleep()
        }
        if state.holdsAssertion(settings, now: now), !lidSleepPending {
            holding = system.hold(state.reason(now: now))
        } else if holding {
            system.release(); holding = false
        }
    }

    func phoneSeen(now: Double = Date().timeIntervalSince1970) {
        state.phone(now: now)
        if settings.enabled, !holding { check(now: now) }
    }

    var line: String? { state.line(settings, sleepDisabled: sleepDisabled, now: Date().timeIntervalSince1970) }
    var accessibilityLine: String? { state.accessibilityLine(settings, sleepDisabled: sleepDisabled, now: Date().timeIntervalSince1970) }

    func setEnabled(_ value: Bool) {
        settings.enabled = value
        save(value, Self.enabledKey)
        restartLoop()
    }

    func setLidClosed(_ value: Bool) async {
        guard let system else {
            error = "The demo doesn't change power settings."
            return
        }
        error = nil
        if value {
            helper = system.registerHelper()
            switch helper {
            case .unavailable:
                error = "Only Side A in Applications can keep a closed Mac awake."
                return
            case .off:
                error = "macOS didn't add Side A's helper. Try again, or check Login Items in System Settings."
                return
            case .needsApproval, .ready:
                break
            }
        } else {
            settings.lidClosed = false
            if asked { restoreSleep() }
            busy = true
            await system.unregisterHelper()
            busy = false
            helper = system.helper
        }
        settings.lidClosed = value
        save(value, Self.lidClosedKey)
        check()
    }

    func setOnBattery(_ value: Bool) {
        settings.onBattery = value
        save(value, Self.onBatteryKey)
        check()
    }

    func refreshHelper() {
        guard let system else { return }
        let status = system.helper
        guard status != helper else { return }
        helper = status
        check()
    }

    func openLoginItems() { system?.openLoginItems() }

    /// Move and Sleep: lets go of the idle-sleep assertion, gives sleep back if the helper held it off, then sleeps the
    /// Mac. Once it wakes, the next check holds sleep off again for whatever is still working.
    func sleepNow() {
        guard let system else { return }
        cancelLidCheck()
        if holding { system.release(); holding = false }
        guard asked else { return system.sleepNow() }
        asked = false
        system.requestLidSleep(false) { [weak self] disabled in
            self?.sleepDisabled = disabled == true
            system.sleepNow()
        }
    }

    func uninstall() async {
        stop()
        guard let system, system.helper != .off else { return }
        await system.unregisterHelper()
        helper = system.helper
    }

    private func restoreSleep(checkLid: Bool = true) {
        guard let system else { return }
        asked = false
        let wasDisabled = sleepDisabled
        system.requestLidSleep(false) { [weak self] disabled in
            guard let self else { return }
            sleepDisabled = disabled == true
            if wasDisabled, disabled == false, checkLid, system.lidClosed(), !system.externalDisplay() { closedLidRestored() }
        }
    }

    private func closedLidRestored() {
        lidSleepPending = true
        if holding { system?.release(); holding = false }
        lidCheck?.cancel()
        lidCheck = Task { [weak self] in
            let wall = ContinuousClock.now, awake = SuspendingClock.now
            try? await Task.sleep(for: .seconds(ClosedLid.settle))
            guard !Task.isCancelled else { return }
            self?.closedLidCheck(elapsed: Self.seconds(ContinuousClock.now - wall), awake: Self.seconds(SuspendingClock.now - awake))
        }
    }

    func closedLidCheck(elapsed: TimeInterval, awake: TimeInterval) {
        guard lidSleepPending, let system else { return }
        if system.externalDisplay() { cancelLidCheck(); return }
        if ClosedLid.sleepNow(lidClosed: system.lidClosed(), externalDisplay: false, elapsed: elapsed, awake: awake) { system.sleepNow() }
    }

    private func cancelLidCheck() {
        lidSleepPending = false
        lidCheck?.cancel(); lidCheck = nil
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private func restartLoop() {
        loop?.cancel(); loop = nil
        guard let system else { return }
        check()
        guard settings.enabled else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await system.refreshWorkingAgents()
                guard !Task.isCancelled else { return }
                self?.check()
                try? await Task.sleep(for: Self.interval)
                guard self != nil else { return }
            }
        }
    }
}

extension HelperStatus {
    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .ready
        case .requiresApproval: self = .needsApproval
        case .notFound: self = .unavailable
        default: self = .off
        }
    }
}

@MainActor
final class MacSleepSystem: SleepSystem {
    private let logger = Logger(subsystem: "com.arnenoori.sidea", category: "keepawake")
    private let service = SMAppService.daemon(plistName: KeepAwakeHelper.plistName)
    private var connection: NSXPCConnection?
    private var assertion: IOPMAssertionID = 0
    private var reason: String?
    private let agents: WorkingAgents
    private var working = 0

    /// `live` is the bridge's live list, which says which of the sessions Claude Code calls busy really are.
    init(root: String, live: @escaping @MainActor () async -> [LiveSession]?) {
        agents = WorkingAgents(root: root, live: live)
    }

    func workingAgents() -> Int { working }

    func refreshWorkingAgents() async {
        let count = await agents.count()
        if !Task.isCancelled { working = count }
    }

    func power() -> KeepAwake.Power {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return KeepAwake.Power(onAC: true, battery: nil) }
        let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        var battery: Int?
        for item in (IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [CFTypeRef]?) ?? [] {
            guard let description = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int, let max = description[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            battery = current * 100 / max
        }
        return KeepAwake.Power(onAC: source != kIOPMBatteryPowerKey, battery: battery)
    }

    func hold(_ reason: String) -> Bool {
        if assertion != 0 {
            if reason != self.reason {
                IOPMAssertionSetProperty(assertion, kIOPMAssertionNameKey as CFString, reason as CFString)
                self.reason = reason
            }
            return true
        }
        var id: IOPMAssertionID = 0
        guard IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                          IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id) == kIOReturnSuccess else { return false }
        assertion = id
        self.reason = reason
        return true
    }

    func release() {
        guard assertion != 0 else { return }
        IOPMAssertionRelease(assertion)
        assertion = 0
        reason = nil
    }

    var helper: HelperStatus { HelperStatus(service.status) }

    func registerHelper() -> HelperStatus {
        do { try service.register() } catch {
            logger.error("couldn't register the keep-awake helper: \(error.localizedDescription, privacy: .public)")
        }
        return helper
    }

    func unregisterHelper() async {
        connection?.invalidate()
        connection = nil
        do { try await service.unregister() } catch {
            logger.error("couldn't unregister the keep-awake helper: \(error.localizedDescription, privacy: .public)")
        }
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    func requestLidSleep(_ disabled: Bool, completion: @escaping @MainActor @Sendable (Bool?) -> Void) {
        guard let opened = connect() else { return completion(nil) }
        // A request after this one must not ride a connection that closes when this reply lands.
        if !disabled { connection = nil }
        nonisolated(unsafe) let connection = opened
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
            Task { @MainActor in completion(nil) }
        } as? KeepAwakeHelping
        proxy?.setLidSleepDisabled(disabled) { result in
            // Nothing left to hold open once sleep is given back; closing lets the helper exit.
            if !disabled { connection.invalidate() }
            Task { @MainActor in completion(result) }
        }
    }

    /// On the main thread at quit, so two seconds at most: the helper's side runs `pmset`, which has no limit of its own,
    /// and a quit stuck here leaves Remote listening with nothing behind it. The request is sent either way.
    func restoreBeforeQuit() {
        guard let connection else { return }
        let answered = DispatchSemaphore(value: 0)
        if let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in answered.signal() }) as? KeepAwakeHelping {
            proxy.setLidSleepDisabled(false) { _ in answered.signal() }
            _ = answered.wait(timeout: .now() + 2)
        }
        connection.invalidate()
    }

    private func connect() -> NSXPCConnection? {
        if let connection { return connection }
        guard let requirement = KeepAwakeHelper.helperRequirement(team: KeepAwakeHelper.teamID()) else { return nil }
        let connection = NSXPCConnection(machServiceName: KeepAwakeHelper.label, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: KeepAwakeHelping.self)
        connection.setCodeSigningRequirement(requirement)
        connection.invalidationHandler = { [weak self, weak connection] in
            Task { @MainActor in if self?.connection === connection { self?.connection = nil } }
        }
        connection.resume()
        self.connection = connection
        return connection
    }

    func lidClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool ?? false
    }

    func externalDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    func sleepNow() {
        Task { _ = await ProcessRunner.run(KeepAwakeHelper.pmset, ["sleepnow"], timeout: nil) }
    }
}
