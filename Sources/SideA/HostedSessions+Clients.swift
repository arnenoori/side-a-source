import Foundation

extension HostedSessions {
    func allClients(_ target: [String] = []) async -> [(String, Client)] {
        let listed = await run(["list-clients"] + target + ["-F", "#{session_name}\t#{client_pid}\t#{client_tty}\t#{client_activity}\t#{client_flags}"])
        return listed.output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 5, let pid = pid_t(parts[1]) else { return nil }
            return (String(parts[0]), Client(pid: pid, tty: String(parts[2]), activity: Double(parts[3]) ?? 0, phone: parts[4].contains("ignore-size")))
        }.sorted { $0.1.activity > $1.1.activity }
    }
}
