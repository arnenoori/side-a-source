import Foundation
import SideACore

extension ProvidersController {
    struct ProbeResult {
        let state: ProbeState
        var windows: [UsageWindow]?
    }

    nonisolated static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment.filter {
            !["SIDE_A_POOL", "ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_SECURESTORAGE_CONFIG_DIR"].contains($0.key)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["PATH"] = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        return env
    }

    nonisolated static func executable(_ command: String, environment: [String: String]) -> URL? {
        let path = (command as NSString).expandingTildeInPath
        let candidates = path.hasPrefix("/") ? [path] : (environment["PATH"] ?? "").split(separator: ":")
            .filter { $0.hasPrefix("/") }.map { "\($0)/\(path)" }
        let files = FileManager.default
        for candidate in candidates where files.isExecutableFile(atPath: candidate) {
            var directory: ObjCBool = false
            if files.fileExists(atPath: candidate, isDirectory: &directory), !directory.boolValue { return URL(fileURLWithPath: candidate) }
        }
        return nil
    }

    func launchConfig(_ instance: ProviderInstance, draftSecrets: [String: String] = [:]) throws -> ACPProcessLaunchConfig {
        try Self.validate([instance])
        let agent = Hosting.Agent(rawValue: instance.driver.rawValue)
        guard let command = instance.command ?? agent?.executableName, !command.isEmpty else { throw ProviderIssue("Enter an executable command.") }
        let resolver = DraftProviderSecrets(draft: draftSecrets, saved: secrets)
        let env: [String: String]
        do { env = try instance.resolvedEnvironment(base: Self.environment, secretResolver: resolver) }
        catch ProviderRegistryError.missingSecret(let name) { throw ProviderIssue("Enter a Keychain value for \(name).") }
        guard let executable = Self.executable(command, environment: env) else { throw ProviderIssue("Install the command or choose its executable path.") }
        let args = agent == .antigravity ? ["acp"] + instance.args : instance.args
        return ACPProcessLaunchConfig(executable: executable, arguments: args, environment: env)
    }

    func probe(_ instance: ProviderInstance, draftSecrets: [String: String] = [:]) async -> ProbeResult {
        if isDemo { return ProbeResult(state: .success(version: instance.driver == .antigravity ? "1.5.24" : "1.1.48", auth: [])) }
        let config: ACPProcessLaunchConfig
        do { config = try launchConfig(instance, draftSecrets: draftSecrets) }
        catch let issue as ProviderIssue { return ProbeResult(state: .failure(issue.message)) }
        catch { return ProbeResult(state: .failure("Check the environment variables and Keychain values.")) }
        do {
            let client = ACPSessionClient(transport: try ProcessACPTransport(config: config), requestTimeout: .seconds(15))
            let result = try await client.probe()
            let env = config.environment ?? [:]
            let sensitive = instance.environment.filter { $0.secretRef != nil }.compactMap { env[$0.name] }
            let version = Self.safeProbeText(result.agentInfo?.version, secrets: sensitive).flatMap(Dependency.version(in:))
            let state = ProbeState.success(version: version,
                                           auth: (result.authMethods ?? []).compactMap { Self.safeProbeText($0.name, secrets: sensitive) })
            let windows = await probeUsage(instance.usageProbe, env: env, secrets: sensitive)
            return ProbeResult(state: state, windows: windows)
        } catch {
            return ProbeResult(state: .failure("ACP handshake failed. Check the command, arguments, and sign-in."))
        }
    }

    private func probeUsage(_ probe: ProviderUsageProbe?, env: [String: String], secrets: [String]) async -> [UsageWindow]? {
        guard let probe, probe.kind == "generic-json", let executable = Self.executable(probe.command, environment: env) else { return nil }
        let run = await ProcessRunner.run(executable.path, probe.args, environment: env, timeout: 10, group: true)
        guard run.status == 0, run.output.count <= 65_536 else { return nil }
        return (try? GenericUsageProbeParser.parse(run.output))?.filter { Self.safeProbeText($0.label, secrets: secrets) != nil }
    }

    private static func safeProbeText(_ value: String?, secrets: [String]) -> String? {
        guard let value, !value.isEmpty, !secrets.contains(where: { !$0.isEmpty && value.contains($0) }) else { return nil }
        return String(Redact.secrets(value).prefix(90))
    }

    func catalog(forceRefresh: Bool = false) async throws -> ACPRegistryIndex {
        if isDemo { return try ACPRegistry.decode(Data(#"{"version":"1","agents":[{"id":"opencode","name":"OpenCode","version":"1.1.48","description":"Coding agent","distribution":{"npx":{"package":"opencode-ai","args":["acp"]}}}]}"#.utf8)) }
        return try await registry.catalog(forceRefresh: forceRefresh)
    }

    func add(_ agent: ACPRegistryAgent, using method: ACPRegistryAgent.Installation) throws {
        if isDemo, let sample = Self.demoProviders.first(where: { $0.acpRegistryAgentID == agent.id }) {
            try save(sample)
            return
        }
        let config = try agent.resolve(method, environment: Self.environment)
        let defaults = (config.environment ?? [:]).filter { Self.environment[$0.key] == nil }
        let id = "registry-\(UUID().uuidString.lowercased())"
        try save(ProviderInstance(id: id, driver: .acpRegistry, displayName: agent.name, iconURL: agent.icon,
                                  command: config.executable.path, args: config.arguments,
                                  environment: defaults.sorted { $0.key < $1.key }.map { ProviderEnvVar(name: $0.key, value: $0.value) },
                                  acpRegistryAgentID: agent.id))
    }
}

private struct DraftProviderSecrets: ProviderSecretResolver {
    let draft: [String: String]
    let saved: any ProviderSecretResolver
    func secret(for ref: String) throws -> String? { try draft[ref] ?? saved.secret(for: ref) }
}
