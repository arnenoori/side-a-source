import Foundation
import SideAProtocol

public typealias ACPJSON = CodexAppServer.JSON

public enum ACPRequestID: Codable, Hashable, Sendable {
    case number(Int64)
    case string(String)

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let number = try? value.decode(Int64.self) { self = .number(number) }
        else { self = .string(try value.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        }
    }
}

public struct ACPRPCError: Codable, Error, Equatable, Sendable {
    public let code: Int
    public let message: String
    public let data: ACPJSON?

    public init(code: Int, message: String, data: ACPJSON? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public enum ACPMessage: Codable, Equatable, Sendable {
    case request(id: ACPRequestID, method: String, params: ACPJSON?)
    case notification(method: String, params: ACPJSON?)
    case response(id: ACPRequestID, result: Result<ACPJSON, ACPRPCError>)

    public static let protocolVersion = 1

    private enum CodingKeys: String, CodingKey { case jsonrpc, id, method, params, result, error }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func invalid(_ key: CodingKeys) -> DecodingError {
            .dataCorruptedError(forKey: key, in: fields, debugDescription: "Invalid JSON-RPC envelope")
        }
        guard try fields.decode(String.self, forKey: .jsonrpc) == "2.0" else { throw invalid(.jsonrpc) }
        if fields.contains(.method) {
            let method = try fields.decode(String.self, forKey: .method)
            guard !method.isEmpty, !fields.contains(.result), !fields.contains(.error) else { throw invalid(.method) }
            let params = try fields.decodeIfPresent(ACPJSON.self, forKey: .params)
            if fields.contains(.id) {
                self = .request(id: try fields.decode(ACPRequestID.self, forKey: .id), method: method, params: params)
            } else {
                self = .notification(method: method, params: params)
            }
        } else {
            guard !fields.contains(.params), fields.contains(.result) != fields.contains(.error) else { throw invalid(.result) }
            let id = try fields.decode(ACPRequestID.self, forKey: .id)
            if fields.contains(.error) {
                self = .response(id: id, result: .failure(try fields.decode(ACPRPCError.self, forKey: .error)))
            } else {
                self = .response(id: id, result: .success(try fields.decode(ACPJSON.self, forKey: .result)))
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode("2.0", forKey: .jsonrpc)
        switch self {
        case .request(let id, let method, let params):
            try fields.encode(id, forKey: .id)
            try fields.encode(method, forKey: .method)
            try fields.encodeIfPresent(params, forKey: .params)
        case .notification(let method, let params):
            try fields.encode(method, forKey: .method)
            try fields.encodeIfPresent(params, forKey: .params)
        case .response(let id, let result):
            try fields.encode(id, forKey: .id)
            switch result {
            case .success(let value): try fields.encode(value, forKey: .result)
            case .failure(let error): try fields.encode(error, forKey: .error)
            }
        }
    }
}

public struct ACPClientCapabilities: Codable, Equatable, Sendable {
    // Baseline permission replies require no capability. Filesystem and terminal callbacks are unadvertised.
    public init() {}
}

public struct InitializeParams: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var clientCapabilities: ACPClientCapabilities

    public init() {
        protocolVersion = ACPMessage.protocolVersion
        clientCapabilities = ACPClientCapabilities()
    }
}

public struct InitializeResult: Codable, Equatable, Sendable {
    public struct AgentInfo: Codable, Equatable, Sendable {
        public let name: String
        public let title: String?
        public let version: String
    }

    public struct AgentCapabilities: Codable, Equatable, Sendable {
        // swiftlint:disable:next discouraged_optional_boolean -- absent capabilities are unsupported per ACP
        public let loadSession: Bool?
        public let promptCapabilities: ACPJSON?
        public let mcpCapabilities: ACPJSON?
        public let sessionCapabilities: ACPJSON?
    }

    public struct AuthMethod: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let description: String?
    }

    public let protocolVersion: Int
    public let agentInfo: AgentInfo?
    public let agentCapabilities: AgentCapabilities?
    public let authMethods: [AuthMethod]?
}

public struct AuthenticateParams: Codable, Equatable, Sendable {
    public let methodId: String
    public init(methodId: String) { self.methodId = methodId }
}

public struct SessionNewParams: Codable, Equatable, Sendable {
    public let cwd: String
    /// ACP supports stdio, HTTP and SSE MCP server objects with different fields.
    public let mcpServers: [ACPJSON]

    public init(cwd: String, mcpServers: [ACPJSON] = []) { self.cwd = cwd; self.mcpServers = mcpServers }
}

public struct SessionNewResult: Codable, Equatable, Sendable {
    public let sessionId: String
    public let models: ACPModelState?
    public let modes: ACPModeState?
}

public struct SessionLoadParams: Codable, Equatable, Sendable {
    public let sessionId: String
    public let cwd: String
    public let mcpServers: [ACPJSON]

    public init(sessionId: String, cwd: String, mcpServers: [ACPJSON] = []) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.mcpServers = mcpServers
    }
}

public struct SessionLoadResult: Codable, Equatable, Sendable {
    public let models: ACPModelState?
    public let modes: ACPModeState?
}

public struct ACPModelState: Codable, Equatable, Sendable {
    public struct Model: Codable, Equatable, Sendable {
        public let modelId: String
        public let name: String
        public let description: String?
    }

    public let currentModelId: String
    public let availableModels: [Model]
}

public struct ACPModeState: Codable, Equatable, Sendable {
    public struct Mode: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let description: String?
    }

    public let currentModeId: String
    public let availableModes: [Mode]
}

public struct SessionPromptParams: Codable, Equatable, Sendable {
    public let sessionId: String
    public let prompt: [ACPJSON]

    public init(sessionId: String, text: String) {
        self.sessionId = sessionId
        prompt = [.object(["type": .string("text"), "text": .string(text)])]
    }
}

public struct SessionPromptResult: Codable, Equatable, Sendable {
    public let stopReason: String
}

public struct SessionCancelParams: Codable, Equatable, Sendable {
    public let sessionId: String
    public init(sessionId: String) { self.sessionId = sessionId }
}

public struct SessionSetModelParams: Codable, Equatable, Sendable {
    public let sessionId: String
    public let modelId: String
    public init(sessionId: String, modelId: String) { self.sessionId = sessionId; self.modelId = modelId }
}

public struct SessionSetModeParams: Codable, Equatable, Sendable {
    public let sessionId: String
    public let modeId: String
    public init(sessionId: String, modeId: String) { self.sessionId = sessionId; self.modeId = modeId }
}

public struct SessionUpdate: Codable, Equatable, Sendable {
    public struct Kind: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let userMessageChunk = Self(rawValue: "user_message_chunk")
        public static let agentMessageChunk = Self(rawValue: "agent_message_chunk")
        public static let agentThoughtChunk = Self(rawValue: "agent_thought_chunk")
        public static let toolCall = Self(rawValue: "tool_call")
        public static let toolCallUpdate = Self(rawValue: "tool_call_update")
        public static let plan = Self(rawValue: "plan")
        public static let availableCommandsUpdate = Self(rawValue: "available_commands_update")
        public static let currentModeUpdate = Self(rawValue: "current_mode_update")
    }

    public let sessionId: String
    public let update: [String: ACPJSON]
    public var kind: Kind? { update["sessionUpdate"]?.string.map(Kind.init(rawValue:)) }
    public var text: String? { update["content"]?["text"]?.string }
}

public struct RequestPermissionParams: Codable, Equatable, Sendable {
    public struct Option: Codable, Equatable, Sendable, Identifiable {
        public var id: String { optionId }
        public let optionId: String
        public let name: String
        public let kind: String
    }

    public let sessionId: String
    public let toolCall: [String: ACPJSON]
    public let options: [Option]
}

public struct RequestPermissionResult: Codable, Equatable, Sendable {
    public enum Outcome: Codable, Equatable, Sendable {
        case cancelled
        case selected(optionId: String)

        private enum CodingKeys: String, CodingKey { case outcome, optionId }
        private enum Kind: String, Codable { case cancelled, selected }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            switch try values.decode(Kind.self, forKey: .outcome) {
            case .cancelled: self = .cancelled
            case .selected: self = .selected(optionId: try values.decode(String.self, forKey: .optionId))
            }
        }

        public func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .cancelled: try values.encode(Kind.cancelled, forKey: .outcome)
            case .selected(let id):
                try values.encode(Kind.selected, forKey: .outcome)
                try values.encode(id, forKey: .optionId)
            }
        }
    }

    public let outcome: Outcome
    public init(outcome: Outcome) { self.outcome = outcome }
}
