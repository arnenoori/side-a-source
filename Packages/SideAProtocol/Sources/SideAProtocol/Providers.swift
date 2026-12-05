import Foundation

public struct ProviderDescriptor: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let driver: String
    public let name: String
    public let accentHex: String?
    public let installed: Bool
    // swiftlint:disable:next discouraged_optional_boolean -- some providers have no sign-in status
    public let signedIn: Bool?
    public let version: String?
    public let supportsACP: Bool
    // swiftlint:disable:next discouraged_optional_boolean -- model support may be unknown until the agent responds
    public let supportsModelSwitch: Bool?
    // swiftlint:disable:next discouraged_optional_boolean -- mode support may be unknown until the agent responds
    public let supportsModeSwitch: Bool?
    // swiftlint:disable:next discouraged_optional_boolean -- absence means usage support has not been reported
    public let supportsUsage: Bool?

    // swiftlint:disable:next function_parameter_count -- the descriptor mirrors the independent wire fields
    public init(id: String, driver: String, name: String, accentHex: String? = nil, installed: Bool,
                // swiftlint:disable:next discouraged_optional_boolean -- some providers have no sign-in status
                signedIn: Bool? = nil, version: String? = nil, supportsACP: Bool,
                // swiftlint:disable:next discouraged_optional_boolean -- model support may be unknown until the agent responds
                supportsModelSwitch: Bool? = nil,
                // swiftlint:disable:next discouraged_optional_boolean -- mode support may be unknown until the agent responds
                supportsModeSwitch: Bool? = nil,
                // swiftlint:disable:next discouraged_optional_boolean -- absence means usage support has not been reported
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
