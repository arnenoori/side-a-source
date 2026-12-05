import Foundation

public struct AntigravityVersion: Comparable, Sendable {
    private let major: Int
    private let minor: Int
    private let patch: Int
    private let prerelease: [String]

    public init?(_ text: String) {
        let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = /(?:agy\s+)?v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?/
        guard let match = version.wholeMatch(of: pattern),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3) else { return nil }
        self.init(major, minor, patch, match.4?.split(separator: ".").map(String.init) ?? [])
        guard !prerelease.contains(where: { $0.count > 1 && $0.hasPrefix("0") && $0.allSatisfy(\.isNumber) }) else { return nil }
    }

    private init(_ major: Int, _ minor: Int, _ patch: Int, _ prerelease: [String] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        let left = (lhs.major, lhs.minor, lhs.patch)
        let right = (rhs.major, rhs.minor, rhs.patch)
        if left != right { return left < right }
        if rhs.prerelease.isEmpty { return !lhs.prerelease.isEmpty }
        if lhs.prerelease.isEmpty { return false }
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) where a != b {
            switch (a.allSatisfy(\.isNumber), b.allSatisfy(\.isNumber)) {
            case (true, true): return a.count == b.count ? a < b : a.count < b.count
            case (true, false): return true
            case (false, true): return false
            case (false, false): return a < b
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    public var supportsSteering: Bool { self >= Self(1, 5, 0) }
    public var supportsOpenModels: Bool { self >= Self(1, 5, 1) }
    public var supportsUsageCommand: Bool { self >= Self(1, 5, 22) }
}

public enum AntigravityMode: String, CaseIterable, Sendable {
    case ask = "default"
    case acceptEdits = "accept-edits"
    case plan, auto, bypassPermissions

    public var title: String {
        switch self {
        case .ask: "Ask"
        case .acceptEdits: "Accept edits"
        case .plan: "Plan"
        case .auto: "Auto"
        case .bypassPermissions: "Bypass permissions"
        }
    }

    public var arguments: [String] {
        switch self {
        case .ask: []
        case .bypassPermissions: ["--dangerously-skip-permissions"]
        default: ["--mode", rawValue]
        }
    }
}

public struct AntigravityACPRuntime: Sendable {
    public let launchConfig: ACPProcessLaunchConfig
    public let version: AntigravityVersion
    public let authMethod: String

    public init(provider: ProviderInstance, executable: URL, version: AntigravityVersion, workingDirectory: URL? = nil,
                baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
                secretResolver: any ProviderSecretResolver = UnsupportedProviderSecretResolver()) throws {
        guard provider.driver == .antigravity, provider.enabled else { throw ACPLifecycleError.unsupportedOperation }
        var base = baseEnvironment
        for name in ["GEMINI_HOME", "GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS", "AGY_ADC_AUTH",
                     "GOOGLE_GEMINI_BASE_URL", "AGY_ACP_CCPA_PROJECT"] {
            base.removeValue(forKey: name)
        }
        var environment = try provider.resolvedEnvironment(base: base, secretResolver: secretResolver)
        authMethod = provider.extraConfig?["authMethod"] ?? "oauth-personal"
        var arguments = ["acp"]
        if let profile = environment["GEMINI_HOME"], !profile.isEmpty {
            let home = (profile as NSString).expandingTildeInPath
            environment["GEMINI_HOME"] = home
            arguments += ["--gemini-dir", home]
            if authMethod == "oauth-personal" {
                // agy 1.5 keeps OAuth in the shared keyring unless it is running over SSH.
                if environment["SSH_CONNECTION"]?.isEmpty != false {
                    environment["SSH_CONNECTION"] = "127.0.0.1 0 127.0.0.1 0"
                }
                environment["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
            }
        }
        launchConfig = ACPProcessLaunchConfig(executable: executable, arguments: arguments + provider.args,
                                             environment: environment, workingDirectory: workingDirectory)
        self.version = version
    }

    public var supportsSteering: Bool { version.supportsSteering }
    public var supportsOpenModels: Bool { version.supportsOpenModels }
    public var supportsUsageCommand: Bool { version.supportsUsageCommand }

    public func makeClient(requestTimeout: Duration = .seconds(30)) throws -> ACPSessionClient {
        guard supportsSteering else { throw ACPLifecycleError.unsupportedOperation }
        return try ACPSessionClient(transport: ProcessACPTransport(config: launchConfig), requestTimeout: requestTimeout)
    }

    public func authenticate(_ client: ACPSessionClient) async throws {
        try await client.authenticate(methodId: authMethod)
    }

    public func setModel(_ modelID: String, sessionID: String, client: ACPSessionClient) async throws {
        guard supportsOpenModels else { throw ACPLifecycleError.unsupportedOperation }
        try await client.setModel(sessionId: sessionID, modelId: modelID)
    }
}
