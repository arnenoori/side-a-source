import Foundation
import SideACore
import Testing

private let catalogJSON = """
{
  "version": "1.0.0",
  "agents": [
    {
      "id": "example-agent", "name": "Example Agent", "description": "Workspace editing", "version": "1.2.3",
      "icon": "https://cdn.agentclientprotocol.com/registry/icons/example.svg",
      "distribution": {
        "npx": {"package": "@example/agent@1.2.3", "args": ["--acp", "literal ; argument"], "env": {"MODE": "registry", "OTHER": "default"}},
        "uvx": {"package": "example-agent@1.2.3", "args": ["serve"]},
        "binary": {"test-platform": {"archive": "https://example.com/archive", "cmd": "./example-agent", "args": ["acp"]}}
      }
    },
    {"id": "other.agent", "name": "Other Agent", "version": "2.0.0", "distribution": {}}
  ]
}
"""

@Test func registrySearchAndDistributionResolutionAreOfflineAndUseLiteralArguments() throws {
    let index = try ACPRegistry.decode(Data(catalogJSON.utf8))
    #expect(index.search("EXAMPLE editing").map(\.id) == ["example-agent"])
    #expect(index.search("other agent").map(\.id) == ["other.agent"])
    #expect(index.search("").count == 2)
    #expect(index.search("missing").isEmpty)
    let agent = try #require(index.agents.first)
    let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-registry-bin-")
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["npx", "uvx", "example-agent"] {
        let file = root.appendingPathComponent(name)
        try Data("placeholder".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
    let env = ["PATH": ".:\(root.path)", "MODE": "instance"]
    let npm = try agent.resolve(.npx, environment: env, workingDirectory: root)
    #expect(npm.executable == root.appendingPathComponent("npx"))
    #expect(npm.arguments == ["--yes", "--", "@example/agent@1.2.3", "--acp", "literal ; argument"])
    #expect(npm.environment?["MODE"] == "instance" && npm.environment?["OTHER"] == "default")
    #expect(npm.workingDirectory == root)

    let uv = try agent.resolve(.uvx, environment: env)
    #expect(uv.executable == root.appendingPathComponent("uvx"))
    #expect(uv.arguments == ["--", "example-agent@1.2.3", "serve"])

    let binary = try agent.resolve(.binary, environment: env, platform: "test-platform")
    #expect(binary.executable == root.appendingPathComponent("example-agent"))
    #expect(binary.arguments == ["acp"])
    #expect(throws: ACPRegistryError.localBinaryRequired) {
        try agent.resolve(.binary, environment: ["PATH": "."], platform: "test-platform")
    }
    let explicit = try agent.resolve(.binary, environment: [:], localBinary: binary.executable, platform: "test-platform")
    #expect(explicit.executable == binary.executable)
    #expect(throws: ACPRegistryError.executableUnavailable("npx")) { try agent.resolve(.npx, environment: [:]) }
}

@Test(arguments: [
    "http://cdn.agentclientprotocol.com/x", "https://cdn.agentclientprotocol.com:443/x",
    "https://cdn.agentclientprotocol.com:/x", "https://you@cdn.agentclientprotocol.com/x",
    "https://cdn.agentclientprotocol.com.example/x", "https://cdn.agentclientprotocol.com@evil.example/x",
    "https://cdn.agentclientprotocol.com\\@evil.example/x", "https://cdn.agentclientprotocol.com"
])
func registryAndProviderStoreRejectIconsOutsideTheAllowlist(_ icon: String) throws {
    #expect(!ProviderRegistryStore.validIconURL(icon))
    let data = Data(catalogJSON.replacingOccurrences(of: "https://cdn.agentclientprotocol.com/registry/icons/example.svg", with: icon).utf8)
    #expect(throws: (any Error).self) { try ACPRegistry.decode(data) }
    let instance = ProviderInstance(id: "example", driver: .acpRegistry, displayName: "Example", iconURL: icon)
    #expect(throws: ProviderRegistryError.invalidIconURL(providerID: "example")) { try ProviderRegistryStore.validate([instance]) }
}

@Test func registryRejectsInvalidAndDuplicateIDsAndUnsafePackageSpecs() throws {
    func catalog(replacing original: String, with replacement: String) -> Data {
        Data(catalogJSON.replacingOccurrences(of: "\"\(original)\"", with: "\"\(replacement)\"").utf8)
    }
    #expect(throws: ACPRegistryError.invalidID("Unsafe/path")) {
        try ACPRegistry.decode(catalog(replacing: "other.agent", with: "Unsafe/path"))
    }
    #expect(throws: ACPRegistryError.duplicateID("example-agent")) {
        try ACPRegistry.decode(catalog(replacing: "other.agent", with: "example-agent"))
    }
    for spec in ["--package=elsewhere", "https://example.com/agent", "../agent", "agent;bad"] {
        let index = try ACPRegistry.decode(catalog(replacing: "@example/agent@1.2.3", with: spec))
        let agent = try #require(index.agents.first)
        #expect(throws: ACPRegistryError.invalidPackage) { try agent.resolve(.npx, environment: [:]) }
    }
}

@Test func registryUsesMemoryTTLAndValidatedDiskCacheWhenOffline() async throws {
    let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-registry-cache-")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = CatalogSource()
    let time = Date(timeIntervalSince1970: 100_000)
    let registry = ACPRegistry(root: root, ttl: 100) { try await source.fetch($0) }
    let first = try await registry.catalog(now: time)
    let cached = try await registry.catalog(now: time.addingTimeInterval(99))
    #expect(cached == first)
    #expect(await source.calls == 1)
    _ = try await registry.catalog(now: time.addingTimeInterval(100))
    #expect(await source.calls == 2)

    let offline = ACPRegistry(root: root, ttl: 100) { _ in throw ACPRegistryError.invalidResponse }
    #expect(try await offline.catalog(forceRefresh: true, now: time.addingTimeInterval(500)) == first)
}

private actor CatalogSource {
    private(set) var calls = 0

    func fetch(_ url: URL) throws -> Data {
        #expect(url.absoluteString == ACPRegistry.registryURL)
        calls += 1
        return Data(catalogJSON.utf8)
    }
}
