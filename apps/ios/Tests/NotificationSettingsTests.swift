import SideAProtocol
import UserNotifications
import XCTest
@testable import SideARemote

@MainActor
final class NotificationSettingsTests: XCTestCase {
    private func fresh() throws -> UserDefaults {
        let suite = "NotificationSettingsTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func summary(_ macs: [String], _ defaults: UserDefaults, host: HostOS = .macos,
                         status: UNAuthorizationStatus = .authorized) -> NotificationSummary {
        NotificationSummary(macs: macs, host: host, status: status, defaults: defaults)
    }

    func testTheSummaryIsShortAndSaysHowMuchIsOn() throws {
        let defaults = try fresh()
        // Autopilot Moves starts off: everything else is on.
        XCTAssertEqual(summary(["studio"], defaults).line, "All but Autopilot Moves")
        XCTAssertEqual(summary(["studio"], defaults).count, "7 of 8")
        defaults.set(true, forKey: NotificationPrefs.Key.rotation.key(mac: "studio"))
        XCTAssertEqual(summary(["studio"], defaults).line, "All")
        defaults.set(false, forKey: NotificationPrefs.Key.macQuiet.key(mac: "studio"))
        XCTAssertEqual(summary(["studio"], defaults, host: .linux).line, "All but Computer Goes Quiet")
        defaults.set(false, forKey: NotificationPrefs.Key.questions.key(mac: "studio"))
        XCTAssertEqual(summary(["studio"], defaults).line, "6 of 8")
        for key in NotificationSummary.kinds { defaults.set(false, forKey: key.key(mac: "studio")) }
        XCTAssertEqual(summary(["studio"], defaults).line, "Off")
    }

    func testHowTheLiveActivityAndTimeSensitiveComeDoesntCount() throws {
        let defaults = try fresh()
        defaults.set(true, forKey: NotificationPrefs.Key.rotation.key(mac: "studio"))
        defaults.set(false, forKey: NotificationPrefs.Key.liveActivity.key(mac: "studio"))
        defaults.set(false, forKey: NotificationPrefs.Key.timeSensitive.key(mac: "studio"))
        XCTAssertEqual(summary(["studio"], defaults).line, "All")
    }

    func testWithSeveralComputersEachOnesSwitchesCount() throws {
        let defaults = try fresh()
        // Autopilot Moves off on both, as it starts: still the one kind off.
        XCTAssertEqual(summary(["studio", "laptop"], defaults).line, "All but Autopilot Moves")
        defaults.set(true, forKey: NotificationPrefs.Key.rotation.key(mac: "laptop"))
        XCTAssertEqual(summary(["studio", "laptop"], defaults).line, "15 of 16")
        defaults.set(true, forKey: NotificationPrefs.Key.rotation.key(mac: "studio"))
        defaults.set(false, forKey: NotificationPrefs.Key.plans.key(mac: "laptop"))
        XCTAssertEqual(summary(["studio", "laptop"], defaults).line, "15 of 16")
        XCTAssertEqual(summary(["studio"], defaults).line, "All")
    }

    func testTheSummaryIsOffWhileIOSShowsNone() throws {
        let defaults = try fresh()
        XCTAssertEqual(summary(["studio"], defaults, status: .denied).line, "Off")
        XCTAssertEqual(summary(["studio"], defaults, status: .notDetermined).count, "Off")
        XCTAssertNotEqual(summary(["studio"], defaults, status: .provisional).line, "Off")
    }

    func testTimeSensitiveIsNamedForWhatItIsUnderRequests() {
        XCTAssertEqual(NotificationPrefs.Key.timeSensitive.title(.macos), "Time Sensitive Requests")
        XCTAssertEqual(NotificationPrefs.Key.macQuiet.title(.linux), "Computer Goes Quiet")
        XCTAssertFalse(NotificationSummary.kinds.contains(.timeSensitive))
        XCTAssertFalse(NotificationSummary.kinds.contains(.liveActivity))
    }

    func testTheAppsOwnNoticesStackWithTheNotificationTheyFollow() {
        let request = PushPayload(t: "request", mac: "m1", sent: 0, rid: "r1", sid: "s1", subtitle: "side-a · Work")
        XCTAssertEqual(PushOpener.thread(request), "side-a")
        XCTAssertEqual(PushOpener.thread(PushPayload(t: "finished", mac: "m1", sent: 0, sid: "s1")), "finished")
        let content = UNMutableNotificationContent()
        let data = (try? JSONEncoder().encode(request)) ?? Data()
        PushOpener.fill(content, with: request, data: data, category: .request, identifier: "r1")
        XCTAssertEqual(content.threadIdentifier, PushOpener.thread(request))
    }
}
