import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum ACPSystemProcess {
    static func spawn(_ config: ACPProcessLaunchConfig, stdio: ACPProcessStdio,
                      onExit: @escaping @Sendable (Int32) -> Void) throws -> ACPProcessControl {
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

        for (index, file) in [stdio.stdin, stdio.stdout, stdio.stderr].enumerated() {
            try check(posix_spawn_file_actions_adddup2(&actions, file.fileDescriptor, Int32(index)))
        }
        if let cwd = config.workingDirectory {
            guard cwd.isFileURL else { throw ACPLifecycleError.stdio(EINVAL) }
            #if os(macOS)
            if #available(macOS 26, *) {
                try check(posix_spawn_file_actions_addchdir(&actions, cwd.path))
            } else {
                try check(posix_spawn_file_actions_addchdir_np(&actions, cwd.path))
            }
            #else
            try check(posix_spawn_file_actions_addchdir_np(&actions, cwd.path))
            #endif
        }
        var defaults = sigset_t()
        var mask = sigset_t()
        sigfillset(&defaults)
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        #if canImport(Darwin)
        let flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        #else
        let flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        try check(posix_spawn_file_actions_addclosefrom_np(&actions, 3))
        #endif
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        guard config.executable.isFileURL else { throw ACPLifecycleError.stdio(EINVAL) }
        let environment = config.environment ?? ProcessInfo.processInfo.environment
        let executable = config.executable.path
        var pid: pid_t = 0
        try withCStringArray([executable] + config.arguments) { argv in
            try withCStringArray(environment.map { "\($0.key)=\($0.value)" }) { envp in
                try check(posix_spawn(&pid, executable, &actions, &attributes, argv, envp))
            }
        }
        let child = Child(pid: pid)
        Thread { onExit(child.reap()) }.start()
        return ACPProcessControl {
            child.signal(SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(2)) { child.signal(SIGKILL) }
        }
    }

    private static func check(_ code: Int32) throws {
        guard code == 0 else { throw ACPLifecycleError.stdio(code) }
    }

    private static func withCStringArray(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) throws -> Void) throws {
        guard !strings.contains(where: { $0.contains("\0") }) else { throw ACPLifecycleError.stdio(EINVAL) }
        let pointers = strings.map { strdup($0) }
        defer { for pointer in pointers { free(pointer) } }
        guard pointers.allSatisfy({ $0 != nil }) else { throw ACPLifecycleError.stdio(ENOMEM) }
        try body(pointers + [nil])
    }

    private final class Child: @unchecked Sendable {
        private let pid: pid_t
        private let lock = NSLock()
        private var exited = false

        init(pid: pid_t) { self.pid = pid }

        func signal(_ signal: Int32) {
            lock.withLock {
                if !exited { _ = kill(pid, signal) }
            }
        }

        func reap() -> Int32 {
            // WNOWAIT keeps the PID reserved until the signal path sees the exit.
            var info = siginfo_t()
            var observed: Int32
            repeat { observed = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) } while observed == -1 && errno == EINTR
            lock.withLock { exited = true }
            guard observed == 0 else { return 255 }
            var status: Int32 = 0
            var waited: pid_t
            repeat { waited = waitpid(pid, &status, 0) } while waited == -1 && errno == EINTR
            guard waited == pid else { return 255 }
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : 128 + signal
        }
    }
}
