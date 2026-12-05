import Foundation
import SideAProtocol
import Testing

@Test(arguments: [AgentProvider.antigravity, .custom])
func configuredAgentProvidersDecodeStrictly(_ agent: AgentProvider) throws {
    let bytes = try JSONEncoder().encode(agent)
    #expect(AgentProvider(rawValue: agent.rawValue) == agent)
    #expect(try JSONDecoder().decode(AgentProvider.self, from: bytes) == agent)
    #expect(try JSONDecoder.reader().decode(AgentProvider.self, from: bytes) == agent)
}

@Test(arguments: ["pilot", "unknown"])
func unrecognizedProvidersAreReaderOnly(_ raw: String) throws {
    let bytes = try JSONEncoder().encode(raw)
    #expect(AgentProvider(rawValue: raw) == nil)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(AgentProvider.self, from: bytes) }
    #expect(try JSONDecoder.reader().decode(AgentProvider.self, from: bytes) == .unknown)
}

@Test func agentAlternativesPreserveTheLegacyHandoffPair() {
    #expect(AgentProvider.claude.other == .codex && AgentProvider.codex.other == .claude)
    #expect(AgentProvider.antigravity.other == nil && AgentProvider.antigravity.others == [.claude, .codex])
    #expect(AgentProvider.claude.others == [.codex, .antigravity])
    #expect(AgentProvider.custom.other == nil && AgentProvider.custom.others.isEmpty)
    #expect(AgentProvider.unknown.other == nil && AgentProvider.unknown.others.isEmpty)
}

@Test func absentProviderFieldsAreOmittedInV1JSON() throws {
    func fields(_ value: some Encodable) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }
    let objects: [any Encodable] = [
        RemoteAccount(id: "a", name: "Alex", provider: .claude, ready: false),
        RemoteSession(id: "s", agent: .claude, title: "Example", project: "Example", status: .unknown),
        HostedSession(name: "s", agent: .claude, cwd: "/example", project: "Example", createdAt: 1),
        StartHosted(cwd: "/example", agent: .claude),
        AgentOptions(agent: .claude, installed: false),
    ]
    for object in objects { #expect(try fields(object)["providerID"] == nil) }
    #expect(try fields(OptionsList(agents: []))["providers"] == nil)

    let descriptor = ProviderDescriptor(id: "example", driver: "acp", name: "Example", installed: true, supportsACP: true)
    let encoded = try fields(descriptor)
    for key in ["accentHex", "signedIn", "version", "supportsModelSwitch", "supportsModeSwitch", "supportsUsage"] {
        #expect(encoded[key] == nil)
    }
    let request = StartHosted(cwd: "/example", agent: .custom, providerID: "example")
    #expect(try JSONDecoder().decode(StartHosted.self, from: JSONEncoder().encode(request)) == request)
    #expect(try ConfirmMessage.subject(start: request) != ConfirmMessage.subject(start: StartHosted(cwd: "/example", agent: .custom, providerID: "other")))
}
