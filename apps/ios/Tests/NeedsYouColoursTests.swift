import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class NeedsYouColoursTests: XCTestCase {
    func testEveryRowThatNeedsYouSaysWhatItWaitsFor() throws {
        let model = AppModel.demo()
        let snapshot = WidgetSnapshot(model, macID: "demo")
        let waiting = snapshot.sessions.filter { $0.phase == .needsYou }
        XCTAssertFalse(waiting.isEmpty)
        for row in waiting {
            let request = model.requests.open.first { $0.sessionID == row.id }
            XCTAssertEqual(row.ask, request.map { $0.isQuestion ? .question : .approval } ?? .attention, row.title)
        }
        XCTAssertTrue(waiting.contains { $0.ask == .question })
        XCTAssertTrue(waiting.contains { $0.ask == .approval })
        XCTAssertTrue(snapshot.sessions.filter { $0.phase == .working }.allSatisfy { $0.ask == nil })
        XCTAssertEqual(WidgetSnapshot.Session.Ask.approval.symbol + ".circle.fill", "hand.raised.circle.fill")
    }

    func testASnapshotAnOlderAppWroteStillReads() throws {
        let older = #"{"id":"a","title":"Fix the flaky sync test","project":"side-a","phase":"needsYou","codex":false}"#
        let row = try JSONDecoder().decode(WidgetSnapshot.Session.self, from: Data(older.utf8))
        XCTAssertNil(row.ask)
        XCTAssertEqual(row.phase, .needsYou)
    }

    func testAWidgetWithoutASnapshotNamesThePairedHost() {
        func mac(_ id: String, _ name: String, _ os: HostOS? = nil) -> PairedMac {
            PairedMac(endpoint: Endpoint(macID: id, baseURL: URL(filePath: "/"), serverKeyHash: "", name: name, os: os), deviceID: "d", deviceName: "iPhone")
        }
        XCTAssertEqual(PairFirst.title([]), "Pair with Your Mac")
        XCTAssertEqual(PairFirst.title([mac("m1", "Studio")]), "Studio")
        XCTAssertEqual(PairFirst.title([mac("m1", "Studio"), mac("m2", "MacBook Pro")]), "2 Macs")
        XCTAssertEqual(PairFirst.title([mac("m1", "Studio"), mac("m2", "buildbox", .linux)]), "2 Computers")
    }

    func testTheExpandedNotificationSaysWhyARequestIsRisky() {
        func card(_ category: String, risk: IslandRisk? = nil, reason: String? = nil, gate: AllowGate? = nil, kind: String = "request") -> NotificationCardModel {
            NotificationCardModel(category: category, payload: PushPayload(t: kind, mac: NotificationAnswer.demoMac, sent: 0, rid: "r1", title: "Allow Bash",
                                                                         body: "rm -rf build", gate: gate, risk: risk, riskReason: reason))
        }
        XCTAssertEqual(card("REQUEST_DESTRUCTIVE", risk: .destructive, reason: "Deletes files outside the project", gate: .biometric).riskText,
                       "Deletes files outside the project")
        XCTAssertEqual(card("REQUEST", risk: .destructive).riskText, "Destructive")
        XCTAssertNotNil(card("REQUEST_DESTRUCTIVE", gate: .biometric).riskText)
        XCTAssertNil(card("REQUEST_SAFE", gate: .lockScreen).riskText)
        XCTAssertNil(card("REQUEST", gate: .unlock).riskText)
        XCTAssertNil(card("QUESTION", risk: .destructive, kind: "question").riskText)
        XCTAssertNil(NotificationCardModel(category: "REQUEST_DESTRUCTIVE", payload: nil).riskText)
    }
}
