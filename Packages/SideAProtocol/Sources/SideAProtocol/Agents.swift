import Foundation

public enum AgentProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case claude, codex, antigravity, custom
    /// An agent a newer Mac runs that this build doesn't know, which only a reader's decoder (`JSONDecoder.reader()`)
    /// makes: the phone keeps the row and offers it nothing that is Claude's or Codex's. Never parsed from a raw value
    /// and refused by every other decoder, so a server can't be asked to run it.
    case unknown
    public static let allCases: [AgentProvider] = [.claude, .codex, .antigravity]
    public init?(rawValue: String) {
        if rawValue == "custom" { self = .custom; return }
        guard let agent = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = agent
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
        case .antigravity: "Antigravity"
        case .custom: "Custom"
        case .unknown: "Agent"
        }
    }
    public var cliName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex CLI"
        case .antigravity: "Antigravity CLI"
        case .custom: "Custom Agent"
        case .unknown: "Agent"
        }
    }
    /// The agent a handoff goes to from this one; none from one this build doesn't know.
    public var other: AgentProvider? {
        switch self {
        case .claude: .codex
        case .codex: .claude
        case .antigravity, .custom, .unknown: nil
        }
    }
    public var others: [AgentProvider] { Self.allCases.contains(self) ? Self.allCases.filter { $0 != self } : [] }
    public var setupURL: URL? {
        switch self {
        case .claude: URL(string: "https://code.claude.com/docs/en/setup")
        case .codex: URL(string: "https://developers.openai.com/codex/cli")
        case .antigravity: URL(string: "https://antigravity.google/docs/getting-started")
        case .custom, .unknown: nil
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
