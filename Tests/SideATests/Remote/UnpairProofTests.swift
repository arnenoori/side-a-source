import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

private func phone(_ id: String, computer: String? = nil) -> RemoteDevice {
    RemoteDevice(id: id, name: "iPhone", model: "iPhone18,1", system: "iOS 26", app: "1", build: 1, hash: Data(count: 32), secretHash: "",
                 created: 0, lastSeen: 1, computer: computer)
}

@MainActor private func controller(_ store: AccountStore, _ keychain: RemoteKeychain = .inMemory()) -> RemoteController {
    RemoteController(store: store, keychain: keychain, prefs: RemotePrefs(defaults: temporaryDefaults()))
}

/// What the relay was asked, in order.
@MainActor private final class FakeRelay {
    var heard: [String] = []
    /// What it answers instead of doing it.
    var refusal: RelayClient.Failure?

    init(_ push: RemotePush) {
        push.deleteDevice = { [weak self] id in
            self?.heard.append("delete " + id)
            if let refusal = self?.refusal { throw refusal }
        }
    }
}

/// The relay keeps a phone's push registration, and tells it when this Mac goes quiet, until it is asked to forget it.
@MainActor @Test func aRelayThatWasAwayForgetsAnUnpairedPhoneOnceItAnswers() async throws {
    let store = AccountStore.forTest(), remote = controller(store), relay = FakeRelay(remote.push)
    for id in ["alex", "you"] { try remote.devices.add(phone(id), replacing: nil) }
    relay.refusal = .unreachable
    remote.revoke("alex")
    #expect(await eventually { relay.heard == ["delete alex"] })
    #expect(remote.prefs.forgetting == ["alex"])

    func asksAgain() async -> Bool {
        relay.refusal = nil
        return await eventually { await remote.push.forgetUnpaired(); return remote.prefs.forgetting.isEmpty }
    }
    #expect(await asksAgain())
    #expect(relay.heard == ["delete alex", "delete alex"])

    relay.refusal = .init(status: 429, code: "rate_limited", message: "")
    remote.revoke("you")
    #expect(await eventually { relay.heard.last == "delete you" })
    try remote.devices.add(phone("you"), replacing: nil)
    let before = relay.heard.count
    #expect(await asksAgain())
    #expect(relay.heard.count == before)
}

@MainActor @Test func aPhoneUnpairedWhileItRegistersForPushDoesntStayAtTheRelay() async throws {
    let store = AccountStore.forTest(), remote = controller(store), relay = FakeRelay(remote.push)
    try remote.devices.add(phone("alex"), replacing: nil)
    remote.push.putDevice = { id, _ in
        remote.revoke(id)
        await eventually { relay.heard == ["delete alex"] && remote.prefs.forgetting.isEmpty }
        relay.heard.append("put " + id)
        return true
    }
    let registered = await remote.push.register("alex", PushRegistration(apnsToken: "ab12", bundleID: "com.example.remote", apnsEnvironment: .sandbox))
    #expect(!registered)
    #expect(await eventually { relay.heard == ["delete alex", "put alex", "delete alex"] })
}

@MainActor @Test func aPhoneIsOutEvenWhenTheListCantBeSaved() throws {
    let store = AccountStore.forTest(), keychain = RemoteKeychain.inMemory()
    let remote = controller(store, keychain)
    try remote.devices.add(phone("alex"), replacing: nil)
    let saved = { DeviceStore(keychain: keychain, prefs: RemotePrefs(defaults: temporaryDefaults())).devices.map(\.id) }
    keychain.failWrites(true)
    remote.revoke("alex")
    #expect(remote.devices.devices.isEmpty && remote.devices.hashes?.isEmpty == true)
    #expect(saved() == ["alex"])
    #expect(DeviceStore(keychain: keychain, prefs: remote.prefs).devices.isEmpty, "it is out after a restart too")

    keychain.failWrites(false)
    remote.sweepOrphans()
    #expect(saved().isEmpty && remote.prefs.removed.isEmpty)
    try remote.devices.add(phone("alex"), replacing: nil)
    #expect(DeviceStore(keychain: keychain, prefs: remote.prefs).devices.map(\.id) == ["alex"])
}

/// Unpair in a notification reaches here while the list can't be read.
@MainActor @Test func aPhoneUnpairedWhileTheListCantBeReadIsOutOnceItCan() throws {
    let keychain = RemoteKeychain.inMemory(), prefs = RemotePrefs(defaults: temporaryDefaults())
    try DeviceStore(keychain: keychain, prefs: prefs).add(phone("alex"), replacing: nil)
    let list = try #require(try keychain.readDevices())
    try keychain.writeDevices(Data("{incomplete".utf8))
    let devices = DeviceStore(keychain: keychain, prefs: prefs)
    keychain.failWrites(true)
    #expect(throws: (any Error).self) { try devices.reset() }
    #expect(devices.unreadable != nil)
    keychain.failWrites(false)
    devices.remove("alex")
    try keychain.writeDevices(list)
    devices.load()
    #expect(devices.unreadable == nil && devices.devices.isEmpty)
}

/// The other computer may be off, and then takes half a minute not to answer.
@MainActor @Test func anUnlinkedComputerIsOutBeforeItIsTold() throws {
    let store = AccountStore.forTest(), remote = controller(store)
    try remote.devices.add(phone("alex-way-in", computer: ""), replacing: nil)
    let link = ComputerLink(mac: MacInfo(id: "alex-mac", name: "alex-mac"), endpoints: Endpoints(tailnet: "127.0.0.1:1"), serverKeyHash: Data(count: 32).base64URL,
                            token: "t", deviceID: "d", deviceSecret: Data(count: 32).base64URL)
    _ = try remote.computers.accept(link, device: "alex-way-in", controller: remote)
    remote.computers.remove("alex-mac", controller: remote)
    #expect(remote.computers.all.isEmpty && remote.devices.devices.isEmpty)
}

/// A list the Keychain won't give can't say which phones it held, but what they left queued can.
@MainActor @Test func startingOverDropsWhatEveryPhoneLeftQueued() throws {
    let store = AccountStore.forTest(), keychain = RemoteKeychain.inMemory()
    try keychain.writeDevices(Data("{incomplete".utf8))
    let remote = controller(store, keychain)
    #expect(remote.devices.unreadable != nil)
    store.island.queued = ["s1": [.waiting("from a phone", from: .init(device: "alex", proven: .none)), .waiting("from this Mac")]]
    remote.resetDevices()
    #expect(remote.devices.unreadable == nil && store.island.devicesQueueing.isEmpty)
    #expect(store.island.queued["s1"] == [.waiting("from this Mac")])
}
