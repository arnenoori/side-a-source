import Foundation
import SideACore

final class WebSocketPeer: @unchecked Sendable {
    static let maxQueued = 1 << 20
    static let pingEvery: TimeInterval = 15
    static let silentFor: TimeInterval = SocketTiming.silentFor

    let id: UInt64
    let device: String
    let path: [String]
    var source = ""
    private weak var connection: HTTPConnection?
    private var parser = WebSocketCodec.Parser()
    private var queuedBytes = 0
    private var closed = false
    private var heard = Date()
    private let opened = Date()
    private var bytesIn = 0
    /// Read on the server's queue.
    private(set) var bytesOut = 0
    private lazy var trafficKey = Traffic.key(method: "WS", path: path)
    private var pinger: DispatchSourceTimer?
    /// Set by the owner on the server's queue.
    var message: ((WebSocketCodec.Message) -> Void)?
    var ending: (() -> Void)?
    var sent: (() -> Void)?

    var queued: Int { queuedBytes }

    init(id: UInt64, device: String, path: [String], connection: HTTPConnection) {
        self.id = id; self.device = device; self.path = path; self.connection = connection
    }

    func startKeepalive(on queue: DispatchQueue) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pingEvery, repeating: Self.pingEvery)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if -self.heard.timeIntervalSinceNow > Self.silentFor { self.close(1001, "silent"); return }
            self.write(WebSocketCodec.frame(.ping(Data())))
        }
        timer.resume()
        pinger = timer
    }

    func received(_ data: Data) {
        guard !closed else { return }
        heard = Date()
        bytesIn += data.count
        Traffic.shared.add(trafficKey, received: data.count)
        for result in parser.feed(data) {
            switch result {
            case .failure(let failure): close(failure.code, failure.reason); return
            case .success(.ping(let payload)): write(WebSocketCodec.frame(.pong(payload)))
            case .success(.pong): break
            case .success(.close(let code, _)): close(code.flatMap { $0 == 1005 ? nil : $0 } ?? 1000, "")
            case .success(let other): message?(other)
            }
            if closed { return }
        }
    }

    func send(_ message: WebSocketCodec.Message) { write(WebSocketCodec.frame(message)) }

    /// Over 1 MiB waiting to go out, the phone is too slow: it reconnects and catches up from its `lastSeq`.
    private func write(_ frame: Data) {
        guard !closed, let connection else { return }
        if queuedBytes + frame.count > Self.maxQueued { close(4008, "too slow"); return }
        queuedBytes += frame.count
        bytesOut += frame.count
        Traffic.shared.add(trafficKey, sent: frame.count)
        connection.send(frame) { [weak self] in
            guard let self else { return }
            queuedBytes -= frame.count
            sent?()
        }
    }

    private var totals: String { "\(Traffic.size(bytesOut)) out, \(Traffic.size(bytesIn)) in over \(Int(-opened.timeIntervalSinceNow)) s" }

    func close(_ code: UInt16, _ reason: String) {
        guard !closed else { return }
        RemoteLog.shared("#\(id) WebSocket closed \(code)" + (reason.isEmpty ? "" : " \(reason)") + ", \(totals)")
        closed = true
        pinger?.cancel()
        connection?.sendThenClose(WebSocketCodec.frame(.close(code: code, reason: reason)))
        ended()
    }

    func ended() {
        if !closed { RemoteLog.shared("#\(id) WebSocket dropped without a close, \(totals)") }
        closed = true
        pinger?.cancel()
        let ending = ending
        self.ending = nil
        ending?()
    }
}
