import Foundation
import Observation
import ServiceManagement

/// State and actions for the first-launch desktop onboarding flow.
@MainActor @Observable
final class OnboardingModel {
    enum Step: Int, CaseIterable, Hashable {
        case welcome
        case dock
        case loginItem

        var next: Step? { Step(rawValue: rawValue + 1) }
        var previous: Step? { Step(rawValue: rawValue - 1) }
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
        let bundleID: String?
        let dockPin: DockPin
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
                bundleID: Bundle.main.bundleIdentifier,
                dockPin: DockPin(),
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

    static let seenKey = "onboardingSeen"
    static let windowID = "onboarding"

    private let system: System

    var step: Step = .welcome
    /// +1 when advancing forward, -1 when going back, for directional step transitions.
    var direction: Int = 1
    var attachToDock: Bool
    var openAtLogin: Bool
    var loginStatus: LoginStatus
    var needsLoginApproval = false
    var errorMessage: String?
    var completed = false

    init(system: System, freshInstall: Bool = false) {
        self.system = system
        let currentLogin = system.readLoginStatus()
        self.loginStatus = currentLogin
        if freshInstall {
            self.attachToDock = true
            self.openAtLogin = true
        } else {
            self.attachToDock = !system.readMenuBarOnly() || system.dockPin.isPinned(bundleURL: system.bundleURL, bundleID: system.bundleID)
            self.openAtLogin = currentLogin == .enabled || currentLogin == .requiresApproval
        }
    }

    static func shouldPresentAtLaunch(
        hasConfig: Bool,
        isDemo: Bool,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        defaults: UserDefaults
    ) -> Bool {
        if arguments.contains("--onboarding") { return true }
        if isDemo || hasConfig { return false }
        return !defaults.bool(forKey: seenKey)
    }

    static func markSeen(in defaults: UserDefaults, isDemo: Bool = false) {
        guard !isDemo else { return }
        defaults.set(true, forKey: seenKey)
    }

    func advance() {
        errorMessage = nil
        if let next = step.next {
            direction = 1
            step = next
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
        system.applyMenuBarOnly(!attachToDock)
        if !system.isDemo {
            if attachToDock {
                _ = system.dockPin.pin(bundleURL: system.bundleURL, bundleID: system.bundleID)
            }
            if system.bundleURL.pathExtension == "app" {
                let currentStatus = system.readLoginStatus()
                let desiredMatchesCurrent = openAtLogin ? (currentStatus == .enabled) : (currentStatus == .disabled)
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
                    Self.markSeen(in: system.defaults, isDemo: system.isDemo)
                    return false
                }
            }
        }
        Self.markSeen(in: system.defaults, isDemo: system.isDemo)
        completed = true
        return true
    }

    func dismissWithoutApplying() {
        Self.markSeen(in: system.defaults, isDemo: system.isDemo)
    }
}
