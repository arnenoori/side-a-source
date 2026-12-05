import Foundation
import SideACore
import Testing

@Test func providerStoreValidatesBeforeReplacingThePrivateFile() throws {
    let root = try PrivateFiles.makeScratchDirectory(prefix: "sidea-providers-")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProviderRegistryStore(root: root)
    let instance = ProviderInstance(id: "example", driver: .acp, displayName: "Example",
                                    environment: [ProviderEnvVar(name: "EXAMPLE_KEY", secretRef: "ref1", sensitive: true)])
    #expect(try store.load().isEmpty)
    try store.save([instance])
    #expect(try store.load() == [instance])
    let mode = try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)
    let original = try Data(contentsOf: store.file)
    #expect(throws: ProviderRegistryError.duplicateID("example")) { try store.save([instance, instance]) }

    var invalid = instance
    invalid.environment[0].value = "must-not-be-persisted"
    #expect(throws: ProviderRegistryError.plaintextSecret("EXAMPLE_KEY")) { try store.save([invalid]) }
    invalid.environment = [ProviderEnvVar(name: "A-B")]
    #expect(throws: ProviderRegistryError.invalidEnvironmentName("A-B")) { try store.save([invalid]) }
    #expect(try Data(contentsOf: store.file) == original)

    let unvalidated = try JSONEncoder().encode([invalid])
    try PrivateFiles.writePrivate(unvalidated, to: store.file)
    #expect(throws: ProviderRegistryError.invalidEnvironmentName("A-B")) { try store.load() }
}

@Test(arguments: ["", "0first", "first.second", "two words", "example\n", String(repeating: "a", count: 65)])
func providerIDSyntaxIsBounded(_ id: String) {
    let instance = ProviderInstance(id: id, driver: .acp, displayName: "Example")
    #expect(throws: ProviderRegistryError.invalidID(id)) { try ProviderRegistryStore.validate([instance]) }
}

@Test(arguments: [
    (ProviderDriverKind.claude, "CLAUDE_CONFIG_DIR"), (.codex, "CODEX_HOME"), (.antigravity, "GEMINI_HOME"),
    (.acp, "SIDE_A_PROVIDER_HOME"), (.acpRegistry, "SIDE_A_PROVIDER_HOME"), (.init(rawValue: "future"), "SIDE_A_PROVIDER_HOME")
])
func providerEnvironmentLayersProfileThenOrderedOverrides(_ driver: ProviderDriverKind, _ variable: String) throws {
    var instance = ProviderInstance(id: "example", driver: driver, displayName: "Example", profileDirectory: "/profiles/example")
    let base = [variable: "/base", "PATH": "/bin", "KEEP": "yes"]
    let resolver = InMemoryProviderSecretResolver(["example-ref": "from-store"])
    #expect(instance.profileEnvVarName == variable)
    #expect(try instance.resolvedEnvironment(base: base, secretResolver: resolver)[variable] == "/profiles/example")
    instance.environment = [ProviderEnvVar(name: variable, value: "/override"), ProviderEnvVar(name: variable, value: "/last"),
                            ProviderEnvVar(name: "TOKEN", secretRef: "example-ref")]
    #expect(try instance.resolvedEnvironment(base: base, secretResolver: resolver) ==
        [variable: "/last", "PATH": "/bin", "KEEP": "yes", "TOKEN": "from-store"])
    #expect(throws: ProviderRegistryError.missingSecret("TOKEN")) {
        try instance.resolvedEnvironment(base: base, secretResolver: InMemoryProviderSecretResolver())
    }
    #expect(throws: ProviderRegistryError.secretsUnsupported) {
        try instance.resolvedEnvironment(base: base, secretResolver: UnsupportedProviderSecretResolver())
    }
}

@Test func unknownDriversRoundTripAndPresentationEditsPreserveRuntime() throws {
    let driver = try JSONDecoder().decode(ProviderDriverKind.self, from: Data(#""future-driver-V2""#.utf8))
    #expect(driver.rawValue == "future-driver-V2")
    let instance = ProviderInstance(id: "example", driver: driver, displayName: "Example")
    #expect(try JSONDecoder().decode(ProviderInstance.self, from: JSONEncoder().encode(instance)) == instance)
    var edited = instance
    edited.displayName = "Friendly Name"
    edited.accentHex = "#0000FF"
    edited.iconURL = "https://cdn.agentclientprotocol.com/icons/example.svg"
    edited.defaultModel = "example-model"
    #expect(edited != instance && edited.runtimeEquals(instance))
    edited.extraConfig = ["mode": "plan"]
    #expect(!edited.runtimeEquals(instance))
    edited = instance
    edited.enabled = false
    #expect(!edited.runtimeEquals(instance))
}

@Test func usageProbeClampsPercentAndPreservesWindowIdentity() throws {
    let data = Data("""
    {"windows":[{"id":"a","label":"First","percent":-1},
                {"id":"b","label":"Second","percent":101,"resetsAt":1765000000},
                {"id":"c","label":"Third","percent":42.5,"resetsAt":null}]}
    """.utf8)
    let windows = try GenericUsageProbeParser.parse(data)
    #expect(windows.map(\.percent) == [0, 100, 42.5])
    #expect(windows.map(\.label) == ["First", "Second", "Third"])
    #expect(windows.map(\.id) == ["a", "b", "c"])
    #expect(windows.map(\.resetsAt) == [nil, 1_765_000_000, nil])
    #expect(throws: DecodingError.self) { try GenericUsageProbeParser.parse(Data("{}".utf8)) }
}

@Test func accountReadsLegacyLibrariesAndPersistsInstanceID() throws {
    let legacy = Data(#"{"id":"a","name":"Example","email":"","ready":true,"allowAuto":true}"#.utf8)
    var account = try JSONDecoder().decode(Account.self, from: legacy)
    #expect(account.provider == .claude && account.providerID == nil)
    account.provider = .custom
    account.providerID = "example"
    #expect(try JSONDecoder().decode(Account.self, from: JSONEncoder().encode(account)) == account)
}
