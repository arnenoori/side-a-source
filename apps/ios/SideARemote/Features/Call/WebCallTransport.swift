import AVFoundation
import SideAProtocol
import SideARemoteShared
import UIKit
import WebKit

/// The call's audio in a hidden web view running `call.html` from the app's bundle: iOS has no WebRTC of its own, and
/// WebKit's needs no third-party package. Swift owns the audio session; the page owns the peer connection.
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
    private var over = false
    private var interruption: NSObjectProtocol?
    /// What the page said about itself, for the debug loopback.
    private(set) var probe: [String: Any] = [:]
    private(set) var microphone: [String: Any] = [:]
    var onPage: (([String: Any]) -> Void)?

    static let page = Bundle.main.url(forResource: "call", withExtension: "html")

    override init() {
        (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self)
        super.init()
    }

    func start(exchange: @escaping @MainActor (_ offer: String) async throws -> String) async throws {
        guard !started, !over else { return }
        started = true
        heard.yield(.connecting)
        try takeAudio()
        let view = try await load()
        let offer = try await view.callAsyncJavaScript("return await sideA.offer()", contentWorld: .page) as? String ?? ""
        guard !offer.isEmpty, !over else { throw CancellationError() }
        let answer = try await exchange(offer)
        guard !over else { throw CancellationError() }
        _ = try await view.callAsyncJavaScript("await sideA.answer(sdp)", arguments: ["sdp": answer], contentWorld: .page)
        apply(muted: muted)
        setSpeaker(speaker)
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        apply(muted: muted)
    }

    /// The receiver unless asked for the speaker, as the Phone app does. Whether WebKit's own audio keeps to the route
    /// set here is a thing a device has to show.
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
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        if started { Self.releaseAudio() }
        heard.finish()
    }

    // MARK: Audio session

    /// One owner for the whole call: dictation can't take it meanwhile (`Microphone`).
    private func takeAudio() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        try session.setActive(true)
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            MainActor.assumeIsolated { if began { self?.heard.yield(.ended(.dropped)) } }
        }
    }

    private static func releaseAudio() {
        do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) } catch {
            RemoteLog.error(.app, "The call's audio session couldn't be released: \(error)")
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
        guard let page = Self.page else { throw CallEnd.failed("This build has no call page.") }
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
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isUserInteractionEnabled = false
        view.alpha = 0
        view.accessibilityElementsHidden = true
        // WebKit stops capturing for a page it thinks is out of sight, so the view sits, invisible, in the window.
        Self.window?.addSubview(view)
        self.view = view
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            loaded = done
            view.loadFileURL(page, allowingReadAccessTo: page)
        }
        probe = try await view.callAsyncJavaScript("return sideA.probe()", contentWorld: .page) as? [String: Any] ?? [:]
        guard probe["secure"] as? Bool == true else { throw CallEnd.failed("The call page isn't a secure context.") }
        return view
    }

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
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
            case "connected": heard.yield(.connected)
            case "failed": heard.yield(.ended(.dropped))
            default: break
            }
        case "levels":
            heard.yield(.levels(CallLevels(you: Self.level(message["you"]), voice: Self.level(message["voice"]))))
        case "caption":
            let speaker: CallSpeaker = message["speaker"] as? String == "you" ? .you : .voice
            if let line = captions.add(speaker, id: message["id"] as? String, delta: message["delta"] as? String ?? "") { heard.yield(.caption(line)) }
        case "closed":
            // The Mac's `call.update` says why; it gets a moment to say it before the line is called dropped.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, !self.over else { return }
                self.heard.yield(.ended(.dropped))
            }
        case "microphone":
            microphone = message
        case "error":
            RemoteLog.log(.app, "call page: \(message["message"] as? String ?? "error")")
        default:
            break
        }
    }

    private static func level(_ value: Any?) -> Float { Float(min(1, max(0, (value as? Double) ?? 0))) }

    /// Only the bundled page, in the main frame, gets the microphone, and only the microphone.
    nonisolated static func grants(_ type: WKMediaCaptureType, origin: String, mainFrame: Bool, frame: URL?, page: URL?) -> Bool {
        guard type == .microphone, mainFrame, origin == "file", let frame, let page else { return false }
        return frame.standardizedFileURL == page.standardizedFileURL
    }
}

extension WebCallTransport: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let page = Self.page, url.standardizedFileURL == page.standardizedFileURL else { return .cancel }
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
        heard.yield(.ended(.dropped))
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                 type: WKMediaCaptureType) async -> WKPermissionDecision {
        Self.grants(type, origin: origin.protocol, mainFrame: frame.isMainFrame, frame: frame.request.url, page: Self.page) ? .grant : .deny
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
}
#endif
