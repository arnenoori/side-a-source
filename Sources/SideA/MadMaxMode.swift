import AppKit
import Observation
import SideACore
import SideASessionKit

/// Mad Max on this Mac: every permission request accepted at once, except what its guards stop (SideACore/MadMax.swift).
/// Turned on here only, until Side A quits. It is not one of the settings Macs share, and a phone has no route to it.
@MainActor @Observable
final class MadMaxMode {
    private(set) var settings: MadMax
    private(set) var log = MadMaxLog()
    @ObservationIgnored private let files: MadMaxFiles
    @ObservationIgnored private let failed: (String) -> Void
    @ObservationIgnored private let observers = NotificationBag()
    /// Side A answers the hooks' socket. Without that the file would only cost each tool call a look at it.
    @ObservationIgnored private var listening = false
    /// The hooks check each call. Without that nothing is accepted either: a session that skips permissions would go unguarded.
    private(set) var guarding = false

    init(root: URL, failed: @escaping (String) -> Void) {
        files = MadMaxFiles(root: root)
        settings = files.read()
        self.failed = failed
    }

    func start(quits: NotificationCenter = .default) {
        listening = true
        let files = files
        observers.clear()
        observers.observe(NSApplication.willTerminateNotification, center: quits, queue: .main) { _ in files.close() }
        syncGate()
    }

    func update(_ change: (inout MadMax) -> Void) {
        var changed = settings
        change(&changed)
        guard changed != settings else { return }
        // Turning it on or off saves nothing, so off always works.
        var saved = changed
        saved.on = settings.on
        if saved != settings {
            do { try files.save(changed) } catch { return failed("Mad Max's guards couldn't be saved, so nothing changed: \(error.localizedDescription)") }
        }
        settings = changed
        syncGate()
    }

    private func syncGate() {
        guarding = false
        guard listening, settings.on else { return files.close() }
        do {
            try files.open()
            guarding = true
        } catch { failed("Mad Max's guards couldn't be turned on, so it accepts nothing until Side A opens again: \(error.localizedDescription)") }
    }

    /// The reply to the hook's look before a tool runs.
    func check(_ request: IslandRequest, session: String) -> Data {
        guard settings.on else { return MadMaxCheck.line(.accept) }
        let verdict = settings.verdict(for: request)
        if case .block(let hit) = verdict { log.add(request, session: session, blocked: hit) }
        return MadMaxCheck.line(verdict)
    }

    /// Mad Max's answer to a request, or nil to show it as ever.
    func answer(_ request: IslandRequest, session: String) -> IslandAnswer? {
        guard guarding, let (answer, hit) = settings.answer(to: request) else { return nil }
        log.add(request, session: session, blocked: hit)
        return answer
    }
}
