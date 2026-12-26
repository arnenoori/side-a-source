import SideACore
import Darwin
import Foundation
import Observation
import SideAProtocol

/// Phone messages for Claude sessions started in a terminal (opt-in). The bridge's `inbox on` adds SessionStart and
/// Stop hooks that wait in the background for `runtime/inbox/<pid>.json` and wake the session with it (island_hook's
/// `inbox`). The newest of a session's hooks writes its pid to `<pid>.watcher`; that it's alive, and the session's
/// child, is what makes a session reachable. Claude Code tells the model such text is not user input, so it reaches
/// Claude as a note and never counts as approval.
@MainActor @Observable
final class ClaudeInbox {
    static let pickup: Duration = .seconds(5)

    private(set) var installed = false
    @ObservationIgnored private weak var store: AccountStore?
    @ObservationIgnored private var unsent: [Int: String] = [:]


    init(store: AccountStore?) { self.store = store }

    private var folder: URL? { store?.root.appendingPathComponent("runtime/inbox") }

    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshedAt = Date.distantPast

    func refresh() async {
        if let refreshing { return await refreshing.value }
        guard Date().timeIntervalSince(refreshedAt) >= 5 else { return }
        let task = Task { await run("status") }
        refreshing = task
        await task.value
        refreshedAt = Date()
        refreshing = nil
    }

    func set(_ on: Bool) async {
        if let refreshing { await refreshing.value }
        await run(on ? "on" : "off")
        refreshedAt = Date()
    }

    private func run(_ state: String) async {
        guard let store, !store.isDemo else { return }
        do {
            let data = try await store.bridgeOutput(["inbox", state])
            installed = (try JSONDecoder().decode([String: Bool].self, from: data))["inbox"] == true
        } catch {
            if state != "status" { store.error = error.localizedDescription }
        }
    }

    #if DEBUG
    var staged: Set<Int>? { didSet { if staged != nil { installed = true } } }
    #endif

    func watching(_ live: LiveSession) -> Bool {
        #if DEBUG
        if let staged { return live.provider == .claude && live.hosted == nil && staged.contains(live.pid) }
        #endif
        guard live.provider == .claude, live.hosted == nil, let folder,
              let text = try? String(contentsOf: folder.appendingPathComponent("\(live.pid).watcher"), encoding: .utf8),
              let watcher = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), watcher > 0 else { return false }
        return Self.parent(of: watcher) == pid_t(live.pid)
    }

    /// Leaves the message for the session's hook. Within `pickup` the hook takes it; one still there then is taken
    /// back and flagged on the session, so the phone never believes a message that sat unread. False while the last one
    /// waits to be taken: written over, it would be lost and still count as delivered. `device` is the phone that sent it,
    /// nil for this Mac.
    func leave(_ text: String, to live: LiveSession, from device: String? = nil) -> Bool {
        #if DEBUG
        if staged != nil { return true }
        #endif
        guard let folder else { return false }
        let id = UUID().uuidString.lowercased()
        let url = folder.appendingPathComponent("\(live.pid).json")
        if let made = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date {
            // Older than `pickup`, it was left before Side A last quit, and would have been taken back.
            guard Date().timeIntervalSince(made) > Double(Self.pickup.components.seconds) else { return false }
            try? FileManager.default.removeItem(at: url)
        }
        let leftAt = Date().timeIntervalSince1970
        do {
            let data = try JSONSerialization.data(withJSONObject: ["text": text, "id": id])
            try PrivateFiles.writePrivate(data, to: url)
        } catch {
            return false
        }
        let pid = live.pid
        if unsent.removeValue(forKey: pid) != nil { store?.remote.events?.liveChanged() }
        Task { [weak self] in
            try? await Task.sleep(for: Self.pickup)
            guard let self else { return }
            let left = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if left?["id"] as? String == id {
                try? FileManager.default.removeItem(at: url)
                self.unsent[pid] = text
                RemoteLog.shared("inbox: no hook took a message for pid \(pid) within \(Self.pickup)")
                self.store?.remote.events?.liveChanged()
            } else if !Self.delivered(id, since: leftAt, in: folder, pid: pid) {
                self.unsent[pid] = text
                RemoteLog.shared("inbox: a message for pid \(pid) was taken, and no hook said it woke the session with it")
                self.store?.remote.events?.liveChanged()
            } else if Island.on {
                let title = device.map { "From \(self.store?.remote.devices.name($0) ?? "iPhone")" } ?? "Sent to \(live.title ?? "the session")"
                self.store?.island.show(.track, title, String(text.prefix(120)), pid: pid, cwd: live.cwd)
            }
        }
        return true
    }

    /// The hook that woke the session writes `<pid>.delivered` with the message's id. Naming a later one is as good: with
    /// one message waiting at a time, a later one was left only after this one was taken.
    private static func delivered(_ id: String, since leftAt: Double, in folder: URL, pid: Int) -> Bool {
        guard let data = FileManager.default.contents(atPath: folder.appendingPathComponent("\(pid).delivered").path),
              let marker = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return marker["id"] as? String == id || (marker["at"] as? Double ?? 0) > leftAt
    }

    func unsent(_ live: LiveSession) -> String? { unsent[live.pid] }

    func prune(_ live: [LiveSession]) {
        let pids = Set(live.map(\.pid))
        unsent = unsent.filter { pids.contains($0.key) }
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}
