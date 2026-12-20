import Foundation
@testable import SideA
import SideAProtocol
import SideARemoteKit
import Testing

@Test func linkedComputerSymbolsAndSubtitlesNeverLeakRelaySentinel() throws {
    #expect(ComputersSection.symbol(for: .macos) == "desktopcomputer")
    #expect(ComputersSection.symbol(for: .linux) == "server.rack")
    #expect(ComputersSection.symbol(for: .wsl) == "pc")

    let relayOnly = LinkedComputer(
        id: "m1", name: "build-box",
        endpoint: Endpoint(macID: "m1", baseURL: Paths.relayBase, serverKeyHash: "k", name: "build-box",
                           relay: RelayRoute(url: try #require(URL(string: "https://relay.example")), installID: "i1"), os: .linux),
        token: "t", linked: 0
    )
    #expect(ComputersSection.subtitle(for: relayOnly) == "Linux · Relay")

    let directMac = LinkedComputer(
        id: "m2", name: "Mac mini",
        endpoint: Endpoint(macID: "m2", baseURL: try #require(URL(string: "https://100.64.0.2:47800")), serverKeyHash: "k", name: "Mac mini", os: .macos),
        token: "t", linked: 0
    )
    #expect(ComputersSection.subtitle(for: directMac) == "100.64.0.2")

    let relayWithAlternate = LinkedComputer(
        id: "m3", name: "dev-box",
        endpoint: Endpoint(macID: "m3", baseURL: Paths.relayBase,
                           alternates: [try #require(URL(string: "https://100.64.0.3:47800"))],
                           serverKeyHash: "k", name: "dev-box", os: .wsl),
        token: "t", linked: 0
    )
    #expect(ComputersSection.subtitle(for: relayWithAlternate) == "WSL · 100.64.0.3")
}

@Test func anotherIdentityInTheKeychainIsNeverTakenOrDeleted() throws {
    let keychain = try TestKeychain()
    let other = RemoteKeychain(service: "someone.elses", keychain: keychain.keychain)
    let theirs = try #require(try other.identity())

    #expect(try keychain.store.identity(create: false) == nil)
    let ours = try #require(try keychain.store.identity())
    #expect(ours.spkiHash != theirs.spkiHash)
    #expect(try keychain.store.identity(create: false)?.spkiHash == ours.spkiHash)
    #expect(RemoteKeychain.signs(ours))

    keychain.store.deleteIdentity()
    #expect(try keychain.store.identity(create: false) == nil)
    #expect(try other.identity(create: false)?.spkiHash == theirs.spkiHash)
    #expect(RemoteKeychain.signs(try #require(try other.identity(create: false))))

    let replaced = try #require(try keychain.store.identity())
    #expect(replaced.spkiHash != ours.spkiHash)
    #expect(try other.identity(create: false)?.spkiHash == theirs.spkiHash)
}
