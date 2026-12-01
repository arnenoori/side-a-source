import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class AppBadgeTests: XCTestCase {
    private func fresh() throws -> UserDefaults {
        let suite = "AppBadgeTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func note(_ id: String, _ kind: String? = "request", mac: String = "m1", category: String = "REQUEST") -> AppBadge.Note {
        AppBadge.Note(id: id, category: category, payload: kind.map { PushPayload(t: $0, mac: mac, sent: 0, rid: id) })
    }

    private func ask(_ request: String, mac: String = "m1") -> AppBadge.Ask { AppBadge.Ask(mac: mac, request: request) }

    // MARK: The count away from the app

    func testTheCountIsWhatTheAppSawOpenWithWhatWasDeliveredAndWhatArrives() {
        let delivered = [note("r2"), note("q1", "question", category: "QUESTION"), note("p1", "plan", category: "PLAN"), note("r1")]
        XCTAssertEqual(AppBadge.count(open: [ask("r1")], delivered: delivered), 4)
        XCTAssertEqual(AppBadge.count(open: [ask("r1")], delivered: delivered, arriving: ask("r3")), 5)
        // The same request again, from the app and from its notification, counts once.
        XCTAssertEqual(AppBadge.count(open: [ask("r2")], delivered: [note("r2")], arriving: ask("r2")), 1)
        // The same id from another computer is another request.
        XCTAssertEqual(AppBadge.count(open: [ask("r1")], delivered: [note("r1", mac: "m2")]), 2)
    }

    func testOnlyWhatWaitsOnAnAnswerCounts() {
        let delivered = [note("t1", "finished", category: "FINISHED"), note("l1", "limit", category: "LIMIT"),
                         note("blind", nil, category: "OPEN"), note("quiet", nil, category: "MAC_QUIET")]
        XCTAssertEqual(AppBadge.count(open: [], delivered: delivered), 0)
        XCTAssertEqual(AppBadge.count(open: [ask("r1")], delivered: delivered), 1)
    }

    func testARequestTheMacMarkedAnsweredLeavesTheCount() {
        // The relay's dismiss push takes the request's notification's place, under the same id.
        let answered = [note("r1", nil, category: PushCategory.answered.rawValue), note("r2")]
        XCTAssertEqual(AppBadge.count(open: [ask("r1"), ask("r2")], delivered: answered), 1)
        XCTAssertEqual(AppBadge.count(open: [ask("r1")], delivered: [], answered: ["r1"]), 0)
        // A push arriving under that id again is the one shown.
        XCTAssertEqual(AppBadge.count(open: [], delivered: answered, arriving: ask("r1")), 2)
    }

    func testAnswerOnThisPhoneLeavesWhatTheAppLastSaw() throws {
        let defaults = try fresh()
        AppBadge.remember([ask("r1"), ask("r2", mac: "m2"), ask("q1")], in: defaults)
        XCTAssertEqual(AppBadge.remembered(in: defaults), [ask("r1"), ask("r2", mac: "m2"), ask("q1")])
        AppBadge.cleared(["r1", "q1"], defaults: defaults)
        XCTAssertEqual(AppBadge.remembered(in: defaults), [ask("r2", mac: "m2")])
        AppBadge.cleared([], defaults: defaults)
        XCTAssertEqual(AppBadge.remembered(in: defaults), [ask("r2", mac: "m2")])
    }

    func testTheSwitchOffShowsNothing() throws {
        let defaults = try fresh()
        XCTAssertTrue(AppBadge.on(in: defaults))
        XCTAssertEqual(AppBadge.shown(3, in: defaults), 3)
        defaults.set(false, forKey: AppBadge.key)
        XCTAssertEqual(AppBadge.shown(3, in: defaults), 0)
    }

    // MARK: The app in front

    private func keeper(_ defaults: UserDefaults) -> (BadgeKeeper, () -> [Int]) {
        var shown: [Int] = []
        let keeper = BadgeKeeper(defaults: defaults) { shown.append($0) }
        return (keeper, { shown })
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    func testInFrontTheBadgeIsEveryComputersOpenRequests() async throws {
        let defaults = try fresh()
        let root = AppRoot(arguments: ["--demo", "--demo-macs", "2"])
        let open = root.macs.map(\.requests.open.count).reduce(0, +)
        XCTAssertGreaterThan(open, 1)
        let (keeper, shown) = keeper(defaults)
        keeper.follow(root, inFront: true)
        XCTAssertEqual(shown().last, open)
        XCTAssertEqual(AppBadge.remembered(in: defaults), BadgeKeeper.asks(root))

        let first = try XCTUnwrap(root.model.requests.open.first)
        root.model.requests.answer(first.id, .deny(message: nil))
        try await eventually("the answer comes off") { shown().last == open - 1 }
        XCTAssertFalse(AppBadge.remembered(in: defaults).contains(AppBadge.Ask(mac: root.model.macID, request: first.id)))
    }

    func testAwayFromTheFrontTheExtensionsCountAndTheFrontCountsAgain() async throws {
        let defaults = try fresh()
        let root = AppRoot(arguments: ["--demo"])
        let (keeper, shown) = keeper(defaults)
        keeper.follow(root, inFront: true)
        let open = root.model.requests.open.count
        XCTAssertEqual(shown(), [open])

        // In the background: the app's requests are what it last heard, so it leaves the badge and what it remembered.
        keeper.follow(root, inFront: false)
        let first = try XCTUnwrap(root.model.requests.open.first)
        root.model.requests.answer(first.id, .deny(message: nil))
        // An "Answered" push lost on the way: the extension's count kept a request no longer open.
        AppBadge.remember(BadgeKeeper.asks(root).union([AppBadge.Ask(mac: "gone", request: "r-lost")]), in: defaults)

        keeper.follow(root, inFront: true)
        XCTAssertEqual(shown().last, open - 1)
        XCTAssertEqual(AppBadge.remembered(in: defaults), BadgeKeeper.asks(root))
        // Nothing was set while it was away; anything since is the count in front.
        XCTAssertTrue(shown().dropFirst().allSatisfy { $0 == open - 1 }, "\(shown())")
    }
}
