import Foundation
import Observation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// The OpenAI key on its way to the Mac, and the only place the phone holds it: in memory, never on disk. It stays while
/// setup is on screen, so a refused key can be corrected and one the Mac couldn't take yet goes once it can; it goes the
/// moment the Mac takes it, setup closes, or the app leaves the foreground.
@Observable
final class CallKeyEntry {
    nonisolated deinit {}

    enum Phase: Equatable {
        case editing, checking
        /// The Mac is out of reach: the key goes by itself once it is back.
        case waiting
    }

    /// What stopped the key, each with its own fix.
    enum Problem: Equatable {
        case notAKey
        case refused(CallKeyProblem)
        /// The Mac didn't answer in time; it had stopped checking by then, so its key is unchanged.
        case noAnswer
        case other(String)
    }

    var text = "" {
        didSet { if text != oldValue, phase == .editing { problem = nil } }
    }
    private(set) var phase = Phase.editing
    private(set) var problem: Problem?
    /// Counts keys the Mac took, for the success haptic.
    private(set) var accepted = 0
    /// Counts `left()`: an answer that arrives after it is about a key no longer here, and is not shown.
    @ObservationIgnored private var visits = 0

    init() {}

    #if DEBUG
    /// The demo's states, as they look partway through.
    init(text: String, phase: Phase, problem: Problem?) {
        self.text = text; self.phase = phase; self.problem = problem
    }
    #endif

    /// Pasted with the system's Paste button: trimmed, so a newline copied with it doesn't make it "not a key".
    func paste(_ pasted: String) {
        guard phase == .editing else { return }
        text = CallKey.cleaned(pasted) ?? pasted.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Continue. True once the Mac has the key.
    @discardableResult
    func send(to store: CallSetupStore, reachable: Bool) async -> Bool {
        guard phase != .checking else { return false }
        guard let key = CallKey.cleaned(text) else {
            problem = .notAKey
            return false
        }
        problem = nil
        guard reachable else {
            phase = .waiting
            return false
        }
        phase = .checking
        let visit = visits
        do {
            try await store.sendKey(key)
            text = ""
            phase = .editing
            accepted += 1
            return true
        } catch where visit != visits {
            phase = .editing
        } catch let failure as RemoteFailure {
            phase = .editing
            problem = CallKeyProblem(failure.error).map(Problem.refused) ?? .other(failure.error.message)
        } catch is CallSetupStore.NoAnswer {
            phase = .editing
            problem = .noAnswer
        } catch ToolError.cancelled {
            // Face ID cancelled: nothing went, and the key is still here to send.
            phase = .editing
        } catch where Self.unreachable(error) {
            phase = .waiting
        } catch {
            phase = .editing
            problem = .other(MacTools.message(error))
        }
        return false
    }

    /// The Mac is back: a key that was waiting for it goes now.
    @discardableResult
    func macBack(_ store: CallSetupStore) async -> Bool {
        guard phase == .waiting else { return false }
        phase = .editing
        return await send(to: store, reachable: true)
    }

    /// Setup closed, or the app left the foreground.
    func left() {
        visits += 1
        text = ""
        problem = nil
        if phase == .waiting { phase = .editing }
    }

    /// Not an answer from the Mac, and not the phone's own refusal: the way to it failed.
    static func unreachable(_ error: Error) -> Bool {
        !(error is RemoteFailure || error is ToolError || error is CancellationError || error is CallSetupStore.NoAnswer)
    }
}
