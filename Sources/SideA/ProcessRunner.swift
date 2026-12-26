import Foundation

/// Runs a program to its end without holding a Swift concurrency thread for it. Stdout and stderr drain at the same
/// time, so a child that fills one pipe while the other is read never stalls; stdin is `input` or the null device.
/// A run past `timeout` gets SIGTERM, and SIGKILL a second later if that didn't end it; a second after that the
/// caller has its answer even if something the child started still holds a pipe open. With `cancels`, cancelling the
/// calling task ends the run the same way.
enum ProcessRunner {
    struct Result: Sendable {
        var status: Int32 = -1
        var output = Data()
        var errors = Data()
        var elapsed: TimeInterval = 0
        var timedOut = false
        /// Ended by a signal, its own or this runner's; `status` is then the signal's number.
        var signaled = false
        /// Why it couldn't start; nothing ran.
        var launchError: (any Error)?
    }

    /// `environment` overrides and `removing` drops keys of this app's environment, which the child otherwise gets
    /// whole. `group` signals the child's process group on timeout, for a child that leads one. `directory` is where it
    /// runs; this app's own working folder otherwise.
    static func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:], removing: [String] = [],
                    input: Data? = nil, timeout: TimeInterval?, priority: QualityOfService = .default, group: Bool = false,
                    directory: URL? = nil, cancels: Bool = false) async -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        process.qualityOfService = priority
        if !environment.isEmpty || !removing.isEmpty {
            var merged = ProcessInfo.processInfo.environment
            for key in removing { merged.removeValue(forKey: key) }
            merged.merge(environment) { $1 }
            process.environment = merged
        }
        let output = Pipe(), errors = Pipe(), stdin = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        let run = Run()
        return await withTaskCancellationHandler {
            await wait(for: process, run, output: output, errors: errors, stdin: stdin, input: input, timeout: timeout, group: group, cancels: cancels)
        } onCancel: {
            // One that hasn't started is ended by `wait`, once it has.
            if cancels { timers.async { if process.isRunning { end(process, run, group: group) } } }
        }
    }

    private static func wait(for process: Process, _ run: Run, output: Pipe, errors: Pipe, stdin: Pipe, input: Data?, timeout: TimeInterval?,
                             group: Bool, cancels: Bool) async -> Result {
        await withCheckedContinuation { continuation in
            run.continuation = continuation
            process.terminationHandler = { finished in
                run.finish { $0.result.status = finished.terminationStatus; $0.result.signaled = finished.terminationReason == .uncaughtSignal }
            }
            do { try process.run() } catch {
                process.terminationHandler = nil
                return continuation.resume(returning: Result(launchError: error))
            }
            onItsOwnThread { let data = output.fileHandleForReading.readDataToEndOfFile(); run.finish { $0.result.output = data } }
            onItsOwnThread { let data = errors.fileHandleForReading.readDataToEndOfFile(); run.finish { $0.result.errors = data } }
            if let input {
                // A child that exits without reading must not take this app down with SIGPIPE.
                signal(SIGPIPE, SIG_IGN)
                onItsOwnThread {
                    try? stdin.fileHandleForWriting.write(contentsOf: input)
                    try? stdin.fileHandleForWriting.close()
                }
            }
            if let timeout {
                timers.asyncAfter(deadline: .now() + timeout) {
                    guard run.waiting else { return }
                    run.finish(counts: false) { $0.result.timedOut = true }
                    end(process, run, group: group)
                }
            }
            if cancels, Task.isCancelled { timers.async { end(process, run, group: group) } }
        }
    }

    /// On `timers`: SIGTERM, then what doesn't take it as an answer, and the caller's answer in two seconds at most.
    private static func end(_ process: Process, _ run: Run, group: Bool) {
        guard run.waiting else { return }
        // Exited, but something it started still holds a pipe open: the caller doesn't wait for that.
        guard process.isRunning else { return run.abandon() }
        stop(process, group: group, signal: SIGTERM)
        timers.asyncAfter(deadline: .now() + 1) {
            stop(process, group: group, signal: SIGKILL)
            timers.asyncAfter(deadline: .now() + 1) { run.abandon() }
        }
    }

    /// A pipe blocks its thread for as long as the child keeps it open, which for a `tmux wait-for` is seconds. On the
    /// global queue each one holds a thread of a pool of a few dozen, and with enough at once none is left for the
    /// timeouts that would end them: every run waits for ever.
    private static func onItsOwnThread(_ work: @escaping @Sendable () -> Void) { Thread.detachNewThread(work) }

    /// Not the global queue either: whatever else in the app fills that pool, a timeout still fires. The work here is a
    /// flag and a signal, so one serial queue serves every run.
    private static let timers = DispatchQueue(label: "com.arnenoori.sidea.process.timeouts")

    /// Only while the process is unreaped, so its pid, and the group it leads, are still this run's.
    private static func stop(_ process: Process, group: Bool, signal: Int32) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        if group { kill(-pid, signal) }
        kill(pid, signal)
    }

    private final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private let started = Date()
        private var pending = 3
        var result = Result()
        var continuation: CheckedContinuation<Result, Never>?

        func finish(counts: Bool = true, _ update: (Run) -> Void) {
            lock.lock()
            update(self)
            if counts { pending -= 1 }
            let done = counts && pending == 0
            var result = self.result
            result.elapsed = Date().timeIntervalSince(started)
            let continuation = done ? self.continuation : nil
            if done { self.continuation = nil }
            lock.unlock()
            continuation?.resume(returning: result)
        }

        var waiting: Bool { lock.lock(); defer { lock.unlock() }; return continuation != nil }

        /// Returns what there is so far, once.
        func abandon() {
            lock.lock()
            var result = self.result
            result.elapsed = Date().timeIntervalSince(started)
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: result)
        }
    }
}
