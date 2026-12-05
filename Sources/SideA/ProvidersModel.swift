import Foundation
import SideACore
import SideAProtocol

@MainActor @Observable final class ProvidersController {
    enum Edit: Equatable { case unchanged, presentation, runtime }
    enum ProbeState: Equatable {
        case running
        case success(version: String?, auth: [String])
        case failure(String)
    }

    private(set) var instances: [ProviderInstance]
    private(set) var probes: [String: ProbeState] = [:]
    private(set) var usage: [String: [UsageWindow]] = [:]
    private(set) var loadError: String?
    let registry: ACPRegistry
    let secrets: any ProviderSecretStore
    let isDemo: Bool
    private let disk: ProviderRegistryStore
    private var revisions: [String: UUID] = [:]
    private var runtimeKeys: [String: UUID] = [:]

    init(root: URL, demo: Bool = false, secrets: (any ProviderSecretStore)? = nil) {
        disk = ProviderRegistryStore(root: root)
        registry = ACPRegistry(root: root)
        isDemo = demo
        self.secrets = secrets ?? (demo ? MemoryProviderSecrets() : KeychainProviderSecretResolver())
        instances = Self.builtIns
        do {
            let saved = try disk.load()
            try Self.validate(saved)
            instances = Self.builtIns.map { builtIn in saved.first { $0.id == builtIn.id } ?? builtIn }
                + saved.filter { Self.agent(for: $0.id) == nil }
            if demo && saved.isEmpty { instances += Self.demoProviders }
        } catch {
            loadError = "Side A couldn’t read providers.json. Repair the file and reopen Side A."
        }
        if demo {
            for provider in instances where provider.id == "opencode" {
                probes[provider.id] = .success(version: "1.1.48", auth: [])
            }
        }
    }

    static let builtIns = [
        ProviderInstance(id: "claude", driver: .claude, displayName: "Claude Code"),
        ProviderInstance(id: "codex", driver: .codex, displayName: "Codex CLI"),
        ProviderInstance(id: "antigravity", driver: .antigravity, displayName: "Antigravity"),
    ]

    static func agent(for id: String) -> AgentProvider? {
        AgentProvider.allCases.first { $0.rawValue == id }
    }

    func instance(_ id: String) -> ProviderInstance? { instances.first { $0.id == id } }

    func setEnabled(_ enabled: Bool, for provider: ProviderInstance) throws {
        guard var current = instance(provider.id) else { return }
        current.enabled = enabled
        try save(current)
    }

    @discardableResult func save(_ instance: ProviderInstance, secretValues: [String: String] = [:]) throws -> Edit {
        let previous = self.instance(instance.id)
        let updated = instances.map { $0.id == instance.id ? instance : $0 } + (previous == nil ? [instance] : [])
        try persist(updated, values: secretValues, previous: previous, next: instance)
        guard previous != instance || !secretValues.isEmpty else { return .unchanged }
        if previous?.runtimeEquals(instance) == true && secretValues.isEmpty { return .presentation }
        invalidate(instance.id)
        return .runtime
    }

    func remove(_ instance: ProviderInstance) throws {
        guard Self.agent(for: instance.id) == nil else { throw ProviderIssue("Switch off a built-in provider to disable it.") }
        guard let previous = self.instance(instance.id) else { return }
        try persist(instances.filter { $0.id != instance.id }, values: [:], previous: previous, next: nil)
        invalidate(instance.id)
    }

    func runtimeKey(for id: String) -> String { runtimeKeys[id]?.uuidString ?? id }

    func invalidate(_ id: String) {
        runtimeKeys[id] = UUID()
        revisions[id] = nil
        probes[id] = nil
        usage[id] = nil
    }

    private func persist(_ updated: [ProviderInstance], values: [String: String], previous: ProviderInstance?, next: ProviderInstance?) throws {
        if let loadError { throw ProviderIssue(loadError) }
        try Self.validate(updated)
        let refs = Set(next?.environment.compactMap(\.secretRef) ?? [])
        guard values.keys.allSatisfy(refs.contains), values.values.allSatisfy({ !$0.contains("\0") }) else {
            throw ProviderIssue("Check the Keychain environment variables.")
        }
        let obsolete = Set(previous?.environment.compactMap(\.secretRef) ?? []).subtracting(refs)
        var undo: [String: String?] = [:]
        do {
            for (ref, value) in values {
                let original = try secrets.secret(for: ref)
                try secrets.set(value, for: ref)
                undo[ref] = .some(original)
            }
            for ref in obsolete {
                let original = try secrets.secret(for: ref)
                try secrets.delete(ref: ref)
                undo[ref] = .some(original)
            }
            try disk.save(updated)
        } catch {
            for (ref, value) in undo {
                do {
                    if let value { try secrets.set(value, for: ref) } else { try secrets.delete(ref: ref) }
                } catch {
                    throw ProviderIssue("A provider secret couldn’t be restored. Check its Keychain entry before retrying.")
                }
            }
            throw error
        }
        instances = updated
    }

    static func validate(_ instances: [ProviderInstance]) throws {
        try ProviderRegistryStore.validate(instances)
        for instance in instances {
            if let builtIn = builtIns.first(where: { $0.id == instance.id }), instance.driver != builtIn.driver {
                throw ProviderIssue("The built-in provider’s driver can’t be changed.")
            }
            var names = Set<String>()
            for entry in instance.environment {
                guard names.insert(entry.name).inserted else { throw ProviderIssue("Each environment variable needs a unique name.") }
                guard entry.secretRef == nil || entry.secretRef == secretRef(instance.id, entry.name) else {
                    throw ProviderIssue("A Keychain reference must belong to its provider and variable.")
                }
                guard !entry.sensitive || entry.secretRef != nil else {
                    throw ProviderIssue("Store sensitive variables in Keychain.")
                }
            }
        }
    }

    static func secretRef(_ id: String, _ name: String) -> String { "\(id):\(name)" }

    func test(_ instance: ProviderInstance) async {
        let revision = UUID()
        revisions[instance.id] = revision
        probes[instance.id] = .running
        let result = await probe(instance)
        guard revisions[instance.id] == revision else { return }
        probes[instance.id] = result.state
        usage[instance.id] = result.windows
    }

    static let demoProviders = [
        ProviderInstance(id: "opencode", driver: .acpRegistry, displayName: "OpenCode", accentHex: "#8B76D5",
                         command: "npx", args: ["--yes", "--", "opencode-ai", "acp"], acpRegistryAgentID: "opencode"),
        ProviderInstance(id: "work-acp", driver: .acp, displayName: "Work ACP", accentHex: "#318B7F", command: "work-agent", args: ["acp"]),
    ]
}

struct ProviderIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
