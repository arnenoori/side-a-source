import Observation
import SideAProtocol

/// What a request a link named turned out to be, once its computer said.
enum RequestFate: Equatable {
    case open(RemoteRequest)
    /// Off its computer's list. `why`: it closed without anybody answering ("Session ended").
    case settled(why: String?)

    static func pill(_ why: String?) -> String { why ?? "Already answered" }
}

extension AppModel {
    /// Waits for the computer, however long it's away; nil once cancelled. Its list as this phone holds it isn't enough:
    /// a push can come before its event, and after a sleep the connection still reads live with the requests from before.
    func fate(of id: RequestID) async -> RequestFate? {
        for await now in Observations({ (request: self.requests.request(id), live: self.mac.state == .live) }) {
            if Task.isCancelled { return nil }
            if let request = now.request { return .open(request) }
            if now.live, case .closed(let why)? = await standing(of: id), requests.request(id) == nil { return .settled(why: why) }
        }
        return nil
    }

    /// nil when the computer went away before it could say: its return asks again.
    private func standing(of id: RequestID) async -> RequestsStore.Standing? {
        guard let check = requests.onCheck else { return .closed(why: nil) }
        while mac.state == .live, !Task.isCancelled {
            if let standing = try? await check(id) { return standing }
            try? await Task.sleep(for: .seconds(1))
        }
        return nil
    }
}
