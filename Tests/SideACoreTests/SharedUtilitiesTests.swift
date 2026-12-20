import Foundation
import SideACore
import SideAProtocol
import Testing

@Test func accountSlugsMatchBridgeCaseFoldingAndASCIIFiltering() {
    let cases = ["Studio Team": "studio-team", "  --Hello__42-- ": "hello-42", "Straße": "strasse",
                 "Été": "t", "Σ": "account", "!!!": "account", "": "account", "WORK": "work"]
    for (name, expected) in cases { #expect(AccountSlug.pinName(name) == expected) }
}

@Test func canonicalJSONPreservesSlashBytesAndSnakeCaseDecoding() throws {
    struct Value: Codable { let aPath: String; let zValue: Int }
    let data = try JSONEncoder.sideACanonical().encode(Value(aPath: "/v1/a", zValue: 2))
    #expect(String(decoding: data, as: UTF8.self) == #"{"aPath":"/v1/a","zValue":2}"#)
    let value = try JSONDecoder.sideASnakeCase().decode(Value.self, from: Data(#"{"a_path":"/v1/a","z_value":2}"#.utf8))
    #expect(value.aPath == "/v1/a" && value.zValue == 2)
}

@Test func privateFilesReplaceWholeContentsAndKeepPrivateModes() throws {
    let folder = try PrivateFiles.makeScratchDirectory(prefix: "sidea-utilities-")
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("nested/value")
    try PrivateFiles.writePrivate(Data("first, longer value".utf8), to: file)
    try PrivateFiles.writePrivate(Data("next".utf8), to: file)
    #expect(try Data(contentsOf: file) == Data("next".utf8))
    for (url, expected) in [(folder, 0o700), (file.deletingLastPathComponent(), 0o700), (file, 0o600)] {
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == expected)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["value"])
    #expect(throws: (any Error).self) { try PrivateFiles.writePrivate(Data(), to: folder) }
}


private let invalidConfigs: [(String, @Sendable (inout Configuration) -> Void)] = [
    ("duplicate identity", { let account = Account(name: "Personal"); $0.accounts = [account, account] }),
    ("unsupported version", { $0.accounts = [Account(name: "Personal")]; $0.version = 3 }),
    ("traversal", { $0.accounts = [Account(id: "../escape", name: "Wrong")] }),
    ("dangling selection", { $0.accounts = [Account(name: "Real")]; $0.selectedID = UUID().uuidString }),
]

@Test(arguments: invalidConfigs)
func anInvalidConfigurationIsRejected(_ name: String, _ change: @Sendable (inout Configuration) -> Void) {
    var config = Configuration()
    change(&config)
    #expect(throws: StorageError.self, "\(name)") { try config.validated() }
}

@Test func persistsPrivateLibraryWithRestrictivePermissions() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) }
    }
    let path = directory.appendingPathComponent("config.json")
    var config = Configuration()
    config.accounts = [Account(name: "Personal")]
    config.selectedID = config.accounts[0].id
    try PrivateFile.write(config, to: path)
    #expect(try PrivateFile.read(Configuration.self, from: path) == config)
    let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
}

@Test func aSecretIsWrittenWholeIntoAFolderOnlyTheOwnerCanOpen() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) }
    }
    let runtime = directory.appendingPathComponent("runtime")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    let key = runtime.appendingPathComponent("pool-key")
    try PrivateFile.write(text: "first\n", to: key)
    try PrivateFile.write(text: "second\n", to: key)
    #expect(try String(contentsOf: key, encoding: .utf8) == "second\n")
    func mode(_ url: URL) throws -> Int? { (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue }
    #expect(try mode(key) == 0o600)
    #expect(try mode(runtime) == 0o700)
    let fresh = directory.appendingPathComponent("fresh/pool-key")
    try PrivateFile.write(text: "x", to: fresh)
    #expect(try mode(fresh.deletingLastPathComponent()) == 0o700)
}

@Test func oldClaudeProfilesKeepIdentityAndConsent() throws {
    let id = UUID().uuidString.lowercased()
    let data = Data("""
    {"id":"\(id)","name":"Personal","email":"person@example.com","ready":true,"allowAuto":true}
    """.utf8)
    let account = try JSONDecoder().decode(Account.self, from: data)
    #expect(account.provider == .claude)
    #expect(account.id == id && account.ready && account.allowAuto)
    #expect(account.email == "person@example.com")
}

@Test func codexProfileRoundTripsAndUnknownProvidersFailClosed() throws {
    let account = Account(name: "Work", ready: true, provider: .codex)
    let data = try JSONEncoder().encode(account)
    #expect(try JSONDecoder().decode(Account.self, from: data) == account)
    let unknown = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "codex", with: "unknown")
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(Account.self, from: Data(unknown.utf8)) }
}

@Test func legacyLibraryPromotesSchemaWithoutChangingAccounts() throws {
    var legacy = Configuration()
    legacy.version = 1
    legacy.accounts = [Account(name: "Personal", email: "person@example.com", ready: true, allowAuto: true)]
    legacy.selectedID = legacy.accounts[0].id
    legacy.smartMode = true
    let migrated = try legacy.validated()
    #expect(migrated.version == 2)
    #expect(migrated.accounts == legacy.accounts)
    #expect(migrated.selectedID == legacy.selectedID && migrated.smartMode)
}
