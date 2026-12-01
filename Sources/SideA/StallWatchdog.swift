import Foundation
import os
import SideAProtocol

/// Notices when the main thread, or a pool that work runs on, stops taking work. At `threshold`, a line in Console,
/// which `perf-summary.py` counts; at `reportAfter`, one line in remote.log and one `sample` of the app into the logs
/// folder, once a stall, so a hang that outlasts anyone watching still leaves its stacks behind; and a line when it runs
/// again. `RemoteServer` asks `stall()`, so a phone hears `busy` instead of waiting. It never ends or restarts the app.
final class StallWatchdog: @unchecked Sendable {
    static let shared = StallWatchdog()
    /// Past this a moment is a stall: two days of an owner's Mac under load had one.
    static let threshold: Duration = .seconds(2)

    struct Probe: Sendable {
        let name: String
        /// What a phone is told is stuck; nil for a pool no route waits on.
        let part: Stall.Part?
        /// Runs the closure on what it measures.
        let send: @Sendable (_ ran: @escaping @Sendable () -> Void) -> Void

        static let main = Probe(name: "main thread", part: .main) { ran in
            // The main queue itself is what's measured, so not a main-actor task.
            // swiftlint:disable:next dispatch_main_async_in_ui
            DispatchQueue.main.async(execute: ran)
        }
        static let tasks = Probe(name: "task pool", part: .tasks) { ran in Task.detached { ran() } }
        /// No route waits on it, but once its threads were all blocked on pipes, and with them every subprocess timeout
        /// in the app, hours before the main thread stopped.
        static let dispatch = Probe(name: "dispatch pool", part: nil) { ran in DispatchQueue.global().async(execute: ran) }
    }

    private struct Slot {
        var sent: SuspendingClock.Instant?
        var during: [String] = []
        var noted = false
        var reported = false
    }

    private let queue = DispatchQueue(label: "com.arnenoori.sidea.stalls", qos: .utility)
    private let probes: [Probe]
    private let reportAfter: Duration
    private let report: @Sendable (String) -> Void
    // Suspending, as in `Perf.timed`: a probe out while the Mac sleeps is no stall.
    private let slots: OSAllocatedUnfairLock<[Slot]>
    private let answered = OSAllocatedUnfairLock(initialState: 0)
    // Confined to `queue`.
    private var timer: DispatchSourceTimer?
    private var sampler: HangSampler?

    init(probes: [Probe] = [.main, .tasks, .dispatch], reportAfter: Duration = .seconds(10),
         report: @escaping @Sendable (String) -> Void = { RemoteLog.shared($0) }) {
        self.probes = probes; self.reportAfter = reportAfter; self.report = report
        slots = OSAllocatedUnfairLock(initialState: Array(repeating: Slot(), count: probes.count))
    }

    /// Probes that have come back, so a test knows the watchdog has been looking.
    var answers: Int { answered.withLock { $0 } }

    /// `sampler` nil: no `sample` runs, as in the demo, which writes nothing outside its own folder.
    func start(sampler: HangSampler? = nil) {
        queue.async { [self] in
            guard timer == nil else { return }
            self.sampler = sampler
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel(); timer = nil
            slots.withLock { $0 = Array(repeating: Slot(), count: probes.count) }
        }
    }

    /// The longest something a route waits on has gone without running, once that is `threshold` or more; nil while
    /// everything runs, and before `start`.
    func stall(now: SuspendingClock.Instant = .now) -> Stall? {
        let ages = slots.withLock { slots in
            zip(probes, slots).compactMap { probe, slot -> (Stall.Part, Duration)? in
                guard let part = probe.part, let sent = slot.sent else { return nil }
                return (part, sent.duration(to: now))
            }
        }
        guard let worst = ages.filter({ $0.1 >= Self.threshold }).max(by: { $0.1 < $1.1 }) else { return nil }
        return Stall(what: worst.0, seconds: Int(worst.1.components.seconds))
    }

    private func tick() {
        let now = SuspendingClock.now
        let during = Perf.inFlight
        for (index, probe) in probes.enumerated() {
            let (send, note, due, began) = slots.withLock { slots -> (Bool, Bool, Bool, [String]) in
                guard let sent = slots[index].sent else {
                    slots[index] = Slot(sent: now, during: during)
                    return (true, false, false, [])
                }
                let age = sent.duration(to: now)
                let note = !slots[index].noted && age >= Self.threshold
                let due = !slots[index].reported && age >= reportAfter
                slots[index].noted = slots[index].noted || note
                slots[index].reported = slots[index].reported || due
                return (false, note, due, slots[index].during)
            }
            if send {
                probe.send { [weak self] in self?.ran(index) }
                continue
            }
            let what = Self.what(began + during)
            if note { Perf.log.error("stall: \(probe.name, privacy: .public) blocked for 2 s and counting, during \(what, privacy: .public)") }
            if due { reportStall(probe, during: what) }
        }
    }

    private func reportStall(_ probe: Probe, during what: String) {
        report("stall: the \(probe.name) hasn't run for \(Self.spoken(reportAfter)), during \(what)")
        sampler?.sample(probe.name.replacingOccurrences(of: " ", with: "-"), on: queue, done: report)
    }

    /// Where the probe ran: kept short, as on the main thread it is the only work the watchdog adds.
    private func ran(_ index: Int) {
        let now = SuspendingClock.now
        let slot = slots.withLock { slots in
            defer { slots[index] = Slot() }
            return slots[index]
        }
        answered.withLock { $0 += 1 }
        guard let sent = slot.sent else { return }
        let blocked = sent.duration(to: now)
        guard blocked >= Self.threshold else { return }
        queue.async { [self] in
            let name = probes[index].name, what = Self.what(slot.during + Perf.inFlight)
            Perf.log.error("stall: \(name, privacy: .public) blocked \(Perf.milliseconds(blocked), privacy: .public) ms, during \(what, privacy: .public)")
            if slot.reported { report("stall: the \(name) ran again after \(Self.spoken(blocked))") }
        }
    }

    private static func what(_ names: [String]) -> String {
        names.isEmpty ? "nothing measured" : Set(names).sorted().joined(separator: ", ")
    }

    static func spoken(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        if seconds < 120 { return "\(seconds) s" }
        if seconds < 7_200 { return "\(seconds / 60) min" }
        return "\(seconds / 3_600) h \(seconds % 3_600 / 60) min"
    }
}

/// One `/usr/bin/sample` of this process into the logs folder for a stall that outlasted `reportAfter`: what each thread
/// was running, nothing of the app's data. At most one an hour for each kind of stall, the newest three kept, each cut
/// to 2 MB, and a run still going after a minute is stopped.
final class HangSampler: @unchecked Sendable {
    static let kept = 3
    static let limit = 2 << 20
    static let every: TimeInterval = 3_600
    static let deadline: TimeInterval = 60

    let folder: URL
    private let tool: String
    private let arguments: @Sendable (_ file: URL) -> [String]
    // Confined to the watchdog's queue.
    private var last: [String: Date] = [:]
    private let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }()

    /// `tool` and `arguments` are for tests; the app samples itself for one second.
    init(folder: URL, tool: String = "/usr/bin/sample", arguments: @escaping @Sendable (_ file: URL) -> [String] = { sampling(getpid(), into: $0) }) {
        self.folder = folder; self.tool = tool; self.arguments = arguments
    }

    static func sampling(_ pid: pid_t, into file: URL) -> [String] { ["\(pid)", "1", "-mayDie", "-file", file.path] }

    /// On `queue`, which `done` is called on with what to log.
    func sample(_ kind: String, on queue: DispatchQueue, done: @escaping @Sendable (String) -> Void) {
        let now = Date()
        if let last = last[kind], now.timeIntervalSince(last) < Self.every { return done("stall: not sampled, one was taken within the hour") }
        let file = folder.appendingPathComponent("hang-\(stamp.string(from: now))-\(kind).txt")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments(file)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [self] finished in
            let status = finished.terminationStatus
            queue.async { [self] in
                let kept = keep(file)
                prune()
                done(kept ? "stall: sampled into \(file.lastPathComponent)" : "stall: sample ended (\(status)) and wrote nothing")
            }
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try process.run()
        } catch {
            return done("stall: couldn't sample: \(error.localizedDescription)")
        }
        // Only a run that started takes the hour: one that couldn't leaves the next stall its sample.
        last[kind] = now
        queue.asyncAfter(deadline: .now() + Self.deadline) { if process.isRunning { process.terminate() } }
    }

    /// Owner-only, like remote.log, and no longer than `limit`.
    private func keep(_ file: URL) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int else { return false }
        chmod(file.path, 0o600)
        if size > Self.limit {
            do {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(Self.limit))
            } catch {
                RemoteLog.shared("stall: couldn't shorten \(file.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return true
    }

    private func prune() {
        let manager = FileManager.default
        let names = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix("hang-") && $0.hasSuffix(".txt") }.sorted()
        for name in names.dropLast(Self.kept) { try? manager.removeItem(at: folder.appendingPathComponent(name)) }
    }
}
