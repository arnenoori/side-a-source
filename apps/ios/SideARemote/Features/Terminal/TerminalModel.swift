import SideARemoteShared
import Foundation
import Observation
import SideAProtocol
import SideARemoteKit

/// What the terminal needs of its connection; tests stand in for it.
nonisolated protocol TerminalPipe: Sendable {
    var events: AsyncStream<TerminalSession.Event> { get }
    var unconfirmed: Int { get async }
    func open(cols: Int, rows: Int, theme: TermTheme?) async throws
    func input(_ bytes: Data) async -> Bool
    func resize(cols: Int, rows: Int) async
    func live() async
    func close() async
}

nonisolated extension TerminalSession: TerminalPipe {}

/// One terminal view of a hosted session: the socket through `TerminalSession`, reconnects, and the
/// order keys leave in. Keys typed while the socket is down wait here (they were never sent, so sending
/// them later can't repeat anything); keys already sent are the Kit's to resend or drop.
@Observable
final class TerminalModel {
    nonisolated deinit {}

    enum Phase: Equatable {
        case attaching, live, reconnecting
        case ended(TerminalEnd)
    }

    let name: String
    var words = TerminalWords(mac: HostOS.macos.your())
    let unlock: TerminalUnlock
    private(set) var phase: Phase = .attaching
    private(set) var size: (cols: Int, rows: Int, owner: String)?
    /// The computer shows its history instead of the running program, whoever scrolled there.
    private(set) var copyMode = false
    /// Keys typed over the history. They'd steer tmux there, so they go once the program is back.
    private(set) var keysHeld = 0
    var notice: String?
    /// A long paste is still on its way.
    private(set) var pasting = false
    var clipboard: ClipboardPermission = .ask

    enum ClipboardPermission { case ask, allowed, denied }

    @ObservationIgnored var output: ((ArraySlice<UInt8>) -> Void)?
    @ObservationIgnored var grid: () -> (cols: Int, rows: Int) = { (80, 24) }
    @ObservationIgnored var modeChanged: ((Bool) -> Void)?
    /// `Capability.terminalScroll`: an older computer can't be told to leave its history.
    @ObservationIgnored var scrolls: () -> Bool = { false }

    @ObservationIgnored private let session: (any TerminalPipe)?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var reconnect: Task<Void, Never>?
    @ObservationIgnored private var attempt = 0
    /// Something typed or pasted. A long paste goes in pieces; `rest` marks the ones after its first.
    private struct Piece {
        let id: Int
        let bytes: Data
        let rest: Bool
    }

    @ObservationIgnored private var waiting: [Piece] = []
    @ObservationIgnored private var pieces = 0
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var waitingBytes = 0
    @ObservationIgnored private var sending = false
    /// A `.drained` or `ready` that came while a send was running, which that send may have refused just before.
    @ObservationIgnored private var sendAgain = false
    @ObservationIgnored private var pendingOutput: [UInt8] = []
    @ObservationIgnored private var flushScheduled = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var wheel: [UInt8] = []
    @ObservationIgnored private var wheeling = false
    /// This phone started the scrolling, so leaving the terminal ends it.
    @ObservationIgnored private var scrolled = false
    @ObservationIgnored private var swiped = Date.distantPast
    /// A swipe's first step went out, or the connection is new, and `mode` is on its way: a key sent now could land in the history.
    @ObservationIgnored private var unsettled: Task<Void, Never>?
    /// The colours the computer answers a program's questions with, told when attaching.
    @ObservationIgnored private var theme = TerminalTheme.sideA.reported
    /// The app is in the background: nothing connects, since nobody could be asked who they are.
    @ObservationIgnored private var away = false
    @ObservationIgnored private var closing: Task<Void, Never>?

    static let maxWaiting = 1024 * 1024
    static let pasteStart = Data("\u{1B}[200~".utf8)
    static let pasteEnd = Data("\u{1B}[201~".utf8)

    init(name: String, session: (any TerminalPipe)?, unlock: TerminalUnlock = TerminalUnlock()) {
        self.name = name; self.session = session; self.unlock = unlock
        if session == nil { phase = .live }
    }

    static func viewer(for name: String, mac: String? = nil, defaults: UserDefaults = .standard) -> String {
        let key = "terminal.viewer.\(mac.map { "\($0)." } ?? "")\(name)"
        if let id = defaults.string(forKey: key) { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: key)
        return id
    }

    func start() {
        guard let session else { return showDemo() }
        guard events == nil else { return }
        closed = false
        away = false
        events = Task { [weak self] in
            for await event in session.events {
                guard let self else { return }
                self.handle(event)
            }
        }
        connect()
    }

    /// The sample data has no computer: its terminal is one screen, drawn again at each size as a program would.
    private func showDemo() {
        output?(DemoTerminal.screen(cols: grid().cols)[...])
        #if DEBUG
        if LaunchLinks.terminalHistory { (copyMode, keysHeld) = (true, 3) }
        #endif
    }

    func stop() {
        closed = true
        reconnect?.cancel()
        events?.cancel()
        events = nil
        watch?.cancel()
        let leave = scrolled && copyMode
        Task { [session] in
            if leave { await session?.live() }
            await session?.close()
        }
    }

    // MARK: Scrolling

    /// The start of a paste went out and its end didn't: whatever is sent now lands inside it.
    private var midPaste: Bool { waiting.first?.rest == true }
    /// While the computer holds the size, someone is typing there.
    var canScroll: Bool { phase == .live && scrolls() && size?.owner != "mac" && !midPaste }
    var canReturn: Bool { phase == .live && copyMode && scrolls() }
    /// Keys and clicks wait or go nowhere: what would get them is tmux's history.
    var holdsKeys: Bool { scrolls() && (copyMode || unsettled != nil) }

    func scroll(_ bytes: [UInt8]) {
        guard canScroll, !bytes.isEmpty, let session else { return }
        if !copyMode {
            swiped = .now
            settle()
        }
        wheel += bytes
        guard !wheeling else { return }
        wheeling = true
        Task { [weak self] in
            while let self, !self.wheel.isEmpty {
                let next = Data(self.wheel)
                self.wheel = []
                // A step the connection can't take now is worth nothing later.
                _ = await session.input(next)
            }
            self?.wheeling = false
        }
    }

    func backToLive() {
        guard let session else { return }
        modeChanged?(false)
        Task { await session.live() }
    }

    /// The history may be up now. Keys wait for the computer to say, but not for long.
    private func settle() {
        unsettled?.cancel()
        unsettled = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.unsettled = nil
            self.sendWaiting()
        }
    }

    private func mode(_ showing: Bool) {
        if showing, !copyMode, Date.now.timeIntervalSince(swiped) < 2 { scrolled = true }
        copyMode = showing
        unsettled?.cancel()
        unsettled = nil
        modeChanged?(showing)
        guard !showing else { return }
        scrolled = false
        keysHeld = 0
        sendWaiting()
    }

    /// The app went to the background or the phone was locked. The unlock ends, and with it the connection it opened.
    func leftTheApp() {
        unlock.leftTheApp()
        guard let session, !closed, !away else { return }
        if case .ended = phase { return }
        away = true
        reconnect?.cancel()
        if phase == .live { phase = .reconnecting }
        closing = Task { await session.close() }
    }

    func cameBack() {
        guard away else { return }
        away = false
        attempt = 0
        connect()
    }

    private func connect() {
        guard let session, !closed, !away else { return }
        reconnect?.cancel()
        let grid = grid()
        reconnect = Task { [weak self, closing] in
            await closing?.value
            guard let unlock = self?.unlock, let reason = self?.words.unlock, await unlock.pass(reason) else {
                if !Task.isCancelled { self?.phase = .ended(.notUnlocked) }
                return
            }
            guard !Task.isCancelled else { return }
            do {
                try await session.open(cols: grid.cols, rows: grid.rows, theme: self?.theme ?? TerminalTheme.sideA.reported)
            } catch {
                guard let self, !self.closed else { return }
                if case .ended = self.phase { return }
                self.schedule()
            }
        }
    }

    /// Attaches again, and says so, when light turned to dark or back: a program that follows the terminal (Claude Code on
    /// "Auto") hears of it only then. Other changes are told the next time it attaches, and so is this one when attaching
    /// would ask for Face ID.
    @discardableResult func use(_ theme: TermTheme) -> Bool {
        let flipped = theme.appearance != self.theme.appearance
        self.theme = theme
        guard session != nil, flipped, phase == .live, unlock.held else { return false }
        connect()
        return true
    }

    /// Asks again after a refusal the person can fix (a cancelled unlock, a screen left open elsewhere).
    func retry() {
        guard case .ended(let end) = phase, end.canRetry, !closed else { return }
        phase = .attaching
        attempt = 0
        connect()
    }

    private func schedule() {
        phase = phase == .attaching ? .attaching : .reconnecting
        guard !away else { return }
        let delay = min(10, 0.5 * pow(2, Double(attempt)))
        attempt += 1
        reconnect = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func handle(_ event: TerminalSession.Event) {
        switch event {
        case .output(let data):
            pendingOutput.append(contentsOf: data)
            scheduleFlush()
        case .size(let cols, let rows, let owner):
            size = (cols, rows, owner)
            if phase != .live {
                phase = .live
                attempt = 0
                // An older computer says so only when the history is up; a newer one always says first.
                if scrolls() { settle() } else if copyMode { mode(false) }
            }
            sendWaiting()
        case .drained: sendWaiting()
        case .copyMode(let on): mode(on)
        case .pasteEnded: dropRest()
        case .notice(let text):
            notice = text
            if text == TerminalSession.restartNotice { dropBrokenPaste() }
        case .exit(_, let reason):
            phase = .ended(.exited(killed: reason == .killed))
        case .closed(let code):
            switch code {
            case 1000 where closed: break
            default:
                if let end = TerminalEnd(closeCode: code) {
                    // An exit already on screen keeps its own words; a refusal replaces them.
                    if end == .exited(killed: false), case .ended = phase { break }
                    phase = .ended(end)
                } else if case .ended = phase {} else { schedule() }
            }
        }
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(8))
            guard let self else { return }
            self.flushScheduled = false
            let bytes = self.pendingOutput
            self.pendingOutput = []
            self.output?(bytes[...])
        }
    }

    @discardableResult func send(_ bytes: Data) -> Bool {
        guard session != nil, !bytes.isEmpty else { return session == nil }
        if case .ended = phase { return false }
        // tmux itself is asking, so the history isn't in the way, and nobody typed it.
        if holdsKeys, let session, TermMouse.isAnswer(bytes) {
            Task { await session.input(bytes) }
            return true
        }
        let bytes = whole(bytes)
        guard waitingBytes + bytes.count <= Self.maxWaiting else {
            let size = Int64(bytes.count).formatted(.byteCount(style: .file))
            notice = "That's too long to paste here (\(size)). Attach it as a file in the chat."
            return false
        }
        add(bytes)
        if copyMode, holdsKeys { keysHeld += 1 }
        sendWaiting()
        return true
    }

    func send(_ bytes: [UInt8]) { send(Data(bytes)) }

    /// A paste between its marks, with Returns for line breaks. Until the first connection the terminal hasn't heard that the program
    /// takes one, and each line would press Return; tmux drops the marks for a program that doesn't. After a dropped line tmux has
    /// forgotten the start and would hand on a plain line feed as Control J.
    private func whole(_ bytes: Data) -> Data {
        let marked = bytes.starts(with: Self.pasteStart)
        guard marked || (phase == .attaching && bytes.count > 1 && bytes.contains(0x0D)) else { return bytes }
        var lines = Data(capacity: bytes.count)
        for byte in bytes where byte != 0x0A || lines.last != 0x0D { lines.append(byte == 0x0A ? 0x0D : byte) }
        return marked ? lines : Self.pasteStart + lines + Self.pasteEnd
    }

    private func add(_ bytes: Data) {
        let parts = TermFrame.inputs(bytes, from: 0).compactMap { if case .input(_, let part) = $0 { part } else { nil } }
        for (index, part) in parts.enumerated() {
            pieces += 1
            waiting.append(Piece(id: pieces, bytes: part, rest: index > 0))
        }
        waitingBytes += bytes.count
        if parts.count > 1 { watchPaste() }
    }

    /// Says so once a paste takes longer than half a second to arrive.
    private func watchPaste() {
        guard watch == nil, let session else { return }
        watch = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            while !Task.isCancelled {
                let unconfirmed = await session.unconfirmed
                guard let self else { return }
                let left = self.waiting.contains(where: \.rest) || unconfirmed > 0
                self.pasting = left && !self.holdsKeys
                guard left else { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            self?.watch = nil
        }
    }

    /// The connection was closed in the middle of a paste, and ended it there.
    private func dropRest() {
        // The piece on its way has yet to be taken off.
        let next = waiting.first?.rest == false ? 1 : 0
        let count = waiting.dropFirst(next).prefix(while: \.rest).count
        waitingBytes -= waiting[next..<(next + count)].reduce(0) { $0 + $1.bytes.count }
        waiting.removeSubrange(next..<(next + count))
    }

    /// Side A restarted and threw away what it hadn't confirmed. The rest of a paste would arrive as typing, each line break sending
    /// what's there, so it goes no further than its end mark.
    private func dropBrokenPaste() {
        guard midPaste else { return }
        let broken = waiting.prefix(while: \.rest)
        waiting.removeFirst(broken.count)
        waitingBytes -= broken.reduce(0) { $0 + $1.bytes.count }
        // The cut between two pieces can fall inside the mark.
        guard broken.suffix(2).reduce(Data(), { $0 + $1.bytes }).suffix(Self.pasteEnd.count) == Self.pasteEnd else { return }
        pieces += 1
        waiting.insert(Piece(id: pieces, bytes: Self.pasteEnd, rest: false), at: 0)
        waitingBytes += Self.pasteEnd.count
    }

    private func sendWaiting() {
        if sending { sendAgain = true }
        guard let session, !sending, phase == .live, !holdsKeys, !waiting.isEmpty else { return }
        sending = true
        Task { [weak self] in
            while let self, self.phase == .live, !self.holdsKeys, let next = self.waiting.first {
                // Not taken: kept until `.drained` (acks made room), or the next `ready` after a dropped socket's `.closed`.
                guard await session.input(next.bytes) else { break }
                guard self.waiting.first?.id == next.id else { continue }
                self.waiting.removeFirst()
                self.waitingBytes -= next.bytes.count
            }
            guard let self else { return }
            self.sending = false
            if self.sendAgain {
                self.sendAgain = false
                self.sendWaiting()
            }
        }
    }

    func resize(cols: Int, rows: Int) {
        guard let session else { return showDemo() }
        guard phase == .live else { return }
        Task { await session.resize(cols: cols, rows: rows) }
    }
}
