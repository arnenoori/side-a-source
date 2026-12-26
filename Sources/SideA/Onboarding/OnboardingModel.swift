import Foundation
import Observation
import ServiceManagement

/// State and actions for the first-launch desktop onboarding flow.
@MainActor @Observable
final class OnboardingModel {
    /// The raw value is what `stepKey` saves, so a step keeps its name when others come or go around it.
    enum Step: String, CaseIterable, Hashable {
        case welcome
        case dock
        case loginItem

        var number: Int { Self.allCases.firstIndex(of: self) ?? 0 }
        var next: Step? { Self.allCases.dropFirst(number + 1).first }
        var previous: Step? { Self.allCases.prefix(number).last }
    }

    enum LoginStatus: Equatable {
        case enabled
        case requiresApproval
        case disabled

        init(_ status: SMAppService.Status) {
            switch status {
            case .enabled: self = .enabled
            case .requiresApproval: self = .requiresApproval
            default: self = .disabled
            }
        }
    }

    struct System {
        let isDemo: Bool
        let bundleURL: URL
        let readMenuBarOnly: @MainActor () -> Bool
        let applyMenuBarOnly: @MainActor (Bool) -> Void
        let readLoginStatus: @MainActor () -> LoginStatus
        let applyLoginItem: @MainActor (Bool) throws -> Void
        let openLoginItems: @MainActor () -> Void
        let defaults: UserDefaults

        @MainActor static func live(store: AccountStore) -> System {
            System(
                isDemo: store.isDemo,
                bundleURL: Bundle.main.bundleURL,
                readMenuBarOnly: { store.config.menuBarOnly },
                applyMenuBarOnly: { store.setMenuBarOnly($0) },
                readLoginStatus: { LoginStatus(SMAppService.mainApp.status) },
                applyLoginItem: { enabled in
                    if enabled {
                        try SMAppService.mainApp.register()
                    } else if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                        try SMAppService.mainApp.unregister()
                    }
                },
                openLoginItems: { SMAppService.openSystemSettingsLoginItems() },
                // swiftlint:disable:next user_defaults_standard -- onboarding completion is local to this Mac.
                defaults: .standard
            )
        }
    }

    /// The first run was finished or skipped.
    static let seenKey = "onboardingSeen"
    /// Where a first run that is neither stands, so quitting or closing its window only puts it off to the next launch.
    static let stepKey = "onboardingStep"

    private let system: System
    /// The new install's own run, not one opened from the Help menu: it is remembered until it ends.
    let firstRun: Bool

    private(set) var step: Step = .welcome
    /// +1 when advancing forward, -1 when going back, for directional step transitions.
    var direction: Int = 1
    var showInDock: Bool
    var openAtLogin: Bool
    var loginStatus: LoginStatus
    var needsLoginApproval = false
    var errorMessage: String?
    var completed = false

    init(system: System, firstRun: Bool = false) {
        self.system = system
        self.firstRun = firstRun
        let currentLogin = system.readLoginStatus()
        self.loginStatus = currentLogin
        if firstRun {
            let saved = system.isDemo ? nil : system.defaults.string(forKey: Self.stepKey)
            let step = saved.flatMap(Step.init(rawValue:)) ?? .welcome
            self.step = step
            // The Dock's answer was applied as it was given.
            self.showInDock = step.number <= Step.dock.number || !system.readMenuBarOnly()
            self.openAtLogin = true
        } else {
            self.showInDock = !system.readMenuBarOnly()
            self.openAtLogin = currentLogin == .enabled || currentLogin == .requiresApproval
        }
        remember()
    }

    static func shouldPresentAtLaunch(
        hasConfig: Bool,
        isDemo: Bool,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        defaults: UserDefaults
    ) -> Bool {
        if arguments.contains("--onboarding") { return true }
        if isDemo || defaults.bool(forKey: seenKey) { return false }
        // The config file is written seconds after the first launch, so only the step tells a run cut short from an install
        // that never had one.
        return !hasConfig || defaults.string(forKey: stepKey) != nil
    }

    static func markSeen(in defaults: UserDefaults, isDemo: Bool = false) {
        guard !isDemo else { return }
        defaults.set(true, forKey: seenKey)
        defaults.removeObject(forKey: stepKey)
    }

    private func remember() {
        guard firstRun, !system.isDemo else { return }
        system.defaults.set(step.rawValue, forKey: Self.stepKey)
    }

    func advance() {
        errorMessage = nil
        if let next = step.next {
            if firstRun, step == .dock { system.applyMenuBarOnly(!showInDock) }
            direction = 1
            step = next
            remember()
        } else {
            finish()
        }
    }

    func goBack() {
        errorMessage = nil
        needsLoginApproval = false
        guard let previous = step.previous else { return }
        direction = -1
        step = previous
        remember()
    }

    func refreshLoginStatus() {
        loginStatus = system.readLoginStatus()
        if loginStatus == .enabled { needsLoginApproval = false }
    }

    func openLoginItemsSettings() {
        system.openLoginItems()
    }

    /// Applies the Dock and Login Item preferences chosen in the flow. Returns true when ready to close.
    @discardableResult
    func finish() -> Bool {
        errorMessage = nil
        system.applyMenuBarOnly(!showInDock)
        if !system.isDemo {
            if system.bundleURL.pathExtension == "app" {
                let currentStatus = system.readLoginStatus()
                let desiredMatchesCurrent = openAtLogin ? (currentStatus == .enabled || needsLoginApproval) : (currentStatus == .disabled)
                if !desiredMatchesCurrent {
                    do {
                        try system.applyLoginItem(openAtLogin)
                    } catch {
                        errorMessage = "Open at login could not be changed: \(error.localizedDescription)"
                    }
                }
                loginStatus = system.readLoginStatus()
                if openAtLogin && loginStatus == .requiresApproval && !needsLoginApproval {
                    needsLoginApproval = true
                    return false
                }
            }
        }
        Self.markSeen(in: system.defaults, isDemo: system.isDemo)
        completed = true
        return true
    }

    /// Ends the first run with nothing more applied. Closing the window doesn't: that run comes back at the next launch.
    func skip() {
        Self.markSeen(in: system.defaults, isDemo: system.isDemo)
        completed = true
    }
}
