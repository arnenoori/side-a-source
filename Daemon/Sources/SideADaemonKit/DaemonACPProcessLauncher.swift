import Foundation
import SideACore

/// ACP keeps its stdio open while sharing the daemon's descriptor and signal policy.
public enum DaemonACPProcessLauncher {
    public static func launch(_ config: ACPProcessLaunchConfig, stdio: ACPProcessStdio,
                              onExit: @escaping @Sendable (Int32) -> Void) throws -> ACPProcessControl {
        guard config.executable.isFileURL, config.workingDirectory?.isFileURL != false else { throw ACPLifecycleError.stdio(EINVAL) }
        let pid: pid_t
        do {
            pid = try Run.spawn(config.executable.path, config.arguments, environment: config.environment,
                                descriptors: [stdio.stdin.fileDescriptor, stdio.stdout.fileDescriptor, stdio.stderr.fileDescriptor],
                                cwd: config.workingDirectory?.path)
        } catch let error as POSIXError {
            throw ACPLifecycleError.stdio(error.code.rawValue)
        }
        let finished = Run.Finished()
        Run.reap(pid, finished: finished, onExit: onExit)
        return ACPProcessControl {
            finished.signal(pid, SIGTERM)
            Task {
                try await Task.sleep(for: Run.grace)
                finished.signal(pid, SIGKILL)
            }
        }
    }
}
