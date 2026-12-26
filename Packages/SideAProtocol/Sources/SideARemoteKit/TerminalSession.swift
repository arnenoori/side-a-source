import Foundation
import SideAProtocol

/// One terminal view of a hosted session on `/v1/ws/term/{name}`. Input is numbered and kept in the
/// shared store until acked, so a reconnect in the same epoch resends exactly what didn't arrive; after
/// Side A restarts, or once the Mac has forgotten this viewer, unacked input is thrown away instead,
/// because a frame that carried Enter may already have run.
public actor TerminalSession {
    public enum Event: Sendable, Equatable {
        case output(Data)
        /// The size to lay out at; `owner` is "mac" or "phone".
        case size(cols: Int, rows: Int, owner: String)
        case copyMode(Bool)
        case exit(status: Int?, reason: TermExitReason)
        /// Something to show in the terminal view, e.g. keys that may not have arrived.
        case notice(String)
        /// `close` came in the middle of a paste and sent its end: what's left of it must not follow.
        case pasteEnded
        /// Acks made room after `input` was refused for having 256 KiB unacked.
        case drained
        case closed(code: Int)
    }

    public static let maxUnacked = 256 * 1024
    static let pasteStart = Data("\u{1B}[200~".utf8)
    static let pasteEnd = Data("\u{1B}[201~".utf8)
    public static let maxImmediateReconnects = 3
    public static let restartNotice = "Side A restarted. Some keys may not have reached the session."

    public let name: String
    /// A UUID per (device, terminal view), kept across reconnects.
    public let viewer: String
    public nonisolated let events: AsyncStream<Event>

    private let client: RemoteClient
    private let outbox: Outbox
    private let continuation: AsyncStream<Event>.Continuation
    private var socket: (any SocketConnection)?
    private var reader: Task<Void, Never>?
    private var connection = 0
    private var epoch: String?
    private var nextSeq: UInt32 = 1
    private var unacked: [(seq: UInt32, epoch: String, bytes: Data)] = []
    private var loaded = false
    /// The current socket's `ready` arrived: until then nothing is sent, so no frame goes out under an epoch
    /// the Mac hasn't confirmed and nothing is replayed except by `ready` itself.
    private var isReady = false
    private var refusedFull = false
    /// A paste's start went out and its end didn't. `tail` is the last bytes sent, since the end can be cut in two.
    private var pasting = false
    private var tail = Data()
    private var immediateReconnects = 0
    private var opened: (cols: Int, rows: Int, theme: TermTheme?)?

    /// Signs each open (`X-SideA-Confirm`, purpose `.terminal`): the Mac lets only the owner into a terminal.
    private let confirm: (@Sendable (String) async -> String?)?

    public init(client: RemoteClient, name: String, viewer: String, outbox: Outbox, confirm: (@Sendable (String) async -> String?)? = nil) {
        self.client = client; self.name = name; self.viewer = viewer; self.outbox = outbox; self.confirm = confirm
        (events, continuation) = AsyncStream.makeStream()
    }

    /// Connects (or reconnects) and says hello; input is accepted once the Mac answers `ready`.
    public func open(cols: Int, rows: Int, theme: TermTheme? = nil) async throws {
        immediateReconnects = 0
        try await openSocket(cols: cols, rows: rows, theme: theme, closeExisting: true)
    }

    private func openSocket(cols: Int, rows: Int, theme: TermTheme?, closeExisting: Bool) async throws {
        if !loaded {
            unacked = await outbox.terminalInput(viewer: viewer)
            epoch = unacked.last?.epoch
            nextSeq = (unacked.last?.seq ?? 0) + 1
            loaded = true
        }
        if closeExisting { disconnect() }
        isReady = false
        opened = (cols, rows, theme)
        connection += 1
        let current = connection
        let socket = try await client.socket("/v1/ws/term/\(name)", confirm: await confirm?(name))
        guard connection == current, !Task.isCancelled else {
            socket.close(code: 1000, reason: nil)
            return
        }
        self.socket = socket
        do {
            try await send(.hello(viewer: viewer, cols: cols, rows: rows, theme: theme), on: socket)
        } catch {
            if connection == current { self.socket = nil }
            socket.close(code: 1000, reason: nil)
            throw error
        }
        guard connection == current, !Task.isCancelled else {
            socket.close(code: 1000, reason: nil)
            return
        }
        reader = Task { await self.read(socket, current) }
    }

    /// Half a paste would leave the program waiting for its end, with everything typed later inside it, on the computer too.
    public func close() async {
        if pasting, isReady {
            continuation.yield(.pasteEnded)
            await send(Self.pasteEnd)
        }
        disconnect()
    }

    private func disconnect() {
        connection += 1
        isReady = false
        reader?.cancel()
        reader = nil
        socket?.close(code: 1000, reason: nil)
        socket = nil
    }

    /// Bytes on their way that the computer hasn't confirmed.
    public var unconfirmed: Int { unacked.reduce(0) { $0 + $1.bytes.count } }

    public func resize(cols: Int, rows: Int) async {
        guard let socket else { return }
        do {
            try await send(.resize(cols: cols, rows: rows), on: socket)
        } catch {
            KitLog.log(.transport, "terminal resize failed: \(KitLog.describe(error))")
        }
    }

    /// Leaves tmux's scroll mode. Only for a host with `Capability.terminalScroll`; an older one ignores it.
    public func live() async {
        guard let socket, isReady else { return }
        do {
            try await send(.live, on: socket)
        } catch {
            KitLog.log(.transport, "terminal live failed: \(KitLog.describe(error))")
        }
    }

    /// Sends keys or a paste, split into frames of at most 16 KiB. False when the view must stop
    /// taking keys: not connected yet, or 256 KiB already wait for acks.
    @discardableResult public func input(_ bytes: Data) async -> Bool {
        guard isReady, epoch != nil else { return false }
        guard unconfirmed + bytes.count <= Self.maxUnacked else {
            refusedFull = true
            return false
        }
        return await send(bytes)
    }

    @discardableResult private func send(_ bytes: Data) async -> Bool {
        guard let socket, isReady, let activeEpoch = epoch else { return false }
        if bytes.starts(with: Self.pasteStart) { pasting = true }
        tail = Data((tail + bytes).suffix(Self.pasteEnd.count))
        if tail == Self.pasteEnd { pasting = false }
        let activeConnection = connection
        // Reserve sequence numbers and buffer every frame atomically before any await so a mid-paste
        // reconnect never leaves a partial paste to be retried in full with duplicate commands.
        let frames = TermFrame.inputs(bytes, from: nextSeq)
        for frame in frames {
            guard case .input(let seq, let part) = frame else { continue }
            unacked.append((seq, activeEpoch, part))
            nextSeq = seq &+ 1
        }
        for frame in frames {
            guard epoch == activeEpoch else { return true }
            guard case .input(let seq, let part) = frame else { continue }
            await outbox.addTerminalInput(viewer: viewer, seq: seq, epoch: activeEpoch, bytes: part)
            guard connection == activeConnection, isReady, epoch == activeEpoch else { continue }
            do {
                try await socket.send(.data(frame.data))
            } catch {
                KitLog.log(.transport, "terminal input send failed: \(KitLog.describe(error))")
            }
        }
        return true
    }

    private func read(_ socket: any SocketConnection, _ current: Int) async {
        do {
            while !Task.isCancelled {
                switch try await socket.receive() {
                case .data(let data):
                    if case .output(let bytes)? = TermFrame(data) { continuation.yield(.output(bytes)) }
                case .text(let text):
                    guard let control = try? JSONDecoder().decode(TermControl.self, from: Data(text.utf8)) else { continue }
                    await handle(control, socket)
                }
            }
        } catch let closed as SocketClosed {
            // A socket replaced by a reconnect closes quietly; only the current one's end is news.
            guard connection == current else { return }
            self.socket = nil
            isReady = false
            if closed.code == 4008, let opened, immediateReconnects < Self.maxImmediateReconnects {
                immediateReconnects += 1
                if (try? await openSocket(cols: opened.cols, rows: opened.rows, theme: opened.theme, closeExisting: false)) != nil { return }
            }
            continuation.yield(.closed(code: closed.code))
        } catch {
            guard connection == current else { return }
            self.socket = nil
            isReady = false
            continuation.yield(.closed(code: 1006))
        }
    }

    private func handle(_ control: TermControl, _ socket: any SocketConnection) async {
        switch control {
        case .ready(let epoch, let applied, let cols, let rows, let owner):
            // Thrown away with what may not have arrived, a paste's end would leave the program taking all that follows for pasted text.
            if await ready(epoch: epoch, applied: applied, socket) { await input(Self.pasteEnd) }
            continuation.yield(.size(cols: cols, rows: rows, owner: owner))
        case .ack(let seq, let error):
            unacked.removeAll { $0.seq <= seq }
            await outbox.dropTerminalInput(viewer: viewer, through: seq)
            if error == "too_large" { continuation.yield(.notice("That paste was too large to send.")) }
            if refusedFull {
                refusedFull = false
                continuation.yield(.drained)
            }
        case .size(let cols, let rows, let owner):
            continuation.yield(.size(cols: cols, rows: rows, owner: owner))
        case .mode(let copy):
            continuation.yield(.copyMode(copy))
        case .exit(let status, let reason):
            continuation.yield(.exit(status: status, reason: reason))
        default:
            break
        }
    }

    /// True when the end of a paste was among the input it threw away.
    func ready(epoch: String, applied: UInt32?, _ socket: any SocketConnection) async -> Bool {
        immediateReconnects = 0
        let uncertain = applied == nil || unacked.contains { $0.epoch != epoch } || (self.epoch.map { $0 != epoch } ?? false)
        self.epoch = epoch
        defer { isReady = true }
        if uncertain {
            if !unacked.isEmpty { continuation.yield(.notice(Self.restartNotice)) }
            let endedPaste = unacked.reduce(Data()) { $0 + $1.bytes }.contains(Self.pasteEnd)
            unacked = []
            tail = Data()
            await outbox.dropTerminalInput(viewer: viewer)
            nextSeq = 1
            return endedPaste
        }
        let applied = applied ?? 0
        unacked.removeAll { $0.seq <= applied }
        await outbox.dropTerminalInput(viewer: viewer, through: applied)
        if unacked.isEmpty { nextSeq = applied &+ 1 }
        for frame in unacked { try? await socket.send(.data(TermFrame.input(seq: frame.seq, bytes: frame.bytes).data)) }
        return false
    }

    private func send(_ control: TermControl, on socket: any SocketConnection) async throws {
        try await socket.send(.text(String(decoding: try RemoteClient.encoder.encode(control), as: UTF8.self)))
    }
}
