import AVFoundation
import Foundation
import SideAProtocol

/// What the audio line reports: the phone talks to the voice model directly, and only it hears who is speaking.
enum CallTransportEvent: Hashable, Sendable {
    case connecting
    case connected
    case levels(CallLevels)
    case caption(CallCaption)
    case ended(CallEnd)
}

/// The phone's end of the audio. It makes the offer, which `exchange` trades through the host for the answer, and
/// owns the microphone and plays the call for its length; where the sound goes is the system's route picker's.
protocol CallTransport: AnyObject {
    var events: AsyncStream<CallTransportEvent> { get }
    func start(exchange: @escaping @MainActor (_ offer: String) async throws -> String) async throws
    func setMuted(_ muted: Bool)
    func end() async
}

/// The host that runs the call: it holds the key, opens the call with the phone's offer, proposes what to tell the agent
/// and says where each proposal stands (`CallUpdate`, the wire's own).
protocol CallHost: AnyObject {
    var updates: AsyncStream<CallUpdate> { get }
    func exchange(_ offer: String) async throws -> String
    /// It can take a hands-free grant (`call.handsFree`); one that can't is never asked for it.
    var takesHandsFree: Bool { get }
    /// The start, asking for the hands-free grant with this Face ID reason when it isn't nil (`CallStart.handsFree`).
    func exchange(_ offer: String, handsFree reason: String?) async throws -> CallAnswer
    /// The grant ends: every instruction from now on waits for Face ID.
    func stopHandsFree()
    /// Send went through the reply path as `turn` (nil when its bubble couldn't be found): once the reply settles the host
    /// hears what it became, so the voice's tool result is true.
    func sent(_ proposal: CallProposal, turn: String?)
    func discarded(_ proposal: CallProposal)
    /// Take Back removed the reply it went as before the agent read it.
    func withdrawn(_ proposal: CallProposal)
    func hangUp() async
    /// Whether a reply of this phone's that failed may go again from the call's card, and the host hear it went after all.
    var takesRetry: Bool { get }
}

/// The host's answer to the offer, and whether it took the hands-free grant.
struct CallAnswer: Hashable, Sendable {
    let sdp: String
    var handsFree = false
}

extension CallHost {
    /// A host that takes no grant.
    var takesHandsFree: Bool { false }
    func exchange(_ offer: String, handsFree reason: String?) async throws -> CallAnswer { CallAnswer(sdp: try await exchange(offer)) }
    func stopHandsFree() {}
}

struct CallLine {
    let transport: any CallTransport
    let host: any CallHost
}

enum CallMicrophone {
    /// Asked as a live call starts, never for the demo, whose call records nothing.
    static func allowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: true
        case .undetermined: await AVAudioApplication.requestRecordPermission()
        default: false
        }
    }
}

/// One recorder at a time. A call holds the microphone for its whole length, so dictation waits for it to end, and a
/// call doesn't start over a recording.
@Observable
final class Microphone {
    nonisolated deinit {}

    static let shared = Microphone()

    enum Use: Hashable { case dictation, call }

    private(set) var use: Use?
    @ObservationIgnored private weak var owner: AnyObject?

    /// A holder freed without letting go holds nothing.
    var current: Use? { owner == nil ? nil : use }

    /// One call takes over from another, which `Calls` is ending.
    func take(_ use: Use, for owner: AnyObject) -> Bool {
        if let current, current != use || (use == .dictation && self.owner !== owner) { return false }
        self.use = use
        self.owner = owner
        return true
    }

    func release(_ owner: AnyObject) {
        guard self.owner === owner else { return }
        use = nil
        self.owner = nil
    }
}
