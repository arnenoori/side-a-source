import Foundation

public struct ProviderDescriptor: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let driver: String
    public let name: String
    public let accentHex: String?
    public let installed: Bool
    public let signedIn: Bool?
    public let version: String?
    public let supportsACP: Bool
    public let supportsModelSwitch: Bool?
    public let supportsModeSwitch: Bool?
    public let supportsUsage: Bool?

    // swiftlint:disable:next function_parameter_count -- the descriptor mirrors the independent wire fields
    public init(id: String, driver: String, name: String, accentHex: String? = nil, installed: Bool,
                signedIn: Bool? = nil, version: String? = nil, supportsACP: Bool,
                supportsModelSwitch: Bool? = nil,
                supportsModeSwitch: Bool? = nil,
                supportsUsage: Bool? = nil) {
        self.id = id
        self.driver = driver
        self.name = name
        self.accentHex = accentHex
        self.installed = installed
        self.signedIn = signedIn
        self.version = version
        self.supportsACP = supportsACP
        self.supportsModelSwitch = supportsModelSwitch
        self.supportsModeSwitch = supportsModeSwitch
        self.supportsUsage = supportsUsage
    }
}

public extension Capability {
    static let providers = Self(rawValue: "providers")
}
