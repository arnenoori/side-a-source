import Foundation
import SideAProtocol

public struct ProviderDriverKind: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let claude = Self(rawValue: "claude")
    public static let codex = Self(rawValue: "codex")
    public static let antigravity = Self(rawValue: "antigravity")
    public static let acp = Self(rawValue: "acp")
    public static let acpRegistry = Self(rawValue: "acp-registry")
}

public struct ProviderEnvVar: Codable, Equatable, Sendable {
    public var name: String
    public var value: String
    public var secretRef: String?
    public var sensitive: Bool

    public init(name: String, value: String = "", secretRef: String? = nil, sensitive: Bool = false) {
        self.name = name
        self.value = value
        self.secretRef = secretRef
        self.sensitive = sensitive
    }
}

public struct ProviderUsageProbe: Codable, Equatable, Sendable {
    public var kind: String
    public var command: String
    public var args: [String]

    public init(kind: String, command: String, args: [String] = []) {
        self.kind = kind
        self.command = command
        self.args = args
    }
}

public enum GenericUsageProbeParser {
    private struct Payload: Decodable { let windows: [UsageWindow] }

    public static func parse(_ data: Data) throws -> [UsageWindow] {
        try JSONDecoder().decode(Payload.self, from: data).windows
    }
}

public protocol ProviderSecretResolver: Sendable {
    func secret(for ref: String) throws -> String?
}

public struct InMemoryProviderSecretResolver: ProviderSecretResolver {
    private let secrets: [String: String]

    public init(_ secrets: [String: String] = [:]) { self.secrets = secrets }

    public func secret(for ref: String) -> String? { secrets[ref] }
}

public struct UnsupportedProviderSecretResolver: ProviderSecretResolver {
    public init() {}

    public func secret(for ref: String) throws -> String? { throw ProviderRegistryError.secretsUnsupported }
}

public enum ProviderRegistryError: Error, Equatable, Sendable {
    case invalidID(String)
    case duplicateID(String)
    case invalidEnvironmentName(String)
    case invalidEnvironmentValue(String)
    case plaintextSecret(String)
    case missingSecret(String)
    case secretsUnsupported
    case invalidIconURL(providerID: String)
}

public struct ProviderInstance: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var driver: ProviderDriverKind
    public var displayName: String
    public var accentHex: String?
    public var iconURL: String?
    public var enabled: Bool
    public var command: String?
    public var args: [String]
    public var environment: [ProviderEnvVar]
    public var profileDirectory: String?
    public var acpRegistryAgentID: String?
    public var usageProbe: ProviderUsageProbe?
    public var defaultModel: String?
    public var extraConfig: [String: String]?

    // swiftlint:disable:next function_parameter_count -- provider editors set these independent configuration fields
    public init(id: String, driver: ProviderDriverKind, displayName: String, accentHex: String? = nil, iconURL: String? = nil,
                enabled: Bool = true, command: String? = nil, args: [String] = [], environment: [ProviderEnvVar] = [],
                profileDirectory: String? = nil, acpRegistryAgentID: String? = nil, usageProbe: ProviderUsageProbe? = nil,
                defaultModel: String? = nil, extraConfig: [String: String]? = nil) {
        self.id = id
        self.driver = driver
        self.displayName = displayName
        self.accentHex = accentHex
        self.iconURL = iconURL
        self.enabled = enabled
        self.command = command
        self.args = args
        self.environment = environment
        self.profileDirectory = profileDirectory
        self.acpRegistryAgentID = acpRegistryAgentID
        self.usageProbe = usageProbe
        self.defaultModel = defaultModel
        self.extraConfig = extraConfig
    }

    public func runtimeEquals(_ other: Self) -> Bool {
        driver == other.driver && enabled == other.enabled && command == other.command && args == other.args
            && environment == other.environment && profileDirectory == other.profileDirectory && acpRegistryAgentID == other.acpRegistryAgentID
            && usageProbe == other.usageProbe && extraConfig == other.extraConfig
    }

    public var profileEnvVarName: String {
        switch driver {
        case .claude: "CLAUDE_CONFIG_DIR"
        case .codex: "CODEX_HOME"
        case .antigravity: "GEMINI_HOME"
        default: "SIDE_A_PROVIDER_HOME"
        }
    }

    public func resolvedEnvironment(base: [String: String], secretResolver: any ProviderSecretResolver) throws -> [String: String] {
        var resolved = base
        if let profileDirectory { resolved[profileEnvVarName] = profileDirectory }
        for entry in environment {
            try ProviderRegistryStore.validate(entry)
            let value: String
            if let ref = entry.secretRef {
                guard let secret = try secretResolver.secret(for: ref) else { throw ProviderRegistryError.missingSecret(entry.name) }
                value = secret
            } else {
                value = entry.value
            }
            guard !value.contains("\0") else { throw ProviderRegistryError.invalidEnvironmentValue(entry.name) }
            resolved[entry.name] = value
        }
        return resolved
    }
}

public struct ProviderRegistryStore: Sendable {
    public let file: URL

    public init(root: URL) { file = root.appendingPathComponent("providers.json", isDirectory: false) }

    public func load() throws -> [ProviderInstance] {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        let providers = try JSONDecoder().decode([ProviderInstance].self, from: data)
        try Self.validate(providers)
        return providers
    }

    public func save(_ providers: [ProviderInstance]) throws {
        try Self.validate(providers)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        try PrivateFiles.writePrivate(encoder.encode(providers), to: file)
    }

    public static func validate(_ providers: [ProviderInstance]) throws {
        var ids = Set<String>()
        for provider in providers {
            guard matches(provider.id, #"\A[A-Za-z][A-Za-z0-9_-]{0,63}\z"#) else { throw ProviderRegistryError.invalidID(provider.id) }
            guard ids.insert(provider.id).inserted else { throw ProviderRegistryError.duplicateID(provider.id) }
            if let icon = provider.iconURL, !validIconURL(icon) { throw ProviderRegistryError.invalidIconURL(providerID: provider.id) }
            if let registryID = provider.acpRegistryAgentID, !validRegistryID(registryID) { throw ProviderRegistryError.invalidID(registryID) }
            for entry in provider.environment { try validate(entry) }
        }
    }

    static func validate(_ entry: ProviderEnvVar) throws {
        guard validEnvironmentName(entry.name) else { throw ProviderRegistryError.invalidEnvironmentName(entry.name) }
        guard entry.secretRef == nil || entry.value.isEmpty else { throw ProviderRegistryError.plaintextSecret(entry.name) }
        guard !entry.value.contains("\0") else { throw ProviderRegistryError.invalidEnvironmentValue(entry.name) }
    }

    static func validEnvironmentName(_ name: String) -> Bool { matches(name, #"\A[A-Za-z_][A-Za-z0-9_]{0,127}\z"#) }

    static func validRegistryID(_ id: String) -> Bool { matches(id, #"\A[a-z0-9][a-z0-9._-]{0,127}\z"#) }

    public static func validIconURL(_ value: String) -> Bool {
        guard value.hasPrefix("https://cdn.agentclientprotocol.com/"),
              let parts = URLComponents(string: value), parts.host == "cdn.agentclientprotocol.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil
        else { return false }
        return parts.path.count > 1 && !value.unicodeScalars.contains { $0.value <= 32 || $0.value == 127 || $0 == "\\" }
    }

    static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
}
