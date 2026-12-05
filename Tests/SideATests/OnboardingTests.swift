import Foundation
@testable import SideA
import Testing

/// In-memory Dock plist store so tests verify Dock tile logic without touching com.apple.dock.
private final class MemoryDockStore: @unchecked Sendable {
    private let lock = NSLock()
    var apps: [[String: Any]]
    var reloads = 0

    init(apps: [[String: Any]] = []) { self.apps = apps }

    var store: DockPin.Store {
        DockPin.Store(
            read: { self.lock.withLock { self.apps } },
            write: { next in self.lock.withLock { self.apps = next }; return true },
            reload: { self.lock.withLock { self.reloads += 1 } }
        )
    }
}

@Test func dockPinAddsIdempotentlyIgnoresNonBundlesAndUnpinsCleanly() {
    let memory = MemoryDockStore()
    let dock = DockPin(store: memory.store)
    let appURL = URL(fileURLWithPath: "/Applications/Side A.app")

    #expect(!dock.pin(bundleURL: URL(fileURLWithPath: "/usr/local/bin/sidea"), bundleID: "com.arnenoori.sidea"))
    #expect(memory.apps.isEmpty && memory.reloads == 0)

    #expect(dock.pin(bundleURL: appURL, bundleID: "com.arnenoori.sidea"))
    #expect(memory.apps.count == 1 && memory.reloads == 1)
    #expect(dock.isPinned(bundleURL: appURL, bundleID: "com.arnenoori.sidea"))

    // Pinning again does not duplicate the tile or restart the Dock.
    #expect(dock.pin(bundleURL: appURL, bundleID: "com.arnenoori.sidea"))
    #expect(memory.apps.count == 1 && memory.reloads == 1)

    #expect(dock.unpin(bundleURL: appURL, bundleID: "com.arnenoori.sidea"))
    #expect(memory.apps.isEmpty && memory.reloads == 2)
    #expect(!dock.unpin(bundleURL: appURL, bundleID: "com.arnenoori.sidea"))
    #expect(memory.reloads == 2)
}

@MainActor @Test func onboardingLaunchGateRespectsFreshInstallExistingConfigDemoAndFlag() throws {
    let suite = "onboarding-gate-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    #expect(OnboardingModel.shouldPresentAtLaunch(hasConfig: false, isDemo: false, arguments: [], defaults: defaults))
    #expect(!OnboardingModel.shouldPresentAtLaunch(hasConfig: true, isDemo: false, arguments: [], defaults: defaults))
    #expect(!OnboardingModel.shouldPresentAtLaunch(hasConfig: false, isDemo: true, arguments: [], defaults: defaults))
    #expect(OnboardingModel.shouldPresentAtLaunch(hasConfig: true, isDemo: true, arguments: ["--demo", "--onboarding"], defaults: defaults))

    OnboardingModel.markSeen(in: defaults, isDemo: true)
    #expect(OnboardingModel.shouldPresentAtLaunch(hasConfig: false, isDemo: false, arguments: [], defaults: defaults))

    OnboardingModel.markSeen(in: defaults, isDemo: false)
    #expect(!OnboardingModel.shouldPresentAtLaunch(hasConfig: false, isDemo: false, arguments: [], defaults: defaults))
}

@MainActor @Test func onboardingFlowAppliesDockAndLoginChoicesAndHandlesApproval() throws {
    let suite = "onboarding-flow-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let memory = MemoryDockStore()
    var menuBarOnly = true
    var loginStatus: OnboardingModel.LoginStatus = .disabled
    var appliedLogin: [Bool] = []
    var openedSettings = 0

    let system = OnboardingModel.System(
        isDemo: false,
        bundleURL: URL(fileURLWithPath: "/Applications/Side A.app"),
        bundleID: "com.arnenoori.sidea",
        dockPin: DockPin(store: memory.store),
        readMenuBarOnly: { menuBarOnly },
        applyMenuBarOnly: { menuBarOnly = $0 },
        readLoginStatus: { loginStatus },
        applyLoginItem: { enabled in
            appliedLogin.append(enabled)
            loginStatus = enabled ? .requiresApproval : .disabled
        },
        openLoginItems: { openedSettings += 1 },
        defaults: defaults
    )

    let model = OnboardingModel(system: system, freshInstall: true)
    #expect(model.step == .welcome)
    #expect(model.attachToDock && model.openAtLogin)

    model.advance()
    #expect(model.step == .dock && model.direction == 1)
    model.goBack()
    #expect(model.step == .welcome && model.direction == -1)

    model.advance()
    model.advance()
    #expect(model.step == .loginItem)

    // First finish sees .requiresApproval, shows the Settings prompt instead of closing immediately.
    #expect(!model.finish())
    #expect(model.needsLoginApproval)
    #expect(!menuBarOnly)
    #expect(memory.apps.count == 1)
    #expect(appliedLogin == [true])
    #expect(defaults.bool(forKey: OnboardingModel.seenKey))

    model.openLoginItemsSettings()
    #expect(openedSettings == 1)

    // Once approved in System Settings, status refreshes and finish completes.
    loginStatus = .enabled
    model.refreshLoginStatus()
    #expect(!model.needsLoginApproval)
    #expect(model.finish())
    #expect(model.completed)
}

@MainActor @Test func onboardingMenuBarOnlyDoesNotPinToDock() throws {
    let suite = "onboarding-menubar-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let memory = MemoryDockStore()
    var menuBarOnly = false
    var appliedLogin: [Bool] = []

    let system = OnboardingModel.System(
        isDemo: false,
        bundleURL: URL(fileURLWithPath: "/Applications/Side A.app"),
        bundleID: "com.arnenoori.sidea",
        dockPin: DockPin(store: memory.store),
        readMenuBarOnly: { menuBarOnly },
        applyMenuBarOnly: { menuBarOnly = $0 },
        readLoginStatus: { .disabled },
        applyLoginItem: { appliedLogin.append($0) },
        openLoginItems: {},
        defaults: defaults
    )

    let model = OnboardingModel(system: system, freshInstall: true)
    model.attachToDock = false
    model.openAtLogin = false
    #expect(model.finish())
    #expect(menuBarOnly)
    #expect(memory.apps.isEmpty)
    // Already disabled: no redundant SMAppService.unregister call.
    #expect(appliedLogin.isEmpty)
    #expect(model.completed)
}
