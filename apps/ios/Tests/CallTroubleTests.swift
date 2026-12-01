import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// Each way a call can break maps to words that say why and what to do, and to a step and a code for the logs.
@MainActor
final class CallTroubleTests: XCTestCase {
    private func trouble(_ end: CallEnd) -> CallTrouble? { if case .trouble(let trouble) = end { trouble } else { nil } }

    /// What the page says when it couldn't make its offer: the system's switch off is the Settings fix, anything else holding
    /// the microphone says so, and a page that can't do a call at all is this phone's failure, not the Mac's.
    func testThePagesFailuresSayWhy() {
        XCTAssertEqual(CallTrouble.page(step: "microphone", name: "NotAllowedError", microphoneAllowed: false), .microphone)
        XCTAssertEqual(trouble(CallTrouble.page(step: "microphone", name: "NotAllowedError", microphoneAllowed: true))?.kind, .microphoneFailed)
        XCTAssertEqual(trouble(CallTrouble.page(step: "microphone", name: "NotReadableError", microphoneAllowed: true))?.kind, .microphoneBusy)
        XCTAssertEqual(trouble(CallTrouble.page(step: "microphone", name: "AbortError", microphoneAllowed: true))?.kind, .microphoneBusy)
        XCTAssertEqual(trouble(CallTrouble.page(step: "microphone", name: "NotFoundError", microphoneAllowed: true))?.kind, .microphoneFailed)
        let insecure = trouble(CallTrouble.page(step: "page", name: "InsecureContext", microphoneAllowed: true))
        XCTAssertEqual(insecure, CallTrouble(.audioFailed, at: .page, code: "InsecureContext"))
        XCTAssertEqual(trouble(CallTrouble.page(step: "offer", name: "OperationError", microphoneAllowed: true))?.stage, .offer)
        XCTAssertEqual(trouble(CallTrouble.page(step: nil, name: nil, microphoneAllowed: true)), CallTrouble(.audioFailed, at: .offer, code: "Error"))
    }

    func testAPageMissingWhatACallNeedsIsNamed() {
        XCTAssertNil(WebCallTransport.missing(["secure": true, "media": true, "rtc": true]))
        XCTAssertEqual(WebCallTransport.missing(["secure": false, "media": false, "rtc": true]), "InsecureContext")
        XCTAssertEqual(WebCallTransport.missing(["secure": true, "media": false, "rtc": true]), "NoMediaDevices")
        XCTAssertEqual(WebCallTransport.missing(["secure": true, "media": true]), "NoRTCPeerConnection")
        XCTAssertEqual(WebCallTransport.missing([:]), "InsecureContext")
    }

    /// Why the start route didn't give a call, or why it couldn't be asked; a cancellation is the hang-up's, not a failure.
    func testTheHostsAnswersSayWhy() {
        func failure(_ status: Int, _ code: ErrorCode, _ message: String = "Words.", details: [String: String]? = nil) -> RemoteFailure {
            RemoteFailure(status: status, error: APIError(code: code, message: message, retryable: false, details: details))
        }
        XCTAssertEqual(CallTrouble.host(failure(503, .callOff))?.kind, .callsOff)
        XCTAssertEqual(CallTrouble.host(failure(409, .callBusy))?.kind, .busy)
        XCTAssertEqual(CallTrouble.host(failure(502, .callKeyRefused))?.kind, .keyRefused)
        XCTAssertEqual(CallTrouble.host(failure(504, .callUnreachable))?.kind, .openAIUnreachable)
        XCTAssertEqual(CallTrouble.host(failure(502, .callFailed, "Bad voice."))?.kind, .provider("Bad voice."))
        XCTAssertEqual(CallTrouble.host(failure(429, .callLimited))?.kind, .limited)
        XCTAssertEqual(CallTrouble.host(failure(400, .badRequest, "Too big."))?.kind, .refused("Too big."))
        XCTAssertEqual(CallTrouble.host(failure(503, .callOff))?.code, "call_off")
        let pair = failure(403, .confirmRequired, details: APIError.confirmDetails(level: .unlock, pairAgain: true))
        XCTAssertEqual(CallTrouble.host(pair)?.kind, .pairAgain)
        XCTAssertEqual(CallTrouble.host(ToolError.locked), CallTrouble(.locked, at: .sign, code: "locked"))
        XCTAssertEqual(CallTrouble.host(ToolError.pairAgain)?.kind, .pairAgain)
        XCTAssertEqual(CallTrouble.host(URLError(.timedOut)), CallTrouble(.timedOut, at: .host, code: "URLError -1001"))
        XCTAssertEqual(CallTrouble.host(URLError(.notConnectedToInternet)), CallTrouble(.unreachable, at: .host, code: "URLError -1009"))
        XCTAssertEqual(CallTrouble.host(RelayRefused())?.kind, .unreachable)
        XCTAssertNil(CallTrouble.host(CancellationError()))
    }

    /// Every one says why in words, with calling again offered only where calling again can work, and names the host as
    /// it is.
    func testEveryTroubleSaysWhyOnTheEndScreen() {
        let kinds: [CallTrouble.Kind] = [.microphoneBusy, .microphoneFailed, .audioFailed, .timedOut, .unreachable, .callsOff, .busy, .keyRefused,
                                         .openAIUnreachable, .provider("Bad voice."), .limited, .refused("No."), .locked, .pairAgain, .connectFailed,
                                         .audioStopped, .microphoneStopped]
        for kind in kinds {
            for host in [HostOS.macos, .linux] {
                let shown = CallScreen.describe(.trouble(CallTrouble(kind, at: .host)), host: host)
                XCTAssertFalse(shown.title.isEmpty, "\(kind)")
                XCTAssertFalse(shown.detail?.isEmpty ?? true, "\(kind) says nothing")
                if host == .linux { XCTAssertFalse("\(shown.title) \(shown.detail ?? "")".contains("Mac"), "\(kind) names a Mac") }
            }
        }
        for kind in [CallTrouble.Kind.callsOff, .keyRefused, .limited, .pairAgain] {
            XCTAssertFalse(CallScreen.describe(.trouble(CallTrouble(kind, at: .host))).again, "\(kind) offers Call Again")
        }
        XCTAssertEqual(CallScreen.describe(.trouble(CallTrouble(.timedOut, at: .connect))).detail,
                       "The call's audio couldn't connect. Check this \(ThisDevice.kind)'s internet connection.")
        XCTAssertEqual(CallScreen.describe(.trouble(CallTrouble(.timedOut, at: .microphone))).detail, "The microphone didn't start in time.")
        XCTAssertEqual(CallScreen.describe(.trouble(CallTrouble(.microphoneBusy, at: .microphone))).symbol, "mic.slash.fill")
        XCTAssertEqual(CallScreen.describe(.dropped).detail, "The call's audio connection was lost.")
        // A provider or Mac that gave no words leaves the line out rather than show an empty one.
        XCTAssertNil(CallScreen.describe(.trouble(CallTrouble(.refused(""), at: .host))).detail)
    }

    /// The log's line names the step and a code, never words: the Mac's own message stays out of it.
    func testTheLogKeepsTheStepAndCodeOnly() {
        let refused = CallEnd.trouble(CallTrouble(.refused("That session isn't on the Mac any more."), at: .host, code: "session_not_found"))
        XCTAssertEqual(refused.failure(connected: false), CallStartFailure(stage: .host, code: "session_not_found"))
        XCTAssertEqual(CallEnd.trouble(CallTrouble(.busy, at: .host)).failure(connected: false)?.code, "call_busy")
        XCTAssertEqual(CallEnd.microphone.failure(connected: false), CallStartFailure(stage: .microphone, code: "denied"))
        XCTAssertEqual(CallEnd.dropped.failure(connected: false)?.stage, .connect)
    }
}
