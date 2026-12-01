import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing

private let rid = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"

@Test func aLaterAnswerReplacesOneStillWaiting() async throws {
    let (outbox, _) = try temporaryOutbox()
    let allow = Outbox.Item.answer(rid, .allow(confirmDestructive: false), macID: "mac1", now: 10)
    let elsewhere = Outbox.Item.answer("other", .allow(confirmDestructive: false), macID: "mac1", now: 11)
    let reply = Outbox.Item.reply("s", RemoteReply(text: "go on"), id: "reply", macID: "mac1", now: 12)
    for item in [allow, elsewhere, reply] { try await outbox.enqueue(item) }

    let deny = Outbox.Item.answer(rid, .deny(message: nil), macID: "mac1", now: 20)
    #expect(await outbox.withdrawOtherAnswers(like: deny, now: 20))
    try await outbox.enqueue(deny)

    #expect(await outbox.items(for: "mac1").map(\.id) == [elsewhere.id, reply.id, deny.id])
    var sent: [String] = []
    while let next = await outbox.claim(for: "mac1", by: "app", now: 21) {
        sent.append(next.id)
        await outbox.remove(next.id)
    }
    #expect(sent.contains(deny.id) && !sent.contains(allow.id))
}

@Test func theSameAnswerAgainIsAReplayNotAReplacement() async throws {
    let (outbox, _) = try temporaryOutbox()
    let allow = Outbox.Item.answer(rid, .allow(confirmDestructive: false), macID: "mac1", now: 10)
    try await outbox.enqueue(allow)
    #expect(await outbox.withdrawOtherAnswers(like: allow, now: 20))
    #expect(await outbox.items(for: "mac1") == [allow])
}

@Test func anAnswerBeingSentIsNotWithdrawn() async throws {
    let (outbox, _) = try temporaryOutbox()
    let allow = Outbox.Item.answer(rid, .allow(confirmDestructive: false), macID: "mac1", now: 10)
    try await outbox.enqueue(allow)
    #expect(await outbox.claim(for: "mac1", by: "app", now: 10)?.id == allow.id)

    let deny = Outbox.Item.answer(rid, .deny(message: nil), macID: "mac1", now: 11)
    #expect(await outbox.withdrawOtherAnswers(like: deny, now: 11) == false)
    #expect(await outbox.items(for: "mac1") == [allow])

    // A claim whose process died lapses, and then it can go.
    #expect(await outbox.withdrawOtherAnswers(like: deny, now: 10 + Outbox.claimLifetime + 1))
    #expect(await outbox.items(for: "mac1").isEmpty)
}
