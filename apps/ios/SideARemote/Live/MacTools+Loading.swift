import Foundation
import SideAProtocol

extension MacTools {
    func loadOptions(force: Bool = false) async {
        if let optionsLoad {
            if let list = await optionsLoad.value { options = list; optionsFresh = true }
            return
        }
        guard !isDemo, can(.options), force || options == nil || !optionsFresh else { return }
        let task = Task { () -> OptionsList? in
            do {
                let client = try await client()
                return try await client.reaching { try await client.options() }
            } catch { return nil }
        }
        optionsLoad = task
        defer { optionsLoad = nil }
        if let list = await task.value { options = list; optionsFresh = true }
    }

    func loadModels(for session: RemoteSession) async {
        guard isLive, session.agent != .unknown else { return }
        let key = session.agent.rawValue + ":" + session.id
        if let task = modelLoads[key] {
            if let models = await task.value { sessionModels[session.id] = models; modelsAt[key] = .now }
            return
        }
        if let at = modelsAt[key], Date.now.timeIntervalSince(at) < 300 { return }
        let task = Task { () -> [ModelOption]? in
            do {
                let client = try await client()
                return try await client.reaching { try await client.models(session.agent, session: session.id) }.models
            } catch { return nil }
        }
        modelLoads[key] = task
        defer { modelLoads[key] = nil }
        if let models = await task.value {
            sessionModels[session.id] = models
            modelsAt[key] = .now
        }
    }
}
