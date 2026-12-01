import CryptoKit
import Foundation
import Network
@testable import SideA
import SideACore

/// OpenAI's Live API in the test process, on a port of its own: `POST /v1/live/sessions` answers with a session id and an
/// SDP answer, `/v1/live/sessions/{id}/attach` is the call's control socket, `POST …/hangup` is recorded, and
/// `POST /v1/responses` (the Mac's fallback delegate) answers what the test set. Shapes follow what the API sent on
/// 2026-11-28 (docs/remote/call.md, `Fixtures/Live`); nothing here reaches OpenAI. The test plays the server's events.
final class FakeLive: @unchecked Sendable {
    typealias JSON = CodexAppServer.JSON

    struct Created { let authorization: String?; let body: JSON }
    struct Attach { let id: String; let authorization: String?; let at: Date }

    /// Touched only on `queue`.
    private final class Socket: @unchecked Sendable {
        let connection: NWConnection
        var buffer = Data()
        var message = Data()
        var opcode: UInt8 = 0
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "FakeLive")
    /// Every open control socket; the newest is the one in use, an older one is a call still closing.
    private var sockets: [Socket] = []
    private var socket: Socket? { sockets.last }
    private var createdList: [Created] = []
    private var attachList: [Attach] = []
    private var frames: [String] = []
    private var hangupList: [String] = []
    private var responsesList: [JSON] = []
    private var responseReply = FakeLive.tellResponse("Add a test for the retry limit", when: "after_turn")
    private var sessions = 0
    private var refusing = false
    private var replaying: [String] = []
    private var status = 201
    private var stalled = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connection.start(queue: queue)
            head(connection, Data())
        }
    }

    func stop() {
        listener.cancel()
        queue.sync {
            for socket in sockets { socket.connection.cancel() }
            sockets = []
        }
    }

    /// Starts listening; the API base the broker is pointed at.
    func base() async throws -> URL {
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let listener = listener
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                if case .ready = state, let port = listener.port?.rawValue { resumed = true; continuation.resume(returning: port) }
                if case .failed(let error) = state { resumed = true; continuation.resume(throwing: error) }
            }
            listener.start(queue: queue)
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/") else { throw URLError(.badURL) }
        return url
    }

    var created: [Created] { queue.sync { createdList } }
    var attaches: [Attach] { queue.sync { attachList } }
    var hangups: [String] { queue.sync { hangupList } }
    /// Every `POST /v1/responses` body.
    var responses: [JSON] { queue.sync { responsesList } }
    var attached: Bool { queue.sync { socket != nil } }
    var open: Int { queue.sync { sockets.count } }
    /// Every client event the broker sent, decoded, in order.
    var commands: [JSON] { queue.sync { frames.compactMap { try? JSONDecoder().decode(JSON.self, from: Data($0.utf8)) } } }
    var rawFrames: [String] { queue.sync { frames } }

    func commands(_ type: String) -> [JSON] { commands.filter { $0["type"]?.string == type } }
    func outputs(_ callID: String) -> [String] {
        commands("response.item.create").filter { $0["item"]?["call_id"]?.string == callID }.compactMap { $0["item"]?["output"]?.string }
    }

    /// Refuse attaching (a 503) until told otherwise.
    func refuseAttach(_ refuse: Bool) { queue.sync { refusing = refuse } }
    /// What each attach replays first, as OpenAI replays the last 3 s.
    func replay(_ frames: [String]) { queue.sync { replaying = frames } }
    func createStatus(_ code: Int) { queue.sync { status = code } }
    func respond(_ body: String) { queue.sync { responseReply = body } }

    /// A Responses body whose one output is a finished `tell_agent` call.
    static func tellResponse(_ message: String, when: String) -> String {
        let arguments = String(decoding: (try? JSONEncoder().encode(["message": message, "when": when])) ?? Data(), as: UTF8.self)
        let escaped = String(decoding: (try? JSONEncoder().encode(arguments)) ?? Data(), as: UTF8.self)
        return #"{"id":"resp_fake","object":"response","status":"completed","output":[{"type":"reasoning","id":"rs_fake","summary":[]},{"type":"function_call","id":"fc_fake","call_id":"call_fake","name":"tell_agent","arguments":\#(escaped),"status":"completed"}]}"#
    }
    /// The connection stays open and says nothing, pongs included: a half-open TCP connection.
    func stall() { queue.sync { stalled = true } }

    /// A server event on the attached socket.
    func send(_ text: String) { queue.async { [self] in if let socket { write(0x1, Data(text.utf8), on: socket) } } }

    /// The control socket goes, as a network drop would take it: no close frame.
    func drop() {
        queue.sync {
            socket?.connection.cancel()
            if !sockets.isEmpty { sockets.removeLast() }
        }
    }

    // MARK: HTTP

    private func head(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, error in
            let buffer = buffer + (data ?? Data())
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return done || error != nil ? connection.cancel() : head(connection, buffer)
            }
            let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ").map(String.init) ?? []
            let method = parts.first ?? "", path = parts.count > 1 ? parts[1] : ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let rest = Data(buffer[end.upperBound...])
            if let key = headers["sec-websocket-key"] { return upgrade(connection, path: path, key: key, headers: headers, rest: rest) }
            body(connection, Int(headers["content-length"] ?? "0") ?? 0, rest) { [self, headers] body in
                answer(connection, method: method, path: path, headers: headers, body: body)
            }
        }
    }

    private func body(_ connection: NWConnection, _ length: Int, _ have: Data, _ done: @escaping @Sendable (Data) -> Void) {
        guard have.count < length else { return done(have.prefix(length)) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, finished, error in
            guard let data, error == nil, !finished || have.count + data.count >= length else { return connection.cancel() }
            body(connection, length, have + data, done)
        }
    }

    private func answer(_ connection: NWConnection, method: String, path: String, headers: [String: String], body: Data) {
        var code = 404, reply = #"{"error":{"message":"not here"}}"#
        if method == "POST", path == "/v1/live/sessions" {
            createdList.append(Created(authorization: headers["authorization"], body: (try? JSONDecoder().decode(JSON.self, from: body)) ?? .null))
            code = status
            if status == 201 {
                sessions += 1
                reply = #"{"session":{"id":"live_\#(sessions)"},"transport":{"type":"webrtc","sdp":"v=0 answer \#(sessions)"}}"#
            } else {
                reply = #"{"error":{"type":"invalid_request_error","message":"Incorrect API key provided"}}"#
            }
        } else if method == "POST", path == "/v1/responses" {
            responsesList.append((try? JSONDecoder().decode(JSON.self, from: body)) ?? .null)
            code = headers["authorization"] == nil ? 401 : 200
            reply = responseReply
        } else if method == "POST", path.hasPrefix("/v1/live/sessions/"), path.hasSuffix("/hangup") {
            hangupList.append(path)
            code = 200
            reply = "{}"
        }
        let text = "HTTP/1.1 \(code) Fake\r\nContent-Type: application/json\r\nContent-Length: \(reply.utf8.count)\r\nConnection: close\r\n\r\n\(reply)"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: WebSocket

    private func upgrade(_ connection: NWConnection, path: String, key: String, headers: [String: String], rest: Data) {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 5, parts[0] == "v1", parts[1] == "live", parts[2] == "sessions", parts[4] == "attach", !refusing,
              headers["authorization"]?.hasPrefix("Bearer ") == true else {
            let text = "HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            return connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
        attachList.append(Attach(id: parts[3], authorization: headers["authorization"], at: Date()))
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        connection.send(content: Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8),
                        completion: .idempotent)
        let socket = Socket(connection)
        sockets.append(socket)
        socket.buffer = rest
        for frame in replaying { write(0x1, Data(frame.utf8), on: socket) }
        read(socket)
    }

    private func read(_ socket: Socket) {
        while let (fin, opcode, payload) = Self.frame(&socket.buffer) {
            if opcode != 0 { socket.opcode = opcode }
            socket.message.append(payload)
            guard fin else { continue }
            let message = socket.message
            socket.message = Data()
            switch socket.opcode {
            case 0x1: frames.append(String(decoding: message, as: UTF8.self))
            case 0x8:
                write(0x8, Data(), on: socket)
                socket.connection.cancel()
                sockets.removeAll { $0 === socket }
                return
            case 0x9: if !stalled { write(0xA, message, on: socket) }
            default: break
            }
        }
        socket.connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, done, error in
            if let data { socket.buffer.append(data) }
            guard !done, error == nil else {
                sockets.removeAll { $0 === socket }
                return socket.connection.cancel()
            }
            read(socket)
        }
    }

    private func write(_ opcode: UInt8, _ payload: Data, on socket: Socket) {
        var head = Data([0x80 | opcode])
        switch payload.count {
        case ..<126: head.append(UInt8(payload.count))
        case ..<65536: head.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xff)])
        default: head.append(127); head.append(contentsOf: (0..<8).reversed().map { UInt8(truncatingIfNeeded: payload.count >> ($0 * 8)) })
        }
        socket.connection.send(content: head + payload, completion: .idempotent)
    }

    private static func frame(_ buffer: inout Data) -> (fin: Bool, opcode: UInt8, payload: Data)? {
        let bytes = [UInt8](buffer.prefix(14))
        guard bytes.count >= 2 else { return nil }
        var length = Int(bytes[1] & 0x7f), at = 2
        if length == 126 {
            guard bytes.count >= 4 else { return nil }
            length = Int(bytes[2]) << 8 | Int(bytes[3]); at = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return nil }
            length = bytes[2..<10].reduce(0) { $0 << 8 | Int($1) }; at = 10
        }
        let masked = bytes[1] & 0x80 != 0
        guard buffer.count >= at + (masked ? 4 : 0) + length else { return nil }
        let start = buffer.startIndex
        let mask = masked ? [UInt8](buffer[(start + at)..<(start + at + 4)]) : []
        at += mask.count
        var payload = [UInt8](buffer[(start + at)..<(start + at + length)])
        if masked { for index in payload.indices { payload[index] ^= mask[index % 4] } }
        buffer = Data(buffer[(start + at + length)...])
        return (bytes[0] & 0x80 != 0, bytes[0] & 0x0f, Data(payload))
    }
}

/// Server events as the Live API reference shows them.
enum LiveEvents {
    static func call(_ callID: String, _ name: String, _ arguments: String = "{}", event: String? = nil) -> String {
        let escaped = String(decoding: (try? JSONEncoder().encode(arguments)) ?? Data(), as: UTF8.self)
        let id = event ?? "ev_\(callID)"
        return #"{"type":"response.event","event_id":"\#(id)","delegation_id":"del_1","event":{"type":"response.output_item.done","output_index":0,"sequence_number":3,"item":{"id":"fc_\#(callID)","type":"function_call","status":"completed","call_id":"\#(callID)","name":"\#(name)","arguments":\#(escaped)}}}"#
    }

    static func tell(_ callID: String, _ message: String, when: String = "after_turn", event: String? = nil) -> String {
        let arguments = String(decoding: (try? JSONEncoder().encode(["message": message, "when": when])) ?? Data(), as: UTF8.self)
        return call(callID, "tell_agent", arguments, event: event)
    }

    static let closed = #"{"type":"session.closed","event_id":"ev_closed","reason":"close_requested","session":{"id":"live_1"},"usage":{"seconds":12}}"#
    static func heard(_ text: String, event: String, at: Int = 1) -> String {
        #"{"type":"session.input_transcript.delta","start_ms":\#(at),"end_ms":\#(at + 200),"delta":"\#(text)","event_id":"\#(event)"}"#
    }
    /// The voice's words, a piece of 200 ms of its audio, as the transcript of what it says.
    static func said(_ text: String, event: String, at: Int = 1) -> String {
        #"{"type":"session.output_transcript.delta","start_ms":\#(at),"end_ms":\#(at + 200),"delta":"\#(text)","event_id":"\#(event)"}"#
    }
    /// A client delegation, as the API sent one on 2026-11-28.
    static func delegated(_ id: String, at: Int = 1, event: String? = nil) -> String {
        #"{"type":"session.delegation.created","offset_ms":\#(at),"delegation":{"id":"\#(id)","type":"delegation","target":"client"},"event_id":"\#(event ?? "ev_" + id)"}"#
    }
}

/// The owner's two real calls of 2026-11-28 as the Mac's control socket heard them, one event a line, ids made up and
/// instructions left out: `client-delegation` (Claude's path) and `responses-delegation` (OpenAI's).
enum LiveFixture {
    static func lines(_ name: String) throws -> [String] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/Live/\(name).jsonl")
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
    }
}
