import Foundation

public enum AgentProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case claude, codex
    /// An agent a newer Mac runs that this build doesn't know, which only a reader's decoder (`JSONDecoder.reader()`)
    /// makes: the phone keeps the row and offers it nothing that is Claude's or Codex's. Never parsed from a raw value
    /// and refused by every other decoder, so a server can't be asked to run it.
    case unknown

    public static let allCases: [AgentProvider] = [.claude, .codex]

    public init?(rawValue: String) {
        switch rawValue {
        case "claude": self = .claude
        case "codex": self = .codex
        default: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        if let known = Self(rawValue: raw) {
            self = known
        } else if decoder.userInfo[.readsUnknownAgents] as? Bool == true {
            self = .unknown
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "No agent named \(raw)"))
        }
    }

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .unknown: "Agent"
        }
    }
    public var cliName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex CLI"
        case .unknown: "Agent"
        }
    }
    /// The agent a handoff goes to from this one; none from one this build doesn't know.
    public var other: AgentProvider? {
        switch self {
        case .claude: .codex
        case .codex: .claude
        case .unknown: nil
        }
    }
    public var setupURL: URL? {
        switch self {
        case .claude: URL(string: "https://code.claude.com/docs/en/setup")
        case .codex: URL(string: "https://developers.openai.com/codex/cli")
        case .unknown: nil
        }
    }
}

public extension CodingUserInfoKey {
    // swiftlint:disable:next force_unwrapping -- a literal key always makes one
    static let readsUnknownAgents = CodingUserInfoKey(rawValue: "sideA.readsUnknownAgents")!
}

public extension JSONDecoder {
    /// For what a Side A computer sends the phone: an agent this build doesn't know decodes as `AgentProvider.unknown`
    /// instead of failing the whole snapshot. A server's own decoders stay strict.
    static func reader() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[.readsUnknownAgents] = true
        return decoder
    }
}
