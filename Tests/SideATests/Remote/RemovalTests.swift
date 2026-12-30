import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import Testing

/// Remove Side A leaves nothing in the Keychain that lets this Mac into another computer or spends the user's OpenAI credit.
@MainActor @Test func removingSideAForgetsLinkedComputersAndTheOpenAIKey() async throws {
    let keychain = RemoteKeychain.inMemory()
    let endpoint = Endpoint(macID: "studio", baseURL: try #require(URL(string: "https://127.0.0.1:1")), serverKeyHash: "made-up", name: "Studio")
    let linked = LinkedComputer(id: "studio", name: "Studio", endpoint: endpoint, token: "made-up-token", linked: 1_800_000_000)
    try keychain.writeComputers(try JSONEncoder().encode([linked]))
    try keychain.writeTranscriptionKey("sk-made-up")
    let remote = RemoteController(store: AccountStore.forTest(), keychain: keychain, prefs: RemotePrefs(defaults: temporaryDefaults()))
    #expect(remote.computers.all.map(\.id) == ["studio"])

    await remote.uninstall()
    #expect(remote.computers.all.isEmpty)
    #expect(try keychain.readComputers() == nil)
    #expect(try keychain.transcriptionKey() == nil)
}
