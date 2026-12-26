import Crypto
import Foundation
import NIOCore
import NIOPosix
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

@Test(arguments: [0, 1, 32 << 10, 256 << 10, (256 << 10) + 1], [0, 1, 32 << 10, 256 << 10, 1 << 20])
func spliceCreditProduct(bytes: Int, grant: Int) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let listener = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let address = try #require(listener.localAddress)
        let channel = try await ClientBootstrap(group: group).connect(to: address).get()
        let second = try await ClientBootstrap(group: group).connect(to: address).get()
        try await channel.eventLoop.submit {
            var frames: [TunnelFrame] = []
            let splice = TunnelSplice { frames.append($0) }
            let one = splice.attach(1, channel)
            let other = splice.attach(2, second)
            splice.read(1, ByteBuffer(repeating: 42, count: bytes))
            splice.received(.credit(1, grant))
            let permitted = min(bytes, (256 << 10) + grant)
            #expect(frames.reduce(0) { $0 + $1.payload.count } == permitted)
            #expect(frames.allSatisfy { $0.stream == 1 && $0.kind == .data && $0.payload.count <= 32 << 10 })
            #expect(one.pending.readableBytes == bytes - permitted)
            #expect((0...(256 << 10)).contains(one.credit) && other.credit == 256 << 10)
            splice.received(TunnelFrame(.fin, 1))
            splice.received(TunnelFrame(.fin, 1))
            #expect(frames.filter { $0.kind == .fin }.count == 1)
            #expect(Set(splice.ids) == [2])
            splice.received(TunnelFrame(.reset, 2))
            #expect(splice.isEmpty)
        }.get()
        try await listener.close().get()
    } catch {
        try await group.shutdownGracefully()
        throw error
    }
    try await group.shutdownGracefully()
}


/// An in-process relay for the daemon's REST calls and its Mac tunnel socket.
final class StubRelay: @unchecked Sendable {
    struct Call { let method: String; let path: String; let body: Data }

    let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    private let lock = NSLock()
    private var calls_: [Call] = []
    private var texts_: [String] = []
    private var sockets: [Channel] = []
    private var frames_: [UInt32: [TunnelFrame]] = [:]
    private var http: Channel?
    private var connections_ = 0
    private var refusal: Int?
    private var deaf = false
    private var address: URL?
    func url() throws -> URL { try #require(address) }

    var connections: Int { lock.withLock { connections_ } }
    var refuseWith: Int? {
        get { lock.withLock { refusal } }
        set { lock.withLock { refusal = newValue } }
    }

    /// Answers 500 to every DELETE.
    var failsDeletes: Bool {
        get { lock.withLock { deaf } }
        set { lock.withLock { deaf = newValue } }
    }

    var calls: [Call] { lock.withLock { calls_ } }
    var texts: [String] { lock.withLock { texts_ } }

    init() throws {
        http = try ServerBootstrap(group: group).serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [self] channel in channel.pipeline.addHandler(HTTPSide(owner: self)) }
            .bind(host: "127.0.0.1", port: 0).wait()
        let port = try #require(http?.localAddress?.port)
        address = try #require(URL(string: "http://127.0.0.1:\(port)"))
    }

    func shutdown() {
        do { try http?.close().wait() } catch { Issue.record(error) }
        do { try group.syncShutdownGracefully() } catch { Issue.record(error) }
    }

    func send(_ frame: TunnelFrame) {
        let wire = WebSocketFrames.frame(.binary, frame.encoded, from: .server)
        lock.withLock { sockets.last }?.writeAndFlush(ByteBuffer(bytes: wire), promise: nil)
    }

    func dropSocket() { lock.withLock { sockets.last }?.close(promise: nil) }

    fileprivate func record(_ call: Call) { lock.withLock { calls_.append(call) } }
    fileprivate func attach(_ socket: Channel) { lock.withLock { sockets.append(socket); connections_ += 1 } }
    fileprivate func text(_ text: String) { lock.withLock { texts_.append(text) } }
    fileprivate func binary(_ data: Data) {
        guard let frame = TunnelFrame(data) else { return }
        lock.withLock { frames_[frame.stream, default: []].append(frame) }
    }

    func framesReceived(_ kind: TunnelFrame.Kind) -> [TunnelFrame] { lock.withLock { frames_.values.flatMap { $0 }.filter { $0.kind == kind } } }

    private final class HTTPSide: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let owner: StubRelay
        var buffer = Data()
        var upgraded = false
        var parser = WebSocketFrames(role: .server, maxMessage: 1 << 20, strict: false)
        init(owner: StubRelay) { self.owner = owner }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = Data(unwrapInboundIn(data).readableBytesView)
            if upgraded { return frames(bytes, context) }
            buffer.append(bytes)
            while let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                guard let first = lines.first else { return context.close(promise: nil) }
                let parts = first.split(separator: " ")
                guard parts.count >= 2 else { return context.close(promise: nil) }
                var fields: [String: String] = [:]
                for line in lines.dropFirst() { if let colon = line.firstIndex(of: ":") { fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) } }
                let length = Int(fields["content-length"] ?? "0") ?? 0
                guard buffer.count >= end.upperBound + length else { return }
                let body = Data(buffer[end.upperBound..<end.upperBound + length])
                let rest = Data(buffer[(end.upperBound + length)...])
                buffer = Data()
                let (method, path) = (String(parts[0]), String(parts[1]))
                owner.record(Call(method: method, path: path, body: body))
                if path == "/v1/tunnel/mac", let key = fields["sec-websocket-key"] {
                    if let status = owner.refuseWith {
                        context.writeAndFlush(wrap("HTTP/1.1 \(status) Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"), promise: nil)
                        return context.close(promise: nil)
                    }
                    upgraded = true
                    context.writeAndFlush(wrap("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(WebSocketFrames.acceptKey(key))\r\n\r\n"), promise: nil)
                    owner.attach(context.channel)
                    if !rest.isEmpty { frames(rest, context) }
                    return
                }
                let answer: String
                if path == "/v1/send", let sent = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let devices = sent["devices"] as? [String] {
                    let results = devices.map { "{\"device\":\"\($0)\",\"result\":\"ok\"}" }.joined(separator: ",")
                    answer = "{\"results\":[\(results)]}"
                } else if method == "PUT" { answer = "{\"verified\":true}" } else { answer = "{}" }
                let reply = "HTTP/1.1 \(method == "DELETE" && owner.failsDeletes ? "500 Broken" : "200 OK")\r\nContent-Type: application/json\r\nContent-Length: \(answer.utf8.count)\r\n\r\n\(answer)"
                context.writeAndFlush(wrap(reply), promise: nil)
                if rest.isEmpty { return }
                buffer = rest
            }
        }

        func frames(_ bytes: Data, _ context: ChannelHandlerContext) {
            parser.append(bytes)
            while let next = parser.next() {
                guard case .success(let frame) = next else { return context.close(promise: nil) }
                switch frame.opcode {
                case .text:
                    let text = String(decoding: frame.payload, as: UTF8.self)
                    owner.text(text)
                    if text == "ping" { context.writeAndFlush(wrap(frameBytes(.text, Data("pong".utf8))), promise: nil) }
                case .binary:
                    owner.binary(frame.payload)
                case .ping: context.writeAndFlush(wrap(frameBytes(.pong, frame.payload)), promise: nil)
                default: break
                }
            }
        }

        private func frameBytes(_ opcode: WebSocketFrames.Opcode, _ payload: Data) -> Data { WebSocketFrames.frame(opcode, payload, from: .server) }
        private func wrap(_ text: String) -> NIOAny { NIOAny(ByteBuffer(string: text)) }
        private func wrap(_ data: Data) -> NIOAny { NIOAny(ByteBuffer(bytes: data)) }
    }

}

private func withRelay<T>(_ stub: StubRelay, _ body: (SideADaemon, URL) async throws -> T) async throws -> T {
    let directory = try temporaryDirectory("relay")
    defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
    var config = DaemonConfig(paths: DaemonPaths(state: directory))
    config.port = 0; config.discover = false; config.os = .linux
    config.relay = RelayConfig(url: try stub.url())
    let daemon = try SideADaemon(config: config)
    try await daemon.start()
    do {
        let result = try await body(daemon, directory)
        try await daemon.stop()
        return result
    } catch {
        do { try await daemon.stop() } catch { Issue.record(error) }
        throw error
    }
}

@Test func aTunnelTheRelayDoesntRecogniseRegistersAgain() async throws {
    let stub = try StubRelay()
    defer { stub.shutdown() }
    try await withRelay(stub) { _, _ in
        #expect(await eventually { stub.connections == 1 })
        let registrations = { stub.calls.filter { $0.method == "POST" && $0.path == "/v1/installs" }.count }
        #expect(registrations() == 1)
        stub.refuseWith = 401
        stub.dropSocket()
        #expect(await eventually(30) { registrations() >= 2 }, "\(stub.calls.map(\.path))")
    }
}

@Test func aStreamTheDaemonCantServeIsResetAndTooManyFromOneSlotAreRefused() async throws {
    let stub = try StubRelay()
    defer { stub.shutdown() }
    try await withRelay(stub) { _, _ in
        #expect(await eventually { stub.connections == 1 })
        for index in 0..<10 { stub.send(TunnelFrame(.open, (5 << 16) | UInt32(index))) }
        #expect(await eventually { stub.framesReceived(.reset).contains { $0.reason == "too_many_streams" } })
        stub.send(TunnelFrame(.data, 0xdead_0001, Data("x".utf8)))
        #expect(await eventually { stub.framesReceived(.reset).contains { $0.stream == 0xdead_0001 && $0.reason == "unknown" } })
    }
}

@Test func aPhonesPushRegistrationReachesTheRelayAndAFinishedTurnGoesOutSealed() async throws {
    let stub = try StubRelay()
    defer { stub.shutdown() }
    try await withRelay(stub) { daemon, _ in
        let phone = FakePhone()
        let pin = daemon.identity.spkiHash
        let paired = try await phone.pair(with: daemon, pin: pin)
        let connection = try await TestConnection.open(port: daemon.port, pin: pin)
        let headers = ["Authorization": "Bearer \(paired.token)", "Content-Type": "application/json"]
        let registration = PushRegistration(apnsToken: "ab12cd34", bundleID: "com.arnenoori.sidea.remote.dev", apnsEnvironment: .sandbox)
        let answer = try await connection.request("POST", "/v1/devices/push", headers: headers.merging(["Idempotency-Key": "p-1"]) { $1 }, body: try JSONEncoder().encode(registration))
        #expect(answer.status == 204)
        #expect(await eventually {
            guard let put = stub.calls.first(where: { $0.method == "PUT" && $0.path == "/v1/devices/\(paired.deviceID)" }),
                  let body = try? JSONSerialization.jsonObject(with: put.body) as? [String: Any] else { return false }
            return body["apnsToken"] as? String == "ab12cd34" && body["secretHash"] as? String == phone.secretHash && body["apnsEnvironment"] as? String == "sandbox"
        })

        let turn = FinishedSession(sessionID: "s1", turnID: "turn-1", title: "Refactor", summary: "Done.", at: Date().timeIntervalSince1970, canFollowUp: false)
        await daemon.sessionFinished(turn)
        let sent = try #require(stub.calls.first { $0.path == "/v1/send" })
        let body = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(body["category"] as? String == "FINISHED" && body["collapseId"] as? String == "turn-1" && body["devices"] as? [String] == [paired.deviceID])
        let sealed = try #require((body["sealed"] as? [String: String])?[paired.deviceID])
        // Only the phone's key opens it: the one derived at pairing, which the daemon holds for this device.
        let device = try #require(await daemon.devices.device(id: paired.deviceID))
        let key = PushKey(key: SymmetricKey(data: try #require(device.pushKey)), keyID: try #require(device.pushKeyID))
        let plain = try PushEnvelope.open(sealed, with: key, category: .finished, collapseID: "turn-1", deviceID: paired.deviceID)
        let payload = try JSONDecoder().decode(PushPayload.self, from: plain)
        #expect(payload.t == PushKind.finished.rawValue && payload.title == "Refactor" && payload.turnID == "turn-1")
        #expect(!String(decoding: sent.body, as: UTF8.self).contains("Refactor"))

        let test = try await connection.request("POST", "/v1/diagnostics/push", headers: headers.merging(["Idempotency-Key": "p-2"]) { $1 }, body: Data("{}".utf8))
        #expect(test.status == 200)
        let diagnostic = try test.json(DiagnosticPush.self)
        #expect(diagnostic.relay == .ok)
        let received = try await connection.request("POST", "/v1/diagnostics/push/\(diagnostic.id)/received", headers: headers.merging(["Idempotency-Key": "p-3"]) { $1 }, body: Data("{}".utf8))
        #expect(received.status == 204)
        await connection.close()
    }
}

/// The relay keeps a phone's push registration, and tells it when this computer goes quiet, until it is asked to forget it.
@Test func aRelayThatFailedForgetsAnUnpairedPhoneOnceItAnswers() async throws {
    let stub = try StubRelay()
    defer { stub.shutdown() }
    try await withRelay(stub) { daemon, _ in
        let link = try #require(daemon.relay)
        link.retryAfter = .milliseconds(20)
        let paired = try await FakePhone().pair(with: daemon, pin: daemon.identity.spkiHash)
        let deletes = { stub.calls.filter { $0.method == "DELETE" && $0.path == "/v1/devices/\(paired.deviceID)" }.count }
        let waiting = { try JSONRecord<Set<String>>(store: daemon.store, name: "relay-forgetting.json").load(default: []) }
        stub.failsDeletes = true
        await daemon.revoke(paired.deviceID)
        #expect(await eventually { deletes() >= 2 })
        #expect(try waiting() == [paired.deviceID])
        stub.failsDeletes = false
        #expect(await eventually { (try? waiting().isEmpty) == true })
    }
}

@Test func aPhoneLookingAtTheAppIsNotPushedAndARevokedOneIsForgottenByTheRelay() async throws {
    let stub = try StubRelay()
    defer { stub.shutdown() }
    try await withRelay(stub) { daemon, _ in
        let phone = FakePhone()
        let paired = try await phone.pair(with: daemon, pin: daemon.identity.spkiHash)
        _ = try await daemon.devices.update(paired.deviceID) { $0.push = PushRegistration(apnsToken: "ab12") }
        await daemon.revoke(paired.deviceID)
        #expect(await eventually { stub.calls.contains { $0.method == "DELETE" && $0.path == "/v1/devices/\(paired.deviceID)" } })
        #expect(await eventually { stub.texts.contains { $0.contains("\"devices\"") && !$0.contains(paired.deviceID) } })
        #expect(RelayLink.skips(EventHub.Presence(foreground: true, viewing: nil, at: Date()), now: Date()))
        #expect(!RelayLink.skips(EventHub.Presence(foreground: true, viewing: nil, at: Date(timeIntervalSinceNow: -60)), now: Date()))
        #expect(!RelayLink.skips(EventHub.Presence(foreground: false, viewing: nil, at: Date()), now: Date()))
    }
}

/// The hub's goodbye still has to cross loopback when the tunnel is told to stop: a phone away from home hears it only if
/// the stream outlives it.
@Test func whatTheHubSaidLastGoesOutBeforeTheTunnel() async throws {
    let stub = try StubRelay()
    defer { stub.shutdown() }
    let accepted = stub.group.next().makePromise(of: (any Channel).self)
    let listener = try await ServerBootstrap(group: stub.group).childChannelInitializer { channel in
        accepted.succeed(channel)
        return channel.eventLoop.makeSucceededVoidFuture()
    }.bind(host: "127.0.0.1", port: 0).get()
    let port = UInt16(try #require(listener.localAddress?.port))
    let tunnel = try RelayTunnel(base: try stub.url(), key: Curve25519.Signing.PrivateKey(), loop: stub.group.next(), register: {}, target: { port })
    tunnel.lastWords = .seconds(60)
    tunnel.start()
    try #require(await eventually { stub.connections == 1 })
    stub.send(TunnelFrame(.open, 1 << 16))
    let server = try await accepted.futureResult.get()
    try #require(await eventually { await tunnel.streamCount() == 1 })
    async let stopped: Void = tunnel.stop(goodbye: TunnelControl.Goodbye.quit)
    server.writeAndFlush(ByteBuffer(string: "bye")).whenComplete { _ in server.close(promise: nil) }
    await stopped
    #expect(await eventually { stub.framesReceived(.data).map(\.payload) == [Data("bye".utf8)] })
    #expect(await eventually { stub.texts.contains(TunnelControl.goodbye(TunnelControl.Goodbye.quit).text) })
    try await listener.close().get()
}

@Test func aRelayThatIsNotAnAddressIsRefused() {
    #expect(RelayChoice.resolve(option: "ftp://x", disabled: false, environment: [:]) == .invalid("ftp://x"))
    #expect(RelayChoice.resolve(option: "nonsense", disabled: false, environment: [:]) == .invalid("nonsense"))
}

@Test func aForwardedAddressIsAnsweredOnlyWhenTheOwnerNamedIt() throws {
    var config = DaemonConfig(paths: DaemonPaths.resolve(override: try temporaryDirectory("hosts").path))
    config.discover = false
    #expect(!SideADaemon.plan(config).hosts.contains("192.0.2.9"))
    config.allowedHosts = ["192.0.2.9", "NAS.Example.Test"]
    let hosts = SideADaemon.plan(config).hosts
    #expect(hosts.contains("192.0.2.9") && hosts.contains("nas.example.test") && hosts.contains("127.0.0.1"))
}
@Test func aRelayPathNeedsAnHTTPSRelayOrOneOnThisMachineAndTheRelaysOwnIDs() throws {
    let id = Data(repeating: 1, count: 16).base64URL, secret = Data(repeating: 2, count: 32).base64URL
    func route(_ url: String, install: String = id, device: String = id, secret: String = secret) -> PeerTunnel.Route? {
        PeerTunnel.Route(relay: RelayInfo(url: url, installID: install, keyID: ""), deviceID: device, secret: secret)
    }
    #expect(route("https://relay.example.test")?.authorization == "Bearer d1.\(id).\(id).\(secret)")
    #expect(route("https://relay.example.test/base/")?.path == "/base/v1/tunnel/phone")
    #expect(route("http://127.0.0.1:8787")?.path == "/v1/tunnel/phone")
    #expect(route("http://relay.example.test") == nil)
    #expect(route("https://relay.example.test", install: "short") == nil)
    #expect(route("https://relay.example.test", device: id + "/") == nil)
    #expect(route("https://relay.example.test", secret: Data(repeating: 2, count: 16).base64URL) == nil)
    #expect(PeerTunnel.Route(relay: nil, deviceID: id, secret: secret) == nil)
}

/// The local side closed with bytes still waiting for credit, and the other end was still sending: what was read is
/// delivered, then the FIN. A RESET would throw the end of an answer away.
@Test func whatALocalSideSaidBeforeItClosedIsDeliveredWhateverArrivesAfter() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let listener = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let channel = try await ClientBootstrap(group: group).connect(to: try #require(listener.localAddress)).get()
        try await channel.eventLoop.submit {
            var frames: [TunnelFrame] = []
            let splice = TunnelSplice { frames.append($0) }
            splice.attach(1, channel)
            let extra = 40 << 10
            splice.read(1, ByteBuffer(repeating: 42, count: TunnelSplice.window + extra))
            channel.close(promise: nil)
            // Refused by the closed socket before the splice hears of the close, then after it.
            splice.received(TunnelFrame(.data, 1, Data(count: 10)))
            splice.localEnded(1, failed: false)
            splice.received(TunnelFrame(.data, 1, Data(count: 10)))
            #expect(frames.allSatisfy { $0.kind == .data } && splice.count == 1)
            splice.received(.credit(1, extra))
            #expect(frames.reduce(0) { $0 + $1.payload.count } == TunnelSplice.window + extra)
            #expect(frames.last?.kind == .fin && !frames.contains { $0.kind == .reset } && splice.isEmpty)
        }.get()
        try await listener.close().get()
    } catch {
        try await group.shutdownGracefully()
        throw error
    }
    try await group.shutdownGracefully()
}

/// One OPEN after another for the same id, before the first has connected and after.
@Test(arguments: [0, 300]) func anOpenForAStreamInUseEndsItInsteadOfAddingAConnection(wait: Int) async throws {
    let stub = try StubRelay()
    defer { stub.shutdown() }
    try await withRelay(stub) { _, _ in
        #expect(await eventually { stub.connections == 1 })
        let id: UInt32 = 5 << 16 | 1
        stub.send(TunnelFrame(.open, id))
        // swiftlint:disable:next sleep_as_sync_in_tests -- lets the first OPEN connect or not; the answer is the same.
        try await Task.sleep(for: .milliseconds(wait))
        stub.send(TunnelFrame(.open, id))
        #expect(await eventually(5) { stub.framesReceived(.reset).contains { $0.stream == id && $0.reason == "reopened" } })
        // Neither is left behind: more for it finds no stream.
        stub.send(TunnelFrame(.data, id, Data("x".utf8)))
        #expect(await eventually(5) { stub.framesReceived(.reset).contains { $0.stream == id && $0.reason == "unknown" } })
    }
}
