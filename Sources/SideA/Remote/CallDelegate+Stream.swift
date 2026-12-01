import Foundation
import SideACore

/// The call's Claude delegate kept warm (docs/remote/call.md): one `claude -p --input-format stream-json` for the life of
/// a call, started as the call starts and fed one user message a decision, each answered by one `result` event. Measured
/// on 2.1.332, a decision on it takes as long as the model does, about 1 s, against 2.2–4.2 s for a process of its own.
/// The session goes in once, as the call starts, so a decision sends only what changed and the rest is read from the
/// prompt cache.
///
/// It runs as a one-off decision would: the launch's environment alone, an empty folder of its own, no tools, nothing
/// saved; and a first event that offers any tool or MCP server ends it. It is killed when the call ends and on any
/// failure; the next decision starts another, and one that exits before it ever answered leaves the rest of the call to a
/// process per decision. Its stdin is this app's: when the app quits or crashes, the process reads the end of it and exits.
final class ClaudeStream: @unchecked Sendable {
    private struct Turn {
        let id: Int
        /// Nil for the first message, which only gives the session.
        let ask: CallDelegateAsk?
        let context: LiveCall.Context
        let done: CheckedContinuation<Result<Data, CallDelegateFailure>, Never>?
    }

    /// What to do once the lock is let go: resuming a waiter or writing to the process never happens under it.
    private enum Effect {
        case resume(CheckedContinuation<Result<Data, CallDelegateFailure>, Never>, Result<Data, CallDelegateFailure>)
        case write(FileHandle, Data)
        case stop(Process, FileHandle?)
    }

    let launch: ClaudeCallDelegate.Launch
    let arguments: [String]
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    /// Bumped for each process, so what an old one says or does when it exits can't touch a newer one.
    private var generation = 0
    private var buffer = Data()
    private var waiting: [Turn] = []
    private var writing: Turn?
    /// What the running process has been told of the session; nil for a new one, which is told all of it.
    private var seen: LiveCall.Context?
    private var answered = false
    private var refused = false
    private var offered = false
    private var closed = false
    private var turns = 0

    init(launch: ClaudeCallDelegate.Launch, arguments: [String]) {
        self.launch = launch; self.arguments = arguments
    }

    /// False once streaming can't work on this Mac's `claude`: decisions run a process each instead.
    var usable: Bool { lock.withLock { !refused } }

    /// This `claude` offered tools or MCP servers despite the flags: it decides nothing more on this call, either way.
    var armed: Bool { lock.withLock { offered } }

    /// The pid of the running process, for tests.
    var pid: Int32? { lock.withLock { process?.processIdentifier } }

    /// Starts the process and gives it the session, while the call connects and the caller starts talking.
    func open(_ context: LiveCall.Context) {
        perform(lock.withLock { () -> [Effect] in
            guard !closed, !refused, process == nil, waiting.isEmpty, writing == nil else { return [] }
            turns += 1
            waiting.append(Turn(id: turns, ask: nil, context: context, done: nil))
            return start() + pump()
        })
    }

    /// One decision within `seconds`, the wait behind the session's first message included.
    func decide(_ ask: CallDelegateAsk, within seconds: Double) async throws(CallDelegateFailure) -> CallDecision {
        let id = lock.withLock { turns += 1; return turns }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.expire(id)
        }
        let result = await withCheckedContinuation { (done: CheckedContinuation<Result<Data, CallDelegateFailure>, Never>) in
            perform(lock.withLock { () -> [Effect] in
                if closed { return [.resume(done, .failure(.failed("call ended")))] }
                if refused { return [.resume(done, .failure(.failed("claude can't stream")))] }
                waiting.append(Turn(id: id, ask: ask, context: ask.context, done: done))
                return (process == nil ? start() : []) + pump()
            })
        }
        timer.cancel()
        let line: Data
        switch result {
        case .success(let data): line = data
        case .failure(let failure): throw failure
        }
        switch LiveCallDelegation.fromCLI(line) {
        case .success(let decision): return decision
        case .failure(let failure):
            // It answered something other than a decision: its next answer starts from a clean process.
            restart()
            switch failure {
            case .malformed: throw .malformed
            case .failed(let kind): throw .failed(kind)
            case .unreadable: throw .failed("unreadable result")
            }
        }
    }

    /// The call is over: whatever waits is told so, and the process goes.
    func close() {
        perform(lock.withLock { () -> [Effect] in
            closed = true
            let waiters = ([writing] + waiting).compactMap { $0?.done }.map { Effect.resume($0, .failure(.failed("call ended"))) }
            writing = nil
            waiting = []
            return waiters + detach()
        })
    }

    // MARK: Under the lock

    private func start() -> [Effect] {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("SideA-call-\(UUID().uuidString)", isDirectory: true)
        do { try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) } catch {
            return refuse("no folder to run in")
        }
        // A write after the process exits must fail with EPIPE instead of taking the app down.
        signal(SIGPIPE, SIG_IGN)
        generation += 1
        let mine = generation
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.binary)
        process.arguments = arguments
        process.environment = launch.env
        process.currentDirectoryURL = folder
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.received(data, from: mine)
        }
        process.terminationHandler = { [weak self] _ in
            try? FileManager.default.removeItem(at: folder)
            self?.ended(mine)
        }
        do { try process.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            try? files.removeItem(at: folder)
            return refuse("couldn't start claude")
        }
        self.process = process
        input = stdin.fileHandleForWriting
        buffer = Data()
        seen = nil
        answered = false
        return []
    }

    /// The next message, once the one before it is answered: one at a time, so each answer is the one asked for.
    private func pump() -> [Effect] {
        guard writing == nil, let input, !waiting.isEmpty else { return [] }
        let turn = waiting.removeFirst()
        let text = turn.ask.map { LiveCallDelegation.turn($0, since: seen) } ?? LiveCallDelegation.prime(turn.context)
        seen = turn.context
        writing = turn
        let message: CodexAppServer.JSON = .object(["type": .string("user"), "message": .object([
            "role": .string("user"), "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        ])])
        guard var line = try? JSONEncoder().encode(message) else { return [] }
        line.append(0x0A)
        return [.write(input, line)]
    }

    /// Lets the running process go, if there is one, and starts another for what still waits.
    private func detach() -> [Effect] {
        guard let process else { return [] }
        let effect = Effect.stop(process, input)
        self.process = nil
        input = nil
        generation += 1
        if let turn = writing {
            writing = nil
            waiting.insert(turn, at: 0)
        }
        return [effect] + (closed || waiting.isEmpty ? [] : start() + pump())
    }

    private func refuse(_ kind: String) -> [Effect] {
        refused = true
        let waiters = ([writing] + waiting).compactMap { $0?.done }.map { Effect.resume($0, .failure(.failed(kind))) }
        writing = nil
        waiting = []
        return waiters + detach()
    }

    // MARK: Events

    private func received(_ data: Data, from mine: Int) {
        perform(lock.withLock { () -> [Effect] in
            guard mine == generation else { return [] }
            buffer.append(data)
            var effects: [Effect] = []
            // A line can end this process (an init offering tools): what came after it is no one's.
            while mine == generation, let end = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<end])
                buffer.removeSubrange(buffer.startIndex...end)
                effects += event(line)
            }
            return effects
        })
    }

    private func event(_ line: Data) -> [Effect] {
        guard let event = try? JSONDecoder().decode(CodexAppServer.JSON.self, from: line) else { return [] }
        switch event["type"]?.string {
        case "system" where event["subtype"]?.string == "init":
            // The flags say no tools and no MCP servers; a CLI that offers one anyway isn't run at all.
            guard ((event["tools"]?.array ?? []) + (event["mcp_servers"]?.array ?? [])).isEmpty else {
                offered = true
                return refuse("claude offered tools")
            }
            return []
        case "result":
            answered = true
            let turn = writing
            writing = nil
            return (turn?.done.map { [Effect.resume($0, .success(line))] } ?? []) + pump()
        default:
            return []
        }
    }

    private func ended(_ mine: Int) {
        perform(lock.withLock { () -> [Effect] in
            guard mine == generation, process != nil else { return [] }
            // Exiting before it ever answered: this `claude` can't stream, so the call goes on a process per decision.
            if !answered { return refuse("claude exited") }
            process = nil
            input = nil
            generation += 1
            let lost = writing?.done.map { [Effect.resume($0, .failure(.failed("claude exited")))] } ?? []
            writing = nil
            return lost + (closed || waiting.isEmpty ? [] : start() + pump())
        })
    }

    /// A decision past its ceiling: still waiting, it just leaves; already with the process, the process goes with it,
    /// so its late answer can never be taken for the next one. So does one still on the session's first message, which
    /// has no ceiling of its own: stuck that long, it would hold up every decision after it.
    private func expire(_ id: Int) {
        perform(lock.withLock { () -> [Effect] in
            if let index = waiting.firstIndex(where: { $0.id == id }) {
                let turn = waiting.remove(at: index)
                let left = turn.done.map { [Effect.resume($0, .failure(.timedOut))] } ?? []
                guard let first = writing, first.ask == nil else { return left }
                return left + detach()
            }
            guard let turn = writing, turn.id == id else { return [] }
            writing = nil
            return (turn.done.map { [Effect.resume($0, .failure(.timedOut))] } ?? []) + detach()
        })
    }

    private func restart() { perform(lock.withLock { detach() }) }

    /// Not the global queue, which a stalled app can fill (`ProcessRunner.timers`): a `claude` that ignores SIGTERM is
    /// still killed then.
    private static let killer = DispatchQueue(label: "com.arnenoori.sidea.call.delegate.kill")

    private func perform(_ effects: [Effect]) {
        for effect in effects {
            switch effect {
            case .resume(let done, let result): done.resume(returning: result)
            case .write(let handle, let data):
                // A process that died meanwhile fails the write; its exit settles the turn.
                do { try handle.write(contentsOf: data) } catch { continue }
            case .stop(let process, let input):
                // The end of stdin is enough for a process between turns; the signals are for one that isn't.
                do { try input?.close() } catch { RemoteLog.shared("call delegate: stdin already closed") }
                guard process.isRunning else { continue }
                process.terminate()
                Self.killer.asyncAfter(deadline: .now() + 1) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }
}
