import Foundation
@testable import SideA
import Testing

/// A stand-in for the bridge: answers each request as its first path says, and notes that it did.
private let helperScript = """
import json, os, sys
root = sys.argv[2]
def note(text):
    with open(os.path.join(root, "helper.log"), "a") as log:
        log.write(text + "\\n")
note("start")
for line in sys.stdin:
    request = json.loads(line)
    args = request["args"]
    note(" ".join(args))
    if "/crash.jsonl" in args[-1]:
        os._exit(3)
    if "/refuse.jsonl" in args[-1]:
        print(json.dumps({"id": request["id"], "error": "database is locked"}), flush=True)
    elif "/busy.jsonl" in args[-1]:
        print(json.dumps({"id": request["id"], "result": {"remaining": -1, "indexed": 0, "sessions": 0}}), flush=True)
    else:
        print(json.dumps({"id": request["id"], "result": {"remaining": 0, "indexed": 1, "sessions": 7}}), flush=True)
"""

@MainActor private final class Fixture {
    let store = AccountStore.forTest()
    var sessions: SessionStore { store.sessions }
    private(set) var alone: [[String]] = []

    init() throws {
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        let script = store.root.appendingPathComponent("helper.py")
        try helperScript.write(to: script, atomically: true, encoding: .utf8)
        store.testBridge = { [weak self] args in
            self?.alone.append(args)
            return Data(#"{"remaining":0,"indexed":2,"sessions":9}"#.utf8)
        }
        sessions.indexer = SessionBridge(python: "/usr/bin/python3", bridge: script, root: store.root)
    }

    var log: [String] {
        let text = (try? String(contentsOf: store.root.appendingPathComponent("helper.log"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }
}

@MainActor @Test func changedTranscriptsGoToOneRunningHelper() async throws {
    let fixture = try Fixture(), sessions = fixture.sessions
    for _ in 0..<3 {
        #expect(await sessions.index(paths: ["/Users/you/a b.jsonl", "/Users/you/c.jsonl"]) == 0)
    }
    #expect(fixture.log == ["start"] + Array(repeating: "index --seconds 8 --path /Users/you/a b.jsonl --path /Users/you/c.jsonl", count: 3))
    #expect(fixture.alone.isEmpty)
    #expect(sessions.total == 7)
    #expect(sessions.indexerRest != nil)
    // Another pass holds the lock: the caller waits and tries again, as before, and no second process joins in.
    #expect(await sessions.index(paths: ["/Users/you/busy.jsonl"]) == -1)
    #expect(fixture.alone.isEmpty)
    await sessions.indexer?.stop()
}

@MainActor @Test func aHelperThatFailsLeavesThePassToAProcessOfItsOwn() async throws {
    let fixture = try Fixture(), sessions = fixture.sessions
    for path in ["/Users/you/crash.jsonl", "/Users/you/refuse.jsonl"] {
        #expect(await sessions.index(paths: [path]) == 0)
        #expect(fixture.alone.last == ["sessions", "index", "--seconds", "8", "--path", path])
        #expect(sessions.total == 9)
    }
    #expect(fixture.alone.count == 2)
    // The next pass starts the helper again.
    #expect(await sessions.index(paths: ["/Users/you/a.jsonl"]) == 0)
    #expect(fixture.log.filter { $0 == "start" }.count == 2)
    #expect(fixture.alone.count == 2)
    await sessions.indexer?.stop()
}

@MainActor @Test func theCatchUpKeepsAProcessOfItsOwn() async throws {
    let fixture = try Fixture(), sessions = fixture.sessions
    #expect(await sessions.index() == 0)
    #expect(fixture.alone == [["sessions", "index", "--seconds", "8"]])
    #expect(fixture.log.isEmpty)
    #expect(sessions.indexerRest == nil)
}
