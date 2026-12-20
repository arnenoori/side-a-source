import Foundation
import Testing
@testable import SideA

@Suite("Mac Progressive Onboarding Tips & Queue Default")
@MainActor
struct MacOnboardingTipsTests {
    private func makePrefs() throws -> (SessionPrefs, String) {
        let suite = "test.sidea.tips.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (SessionPrefs(defaults: defaults), suite)
    }

    @Test func queueByDefaultAndTipDismissalsPersist() throws {
        let (prefs, suite) = try makePrefs()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let desk = SessionDesk(prefs: prefs, persist: true)
        #expect(!desk.queueByDefault)
        #expect(!desk.isTipDismissed(.queueDefault))
        #expect(!desk.isTipDismissed(.boardView))

        desk.queueByDefault = true
        #expect(desk.queueByDefault)
        #expect(desk.isTipDismissed(.queueDefault))

        desk.viewMode = .board
        #expect(desk.isTipDismissed(.boardView))

        let reloaded = SessionDesk(prefs: prefs, persist: true)
        #expect(reloaded.queueByDefault)
        #expect(reloaded.isTipDismissed(.queueDefault))
        #expect(reloaded.isTipDismissed(.boardView))
    }

    @Test func demoDeskNeverWritesToDefaults() throws {
        let (prefs, suite) = try makePrefs()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let demoDesk = SessionDesk(prefs: prefs, persist: false)
        demoDesk.queueByDefault = true
        demoDesk.dismissTip(.boardView)

        let fresh = SessionDesk(prefs: prefs, persist: true)
        #expect(!fresh.queueByDefault)
        #expect(!fresh.isTipDismissed(.queueDefault))
        #expect(!fresh.isTipDismissed(.boardView))
    }
}
