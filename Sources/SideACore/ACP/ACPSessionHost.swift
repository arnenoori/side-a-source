import Foundation
import SideAProtocol

public struct ACPSessionReference: Codable, Equatable, Sendable {
    public let providerID: String
    public let cwd: String
    public let remoteSessionID: String

    public var key: SessionKey { "acp-\(providerID)-\(remoteSessionID)" }

    public init(providerID: String, cwd: String, remoteSessionID: String) {
        self.providerID = providerID
        self.cwd = cwd
        self.remoteSessionID = remoteSessionID
    }
}

public struct ACPTranscriptItem: Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case user, assistant, thought, tool }

    public let id: UUID
    public let kind: Kind
    public fileprivate(set) var text: String
    public fileprivate(set) var tool: [String: ACPJSON]?

    fileprivate init(kind: Kind, text: String, tool: [String: ACPJSON]? = nil) {
        id = UUID()
        self.kind = kind
        self.text = text
        self.tool = tool
    }
}

public struct ACPHostedSession: Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable {
        case active
        case ended(ACPDisconnect)
        case failed(ACPDisconnect)
    }

    public var id: SessionKey { reference.key }
    public let reference: ACPSessionReference
    public fileprivate(set) var state: State = .active
    public fileprivate(set) var models: ACPModelState?
    public fileprivate(set) var modes: ACPModeState?
    public fileprivate(set) var currentModelID: String?
    public fileprivate(set) var currentModeID: String?
    public fileprivate(set) var availableCommands: [ACPJSON] = []
    public fileprivate(set) var plan: [ACPJSON] = []

    public var abilities: Set<SessionAbility> {
        guard state == .active else { return [.transcript] }
        var result: Set<SessionAbility> = [.transcript, .followUp, .interrupt]
        if models?.availableModels.isEmpty == false { result.insert(.settingsModel) }
        if modes?.availableModes.isEmpty == false { result.insert(.settingsMode) }
        return result
    }
}

public struct ACPPendingPermission: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let sessionKey: SessionKey
    public let params: RequestPermissionParams
}

public enum ACPHostEvent: Sendable {
    case sessionChanged(SessionKey)
    case transcriptChanged(SessionKey)
    case permissionRequested(ACPPendingPermission)
    case permissionResolved(UUID)
}

public actor ACPSessionHost {
    public nonisolated let events: AsyncStream<ACPHostEvent>
    private let eventSink: AsyncStream<ACPHostEvent>.Continuation
    private var entries: [SessionKey: Entry] = [:]
    private var claimedClients: Set<ObjectIdentifier> = []
    private var loadingKeys: Set<SessionKey> = []
    private var permissions: [Pending] = []

    private struct Entry {
        var session: ACPHostedSession
        var transcript: [ACPTranscriptItem] = []
        var toolItems: [String: Int] = [:]
        var client: ACPSessionClient?
        var listener: Task<Void, Never>?
        var closing = false
    }

    private struct Pending {
        let permission: ACPPendingPermission
        let reply: @Sendable (RequestPermissionResult.Outcome) async throws -> Void
    }

    public init() { (events, eventSink) = AsyncStream.makeStream() }

    deinit {
        eventSink.finish()
        for entry in entries.values { entry.listener?.cancel() }
    }

    /// Each hosted session owns a fresh client and subprocess. Authenticate on that client before opening, if needed.
    public func open(providerID: String, cwd: String, client: ACPSessionClient, mcpServers: [ACPJSON] = []) async throws -> ACPHostedSession {
        try claim(client)
        do {
            let started = try await client.newSession(cwd: cwd, mcpServers: mcpServers)
            let reference = ACPSessionReference(providerID: providerID, cwd: cwd, remoteSessionID: started.sessionId)
            guard !loadingKeys.contains(reference.key) else { throw ACPLifecycleError.duplicateSession }
            return try install(reference, client: client, models: started.models, modes: started.modes)
        } catch {
            await abandon(client)
            throw error
        }
    }

    /// The caller can persist the reference and supply it to a fresh client after an app restart.
    public func load(_ reference: ACPSessionReference, client: ACPSessionClient, mcpServers: [ACPJSON] = []) async throws -> ACPHostedSession {
        try checkKey(reference)
        try claim(client)
        loadingKeys.insert(reference.key)
        defer { loadingKeys.remove(reference.key) }
        do {
            let loaded = try await client.loadSession(id: reference.remoteSessionID, cwd: reference.cwd, mcpServers: mcpServers)
            return try install(reference, client: client, models: loaded.models, modes: loaded.modes)
        } catch {
            await abandon(client)
            throw error
        }
    }

    public func session(_ key: SessionKey) -> ACPHostedSession? { entries[key]?.session }

    public func sessions() -> [ACPHostedSession] { entries.values.map(\.session).sorted { $0.id < $1.id } }

    public func transcript(for key: SessionKey) -> [ACPTranscriptItem] { entries[key]?.transcript ?? [] }

    public func pendingPermissions(for key: SessionKey? = nil) -> [ACPPendingPermission] {
        permissions.map(\.permission).filter { key == nil || $0.sessionKey == key }
    }

    public func resolvePermission(_ id: UUID, outcome: RequestPermissionResult.Outcome) async throws {
        guard let pending = permissions.first(where: { $0.permission.id == id }) else { throw ACPLifecycleError.permissionUnavailable }
        try await pending.reply(outcome)
        removePermission(id)
    }

    public func prompt(_ key: SessionKey, text: String) async throws -> SessionPromptResult {
        let entry = try activeEntry(key)
        return try await entry.client.prompt(sessionId: entry.reference.remoteSessionID, text: text)
    }

    public func cancel(_ key: SessionKey) async throws {
        let entry = try activeEntry(key)
        try await entry.client.cancel(sessionId: entry.reference.remoteSessionID)
    }

    public func setModel(_ key: SessionKey, modelId: String) async throws {
        let entry = try activeEntry(key)
        guard entries[key]?.session.abilities.contains(.settingsModel) == true else { throw ACPLifecycleError.unsupportedOperation }
        try await entry.client.setModel(sessionId: entry.reference.remoteSessionID, modelId: modelId)
        guard entries[key]?.client === entry.client else { return }
        entries[key]?.session.currentModelID = modelId
        eventSink.yield(.sessionChanged(key))
    }

    public func setMode(_ key: SessionKey, modeId: String) async throws {
        let entry = try activeEntry(key)
        guard entries[key]?.session.abilities.contains(.settingsMode) == true else { throw ACPLifecycleError.unsupportedOperation }
        try await entry.client.setMode(sessionId: entry.reference.remoteSessionID, modeId: modeId)
        guard entries[key]?.client === entry.client else { return }
        entries[key]?.session.currentModeID = modeId
        eventSink.yield(.sessionChanged(key))
    }

    public func end(_ key: SessionKey) async {
        guard let client = entries[key]?.client else { return }
        entries[key]?.closing = true
        let listener = entries[key]?.listener
        await client.close()
        await listener?.value
    }

    private func claim(_ client: ACPSessionClient) throws {
        guard claimedClients.insert(ObjectIdentifier(client)).inserted else { throw ACPLifecycleError.connectionInUse }
    }

    private func abandon(_ client: ACPSessionClient) async {
        await client.close()
        claimedClients.remove(ObjectIdentifier(client))
    }

    private func checkKey(_ reference: ACPSessionReference) throws {
        guard !reference.remoteSessionID.isEmpty else { throw ACPLifecycleError.invalidSessionID }
        if let entry = entries[reference.key], entry.client != nil || entry.session.reference != reference {
            throw ACPLifecycleError.duplicateSession
        }
        guard !loadingKeys.contains(reference.key) else { throw ACPLifecycleError.duplicateSession }
    }

    private func install(_ reference: ACPSessionReference, client: ACPSessionClient,
                         models: ACPModelState?, modes: ACPModeState?) throws -> ACPHostedSession {
        try Task.checkCancellation()
        if let entry = entries[reference.key], entry.client != nil || entry.session.reference != reference {
            throw ACPLifecycleError.duplicateSession
        }
        let key = reference.key
        let session = ACPHostedSession(reference: reference, models: models, modes: modes,
                                       currentModelID: models?.currentModelId, currentModeID: modes?.currentModeId)
        var entry = Entry(session: session, client: client)
        entry.listener = Task { [weak self, events = client.events] in
            for await event in events { await self?.receive(event, key: key) }
        }
        entries[key] = entry
        eventSink.yield(.sessionChanged(key))
        return session
    }

    private func activeEntry(_ key: SessionKey) throws -> (reference: ACPSessionReference, client: ACPSessionClient) {
        guard let entry = entries[key] else { throw ACPLifecycleError.unknownSession }
        guard !entry.closing, let client = entry.client else { throw ACPLifecycleError.closed }
        return (entry.session.reference, client)
    }

    private func receive(_ event: ACPEvent, key: SessionKey) async {
        guard let entry = entries[key] else { return }
        let id = entry.session.reference.remoteSessionID
        switch event {
        case .userPrompt(let sessionId, let text) where sessionId == id: append(.user, text: text, to: key, merge: false)
        case .update(let update) where update.sessionId == id: apply(update, to: key)
        case .permissionRequest(let request):
            guard request.params.sessionId == id, !entry.closing else {
                do { try await request.reply(.cancelled) }
                catch { /* The request may already have expired or disconnected. */ }
                return
            }
            let permission = ACPPendingPermission(id: request.id, sessionKey: key, params: request.params)
            permissions.append(Pending(permission: permission, reply: request.reply))
            eventSink.yield(.permissionRequested(permission))
        case .permissionResolved(let id): removePermission(id)
        case .disconnected(let reason):
            let ended = entry.closing || reason.exitStatus == 0
            entries[key]?.session.state = ended ? .ended(reason) : .failed(reason)
            if let client = entry.client { claimedClients.remove(ObjectIdentifier(client)) }
            entries[key]?.client = nil
            entries[key]?.listener = nil
            for pending in pendingPermissions(for: key) { removePermission(pending.id) }
            eventSink.yield(.sessionChanged(key))
        default: break
        }
    }

    private func removePermission(_ id: UUID) {
        guard let index = permissions.firstIndex(where: { $0.permission.id == id }) else { return }
        permissions.remove(at: index)
        eventSink.yield(.permissionResolved(id))
    }

    private func apply(_ event: SessionUpdate, to key: SessionKey) {
        switch event.kind {
        case .userMessageChunk: if let text = event.text { append(.user, text: text, to: key) }
        case .agentMessageChunk: if let text = event.text { append(.assistant, text: text, to: key) }
        case .agentThoughtChunk: if let text = event.text { append(.thought, text: text, to: key) }
        case .toolCall, .toolCallUpdate: updateTool(event.update, in: key)
        case .plan:
            entries[key]?.session.plan = event.update["entries"]?.array ?? []
            eventSink.yield(.sessionChanged(key))
        case .availableCommandsUpdate:
            entries[key]?.session.availableCommands = event.update["availableCommands"]?.array ?? []
            eventSink.yield(.sessionChanged(key))
        case .currentModeUpdate:
            entries[key]?.session.currentModeID = event.update["currentModeId"]?.string
            eventSink.yield(.sessionChanged(key))
        default: break
        }
    }

    private func append(_ kind: ACPTranscriptItem.Kind, text: String, to key: SessionKey, merge: Bool = true) {
        guard let last = entries[key]?.transcript.indices.last, merge, entries[key]?.transcript[last].kind == kind else {
            entries[key]?.transcript.append(ACPTranscriptItem(kind: kind, text: text))
            eventSink.yield(.transcriptChanged(key))
            return
        }
        entries[key]?.transcript[last].text += text
        eventSink.yield(.transcriptChanged(key))
    }

    private func updateTool(_ update: [String: ACPJSON], in key: SessionKey) {
        guard let id = update["toolCallId"]?.string else { return }
        if let index = entries[key]?.toolItems[id] {
            entries[key]?.transcript[index].tool?.merge(update) { _, current in current }
            if let title = update["title"]?.string { entries[key]?.transcript[index].text = title }
        } else if let index = entries[key]?.transcript.count {
            entries[key]?.toolItems[id] = index
            entries[key]?.transcript.append(ACPTranscriptItem(kind: .tool, text: update["title"]?.string ?? "", tool: update))
        }
        eventSink.yield(.transcriptChanged(key))
    }
}
