import Foundation
import SideACore

/// When live samples were started and which failed, kept in the samples' folder so neither a relaunch nor a crash resets
/// what they may spend: at most `LiveCall.liveSamplesAnHour` an hour and `liveSamplesADay` a day, and a voice that failed
/// rests for `liveSampleCoolDown` unless the user asks for it again. Wall-clock time, as it must outlast the process; a
/// clock set back can't empty it, and a file that can't be read counts as a spent hour, not as none.
@MainActor final class CallSampleLedger {
    private struct Kept: Codable {
        var starts: [Date] = []
        var failed: [String: Date] = [:]
    }

    private let file: URL?
    private var kept: Kept
    /// The file was there and couldn't be read: what it held is unknown, so the hour it is first asked in counts as spent.
    private var unread = false

    init(folder: URL?) {
        file = folder?.appendingPathComponent("live-samples.json")
        do { kept = try Self.read(file) ?? Kept() } catch {
            RemoteLog.shared("live sample ledger unreadable, counting this hour as spent: \(error.localizedDescription)")
            kept = Kept()
            unread = true
        }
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
        if unread {
            unread = false
            kept.starts = Array(repeating: now, count: LiveCall.liveSamplesAnHour)
            save()
        }
        // A date ahead of now is one the clock was set back past: it counts as now, never as not at all.
        kept.starts = kept.starts.map { min($0, now) }.filter { now.timeIntervalSince($0) < 86400 }
        kept.failed = kept.failed.mapValues { min($0, now) }.filter { now.timeIntervalSince($0.value) < LiveCall.liveSampleCoolDown }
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

    /// Nil when there is no ledger yet; one there that can't be read or decoded throws.
    private static func read(_ file: URL?) throws -> Kept? {
        guard let file else { return nil }
        let data: Data
        do { data = try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return nil }
        return try JSONDecoder().decode(Kept.self, from: data)
    }
}
