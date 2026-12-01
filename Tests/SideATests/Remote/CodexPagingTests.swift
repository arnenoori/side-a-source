@testable import SideA
import SideACore
import Testing

/// The daemon's lists (`thread/loaded/list`, `thread/queue/list`) come a page at a time. `thread/loaded/list` was paged
/// with no bound: a daemon that kept handing out cursors kept Side A asking for ever.
@MainActor @Test func aDaemonsListIsReadAtMostTwentyPagesAndNeverTheSameCursorTwice() async {
    var asked = 0
    let endless = await CodexTerminals.paged { _ in
        asked += 1
        return .object(["data": .array([.string("t\(asked)")]), "nextCursor": .string("c\(asked)")])
    }
    #expect(asked == 20 && endless.data.count == 20 && !endless.finished)
    asked = 0
    let looping = await CodexTerminals.paged { _ in
        asked += 1
        return .object(["data": .array([.string("t")]), "nextCursor": .string("again")])
    }
    #expect(asked == 2 && !looping.finished)

    var cursors: [CodexAppServer.JSON] = []
    let whole = await CodexTerminals.paged { cursor in
        cursors.append(cursor)
        return cursor == .null ? .object(["data": .array([.string("a")]), "nextCursor": .string("next")]) : .object(["data": .array([.string("b")])])
    }
    #expect(whole.finished && whole.data == [.string("a"), .string("b")] && cursors == [.null, .string("next")])
    let broken = await CodexTerminals.paged { cursor in cursor == .null ? .object(["data": .array([.string("a")]), "nextCursor": .string("next")]) : nil }
    #expect(!broken.finished && broken.data == [.string("a")], "as far as it got")
}
