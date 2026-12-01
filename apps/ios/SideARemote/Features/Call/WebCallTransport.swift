import AVFoundation
import SideAProtocol
import SideARemoteShared
import UIKit
import WebKit

/// The call's audio in a hidden web view running `call.html` from the app's bundle: iOS has no WebRTC of its own, and
/// WebKit's needs no third-party package. The page owns the peer connection, and WebKit owns the audio.
///
/// On a device WebKit records and plays in a process of its own, with an audio session of its own (`AudioSessionIOS`
/// takes that process's `AVAudioSession.sharedInstance()` to play-and-record and activates it, not mixable, as the page
/// takes the microphone). So this app never activates its own session for a call: two sessions that won't mix interrupt
/// each other, and an interruption of the app's is WebKit starting, not the call ending. A simulator records from a mock
/// microphone and fakes play-and-record, so it shows none of this.
final class WebCallTransport: NSObject, CallTransport {
    nonisolated deinit {}

    let events: AsyncStream<CallTransportEvent>
    private let heard: AsyncStream<CallTransportEvent>.Continuation
    private var view: WKWebView?
    private var loaded: CheckedContinuation<Void, Error>?
    private var captions = CallCaptionLines()
    private var muted = false
    private var speaker = true
    private var started = false
    private var connected = false
    private var over = false
    /// Where the start is, for a page process that goes away under it.
    private var stage = CallStartStage.page
    private var startedAt = ContinuousClock.now
    private var answeredAt: ContinuousClock.Instant?
    private var watchdog: Task<Void, Never>?
    /// What the page said about itself, for the debug loopback.
    private(set) var probe: [String: Any] = [:]
    private(set) var microphone: [String: Any] = [:]
    var onPage: (([String: Any]) -> Void)?

    static let page = Bundle.main.url(forResource: "call", withExtension: "html")

    /// How long each step may take before the call says it timed out. Loading the bundled page and starting the microphone
    /// take well under a second; ICE after the answer a few. Tests make them short.
    struct Limits: Sendable {
        var page: Double = 10
        var offer: Double = 20
        var connect: Double = 20
    }

    private let limits: Limits

    init(limits: Limits = Limits()) {
        self.limits = limits
        (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self)
        super.init()
    }

    func start(exchange: @escaping @MainActor (_ offer: String) async throws -> String) async throws {
        guard !started, !over else { return }
        started = true
        startedAt = .now
        heard.yield(.connecting)
        prepareAudio()
        stage = .page
        let view = try await within(limits.page, .page) { try await self.load() }
        RemoteLog.log(.app, "call page ready in \(Self.since(startedAt)): \(Self.describe(probe))")
        stage = .offer
        let began = ContinuousClock.now
        let offer = try await within(limits.offer, .microphone) { try await self.offer(view) }
        guard !over else { throw CancellationError() }
        RemoteLog.log(.app, "call offer ready in \(Self.since(began)), \(offer.utf8.count) bytes")
        stage = .host
        let answer = try await exchange(offer)
        guard !over else { throw CancellationError() }
        stage = .connect
        do { _ = try await view.callAsyncJavaScript("await sideA.answer(sdp)", arguments: ["sdp": answer], contentWorld: .page) } catch {
            throw CallEnd.trouble(CallTrouble(.audioFailed, at: .connect, code: CallTrouble.code(error)))
        }
        answeredAt = .now
        watch(within: limits.connect)
        apply(muted: muted)
        setSpeaker(speaker)
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        apply(muted: muted)
    }

    /// The receiver unless asked for the speaker, as the Phone app does. This reaches the app's own audio session, which
    /// isn't the one WebKit plays through on a device, so whether it moves the call's sound is a thing a device has to show.
    func setSpeaker(_ on: Bool) {
        speaker = on
        guard started, !over else { return }
        do { try AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none) } catch {
            RemoteLog.error(.app, "The call's speaker couldn't be set: \(error)")
        }
    }

    func end() async {
        guard !over else { return }
        over = true
        watchdog?.cancel()
        watchdog = nil
        if let view {
            do { _ = try await view.callAsyncJavaScript("sideA.end()", contentWorld: .page) } catch {
                RemoteLog.log(.app, "The call page didn't close cleanly: \(error)")
            }
            view.removeFromSuperview()
            view.configuration.userContentController.removeScriptMessageHandler(forName: "call", contentWorld: .page)
        }
        view = nil
        loaded?.resume(throwing: CancellationError())
        loaded = nil
        heard.finish()
    }

    // MARK: Audio session

    /// Play-and-record for the call's route controls to read, never activated: WebKit's process activates its own.
    private func prepareAudio() {
        do { try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP]) } catch {
            RemoteLog.error(.app, "The call's audio category couldn't be set: \(error)")
        }
    }

    /// Where the audio session stands, for the debug loopback and a device to check.
    static var audioRoute: String {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
        let inputs = session.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ",")
        return "\(session.category.rawValue) · \(session.mode.rawValue) · in \(inputs.isEmpty ? "none" : inputs) · out \(outputs.isEmpty ? "none" : outputs)"
    }

    // MARK: The page

    private func load() async throws -> WKWebView {
        guard let page = Self.page else { throw CallEnd.trouble(CallTrouble(.audioFailed, at: .page, code: "no_page")) }
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        let names = [
            "label": CallChannel.label, "mute": CallChannel.mute, "unmute": CallChannel.unmute,
            "heard": CallChannel.heard, "said": CallChannel.said, "closed": CallChannel.closed,
        ]
        let json = String(decoding: (try? JSONSerialization.data(withJSONObject: names, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self)
        configuration.userContentController.addUserScript(WKUserScript(source: "window.sideACallNames = \(json);", injectionTime: .atDocumentStart,
                                                                       forMainFrameOnly: true))
        configuration.userContentController.add(WeakMessages(self), contentWorld: .page, name: "call")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        #if DEBUG
        // Safari's Develop menu reaches the page on a simulator or a device.
        view.isInspectable = true
        #endif
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isUserInteractionEnabled = false
        view.alpha = 0
        view.accessibilityElementsHidden = true
        // WebKit stops capturing for a page it thinks is out of sight, so the view sits, invisible, in the window.
        if let window = Self.window { window.addSubview(view) } else { RemoteLog.error(.app, "call page has no window to sit in") }
        self.view = view
        do {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                loaded = done
                view.loadFileURL(page, allowingReadAccessTo: page)
            }
            probe = try await view.callAsyncJavaScript("return sideA.probe()", contentWorld: .page) as? [String: Any] ?? [:]
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CallEnd.trouble(CallTrouble(.audioFailed, at: .page, code: CallTrouble.code(error)))
        }
        if let missing = Self.missing(probe) { throw CallEnd.trouble(CallTrouble(.audioFailed, at: .page, code: missing)) }
        return view
    }

    /// What the page lacks for a call: a secure context, the microphone, WebRTC. Nil when it has them all.
    nonisolated static func missing(_ probe: [String: Any]) -> String? {
        if probe["secure"] as? Bool != true { return "InsecureContext" }
        if probe["media"] as? Bool != true { return "NoMediaDevices" }
        if probe["rtc"] as? Bool != true { return "NoRTCPeerConnection" }
        return nil
    }

    private func offer(_ view: WKWebView) async throws -> String {
        let made: [String: Any]
        do { made = try await view.callAsyncJavaScript("return await sideA.offer()", contentWorld: .page) as? [String: Any] ?? [:] } catch {
            throw CallEnd.trouble(CallTrouble(.audioFailed, at: .offer, code: CallTrouble.code(error)))
        }
        if let sdp = made["sdp"] as? String, !sdp.isEmpty { return sdp }
        throw CallTrouble.page(step: made["failed"] as? String, name: made["name"] as? String,
                               microphoneAllowed: AVAudioApplication.shared.recordPermission == .granted)
    }

    private static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.compactMap(\.keyWindow).first ?? scenes.flatMap(\.windows).first
    }

    /// `work`, or the call timing out at `stage` if it hasn't finished in `seconds`. A web view's script can't be
    /// cancelled, so what it would have returned after that is dropped.
    private func within<T: Sendable>(_ seconds: Double, _ stage: CallStartStage, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let once = Once<T>()
        return try await withCheckedThrowingContinuation { done in
            once.done = done
            let job = Task { @MainActor in
                do { once.finish(.success(try await work())) } catch { once.finish(.failure(error)) }
            }
            let timer = Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                job.cancel()
                once.finish(.failure(CallEnd.trouble(CallTrouble(.timedOut, at: stage, code: "after \(Int(seconds * 1000)) ms"))))
            }
            once.onFinish = { timer.cancel() }
        }
    }

    /// The line has `seconds` from the answer to connect.
    private func watch(within seconds: Double) {
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, !over, !connected else { return }
            heard.yield(.ended(.trouble(CallTrouble(.timedOut, at: .connect, code: "after \(Int(seconds * 1000)) ms"))))
        }
    }

    private func apply(muted: Bool) {
        guard let view, started, !over else { return }
        Task {
            do { _ = try await view.callAsyncJavaScript("sideA.mute(on)", arguments: ["on": muted], contentWorld: .page) } catch {
                RemoteLog.error(.app, "The call page couldn't \(muted ? "mute" : "unmute"): \(error)")
            }
        }
    }

    fileprivate func received(_ body: Any) {
        guard let message = body as? [String: Any], let kind = message["kind"] as? String, !over else { return }
        onPage?(message)
        switch kind {
        case "state":
            switch message["state"] as? String {
            case "connected":
                guard !connected else { return }
                connected = true
                watchdog?.cancel()
                RemoteLog.log(.app, "call audio connected \(answeredAt.map(Self.since) ?? "?") after the answer")
                heard.yield(.connected)
            case "failed":
                heard.yield(.ended(connected ? .dropped : .trouble(CallTrouble(.connectFailed, at: .connect, code: "ice_failed"))))
            default: break
            }
        case "levels":
            heard.yield(.levels(CallLevels(you: Self.level(message["you"]), voice: Self.level(message["voice"]))))
        case "caption":
            let speaker: CallSpeaker = message["speaker"] as? String == "you" ? .you : .voice
            if let line = captions.add(speaker, id: message["id"] as? String, delta: message["delta"] as? String ?? "") { heard.yield(.caption(line)) }
        case "closed":
            // OpenAI closed the session. The Mac's `call.update` says why; it gets a moment to say it first.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, !self.over else { return }
                self.heard.yield(.ended(.closed(.provider)))
            }
        case "microphone" where message["state"] as? String == "ended":
            RemoteLog.error(.app, "call microphone track ended")
            heard.yield(.ended(.trouble(CallTrouble(.microphoneStopped, at: connected ? .live : .microphone, code: "track_ended"))))
        case "microphone":
            microphone = message
        case "error":
            RemoteLog.log(.app, "call page: \(message["message"] as? String ?? "error")")
        default:
            break
        }
    }

    private static func level(_ value: Any?) -> Float { Float(min(1, max(0, (value as? Double) ?? 0))) }

    private static func since(_ start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        return "\(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000) ms"
    }

    private static func describe(_ probe: [String: Any]) -> String {
        func yes(_ key: String) -> String { probe[key] as? Bool == true ? "yes" : "no" }
        return "secure \(yes("secure")), mediaDevices \(yes("media")), RTCPeerConnection \(yes("rtc")), origin \(probe["origin"] as? String ?? "?")"
    }

    /// Only the bundled page, in the main frame, gets the microphone, and only the microphone.
    nonisolated static func grants(_ type: WKMediaCaptureType, origin: String, mainFrame: Bool, frame: URL?, page: URL?) -> Bool {
        guard type == .microphone, mainFrame, origin == "file", let frame, let page else { return false }
        return frame.standardizedFileURL == page.standardizedFileURL
    }
}

extension WebCallTransport: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let page = Self.page, url.standardizedFileURL == page.standardizedFileURL else {
            RemoteLog.error(.app, "call page navigation refused: \(action.request.url?.scheme ?? "no url")")
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        loaded?.resume()
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        loaded?.resume(throwing: error)
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        loaded?.resume(throwing: error)
        loaded = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        RemoteLog.error(.app, "call page's process ended")
        heard.yield(.ended(.trouble(CallTrouble(.audioStopped, at: connected ? .live : stage, code: "webcontent_terminated"))))
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                 type: WKMediaCaptureType) async -> WKPermissionDecision {
        let granted = Self.grants(type, origin: origin.protocol, mainFrame: frame.isMainFrame, frame: frame.request.url, page: Self.page)
        if !granted { RemoteLog.error(.app, "call page's capture refused: \(origin.protocol), main frame \(frame.isMainFrame)") }
        return granted ? .grant : .deny
    }
}

/// Resumes its continuation once: with the work's result, or with the timeout, whichever comes first.
private final class Once<T: Sendable> {
    nonisolated deinit {}

    var done: CheckedContinuation<T, Error>?
    var onFinish: (() -> Void)?

    func finish(_ result: Result<T, Error>) {
        guard let done else { return }
        self.done = nil
        onFinish?()
        onFinish = nil
        done.resume(with: result)
    }
}

/// The content controller keeps its handlers for good; this keeps it from keeping the transport.
private final class WeakMessages: NSObject, WKScriptMessageHandler {
    nonisolated deinit {}

    private weak var transport: WebCallTransport?

    init(_ transport: WebCallTransport) { self.transport = transport }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        transport?.received(message.body)
    }
}

/// Captions from transcript deltas: an event's item names its line when it has one; otherwise a speaker's words run on
/// in their latest line until the other side speaks.
struct CallCaptionLines {
    private var lines: [CallCaption] = []
    private var count = 0

    mutating func add(_ speaker: CallSpeaker, id: String?, delta: String) -> CallCaption? {
        guard !delta.isEmpty else { return nil }
        let key = id.map { "\(speaker)-\($0)" }
        let index = key.flatMap { key in lines.lastIndex { $0.id == key } }
            ?? (key == nil && lines.last?.speaker == speaker && lines.last?.final == false ? lines.indices.last : nil)
        if let index {
            lines[index].text += delta
            return lines[index]
        }
        if let last = lines.indices.last { lines[last].final = true }
        count += 1
        let line = CallCaption(id: key ?? "\(speaker)-line-\(count)", speaker: speaker, text: delta.trimmingCharacters(in: .whitespaces), final: false)
        lines = Array((lines + [line]).suffix(8))
        return line
    }
}

#if DEBUG
extension WebCallTransport {
    /// The page's second peer answers instead of a server, for the loopback proof (`--call-loopback`).
    func loopbackAnswer(_ offer: String) async throws -> String {
        guard let view else { throw CancellationError() }
        return try await view.callAsyncJavaScript("return await sideA.loopbackAnswer(offer)", arguments: ["offer": offer], contentWorld: .page) as? String ?? ""
    }

    func loopbackStats() async -> [String: Any] {
        guard let view else { return [:] }
        do { return try await view.callAsyncJavaScript("return await sideA.loopbackStats()", contentWorld: .page) as? [String: Any] ?? [:] } catch {
            return ["error": error.localizedDescription]
        }
    }

    /// Loads the call's page as a call does and reads what it says about itself, recording nothing: the secure context,
    /// the microphone's API and WebRTC that a call needs.
    func probePage() async throws -> [String: Any] {
        started = true
        defer { Task { await end() } }
        do { _ = try await within(limits.page, .page) { try await self.load() } } catch CallEnd.trouble(let trouble) where trouble.stage == .page && !probe.isEmpty {
            // It loaded and said what it lacks: that is the answer.
        }
        return probe
    }
}
#endif
