import Foundation

/// One finished child process.
public struct ProcessResult: Sendable {
    public let status: Int32
    public let output: String
    public let errors: String
    public let timedOut: Bool
}

/// Runs programs without a shell. Arguments are never joined into a command line, and stdin is closed unless text is given
/// (a program that waits on a terminal prompt then fails at once instead of hanging the daemon).
///
/// This is `posix_spawn` and `waitpid` rather than Foundation's `Process`: on Linux, `Process` never noticed the exit of
/// `tmux new-session -d`, whose client forks its server, so the call waited for ever. Output goes to files, not pipes, for
/// the same reason: the server it leaves behind holds a pipe's write end open, and reading to end of file would wait for
/// the server instead of the program.
public enum Run {
    public static func process(_ executable: String, _ arguments: [String], environment: [String: String]? = nil, input: Data? = nil,
                               timeout: TimeInterval = 30) async -> ProcessResult {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidead-run-\(UUID().uuidString)")
        let outFile = folder.appendingPathComponent("out"), errFile = folder.appendingPathComponent("err")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return ProcessResult(status: 127, output: "", errors: "no room for the program's output: \(error)", timedOut: false)
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let outFD = open(outFile.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        let errFD = open(errFile.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        var pipeFDs: [Int32] = [-1, -1]
        if input != nil {
            _ = pipe(&pipeFDs)
            // The child gets the read end as its stdin; a copy of the write end would keep its stdin from ever ending.
            for descriptor in pipeFDs { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        }
        let nullFD = input == nil ? open("/dev/null", O_RDONLY | O_CLOEXEC) : -1
        defer { for descriptor in [outFD, errFD, nullFD] where descriptor >= 0 { close(descriptor) } }
        guard outFD >= 0, errFD >= 0 else { return ProcessResult(status: 127, output: "", errors: "no room for the program's output", timedOut: false) }

        let pid: pid_t
        do {
            pid = try spawn(executable, arguments, environment: environment, descriptors: [input == nil ? nullFD : pipeFDs[0], outFD, errFD])
        } catch {
            if input != nil { pipeFDs.forEach { close($0) } }
            return ProcessResult(status: 127, output: "", errors: "\(executable) couldn't start (\(error.localizedDescription))", timedOut: false)
        }
        if input != nil { close(pipeFDs[0]) }
        let finished = Finished()
        reap(pid, finished: finished) { finished.fire($0) }
        // The timer runs from the start: a program that never reads its input would otherwise hold the write, and the call, for good.
        let timer = Task {
            try await Task.sleep(for: .seconds(timeout))
            finished.timedOut()
            finished.signal(pid, SIGTERM)
            // One that ignores SIGTERM gets a few seconds, then SIGKILL.
            try await Task.sleep(for: Self.grace)
            finished.signal(pid, SIGKILL)
        }
        if let input { Self.feed(input, to: pipeFDs[1]) }
        let status = await finished.wait()
        timer.cancel()
        return ProcessResult(status: status, output: String(decoding: (try? Data(contentsOf: outFile)) ?? Data(), as: UTF8.self),
                             errors: String(decoding: (try? Data(contentsOf: errFile)) ?? Data(), as: UTF8.self), timedOut: finished.didTimeOut)
    }

    static func spawn(_ executable: String, _ arguments: [String], environment: [String: String]?,
                      descriptors: [Int32], cwd: String? = nil) throws -> pid_t {
        #if os(Linux)
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #else
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #endif
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        for (index, descriptor) in descriptors.enumerated() {
            try check(posix_spawn_file_actions_adddup2(&actions, descriptor, Int32(index)))
        }
        if let cwd {
            guard !cwd.contains("\0") else { throw POSIXError(.EINVAL) }
            #if os(macOS)
            if #available(macOS 26, *) {
                try check(posix_spawn_file_actions_addchdir(&actions, cwd))
            } else {
                try check(posix_spawn_file_actions_addchdir_np(&actions, cwd))
            }
            #else
            try check(posix_spawn_file_actions_addchdir_np(&actions, cwd))
            #endif
        }

        // Neither a tmux server nor an ACP agent may inherit a daemon listener.
        // Restore default signals so children can see SIGTERM and broken pipes.
        var defaults = sigset_t(), mask = sigset_t()
        sigfillset(&defaults)
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        #if os(Linux)
        try check(posix_spawn_file_actions_addclosefrom_np(&actions, 3))
        let flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        #else
        let flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        #endif
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        let settings = environment ?? ProcessInfo.processInfo.environment
        let args = [executable] + arguments
        let vars = settings.map { "\($0.key)=\($0.value)" }
        guard !(args + vars).contains(where: { $0.contains("\0") }) else { throw POSIXError(.EINVAL) }
        let argv = args.map { strdup($0) }, envp = vars.map { strdup($0) }
        defer { for pointer in argv + envp { free(pointer) } }
        guard (argv + envp).allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, argv + [nil], envp + [nil]))
        return pid
    }

    private static func check(_ code: Int32) throws {
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    }

    static func reap(_ pid: pid_t, finished: Finished, onExit: @escaping @Sendable (Int32) -> Void) {
        Thread {
            // Keep the PID reserved until the signal path has seen the exit.
            var info = siginfo_t()
            var observed: Int32
            repeat { observed = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) } while observed < 0 && errno == EINTR
            finished.exited()
            guard observed == 0 else { onExit(255); return }
            var status: Int32 = 0
            var waited: pid_t
            repeat { waited = waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
            guard waited == pid else { onExit(255); return }
            let signal = status & 0x7f
            onExit(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
        }.start()
    }

    /// How long a program that outlived its timeout has after SIGTERM before SIGKILL.
    static let grace = Duration.seconds(3)

    /// Writes `input` to the child's stdin on a thread of its own, so a child that doesn't read it holds only that thread.
    private static func feed(_ input: Data, to descriptor: Int32) {
        // A child that exits or is killed before reading it all fails the write with EPIPE, and the SIGPIPE that comes with it
        // must not end the daemon, or a test: Darwin sends it to the whole process unless the descriptor says not to; Linux
        // sends it to the writing thread, which blocks it and ends with it pending.
        #if canImport(Darwin)
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        #endif
        let writer = Thread {
            #if !canImport(Darwin)
            var pipeSignal = sigset_t()
            sigemptyset(&pipeSignal)
            sigaddset(&pipeSignal, SIGPIPE)
            pthread_sigmask(SIG_BLOCK, &pipeSignal, nil)
            #endif
            input.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = write(descriptor, base + offset, raw.count - offset)
                    if written < 0, errno == EINTR { continue }
                    if written <= 0 { break }
                    offset += written
                }
            }
            close(descriptor)
        }
        writer.start()
    }

    final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var status: Int32?
        private var late = false
        private var gone = false
        private var waiters: [CheckedContinuation<Int32, Never>] = []

        /// Sends `signal` while the program hasn't exited; after that its pid may be reaped and reused.
        func signal(_ pid: pid_t, _ signal: Int32) {
            lock.lock(); defer { lock.unlock() }
            if !gone { kill(pid, signal) }
        }

        func exited() { lock.lock(); gone = true; lock.unlock() }

        func fire(_ code: Int32) {
            lock.lock(); status = code; let pending = waiters; waiters = []; lock.unlock()
            for waiter in pending { waiter.resume(returning: code) }
        }

        func timedOut() { lock.lock(); late = true; lock.unlock() }
        var didTimeOut: Bool { lock.lock(); defer { lock.unlock() }; return late }

        func wait() async -> Int32 {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let status { lock.unlock(); continuation.resume(returning: status); return }
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    /// The first executable called `name` on `PATH` (and `extra`), or nil.
    public static func which(_ name: String, extra: [String] = [], environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if name.contains("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        let folders = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init) + extra
        return folders.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

extension Run {
    /// A process that runs: one a signal reaches, and not one that ended and waits to be reaped, which `kill(pid, 0)`
    /// cannot tell apart. tmux 3.4, the oldest Linux hosting supports, can leave a remain-on-exit pane's agent so until
    /// another of its children ends; the bridge reads it the same way (`hostos.exited`).
    public static func running(_ pid: Int) -> Bool { pid > 1 && (kill(pid_t(pid), 0) == 0 || errno == EPERM) && !exited(pid) }

    static func exited(_ pid: Int) -> Bool {
        #if os(Linux)
        // The name in parentheses may itself hold spaces and parentheses; the state follows the last one.
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let name = stat.lastIndex(of: ")") else { return false }
        return stat[stat.index(after: name)...].split(separator: " ").first.map { $0 == "Z" || $0 == "X" } ?? false
        #else
        return false
        #endif
    }
}

/// `read(2)`, named so it isn't taken for `FileHandle.read`.
private func systemRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    #if canImport(Darwin)
    Darwin.read(descriptor, buffer, count)
    #else
    Glibc.read(descriptor, buffer, count)
    #endif
}

extension FileHandle {
    /// What `read(2)` returns next, retrying when a signal interrupts it; empty at the end. Foundation's `availableData` treats
    /// EINTR as fatal on Linux, and a child's exit signals this process (it showed under amd64 emulation).
    func nextChunk(limit: Int = 65_536) -> Data {
        var buffer = [UInt8](repeating: 0, count: limit)
        while true {
            let descriptor = fileDescriptor
            let count = buffer.withUnsafeMutableBytes { systemRead(descriptor, $0.baseAddress, limit) }
            if count > 0 { return Data(buffer[0..<count]) }
            if count == 0 || errno != EINTR { return Data() }
        }
    }
}
