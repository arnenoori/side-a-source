import Foundation
import SideACore

/// When live samples were started and which failed, kept in the samples' folder so neither a relaunch nor a crash resets
/// what they may spend: at most `LiveCall.liveSamplesAnHour` an hour and `liveSamplesADay` a day, and a voice that failed
/// rests for `liveSampleCoolDown` unless the user asks for it again. Wall-clock time, as it must outlast the process.
@MainActor final class CallSampleLedger {
    private struct Kept: Codable {
        var starts: [Date] = []
        var failed: [String: Date] = [:]
    }

    private let file: URL?
    private var kept: Kept

    init(folder: URL?) {
        file = folder?.appendingPathComponent("live-samples.json")
        kept = Self.read(file) ?? Kept()
    }

    enum Refusal: Equatable { case hour, day, resting }

    /// Why a live sample may not start now, if anything; `retry` is the user asking again, which a resting voice allows.
    func refusal(_ voice: String, at now: Date, retry: Bool) -> Refusal? {
        prune(now)
        if !retry, let failed = kept.failed[voice], now.timeIntervalSince(failed) < LiveCall.liveSampleCoolDown { return .resting }
        if kept.starts.count { now.timeIntervalSince($0) < 3600 } >= LiveCall.liveSamplesAnHour { return .hour }
        if kept.starts.count >= LiveCall.liveSamplesADay { return .day }
        return nil
    }

    func started(at now: Date) {
        kept.starts.append(now)
        save()
    }

    func ended(_ voice: String, failed: Bool, at now: Date) {
        kept.failed[voice] = failed ? now : nil
        save()
    }

    private func prune(_ now: Date) {
        kept.starts.removeAll { now.timeIntervalSince($0) >= 86400 || $0 > now.addingTimeInterval(60) }
        kept.failed = kept.failed.filter { now.timeIntervalSince($0.value) < LiveCall.liveSampleCoolDown }
    }

    private func save() {
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(kept).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            RemoteLog.shared("live sample ledger not kept: \(error.localizedDescription)")
        }
    }

    private static func read(_ file: URL?) -> Kept? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        do { return try JSONDecoder().decode(Kept.self, from: data) } catch {
            RemoteLog.shared("live sample ledger unreadable, starting afresh: \(error.localizedDescription)")
            return nil
        }
    }
}
