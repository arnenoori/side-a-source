import AVFoundation
import SideAProtocol
import UIKit
import WebKit
import XCTest
@testable import SideARemote

/// The call's real page in a real web view, up to its offer, with a peer in the same page answering in place of OpenAI.
/// A simulator records from WebKit's mock microphone, so what a device's own audio does around it is played in by hand.
@MainActor
final class CallPageTests: XCTestCase {
    /// The Mac's side, answered by the page's own second peer.
    private final class LoopbackHost: CallHost {
        nonisolated deinit {}

        let updates: AsyncStream<CallUpdate>
        private let told: AsyncStream<CallUpdate>.Continuation
        weak var transport: WebCallTransport?
        private(set) var offers: [String] = []
        /// Answers with credentials and addresses that aren't the peer's, so the line never connects.
        var strip = false

        init() { (updates, told) = AsyncStream.makeStream(of: CallUpdate.self) }

        func exchange(_ offer: String) async throws -> String {
            offers.append(offer)
            guard let transport else { throw CancellationError() }
            let answer = try await transport.loopbackAnswer(offer)
            guard strip else { return answer }
            return answer.components(separatedBy: "\r\n").compactMap { line in
                if line.hasPrefix("a=candidate") { return nil }
                if line.hasPrefix("a=ice-ufrag:") { return "a=ice-ufrag:zzzz" }
                if line.hasPrefix("a=ice-pwd:") { return "a=ice-pwd:" + String(repeating: "z", count: 24) }
                return line
            }.joined(separator: "\r\n")
        }

        func sent(_ proposal: CallProposal, turn: String?) {}
        func discarded(_ proposal: CallProposal) {}
        func withdrawn(_ proposal: CallProposal) {}
        func hangUp() async { told.finish() }
        var takesRetry: Bool { false }
    }

    private func eventually(_ what: String, within seconds: Double = 20, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("never: \(what)")
    }

    /// The page loads from the app's bundle as a secure context, so `navigator.mediaDevices` and WebRTC are there: without
    /// a secure context WebKit leaves `mediaDevices` undefined and no offer can be made.
    func testThePageIsASecureContextWithTheMicrophoneAndWebRTC() async throws {
        let probe = try await WebCallTransport().probePage()
        XCTAssertEqual(probe["secure"] as? Bool, true)
        XCTAssertEqual(probe["protocol"] as? String, "file:")
        XCTAssertEqual(probe["media"] as? Bool, true)
        XCTAssertEqual(probe["rtc"] as? Bool, true)
        XCTAssertNil(WebCallTransport.missing(probe))
    }

    private var callPages: Int {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).flatMap(\.subviews)
            .filter { $0 is WKWebView }.count
    }

    /// Ended before its page has begun to load: no page is made after the end, so none is left in the window holding the
    /// microphone with nothing to close it, and the start ends as a hang-up.
    func testAnEndBeforeThePageLoadsLeavesNothingBehind() async throws {
        let before = callPages
        let transport = WebCallTransport(limits: WebCallTransport.Limits(page: 10, offer: 2, connect: 1))
        let starting = Task { try await transport.start { _ in "" } }
        // The start goes as far as handing the page's load to a task of its own; the end comes before that task runs.
        await Task.yield()
        await transport.end()
        let result = await starting.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertTrue(transport.probe.isEmpty, "the page never loaded")
        XCTAssertEqual(callPages, before, "no page left in the window")
    }

    /// An answer the line never connects with ends the call saying so, instead of leaving it on Connecting.
    func testAnAnswerThatNeverConnectsTimesOut() async throws {
        try XCTSkipUnless(AVAudioApplication.shared.recordPermission == .granted,
                          "Grant this simulator's microphone to Side A Remote (xcrun simctl privacy <udid> grant microphone <bundle id>).")
        let transport = WebCallTransport(limits: WebCallTransport.Limits(connect: 0.5))
        let host = LoopbackHost()
        host.transport = transport
        host.strip = true
        let call = CallModel(sessionID: "s", macID: "m", model: nil)
        call.dial { .success(CallLine(transport: transport, host: host)) }
        try await eventually("over") { call.state.isOver }
        XCTAssertEqual(call.state.end, .trouble(CallTrouble(.timedOut, at: .connect, code: "after 500 ms")))
        XCTAssertNil(call.connectedAt)
    }

    /// On a device WebKit records and plays in a process of its own, with an audio session of its own that it starts as the
    /// page takes the microphone; the app's session hears that as an interruption. A call must not end for it.
    func testTheAppsAudioSessionBeingInterruptedDoesntEndTheCall() async throws {
        try XCTSkipUnless(AVAudioApplication.shared.recordPermission == .granted,
                          "Grant this simulator's microphone to Side A Remote (xcrun simctl privacy <udid> grant microphone <bundle id>).")
        let transport = WebCallTransport()
        let host = LoopbackHost()
        host.transport = transport
        let call = CallModel(sessionID: "s", macID: "m", model: nil)
        call.dial { .success(CallLine(transport: transport, host: host)) }
        // As WebKit's process takes the microphone, at whatever point of the start that lands.
        while host.offers.isEmpty, !call.state.isOver {
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                                            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
            try await Task.sleep(for: .milliseconds(20))
        }
        try await eventually("connected or over") { call.state.isLive || call.state.isOver }
        XCTAssertEqual(call.state.end, nil, "the call ended before its offer reached the Mac")
        XCTAssertEqual(host.offers.count, 1)
        XCTAssertTrue(host.offers.first?.contains("m=audio") == true)
        XCTAssertTrue(host.offers.first?.contains("webrtc-datachannel") == true)
        call.end()
        try await eventually("hung up") { call.state.isOver }
    }
}
