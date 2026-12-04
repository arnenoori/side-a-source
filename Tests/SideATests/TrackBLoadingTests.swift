import Foundation
@testable import SideA
import Testing

private let countingBridge = #"""
import json, os, sys
root = sys.argv[sys.argv.index('--root') + 1]
for line in sys.stdin:
    request = json.loads(line)
    args = request['args']
    with open(os.path.join(root, 'calls.jsonl'), 'a') as log:
        log.write(json.dumps(args) + '\n')
    if '--format' in args:
        delta = '--after' in args
        result = {'session_id': 's1', 'generation': 'g1', 'before': None, 'after': 'g1.3.1' if delta else 'g1.2.0',
                  'has_more_after': False, 'count': 3 if delta else 2, 'inherited_before': 0, 'reset': False,
                  'messages': [{'seq': 3 if delta else 1, 'uuid': 'u3' if delta else 'u1', 'role': 'user', 'text': 'next' if delta else 'question'}],
                  'replaced': [{'seq': 2, 'uuid': 'u2', 'role': 'assistant', 'text': 'complete'}] if delta else []}
        if not delta:
            result['messages'].append({'seq': 2, 'uuid': 'u2', 'role': 'assistant', 'text': 'partial'})
    else:
        result = {'session': {'id': 's1', 'agent': 'claude', 'cwd': '/fixture/app'}, 'messages': [], 'truncated': 0,
                  'forks': [], 'parent': None, 'focus': None, 'later': 0, 'inherited_before': 0}
    sys.stdout.write(json.dumps({'id': request['id'], 'result': result}) + '\n')
    sys.stdout.flush()
"""#

@MainActor @Test func aHoveredWireConversationOpensWithoutAnotherBridgeReadAndStreamsDeltas() async throws {
    let store = AccountStore.forTest()
    let model = SessionStore(store: store, prefs: SessionPrefs(defaults: temporaryDefaults()))
    let folder = store.root
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let bridge = folder.appendingPathComponent("fixture.py")
    try countingBridge.write(to: bridge, atomically: true, encoding: .utf8)
    model.transcriptSource = (home: folder, bridge: bridge, python: "/usr/bin/python3", root: folder)
    let log = folder.appendingPathComponent("calls.jsonl")
    func calls() throws -> [[String]] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }
    model.prefetch("s1")
    #expect(await eventually {
        let metadata = await model.metadataCache.peek("s1", as: SessionDetail.self)
        return model.desk.wire["s1"] != nil && metadata != nil
    })
    model.open("s1")
    #expect(await eventually { model.detail?.session.id == "s1" && !model.loading })
    model.open("s1")
    #expect(await eventually { model.wireTasks.isEmpty && !model.loading })
    let initial = try calls()
    #expect(initial.count == 2)
    #expect(initial.filter { $0.contains("remote") }.count == 1)
    #expect(initial.contains(["show", "--limit", "1", "--", "s1"]))
    await model.loadWire("s1", refresh: true)
    #expect(model.desk.wire["s1"]?.messages.map(\.seq) == [1, 2, 3])
    #expect(model.desk.wire["s1"]?.prepared[2]?.text == "complete")
    #expect(try calls().last?.contains("--after") == true)
    #expect(try calls().count == 3)
    await model.remoteReader?.stop()
}

@MainActor @Test func aShortSearchFiltersCachedTitlesAndProjectsBeforeDebouncing() throws {
    let store = AccountStore.forTest()
    let model = SessionStore(store: store, prefs: SessionPrefs(defaults: temporaryDefaults()))
    model.results = try JSONDecoder().decode([SessionInfo].self, from: Data(#"[{"id":"1","agent":"claude","title":"Build billing","cwd":"/fixture/api"},{"id":"2","agent":"codex","title":"Test checkout","cwd":"/fixture/web"}]"#.utf8))
    model.query = "bi"
    model.queryChanged()
    #expect(model.results.map(\.id) == ["1"])
    model.query = "w"
    model.queryChanged()
    #expect(model.results.map(\.id) == ["2"])
    model.searchTask?.cancel()
}

@MainActor @Test func shortSearchesAlsoFilterWithinAnAgentAndClearingRestoresRecentRows() throws {
    let store = AccountStore.forTest()
    let model = SessionStore(store: store, prefs: SessionPrefs(defaults: temporaryDefaults()))
    model.agent = "codex"
    model.results = try JSONDecoder().decode([SessionInfo].self, from: Data(#"[{"id":"1","agent":"codex","title":"Build billing"},{"id":"2","agent":"codex","title":"Test checkout"}]"#.utf8))
    model.query = "te"
    model.queryChanged()
    #expect(model.results.map(\.id) == ["2"])
    model.query = ""
    model.queryChanged()
    #expect(model.results.map(\.id) == ["1", "2"])
    model.searchTask?.cancel()
}
