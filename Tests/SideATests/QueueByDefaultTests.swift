import Foundation
import Testing
@testable import SideA

@Suite("Queue Default")
@MainActor
struct QueueByDefaultTests {
    private func makePrefs() throws -> (SessionPrefs, String) {
        let suite = "test.sidea.queue.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (SessionPrefs(defaults: defaults), suite)
    }

    @Test func queueByDefaultPersists() throws {
        let (prefs, suite) = try makePrefs()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let desk = SessionDesk(prefs: prefs, persist: true)
        #expect(!desk.queueByDefault)
        desk.queueByDefault = true
        #expect(SessionDesk(prefs: prefs, persist: true).queueByDefault)
    }

    @Test func demoDeskNeverWritesToDefaults() throws {
        let (prefs, suite) = try makePrefs()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        SessionDesk(prefs: prefs, persist: false).queueByDefault = true
        #expect(!SessionDesk(prefs: prefs, persist: true).queueByDefault)
    }
}
