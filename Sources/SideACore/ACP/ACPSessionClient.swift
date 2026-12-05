import Foundation

public struct ACPPermissionRequest: Sendable, Identifiable {
    public let id: UUID
    public let params: RequestPermissionParams
    public let reply: @Sendable (RequestPermissionResult.Outcome) async throws -> Void
}

public enum ACPEvent: Sendable {
    case update(SessionUpdate)
    case userPrompt(sessionId: String, text: String)
    case permissionRequest(ACPPermissionRequest)
    case permissionResolved(UUID)
    case malformedMessage
    case disconnected(ACPDisconnect)
}

public actor ACPSessionClient {
    public nonisolated let events: AsyncStream<ACPEvent>
    private let eventSink: AsyncStream<ACPEvent>.Continuation
    private let transport: any ACPTransport
    private let requestTimeout: Duration
    private let permissionTimeout: Duration
    private var receiver: Task<Void, Never>?
    private var initialization: Task<InitializeResult, Error>?
    private var disconnect: ACPDisconnect?
    private var reachedClose = false
    private var nextID: Int64 = 0
    private var requests: [ACPRequestID: InFlight] = [:]
    private var permissions: [UUID: Permission] = [:]
    private var activePrompts: Set<String> = []
    private var cancellingPrompts: Set<String> = []

    private struct InFlight {
        let continuation: CheckedContinuation<ACPJSON, Error>
        let sender: Task<Void, Never>
        let promptSessionID: String?
        var timer: Task<Void, Never>?
    }

    private struct Permission {
        let requestID: ACPRequestID
        let params: RequestPermissionParams
        let timer: Task<Void, Never>
    }

    public init(transport: any ACPTransport, requestTimeout: Duration = .seconds(30), permissionTimeout: Duration = .seconds(120)) {
        self.transport = transport
        self.requestTimeout = requestTimeout
        self.permissionTimeout = permissionTimeout
        (events, eventSink) = AsyncStream.makeStream()
    }

    deinit {
        receiver?.cancel()
        eventSink.finish()
        let transport = transport
        Task { await transport.close() }
    }

    public func initialize() async throws -> InitializeResult {
        try checkConnected()
        if let initialization { return try await initialization.value }
        let task = Task {
            let result = try await call("initialize", InitializeParams(), as: InitializeResult.self)
            guard result.protocolVersion == ACPMessage.protocolVersion else { throw ACPLifecycleError.unsupportedVersion(result.protocolVersion) }
            return result
        }
        initialization = task
        do { return try await task.value }
        catch {
            initialization = nil
            throw error
        }
    }

    public func authenticate(methodId: String) async throws {
        _ = try await initialize()
        _ = try await request("authenticate", params: AuthenticateParams(methodId: methodId))
    }

    /// Settings uses a fresh client for a one-shot handshake.
    public func probe() async throws -> InitializeResult {
        do {
            let result = try await initialize()
            await close()
            return result
        } catch {
            await close()
            throw error
        }
    }

    public func newSession(cwd: String, mcpServers: [ACPJSON] = []) async throws -> SessionNewResult {
        _ = try await initialize()
        let result = try await call("session/new", SessionNewParams(cwd: cwd, mcpServers: mcpServers), as: SessionNewResult.self)
        guard !result.sessionId.isEmpty else { throw ACPLifecycleError.invalidSessionID }
        return result
    }

    public func loadSession(id: String, cwd: String, mcpServers: [ACPJSON] = []) async throws -> SessionLoadResult {
        let initialized = try await initialize()
        guard initialized.agentCapabilities?.loadSession == true else { throw ACPLifecycleError.unsupportedOperation }
        let response = try await request("session/load", params: SessionLoadParams(sessionId: id, cwd: cwd, mcpServers: mcpServers))
        return try Self.decode(SessionLoadResult.self, from: response == .null ? .object([:]) : response)
    }

    public func prompt(sessionId: String, text: String) async throws -> SessionPromptResult {
        _ = try await initialize()
        try Task.checkCancellation()
        guard activePrompts.insert(sessionId).inserted else { throw ACPLifecycleError.sessionBusy }
        defer {
            activePrompts.remove(sessionId)
            cancellingPrompts.remove(sessionId)
        }
        eventSink.yield(.userPrompt(sessionId: sessionId, text: text))
        do {
            let params = SessionPromptParams(sessionId: sessionId, text: text)
            let response = try await request("session/prompt", params: params, promptSessionID: sessionId)
            try Task.checkCancellation()
            return try Self.decode(SessionPromptResult.self, from: response)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    public func cancel(sessionId: String) async throws {
        try checkConnected()
        if let (id, request) = requests.first(where: { $0.value.promptSessionID == sessionId }) {
            guard cancellingPrompts.insert(sessionId).inserted else { return }
            // A task can be cancelled before its sender has reached the transport. Preserve wire order.
            await request.sender.value
            guard requests[id] != nil else { return }
            requests[id]?.timer = Task { [weak self, requestTimeout] in
                do { try await Task.sleep(for: requestTimeout) }
                catch { return }
                await self?.cancelTimedOut(id)
            }
        }
        let params = try Self.json(SessionCancelParams(sessionId: sessionId))
        try await transport.send(.notification(method: "session/cancel", params: params))
        let ids = permissions.keys.filter { permissions[$0]?.params.sessionId == sessionId }
        for id in ids { await cancelPermission(id) }
    }

    public func setModel(sessionId: String, modelId: String) async throws {
        _ = try await initialize()
        _ = try await request("session/set_model", params: SessionSetModelParams(sessionId: sessionId, modelId: modelId))
    }

    public func setMode(sessionId: String, modeId: String) async throws {
        _ = try await initialize()
        _ = try await request("session/set_mode", params: SessionSetModeParams(sessionId: sessionId, modeId: modeId))
    }

    public func close() async {
        reachedClose = true
        failRequests(with: ACPLifecycleError.closed)
        await transport.close()
        if let receiver { await receiver.value }
        else { didDisconnect(ACPDisconnect(exitStatus: nil)) }
    }

    private func cancelTimedOut(_ id: ACPRequestID) async {
        guard requests[id] != nil else { return }
        complete(id, with: .failure(ACPLifecycleError.timeout(method: "session/cancel")))
        // The old turn might still be running. A fresh connection is needed before admitting another.
        await close()
    }

    private func call<P: Encodable, R: Decodable>(_ method: String, _ params: P, as type: R.Type) async throws -> R {
        let response = try await request(method, params: params)
        return try Self.decode(type, from: response)
    }

    private func request<P: Encodable>(_ method: String, params: P, promptSessionID: String? = nil) async throws -> ACPJSON {
        try checkConnected()
        try Task.checkCancellation()
        startReceiving()
        nextID += 1
        let id = ACPRequestID.number(nextID)
        let message = ACPMessage.request(id: id, method: method, params: try Self.json(params))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let sender = Task {
                    do { try await transport.send(message) }
                    catch { complete(id, with: .failure(error)) }
                }
                let timer = promptSessionID == nil ? Task {
                    do { try await Task.sleep(for: requestTimeout) }
                    catch { return }
                    complete(id, with: .failure(ACPLifecycleError.timeout(method: method)))
                } : nil
                requests[id] = InFlight(continuation: continuation, sender: sender, promptSessionID: promptSessionID, timer: timer)
            }
        } onCancel: {
            Task { await self.cancelRequest(id) }
        }
    }

    private func cancelRequest(_ id: ACPRequestID) async {
        guard let request = requests[id] else { return }
        if let sessionId = request.promptSessionID {
            do { try await cancel(sessionId: sessionId) }
            catch { complete(id, with: .failure(error)) }
        } else {
            complete(id, with: .failure(CancellationError()))
        }
    }

    private func checkConnected() throws {
        if reachedClose { throw ACPLifecycleError.closed }
        if let disconnect { throw ACPLifecycleError.disconnected(disconnect) }
    }

    private func startReceiving() {
        guard receiver == nil else { return }
        receiver = Task { [weak self, transport] in
            for await event in transport.events {
                await self?.receive(event)
            }
            await self?.didDisconnect(ACPDisconnect(exitStatus: nil))
        }
    }

    private func receive(_ event: ACPTransportEvent) async {
        switch event {
        case .message(.response(let id, let result)): complete(id, with: result.mapError { $0 })
        case .message(.notification("session/update", let params)):
            if let update = try? Self.decode(SessionUpdate.self, from: params) { eventSink.yield(.update(update)) }
            else { eventSink.yield(.malformedMessage) }
        case .message(.request(let id, let method, let params)):
            await receiveRequest(id: id, method: method, params: params)
        case .malformedMessage: eventSink.yield(.malformedMessage)
        case .disconnected(let reason): didDisconnect(reason)
        case .message(.notification): break
        }
    }

    private func receiveRequest(id: ACPRequestID, method: String, params: ACPJSON?) async {
        guard method == "session/request_permission" else {
            await rejectRequest(id, code: -32601, message: "Method not implemented")
            return
        }
        guard let params = try? Self.decode(RequestPermissionParams.self, from: params),
              let toolID = params.toolCall["toolCallId"]?.string, !toolID.isEmpty, !params.sessionId.isEmpty,
              !params.options.isEmpty, Set(params.options.map(\.optionId)).count == params.options.count,
              params.options.allSatisfy({ !$0.optionId.isEmpty }) else {
            await rejectRequest(id, code: -32602, message: "Invalid permission request")
            return
        }
        guard !permissions.values.contains(where: { $0.requestID == id }) else { return }
        let token = UUID()
        let timer = Task { [weak self, permissionTimeout] in
            do { try await Task.sleep(for: permissionTimeout) }
            catch { return }
            await self?.cancelPermission(token)
        }
        permissions[token] = Permission(requestID: id, params: params, timer: timer)
        let request = ACPPermissionRequest(id: token, params: params) { [weak self] outcome in
            guard let self else { throw ACPLifecycleError.permissionUnavailable }
            try await self.reply(to: token, outcome: outcome)
        }
        if reachedClose || cancellingPrompts.contains(params.sessionId) { await cancelPermission(token) }
        else { eventSink.yield(.permissionRequest(request)) }
    }

    private func rejectRequest(_ id: ACPRequestID, code: Int, message: String) async {
        do { try await transport.send(.response(id: id, result: .failure(ACPRPCError(code: code, message: message)))) }
        catch { /* A closed transport will finish its event stream. */ }
    }

    private func reply(to token: UUID, outcome: RequestPermissionResult.Outcome) async throws {
        guard let permission = permissions[token] else { throw ACPLifecycleError.permissionUnavailable }
        if case .selected(let id) = outcome {
            guard !reachedClose, !cancellingPrompts.contains(permission.params.sessionId) else { throw ACPLifecycleError.permissionUnavailable }
            guard permission.params.options.contains(where: { $0.optionId == id }) else { throw ACPLifecycleError.invalidPermissionOption }
        }
        let value = try Self.json(RequestPermissionResult(outcome: outcome))
        permissions.removeValue(forKey: token)
        // The timer itself may be delivering this reply; cancel it after the write.
        defer { permission.timer.cancel() }
        eventSink.yield(.permissionResolved(token))
        let response = ACPMessage.response(id: permission.requestID, result: .success(value))
        let delivery = Task { try await transport.send(response) }
        try await delivery.value
    }

    private func cancelPermission(_ token: UUID) async {
        do { try await reply(to: token, outcome: .cancelled) }
        catch { /* A concurrent decision or disconnect already removed it. */ }
    }

    private func complete(_ id: ACPRequestID, with result: Result<ACPJSON, Error>) {
        guard let request = requests.removeValue(forKey: id) else { return }
        request.sender.cancel()
        request.timer?.cancel()
        request.continuation.resume(with: result)
    }

    private func failRequests(with error: any Error) {
        for id in Array(requests.keys) { complete(id, with: .failure(error)) }
    }

    private func didDisconnect(_ reason: ACPDisconnect) {
        guard disconnect == nil else { return }
        disconnect = reason
        failRequests(with: ACPLifecycleError.disconnected(reason))
        for (id, permission) in permissions {
            permission.timer.cancel()
            eventSink.yield(.permissionResolved(id))
        }
        permissions.removeAll()
        eventSink.yield(.disconnected(reason))
        eventSink.finish()
    }

    private static func json<P: Encodable>(_ payload: P) throws -> ACPJSON {
        try JSONDecoder().decode(ACPJSON.self, from: JSONEncoder().encode(payload))
    }

    private static func decode<R: Decodable>(_ type: R.Type, from json: ACPJSON?) throws -> R {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(json ?? .null))
    }
}
