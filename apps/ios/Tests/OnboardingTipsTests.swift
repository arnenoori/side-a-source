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

    func testOffersQueueChoiceRequiresBothSteerAndQueue() {
        XCTAssertTrue(Delivery.offersQueueChoice([.steer, .afterTurn]))
        XCTAssertTrue(Delivery.offersQueueChoice([.nextStep, .afterTurn, .interrupt]))
        XCTAssertFalse(Delivery.offersQueueChoice([.afterTurn, .interrupt]))
        XCTAssertFalse(Delivery.offersQueueChoice([.afterTurn]))
        XCTAssertFalse(Delivery.offersQueueChoice([.steer, .interrupt]))
    }

    func testLinklessLiveModelCannotSendOrFakeDelivery() {
        let session = RemoteSession(id: "s1", agent: .claude, title: "Work", project: "app", status: .working,
                                    abilities: [.note, .followUp, .interrupt])
        let model = AppModel(mac: MacConnection(name: "Mac", state: .connecting, lastSeen: .now),
                             sessions: SessionsStore([session]), requests: RequestsStore([]),
                             transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                             history: HistoryStore([]), mode: .live(nil, nil))
        XCTAssertFalse(model.hasTransport)
        XCTAssertFalse(model.canSend())

        model.reply("hello", to: "s1")
        XCTAssertTrue(model.transcripts.outgoing["s1"]?.isEmpty ?? true)
        XCTAssertEqual(model.transcripts.drafts["s1"], "hello")
        XCTAssertNotNil(model.transcripts.notices["s1"])

        var interrupted: Bool?
        model.interrupt("s1") { interrupted = $0 }
        XCTAssertEqual(interrupted, false)
        XCTAssertNil(model.sessions.session("s1")?.mail)
    }

    func testSetWorkingDeliveryClearsPerTurnChoicesAcrossAllMacs() {
        let root = AppRoot(arguments: ["--demo", "--demo-macs", "2"])
        XCTAssertEqual(root.macs.count, 2)
        let shipID = DemoData.ID.ship
        root.macs[0].chooseDelivery(.afterTurn, for: shipID)
        XCTAssertEqual(root.macs[0].pickedDelivery(shipID), .afterTurn)

        root.setWorkingDelivery(.queue)
        XCTAssertEqual(root.tips.workingDelivery, .queue)
        XCTAssertNil(root.macs[0].pickedDelivery(shipID))
    }

    func testForgetDemoMacSkipsPersistenceCleanupAndClearsStaleNewSessionTarget() {
        let root = AppRoot(arguments: ["--demo", "--demo-macs", "2"])
        var forgotten: [String] = []
        root.forgetStored = { forgotten.append($0) }
        let secondID = root.macs[1].macID
        root.newSession.macID = secondID
        root.forget(secondID)
        XCTAssertTrue(forgotten.isEmpty)
        XCTAssertNil(root.newSession.macID)
    }

    func testMacShapesForgetRemovesOnlyTargetMac() throws {
        let defaults = try makeDefaults()
        MacShapes.set(portable: true, for: "mac-a", in: defaults)
        MacShapes.set(portable: true, for: "mac-b", in: defaults)
        MacShapes.forget(mac: "mac-a", in: defaults)
        XCTAssertFalse(MacShapes.portable("mac-a", in: defaults))
        XCTAssertTrue(MacShapes.portable("mac-b", in: defaults))
    }

    func testComposerStatusAndActionDisableSaveDuringBriefReconnect() {
        let editStatus = ComposerStatus.resolve(
            unsent: nil, disconnected: false, connectionNotice: nil,
            editing: true, hasText: true, isAway: true, dropped: nil, message: nil
        )
        XCTAssertEqual(editStatus, .reconnectToSave)

        let sendStatus = ComposerStatus.resolve(
            unsent: nil, disconnected: false, connectionNotice: nil,
            editing: false, hasText: true, isAway: true, dropped: nil, message: nil
        )
        XCTAssertEqual(sendStatus, .sendsWhenConnected)

        let saveAction = ComposerAction.resolve(round: .save, delivery: nil, disconnected: false, isAway: true, photosHold: false)
        XCTAssertEqual(saveAction, .save(hold: .reconnecting))

        let attachmentSaveAction = ComposerAction.resolve(round: .save, delivery: nil, disconnected: false, isAway: false, photosHold: true)
        XCTAssertEqual(attachmentSaveAction, .save(hold: .attachment))

        let sendAction = ComposerAction.resolve(round: .send, delivery: .afterTurn, disconnected: false, isAway: true, photosHold: false)
        XCTAssertEqual(sendAction, .send(symbol: SendsWhenConnected.symbol, label: SendsWhenConnected.action, disabled: false, briefReconnect: true))
    }

    func testShowsQueueDefaultTipRequiresAllConditions() {
        XCTAssertTrue(OnboardingTip.showsQueueDefault(
            hasSuggestion: false, stripShown: false, disconnected: false, disabled: false,
            editing: false, deliveries: [.steer, .afterTurn], workingDelivery: .steerNow, dismissed: false
        ))
        XCTAssertFalse(OnboardingTip.showsQueueDefault(
            hasSuggestion: false, stripShown: false, disconnected: false, disabled: false,
            editing: false, deliveries: [.afterTurn, .interrupt], workingDelivery: .steerNow, dismissed: false
        ))
        XCTAssertFalse(OnboardingTip.showsQueueDefault(
            hasSuggestion: false, stripShown: false, disconnected: true, disabled: false,
            editing: false, deliveries: [.steer, .afterTurn], workingDelivery: .steerNow, dismissed: false
        ))
    }
}
