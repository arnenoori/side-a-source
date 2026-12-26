import Foundation

/// Checked right before a quit signal, since a pid from the listing may since belong to another process.
public enum ProcessCheck {
    #if canImport(Darwin)
    public static func startTime(_ pid: Int) -> Double? {
        guard pid > 0, pid <= Int(Int32.max) else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, Int32(pid)]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
    }
    #else
    /// The boot time plus the process's start in clock ticks after it: how `ps` works out `lstart`.
    public static func startTime(_ pid: Int) -> Double? {
        guard pid > 0, let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let name = stat.lastIndex(of: ")"),
              let kernel = try? String(contentsOfFile: "/proc/stat", encoding: .utf8),
              let boot = kernel.split(separator: "\n").first(where: { $0.hasPrefix("btime ") }).flatMap({ Double($0.dropFirst(6)) }) else { return nil }
        // What follows the name in parentheses starts at field 3; the start is field 22.
        let fields = stat[stat.index(after: name)...].split(separator: " ")
        guard fields.count > 19, let ticks = Double(fields[19]) else { return nil }
        return boot + ticks / Double(sysconf(Int32(_SC_CLK_TCK)))
    }
    #endif

    public static func alive(_ pid: Int) -> Bool { startTime(pid) != nil }

    /// `started` comes from ps, in whole seconds.
    public static func maySignal(pid: Int, started: Double?, own: Int = Int(getpid())) -> Bool {
        guard pid > 1, pid != own, let started, let now = startTime(pid) else { return false }
        return abs(now.rounded(.down) - started) <= 1
    }
}

/// How long a bridge run may take. A process can spend most of its time waiting for a CPU, so a limit
/// that suits a calm Mac stretches with the load instead of reading as a failure.
public enum BridgeDeadline {
    public static func seconds(_ base: Double, load: Double, cores: Int) -> Double {
        base * min(4, max(1, load / Double(max(cores, 1))))
    }

    public static func current(_ base: Double) -> Double {
        var load = [0.0]
        guard getloadavg(&load, 1) == 1 else { return base }
        return seconds(base, load: load[0], cores: sysconf(Int32(_SC_NPROCESSORS_ONLN)))
    }
}
