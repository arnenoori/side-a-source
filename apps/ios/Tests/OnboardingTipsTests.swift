import Foundation
import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class OnboardingTipsTests: XCTestCase {
    nonisolated deinit {}

    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        suites.removeAll()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "test.onboardingtips.\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func testWorkingDeliveryDefaultAndTipDismissalPersist() throws {
        let defaults = try makeDefaults()
        let state = OnboardingTipState(defaults: defaults, persist: true)
        XCTAssertEqual(state.workingDelivery, .steerNow)
        XCTAssertFalse(state.isDismissed(.queueDefault))
        XCTAssertFalse(state.isDismissed(.labelComputers))

        state.setWorkingDelivery(.queue)
        XCTAssertEqual(state.workingDelivery, .queue)
        XCTAssertTrue(state.isDismissed(.queueDefault))

        state.dismiss(.labelComputers)
        XCTAssertTrue(state.isDismissed(.labelComputers))

        let reloaded = OnboardingTipState(defaults: defaults, persist: true)
        XCTAssertEqual(reloaded.workingDelivery, .queue)
        XCTAssertTrue(reloaded.isDismissed(.queueDefault))
        XCTAssertTrue(reloaded.isDismissed(.labelComputers))
    }

    func testDemoTipStateNeverWritesToDefaults() throws {
        let defaults = try makeDefaults()
        let demo = OnboardingTipState(defaults: defaults, persist: false)
        demo.setWorkingDelivery(.queue)
        demo.dismiss(.labelComputers)

        let fresh = OnboardingTipState(defaults: defaults, persist: true)
        XCTAssertEqual(fresh.workingDelivery, .steerNow)
        XCTAssertFalse(fresh.isDismissed(.queueDefault))
        XCTAssertFalse(fresh.isDismissed(.labelComputers))
    }

    func testDefaultDeliveryFollowsWorkingDeliveryPreferenceAndAllowsPerTurnOverride() {
        let offered: [Delivery] = [.nextStep, .afterTurn, .interrupt]
        XCTAssertEqual(AppModel.defaultDelivery(in: offered, preferQueue: false), .nextStep)
        XCTAssertEqual(AppModel.defaultDelivery(in: offered, preferQueue: true), .afterTurn)
        XCTAssertEqual(AppModel.defaultDelivery(in: [.steer, .interrupt], preferQueue: true), .steer)

        let model = AppModel.demo()
        let shipID = DemoData.ID.ship
        XCTAssertEqual(model.delivery(shipID), .nextStep)

        model.tips.setWorkingDelivery(.queue)
        XCTAssertEqual(model.delivery(shipID), .afterTurn)

        model.chooseDelivery(.nextStep, for: shipID)
        XCTAssertEqual(model.delivery(shipID), .nextStep)
    }
}
