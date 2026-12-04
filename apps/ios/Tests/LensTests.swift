import SideAProtocol
import SideARemoteKit
import UIKit
import XCTest
@testable import SideARemote

/// The pairing flow's stages, lens geometry, confirmation countdown, and failure details.
@MainActor
final class LensTests: XCTestCase {
    private let deadline = Date(timeIntervalSinceReferenceDate: 800_000_060)
    private let mac = PairedMac(endpoint: Endpoint(macID: "m", baseURL: URL(filePath: "/"), serverKeyHash: "", name: "MacBook Pro"),
                                deviceID: "d", deviceName: "iPhone")

    // MARK: Stages

    func testEachPhaseShowsItsStage() {
        XCTAssertEqual(LensStage(locked: false, holding: false, phase: nil), .scanning)
        XCTAssertEqual(LensStage(locked: true, holding: false, phase: nil), .locked, "a code locked behind an alert stays locked")
        XCTAssertEqual(LensStage(locked: true, holding: true, phase: .running(.reaching)), .locked)
        XCTAssertEqual(LensStage(locked: true, holding: true, phase: .failed(PairingFailure(.other, title: "x", primary: .tryAgain))), .locked,
                       "the corners hold on the code even when the run fails at once")
        XCTAssertEqual(LensStage(locked: true, holding: false, phase: .running(.reaching)), .reaching)
        XCTAssertEqual(LensStage(locked: false, holding: false, phase: .running(.reaching)), .reaching, "from a link there's no code to hold")
        XCTAssertEqual(LensStage(locked: true, holding: false, phase: .running(.code)), .sending)
        XCTAssertEqual(LensStage(locked: true, holding: false, phase: .running(.saving)), .sending)
        XCTAssertEqual(LensStage(locked: true, holding: false, phase: .comparing(code: "035 223", deadline: deadline)),
                       .comparing(code: "035 223", deadline: deadline))
        XCTAssertEqual(LensStage(locked: true, holding: false, phase: .paired(mac)), .paired)
    }

    // MARK: Haptics

    // MARK: Bounds

    func testTheLensBoxesTheCodePadded() throws {
        let bounds = CGRect(x: 0, y: 0, width: 402, height: 874)
        let corners = [CGPoint(x: 120, y: 300), CGPoint(x: 290, y: 300), CGPoint(x: 290, y: 470), CGPoint(x: 120, y: 470)]
        XCTAssertEqual(LensGeometry.lock(corners, in: bounds), CGRect(x: 110, y: 290, width: 190, height: 190))
    }

    func testATiltedCodeGetsTheBoxAroundIt() {
        let bounds = CGRect(x: 0, y: 0, width: 402, height: 874)
        let corners = [CGPoint(x: 200, y: 300), CGPoint(x: 300, y: 400), CGPoint(x: 200, y: 500), CGPoint(x: 100, y: 400)]
        XCTAssertEqual(LensGeometry.lock(corners, in: bounds), CGRect(x: 90, y: 290, width: 220, height: 220))
    }

    func testAFarCodeStillGetsCornersThatReadAsCorners() throws {
        let bounds = CGRect(x: 0, y: 0, width: 402, height: 874)
        let corners = [CGPoint(x: 190, y: 400), CGPoint(x: 210, y: 400), CGPoint(x: 210, y: 420), CGPoint(x: 190, y: 420)]
        let lens = try XCTUnwrap(LensGeometry.lock(corners, in: bounds))
        XCTAssertEqual(lens.size, CGSize(width: LensGeometry.smallestLock, height: LensGeometry.smallestLock))
        XCTAssertEqual(lens.midX, 200)
        XCTAssertEqual(lens.midY, 410)
    }

    func testACodeAtTheEdgeKeepsTheLensOnScreen() throws {
        let bounds = CGRect(x: 0, y: 0, width: 402, height: 874)
        let corners = [CGPoint(x: -20, y: 2), CGPoint(x: 100, y: 2), CGPoint(x: 100, y: 122), CGPoint(x: -20, y: 122)]
        let lens = try XCTUnwrap(LensGeometry.lock(corners, in: bounds))
        XCTAssertTrue(bounds.contains(lens), "\(lens)")
        XCTAssertEqual(lens.size, CGSize(width: 140, height: 140))
        let huge = [CGPoint(x: -100, y: -100), CGPoint(x: 600, y: -100), CGPoint(x: 600, y: 1000), CGPoint(x: -100, y: 1000)]
        XCTAssertEqual(LensGeometry.lock(huge, in: bounds), bounds)
        XCTAssertNil(LensGeometry.lock([], in: bounds))
    }

    // MARK: Countdown

    func testTheCountdownRunsFromTheMacsDeadline() {
        let window = ConfirmWindow(start: deadline.addingTimeInterval(-59.6), deadline: deadline)
        XCTAssertEqual(window.left(at: window.start), 60)
        XCTAssertEqual(window.left(at: deadline.addingTimeInterval(-51)), 51, "a tick on the second doesn't round up past it")
        XCTAssertEqual(window.left(at: deadline.addingTimeInterval(-50.5)), 51)
        XCTAssertEqual(window.left(at: deadline), 0)
        XCTAssertEqual(window.left(at: deadline.addingTimeInterval(5)), 0)
        XCTAssertEqual(window.fraction(at: window.start), 1)
        XCTAssertEqual(window.fraction(at: deadline.addingTimeInterval(-29.8)), 0.5, accuracy: 1e-6)
        XCTAssertEqual(window.fraction(at: deadline), 0)
        XCTAssertEqual(window.fraction(at: deadline.addingTimeInterval(3)), 0)
        XCTAssertEqual(window.fraction(at: window.start.addingTimeInterval(-3)), 1)
    }

    func testTheTicksFallOnWholeSecondsBeforeTheDeadline() {
        let window = ConfirmWindow(start: deadline.addingTimeInterval(-59.6), deadline: deadline)
        XCTAssertLessThanOrEqual(window.firstTick, window.start)
        XCTAssertEqual(deadline.timeIntervalSince(window.firstTick), 60, accuracy: 1e-6)
    }

    func testTheWarningTicksOnceAtTenSecondsLeft() {
        XCTAssertTrue(ConfirmWindow.warns(from: 11, to: 10))
        XCTAssertTrue(ConfirmWindow.warns(from: 13, to: 9), "a late tick still warns")
        XCTAssertFalse(ConfirmWindow.warns(from: 10, to: 9))
        XCTAssertFalse(ConfirmWindow.warns(from: 12, to: 11))
        XCTAssertFalse(ConfirmWindow.warns(from: 11, to: 0), "the deadline itself is the failure's moment")
        let window = ConfirmWindow(start: deadline.addingTimeInterval(-60), deadline: deadline)
        XCTAssertTrue(window.low(at: deadline.addingTimeInterval(-10)))
        XCTAssertFalse(window.low(at: deadline.addingTimeInterval(-11)))
    }

    // MARK: Details

    func testDetailsShowOnlyWhereTheAddressesHelp() async {
        let lines = ["192.168.1.24:47800 · answered after 0.4 s"]
        let mismatch = await PairingFailure(RemoteFailure(status: 403, error: APIError(code: .sasMismatch, message: "")), macName: "MacBook Pro")
        XCTAssertNil(mismatch.withProbe(lines).detail, "the codes didn't match: the Mac answered, its address says nothing")
        let timeout = await PairingFailure(RemoteFailure(status: 408, error: APIError(code: .confirmTimeout, message: "")), macName: "MacBook Pro")
        XCTAssertNil(timeout.withProbe(lines).detail)
        let limited = await PairingFailure(RemoteFailure(status: 429, error: APIError(code: .rateLimited, message: "", retryable: true)),
                                           macName: "MacBook Pro")
        XCTAssertNil(limited.withProbe(lines).detail)
        let declined = await PairingFailure(RemoteFailure(status: 403, error: APIError(code: .declined, message: "")), macName: "MacBook Pro")
        XCTAssertNil(declined.withProbe(lines).detail)

        let unreachable = ["100.101.12.4:47800 · unreachable (URLError -1004) after 1.3 s"]
        let closed = await PairingFailure(URLError(.cannotConnectToHost), macName: "MacBook Pro")
        XCTAssertEqual(closed.withProbe(unreachable).detail, unreachable[0])
        let local = await PairingFailure(LocalNetworkDenied(), macName: "MacBook Pro")
        XCTAssertEqual(local.withProbe(unreachable).detail, unreachable[0])
        XCTAssertEqual(local.primary, .openSettings)
        XCTAssertEqual(local.secondary, .tryAgain)
        let tls = await PairingFailure(URLError(.secureConnectionFailed, userInfo: ["_kCFStreamErrorCodeKey": -9802]), macName: "MacBook Pro")
        XCTAssertEqual(tls.withProbe(unreachable).detail, "TLS error -1200 (-9802)\n" + unreachable[0])
        let notSideA = await PairingFailure(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "")), macName: "MacBook Pro")
        XCTAssertEqual(notSideA.withProbe(lines).detail, lines[0], "which address answered as something else")
        XCTAssertNil(closed.withProbe([]).detail)
    }

    // MARK: VoiceOver

    // MARK: Model

    func testTheLensHoldsOnTheCodeThenFreezesTheCamera() async throws {
        let model = LensModel()
        let id = UUID()
        model.lock(CGRect(x: 100, y: 300, width: 190, height: 190), id: id, payload: "p")
        XCTAssertEqual(model.stage, .locked)
        model.follow(CGRect(x: 104, y: 302, width: 190, height: 190), id: UUID())
        XCTAssertEqual(model.code?.minX, 100, "another code doesn't move the lens")
        model.follow(CGRect(x: 104, y: 302, width: 190, height: 190), id: id)
        XCTAssertEqual(model.code?.minX, 104)
        let run = PairingRun(invitation: PairingClient.Invitation(address: "100.101.12.4:47800", fp: "k", macID: "demo-mac", code: "ABCD2345"))
        run.script = { _ in [] }
        model.begin(run, replacing: nil)
        XCTAssertEqual(model.stage, .locked, "the corners finish their hold first")
        XCTAssertFalse(model.frozen)
        try await eventually("the hold ends") { model.stage == .reaching }
        XCTAssertTrue(model.frozen)
        model.follow(CGRect(x: 0, y: 0, width: 190, height: 190), id: id)
        XCTAssertEqual(model.code?.minX, 104, "a frozen frame doesn't track")
    }

    func testLettingGoReturnsToTheViewfinderAndSkipsTheSameCode() {
        let model = LensModel()
        model.lock(CGRect(x: 100, y: 300, width: 190, height: 190), id: UUID(), payload: "code-1")
        model.release()
        XCTAssertEqual(model.stage, .scanning)
        XCTAssertNil(model.code)
        XCTAssertFalse(model.frozen)
        XCTAssertEqual(model.spent, "code-1", "the code still in view isn't taken again at once")
        model.lost("code-2")
        XCTAssertEqual(model.spent, "code-1")
        model.lost("code-1")
        XCTAssertNil(model.spent, "once the camera has lost it, it can be scanned again")
    }

    func testALinkStartsReachingWithNothingToFreeze() {
        let model = LensModel()
        let run = PairingRun(invitation: PairingClient.Invitation(address: "100.101.12.4:47800", fp: "k", code: "ABCD2345"))
        run.script = { _ in [] }
        model.begin(run, replacing: nil)
        XCTAssertEqual(model.stage, .reaching)
        XCTAssertFalse(model.frozen)
    }

    func testAScriptedRunPlaysItsPhasesAndPairsOnTheSecondTry() async throws {
        let run = PairingRun(invitation: PairingClient.Invitation(address: "100.101.12.4:47800", fp: "k", code: "ABCD2345"))
        let failure = PairingFailure(.unreachable, title: "Open Side A on MacBook Pro and try again.", primary: .tryAgain)
        let mac = mac
        run.script = { attempt in
            attempt == 1 ? [PairingRun.Beat(after: .zero) { .failed(failure) }]
                : [PairingRun.Beat(after: .zero) { .running(.code) }, PairingRun.Beat(after: .zero) { .paired(mac) }]
        }
        run.start()
        try await eventually("the first try fails") { run.phase == .failed(failure) }
        run.start()
        try await eventually("the second pairs") { run.phase == .paired(mac) }
    }

    /// The keychain has the pairing once "Connected" shows: Cancel then, or during the accent step, still adds the Mac to
    /// the app, once, however the flow ends.
    func testAPairingSavedBeforeCancelIsStillHandedOver() async throws {
        let model = LensModel()
        let run = PairingRun(invitation: PairingClient.Invitation(address: "100.101.12.4:47800", fp: "k", code: "ABCD2345"))
        let mac = mac
        run.script = { _ in [PairingRun.Beat(after: .zero) { .paired(mac) }] }
        model.begin(run, replacing: nil)
        try await eventually("paired") { model.stage == .paired }
        var handed: [PairedMac] = []
        model.close { handed.append($0) }
        model.close { handed.append($0) }
        XCTAssertEqual(handed, [mac])
        XCTAssertEqual(model.stage, .scanning)

        let unfinished = PairingRun(invitation: PairingClient.Invitation(address: "100.101.12.4:47800", fp: "k", code: "ABCD2345"))
        unfinished.script = { _ in [] }
        model.begin(unfinished, replacing: nil)
        model.close { handed.append($0) }
        XCTAssertEqual(handed, [mac], "a run that hasn't paired hands nothing over")
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }
}
