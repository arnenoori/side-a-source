import Foundation
import SideAProtocol
import Testing

struct WorkspaceUpgradesCodableTests {
    @Test func promptCacheInfo() throws {
        try checkWire(PromptCacheInfo(expiresAt: 4_600.5, ttlSeconds: 3_600, poolExtended: true),
                      json: #"{"expiresAt":4600.5,"ttlSeconds":3600,"poolExtended":true}"#)
        try checkWire(PromptCacheInfo(expiresAt: 1_300, ttlSeconds: 300),
                      json: #"{"expiresAt":1300,"ttlSeconds":300,"poolExtended":false}"#)
    }

    @Test func subagentSummary() throws {
        try checkWire(SubagentSummary(id: "worker", name: "alex", status: .finished, failed: true),
                      json: #"{"id":"worker","name":"alex","status":"finished","failed":true}"#)
        try checkWire(SubagentSummary(id: "worker", name: "alex", status: .working),
                      json: #"{"id":"worker","name":"alex","status":"working","failed":false}"#)
    }

    @Test func sessionChanges() throws {
        let file = FileDiff(path: "Readme.md", oldPath: "Notes.md", change: .renamed, additions: 0, deletions: 0, hunks: [])
        let commit = GitCommitSummary(id: "abc1234", subject: "Rename notes", at: 999)
        let review = DiffReviewState(viewed: [file.path], updatedAt: 1_000)
        try checkWire(SessionChanges(scope: .commit, files: [file], commits: [commit], commitID: commit.id,
                                     running: true, note: "Showing one commit", review: review), json: #"""
            {
              "scope":"commit",
              "files":[{"path":"Readme.md","oldPath":"Notes.md","change":"renamed",
                        "additions":0,"deletions":0,"hunks":[],"truncated":false}],
              "commits":[{"id":"abc1234","subject":"Rename notes","at":999}],
              "commitID":"abc1234","running":true,"note":"Showing one commit",
              "review":{"viewed":["Readme.md"],"comments":[],"updatedAt":1000}
            }
            """#)
        try checkWire(SessionChanges(scope: .uncommitted, files: []),
                      json: #"{"scope":"uncommitted","files":[],"running":false}"#)
    }

    @Test func wireDiffComment() throws {
        try checkWire(diffComment, json: diffCommentJSON)
        try checkWire(WireDiffComment(id: "note-2", path: "Readme.md", scope: .turn, startLine: 8,
                                      body: "Keep this example", at: 1_001), json: #"""
            {"id":"note-2","path":"Readme.md","scope":"turn","startLine":8,"endLine":8,
             "side":"new","body":"Keep this example","at":1001}
            """#)
    }

    @Test func diffReviewState() throws {
        try checkWire(DiffReviewState(viewed: ["Readme.md", "Notes.md"], comments: [diffComment], updatedAt: 1_002),
                      json: """
            {"viewed":["Readme.md","Notes.md"],"comments":[\(diffCommentJSON)],"updatedAt":1002}
            """)
        try checkWire(DiffReviewState(), json: #"{"viewed":[],"comments":[],"updatedAt":0}"#)
    }

    @Test func pullRequestDetails() throws {
        let url = "https://github.com/you/demo/pull/7"
        let pull = PullRequest(url: url, number: 7, title: "Update notes", state: .open, checks: .failing)
        let checks = [
            PullRequestCheck(name: "build", state: .failing, conclusion: "FAILURE", detailsURL: "https://example.com/check/1"),
            PullRequestCheck(name: "lint", state: .pending),
        ]
        let comments = [
            PullRequestReviewComment(id: "c1", author: "alex", path: "Readme.md", line: 8, body: "Update the example",
                                     url: url + "#discussion_1", at: 1_000),
            PullRequestReviewComment(id: "c2", author: "you", body: "Thanks"),
        ]
        try checkWire(PullRequestDetails(pull: pull, checks: checks, comments: comments, fixChecksPrompt: "Fix build"),
                      json: #"""
            {
              "pull":{"url":"https://github.com/you/demo/pull/7","number":7,"title":"Update notes","state":"open","checks":"failing"},
              "checks":[{"name":"build","state":"failing","conclusion":"FAILURE","detailsURL":"https://example.com/check/1"},
                        {"name":"lint","state":"pending"}],
              "comments":[{"id":"c1","author":"alex","path":"Readme.md","line":8,"body":"Update the example",
                           "url":"https://github.com/you/demo/pull/7#discussion_1","at":1000},
                          {"id":"c2","author":"you","body":"Thanks"}],
              "fixChecksPrompt":"Fix build"
            }
            """#)
        try checkWire(PullRequestDetails(pull: PullRequest(url: "https://example.com/demo")), json: #"""
            {"pull":{"url":"https://example.com/demo"},"checks":[],"comments":[]}
            """#)
    }

    @Test func quickCommandsList() throws {
        let prompt = QuickCommand(id: "review", label: "Review", text: "Review the changes")
        let action = QuickCommand(id: "status", label: "Status", text: "git status", kind: .shell,
                                  scope: .project, project: "demo", agent: .codex, submitImmediately: true)
        let promptJSON = """
            {"id":"review","label":"Review","text":"Review the changes","kind":"prompt","scope":"global","submitImmediately":false}
            """
        try checkWire(QuickCommandsList(commands: [prompt], projectActions: [action]), json: """
            {"commands":[\(promptJSON)],"projectActions":[
              {"id":"status","label":"Status","text":"git status","kind":"shell","scope":"project",
               "project":"demo","agent":"codex","submitImmediately":true}]}
            """)
        try checkWire(QuickCommandsList(commands: [prompt]), json: #"{"commands":[\#(promptJSON)]}"#)
    }

    @Test func directoryListing() throws {
        let entries = [
            DirectoryEntry(name: "examples", path: "docs/examples", isDirectory: true),
            DirectoryEntry(name: "Readme.md", path: "docs/Readme.md", isDirectory: false, bytes: 42),
        ]
        try checkWire(DirectoryListing(dir: "docs", entries: entries, truncated: true), json: #"""
            {"dir":"docs","truncated":true,"entries":[
              {"name":"examples","path":"docs/examples","isDirectory":true},
              {"name":"Readme.md","path":"docs/Readme.md","isDirectory":false,"bytes":42}]}
            """#)
    }

    @Test func doctorReport() throws {
        let checks = [
            DoctorCheck(id: "hosting", title: "Hosting", status: .ok, detail: "Available"),
            DoctorCheck(id: "hooks", title: "Hooks", status: .warning, detail: "Disabled", fixHint: "Enable hooks in Settings"),
        ]
        try checkWire(DoctorReport(checkedAt: 1_000, checks: checks), json: #"""
            {"checkedAt":1000,"checks":[
              {"id":"hosting","title":"Hosting","status":"ok","detail":"Available"},
              {"id":"hooks","title":"Hooks","status":"warning","detail":"Disabled","fixHint":"Enable hooks in Settings"}]}
            """#)
    }

    @Test func muteRequestAndSessionLineageGrouping() throws {
        try checkWire(MuteRequest(muted: true), json: #"{"muted":true}"#)
        struct Row: Identifiable, Equatable { let id: String; let parent: String? }
        let rows = [
            Row(id: "root", parent: nil),
            Row(id: "child-1", parent: "root"),
            Row(id: "child-1", parent: "root"),
            Row(id: "grandchild", parent: "child-1"),
            Row(id: "orphan", parent: "missing"),
            Row(id: "cyc-a", parent: "cyc-b"),
            Row(id: "cyc-b", parent: "cyc-a"),
        ]
        let grouped = SessionLineage.group(rows, id: \.id, parentID: \.parent)
        #expect(grouped.map(\.item.id) == ["root", "orphan", "cyc-a", "cyc-b"])
        #expect(grouped.first?.children.map(\.id) == ["child-1", "child-1", "grandchild"])
        let startWithoutBranch = try JSONEncoder().encode(StartHosted(cwd: "/tmp/demo", agent: .claude, worktree: true))
        #expect(String(decoding: startWithoutBranch, as: UTF8.self).contains("baseBranch") == false)
        let startWithBranch = StartHosted(cwd: "/tmp/demo", agent: .claude, worktree: true, baseBranch: "main")
        let decodedStart = try JSONDecoder().decode(StartHosted.self, from: try JSONEncoder().encode(startWithBranch))
        #expect(decodedStart.baseBranch == "main")
        #expect(SessionLineage.summary(working: 1, waiting: 0, total: 2) == "2 workers · 1 working")
        #expect(SessionLineage.summary(working: 0, waiting: 1, total: 1) == "1 worker · 1 needs you")
        #expect(SessionLineage.summary(working: 0, waiting: 0, total: 3) == "3 workers · all done")
    }

    @Test func remoteSessionWorkspaceFields() throws {
        var session = RemoteSession(id: "child", agent: .claude, title: "Update notes", project: "demo", status: .finished)
        session.cache = PromptCacheInfo(expiresAt: 4_600, ttlSeconds: 3_600, poolExtended: true)
        session.parentSessionID = "parent"
        session.subagents = [SubagentSummary(id: "worker", name: "alex", status: .working)]
        session.checkpoint = "Examples updated"
        for unread in [false, true] {
            session.unread = unread
            try checkWire(session, json: """
                {\(sessionFieldsJSON),
                 "cache":{"expiresAt":4600,"ttlSeconds":3600,"poolExtended":true},
                 "parentSessionID":"parent","subagents":[{"id":"worker","name":"alex","status":"working","failed":false}],
                 "checkpoint":"Examples updated","unread":\(unread)}
                """)
        }
    }

    @Test func olderRemoteSessionOmitsWorkspaceFields() throws {
        let session = RemoteSession(id: "child", agent: .claude, title: "Update notes", project: "demo", status: .finished)
        let decoded = try checkWire(session, json: "{\(sessionFieldsJSON)}")
        #expect(decoded.cache == nil)
        #expect(decoded.parentSessionID == nil)
        #expect(decoded.subagents == nil)
        #expect(decoded.checkpoint == nil)
        #expect(decoded.unread == nil)
    }

    private var sessionFieldsJSON: String {
        """
        "id":"child","agent":"claude","title":"Update notes","project":"demo","status":"finished",
        "worktree":false,"headless":false,"openRequests":[],"abilities":[]
        """
    }

    private var diffComment: WireDiffComment {
        WireDiffComment(id: "note-1", path: "Readme.md", scope: .branch, startLine: 2, endLine: 5,
                        side: .old, body: "Keep these notes", quote: "Example", at: 1_000)
    }

    private var diffCommentJSON: String {
        """
        {"id":"note-1","path":"Readme.md","scope":"branch","startLine":2,"endLine":5,
         "side":"old","body":"Keep these notes","quote":"Example","at":1000}
        """
    }

    @discardableResult
    private func checkWire<Value: Codable & Equatable>(_ value: Value, json: String,
                                                      sourceLocation: SourceLocation = #_sourceLocation) throws -> Value {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(value)
        let fixture = Data(json.utf8)
        let object = try JSONSerialization.jsonObject(with: fixture)
        let expected = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])

        #expect(String(decoding: encoded, as: UTF8.self) == String(decoding: expected, as: UTF8.self),
                sourceLocation: sourceLocation)
        let decoder = JSONDecoder()
        #expect(try decoder.decode(Value.self, from: encoded) == value, sourceLocation: sourceLocation)
        let decoded = try decoder.decode(Value.self, from: fixture)
        #expect(decoded == value, sourceLocation: sourceLocation)
        return decoded
    }
}
