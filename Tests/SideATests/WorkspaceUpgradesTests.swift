import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

struct WorkspaceUpgradesTests {
    @Test func cacheTTLDependsOnProviderAndPoolMode() {
        #expect(PromptCache.info(agent: .claude, status: .finished, lastReplyAt: 1_000, poolMode: false, now: 1_001)
                == PromptCacheInfo(expiresAt: 1_300, ttlSeconds: 300, poolExtended: false))
        #expect(PromptCache.info(agent: .claude, status: .finished, lastReplyAt: 1_000, poolMode: true, now: 1_001)
                == PromptCacheInfo(expiresAt: 4_600, ttlSeconds: 3_600, poolExtended: true))
        for poolMode in [false, true] {
            #expect(PromptCache.info(agent: .codex, status: .idle, lastReplyAt: 1_000, poolMode: poolMode, now: 1_001)
                    == PromptCacheInfo(expiresAt: 1_300, ttlSeconds: 300, poolExtended: false))
            #expect(PromptCache.ttlSeconds(for: .unknown, poolMode: poolMode) == nil)
        }
    }

    @Test(arguments: [SessionStatus.working, .starting, .exited])
    func cacheIsHiddenOutsideSettledSessions(status: SessionStatus) {
        #expect(PromptCache.info(agent: .claude, status: status, lastReplyAt: 1_000, poolMode: false, now: 1_001) == nil)
    }

    @Test func cacheWarmthUsesExpiryAndRoundsFractionalSecondsUp() {
        let cache = PromptCacheInfo(expiresAt: 1_300, ttlSeconds: 300)
        #expect(PromptCache.warmth(of: cache, now: 1_239.5) == .warm(remainingSeconds: 61))
        #expect(PromptCache.warmth(of: cache, now: 1_240) == .expiringSoon(remainingSeconds: 60))
        #expect(PromptCache.warmth(of: cache, now: 1_299.5) == .expiringSoon(remainingSeconds: 1))
        #expect(PromptCache.warmth(of: cache, now: 1_300) == .cold)
        #expect(PromptCache.warmth(of: cache, now: 1_301) == .cold)
        #expect(PromptCache.info(agent: .claude, status: .idle, lastReplyAt: 1_000, poolMode: false, now: 1_300) == nil)
        #expect(PromptCache.info(agent: .claude, status: .idle, lastReplyAt: nil, poolMode: false, now: 1_001) == nil)
    }

    @Test func cacheCountdownPadsSecondsAndClampsExpiredValues() {
        #expect(PromptCache.countdownText(remainingSeconds: 3_600) == "60:00")
        #expect(PromptCache.countdownText(remainingSeconds: 65) == "1:05")
        #expect(PromptCache.countdownText(remainingSeconds: 9) == "0:09")
        #expect(PromptCache.countdownText(remainingSeconds: -1) == "0:00")
    }

    @Test func fixChecksPromptCapsDisplayedFailuresAtTwelve() throws {
        let failures = (1...14).map { PullRequestCheck(name: "job-\($0)", state: .failing) }
        let pull = PullRequest(url: pullURL)
        let prompt = try #require(PullRequestPrompts.fixChecksPrompt(pull: pull, checks: failures))
        let bullets = prompt.split(separator: "\n").filter { $0.hasPrefix("- ") }.map(String.init)
        #expect(bullets == (1...12).map { "- job-\($0)" } + ["- … and 2 more failing checks"])
    }

    @Test func reviewCommentPromptIncludesFileAndLineAndRedactsSecrets() {
        let comment = PullRequestReviewComment(id: "review", author: "alex", path: "docs/Readme.md", line: 8,
                                               body: "  Remove token=\(fakeSecret)\nUse a placeholder.  ")
        let prompt = PullRequestPrompts.reviewCommentPrompt(pull: PullRequest(url: pullURL), comment: comment)
        #expect(prompt.hasPrefix("Address this review comment from @alex on PR #7 at `docs/Readme.md:L8`:"))
        #expect(prompt.contains("> Remove token=[redacted]\n> Use a placeholder."))
        #expect(prompt.contains(fakeSecret) == false)
    }

    @Test func quickCommandsPersistAcrossFreshStores() throws {
        try withWorkspace { root in
            let url = root.appendingPathComponent("commands.json")
            let store = QuickCommandsStore(url: url)
            let command = QuickCommand(id: "notes", label: "Review notes", text: "Review the notes", scope: .project,
                                       project: "demo", agent: .codex, submitImmediately: true)
            #expect(store.list().isEmpty)
            try store.replace([command])
            #expect(QuickCommandsStore(url: url).list() == [command])
            try store.replace([])
            #expect(QuickCommandsStore(url: url).list().isEmpty)
        }
    }

    @Test func quickCommandsRejectShellControlCharactersAndDeduplicateTrimmedIDs() throws {
        try withWorkspace { root in
            let url = root.appendingPathComponent("commands.json")
            let inputs = [
                QuickCommand(id: " notes ", label: " Review notes ", text: " Read the notes\nReport changes "),
                QuickCommand(id: "notes", label: "Duplicate", text: "Skip"),
                QuickCommand(id: "newline", label: "Shell newline", text: "git status\ngit diff", kind: .shell),
                QuickCommand(id: "escape", label: "Shell\u{1B}escape", text: "git status", kind: .shell),
                QuickCommand(id: "shell", label: "Status", text: "git status", kind: .shell),
            ]
            let expected = [
                QuickCommand(id: "notes", label: "Review notes", text: "Read the notes\nReport changes"),
                QuickCommand(id: "shell", label: "Status", text: "git status", kind: .shell),
            ]
            let saved = try QuickCommandsStore(url: url).replace(inputs)
            #expect(saved == expected)
            #expect(QuickCommandsStore(url: url).list() == expected)
        }
    }

    @Test func quickCommandsRankProjectThenLabelPrefixThenAlphabetically() {
        let commands = [
            QuickCommand(id: "other-project", label: "Build demo", text: "Run", scope: .project, project: "other"),
            QuickCommand(id: "other-agent", label: "Build demo", text: "Run", agent: .claude),
            QuickCommand(id: "unmatched", label: "Review", text: "Read the changes"),
            QuickCommand(id: "project-body", label: "Alpha", text: "Run the build", scope: .project, project: "demo"),
            QuickCommand(id: "global-prefix", label: "Build", text: "Run"),
            QuickCommand(id: "project-prefix-b", label: "Build notes", text: "Run", scope: .project, project: "demo"),
            QuickCommand(id: "project-prefix-a", label: "Build docs", text: "Run", scope: .project, project: "demo", agent: .codex),
            QuickCommand(id: "global-body", label: "About", text: "Read the build log"),
        ]
        let matches = QuickCommandsStore.matching(commands, project: "DEMO", agent: .codex, query: "  BuIlD  ")
        #expect(matches.map(\.id) == ["project-prefix-a", "project-prefix-b", "project-body", "global-prefix", "global-body"])
    }

    @Test func diffReviewPersistsViewedFilesAndLineRanges() throws {
        try withWorkspace { root in
            let url = root.appendingPathComponent("review.json")
            let store = DiffReviewStore(url: url)
            let expected = DiffReviewState(viewed: ["Readme.md", "Notes.md"], comments: [rangeComment], updatedAt: 1_002)
            let incoming = DiffReviewState(viewed: [" Readme.md ", "Notes.md", "Readme.md"], comments: [rangeComment])
            let saved = try store.save(incoming, for: "session", now: 1_002)
            #expect(saved == expected)
            #expect(DiffReviewStore(url: url).state(for: "session") == expected)
            #expect(DiffReviewStore(url: url).state(for: "other") == DiffReviewState())
            try store.save(DiffReviewState(), for: "session", now: 1_003)
            #expect(DiffReviewStore(url: url).state(for: "session") == DiffReviewState())
        }
    }

    @Test func diffReviewRetainsOnlyTheMostRecentlyUpdatedSessions() throws {
        try withWorkspace { root in
            let url = root.appendingPathComponent("review.json")
            let store = DiffReviewStore(url: url)
            let state = DiffReviewState(viewed: ["Readme.md"])
            let cap = 120
            for index in 0..<cap {
                try store.save(state, for: "session-\(index)", now: 1_000 + Double(index))
            }
            try store.save(state, for: "session-0", now: 2_000)
            try store.save(state, for: "new-session", now: 2_001)

            let reloaded = DiffReviewStore(url: url)
            #expect(reloaded.state(for: "session-1") == DiffReviewState())
            #expect(reloaded.state(for: "session-0").updatedAt == 2_000)
            #expect(reloaded.state(for: "new-session").updatedAt == 2_001)
            for index in 2..<cap {
                #expect(reloaded.state(for: "session-\(index)").viewed == ["Readme.md"])
            }
        }
    }

    @Test func diffReviewMessageFormatsRangesRemovedLinesAndQuotes() {
        let single = WireDiffComment(id: "note-2", path: "Notes.md", scope: .branch, startLine: 8,
                                     body: "Add a link.", quote: "  ", at: 1_001)
        #expect(DiffReviewStore.formatMessage([rangeComment, single]) == """
            Please address these diff review notes:

            - `Readme.md:L2-L5` (removed): Keep the example.
              > `Old example`
            - `Notes.md:L8`: Add a link.
            """)
        #expect(DiffReviewStore.formatMessage([]).isEmpty)
    }

    @Test func checkpointRedactsSecretsBeforeApplyingTheCharacterCap() throws {
        try withWorkspace { root in
            let url = root.appendingPathComponent("metadata.json")
            let store = SessionMetaStore(url: url)
            store.setCheckpoint("  token=\(fakeSecret)\n\(String(repeating: "x", count: 200))  ", for: "child", now: 1_000)
            let checkpoint = try #require(SessionMetaStore(url: url).entry(for: "child")?.checkpoint)
            let prefix = "token=[redacted] "
            #expect(checkpoint == prefix + String(repeating: "x", count: 160 - prefix.count))
            #expect(checkpoint.contains(fakeSecret) == false)
        }
    }

    @Test func sessionMetaRejectsSelfParentWithoutDiscardingPriorParent() throws {
        try withWorkspace { root in
            let url = root.appendingPathComponent("metadata.json")
            let store = SessionMetaStore(url: url)
            store.setParent("child", for: "child", now: 1_000)
            #expect(store.entry(for: "child") == nil)
            store.setParent(" parent ", for: "child", now: 1_001)
            store.setParent(" child ", for: "child", now: 1_002)
            #expect(SessionMetaStore(url: url).entry(for: "child")?.parentSessionID == "parent")
        }
    }

    @Test func sessionMetaReadAcknowledgementIsMonotonicAndPersists() throws {
        try withWorkspace { root in
            let url = root.appendingPathComponent("metadata.json")
            let store = SessionMetaStore(url: url)
            #expect(store.isUnread(session: "child", lastReplyAt: 1_000, status: .finished))
            #expect(store.isUnread(session: "child", lastReplyAt: nil, status: .finished) == false)
            store.acknowledgeRead(for: "child", at: 1_000)
            store.acknowledgeRead(for: "child", at: 999)

            let reloaded = SessionMetaStore(url: url)
            #expect(reloaded.entry(for: "child")?.lastReadAt == 1_000)
            #expect(reloaded.isUnread(session: "child", lastReplyAt: 1_000, status: .finished) == false)
            for status in [SessionStatus.finished, .waiting, .idle] {
                #expect(reloaded.isUnread(session: "child", lastReplyAt: 1_001, status: status))
            }
            #expect(reloaded.isUnread(session: "child", lastReplyAt: 1_001, status: .working) == false)
        }
    }

    @Test func fileExplorerSortsDirectoriesFirstAndHidesPrivateEntries() throws {
        try withWorkspace { root in
            let files = FileManager.default
            for name in ["zeta", "Beta", ".git"] {
                try files.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
            }
            for name in ["Notes.md", "alpha.txt", ".env", ".env.local", "demo.pem"] {
                try Data("demo".utf8).write(to: root.appendingPathComponent(name))
            }
            let listing = try FileExplorer.list("", in: root.path).get()
            #expect(listing == DirectoryListing(dir: "", entries: [
                DirectoryEntry(name: "Beta", path: "Beta", isDirectory: true),
                DirectoryEntry(name: "zeta", path: "zeta", isDirectory: true),
                DirectoryEntry(name: "alpha.txt", path: "alpha.txt", isDirectory: false, bytes: 4),
                DirectoryEntry(name: "Notes.md", path: "Notes.md", isDirectory: false, bytes: 4),
            ]))
        }
    }

    @Test func fileExplorerRejectsTraversalAndSymlinksOutsideTheRoot() throws {
        try withWorkspace { base in
            let files = FileManager.default
            let root = base.appendingPathComponent("demo")
            let outside = base.appendingPathComponent("demo-sibling")
            try files.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
            try files.createDirectory(at: outside, withIntermediateDirectories: false)
            try Data("demo".utf8).write(to: root.appendingPathComponent("docs/Readme.md"))
            try files.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)

            let listing = try FileExplorer.list("docs", in: root.path).get()
            #expect(listing.entries.map(\.path) == ["docs/Readme.md"])
            #expect(FileExplorer.list("../demo-sibling", in: root.path) == .failure(.outside))
            #expect(FileExplorer.list("docs/../docs", in: root.path) == .failure(.outside))
            #expect(FileExplorer.list("linked", in: root.path) == .failure(.outside))
            let rootListing = try FileExplorer.list("", in: root.path).get()
            #expect(rootListing.entries.map(\.name) == ["docs"])
        }
    }

    /// The phone's token alone lists folders, so nothing the file viewer would refuse is named, folders included.
    @Test func fileExplorerListsNothingTheFileViewerRefuses() throws {
        try withWorkspace { root in
            let files = FileManager.default
            for name in ["src", ".ssh", ".aws", ".Codex", ".azure", ".github"] {
                try files.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
            }
            for name in ["main.swift", ".netrc", ".NPMRC", "id_ecdsa", "prod.tfvars", "secrets.yaml", ".zsh_history", "service-account.json", ".swiftlint.yml"] {
                try Data("demo".utf8).write(to: root.appendingPathComponent(name))
            }
            try files.createSymbolicLink(at: root.appendingPathComponent("keys"), withDestinationURL: root.appendingPathComponent(".ssh"))

            let listing = try FileExplorer.list("", in: root.path).get()
            #expect(Set(listing.entries.map(\.name)) == [".github", "src", "main.swift", ".swiftlint.yml"])
            for folder in [".ssh", ".aws", ".Codex", ".azure", ".Git", "keys"] {
                #expect(throws: FileExplorer.Failure.self, "\(folder)") { try FileExplorer.list(folder, in: root.path).get() }
            }
        }
    }

    @Test func fileExplorerShowsNothingHiddenOfTheHomeFolder() throws {
        try withWorkspace { base in
            let files = FileManager.default
            for name in ["Library/Mail", ".config/gh", ".claude", "work/.github", "Documents"] {
                try files.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            let home = try #require(FileReads.real(base.path))
            let listing = try FileExplorer.list("", in: home, home: home).get()
            #expect(listing.entries.map(\.name) == ["Documents", "work"])
            #expect(try FileExplorer.list("work", in: home, home: home).get().entries.isEmpty)
            #expect(try FileExplorer.list("", in: home + "/work", home: home).get().entries.map(\.name) == [".github"])
            for folder in ["Library", "Library/Mail", ".config", ".claude"] {
                #expect(FileExplorer.list(folder, in: home, home: home) == .failure(.outside), "\(folder)")
            }
        }
    }

    @Test func pullRequestDetailsParsesChecksCommentsAndReviews() throws {
        let json = #"""
            {
              "number":7,"title":"Update notes","state":"OPEN","isDraft":true,
              "statusCheckRollup":[
                {"name":" lint ","status":"COMPLETED","conclusion":"SUCCESS"},
                {"context":"ci/build","state":"ERROR","targetUrl":"https://example.com/check/1"},
                {"name":"package","status":"IN_PROGRESS","conclusion":""}
              ],
              "comments":[
                {"id":"c1","author":{"login":"alex"},"body":" Use token=fixture-secret-value here. ",
                 "url":"https://example.com/comment/1","createdAt":"2024-01-01T00:00:00Z"},
                {"id":"c2","body":" "}
              ],
              "reviews":[
                {"id":"r1","author":{"login":"you"},"body":"Update the example.","state":"CHANGES_REQUESTED",
                 "submittedAt":"2024-01-01T00:01:00Z"}
              ]
            }
            """#
        let details = try #require(PullRequests.parseDetails(Data(json.utf8), url: pullURL))
        #expect(details.pull == PullRequest(url: pullURL, number: 7, title: "Update notes", state: .draft, checks: .failing))
        #expect(details.checks == [
            PullRequestCheck(name: "lint", state: .passing, conclusion: "SUCCESS"),
            PullRequestCheck(name: "ci/build", state: .failing, conclusion: "ERROR", detailsURL: "https://example.com/check/1"),
            PullRequestCheck(name: "package", state: .pending, conclusion: ""),
        ])
        #expect(details.comments == [
            PullRequestReviewComment(id: "c1", author: "alex", body: "Use token=[redacted] here.",
                                     url: "https://example.com/comment/1", at: 1_704_067_200),
            PullRequestReviewComment(id: "r1", author: "you", body: "Update the example.", at: 1_704_067_260),
        ])
        let prompt = try #require(details.fixChecksPrompt)
        #expect(prompt.hasPrefix("Fix the failing CI checks on PR #7 (Update notes):"))
        #expect(prompt.split(separator: "\n").filter { $0.hasPrefix("- ") }
                == ["- ci/build [error] — https://example.com/check/1"])
    }

    @Test func pullRequestDetailsOmitsFixPromptWhenAllChecksPass() throws {
        let json = #"{"state":"MERGED","statusCheckRollup":[{"context":"ci/build","state":"SUCCESS"}]}"#
        let details = try #require(PullRequests.parseDetails(Data(json.utf8), url: pullURL))
        #expect(details.pull.state == .merged)
        #expect(details.pull.checks == .passing)
        #expect(details.comments.isEmpty)
        #expect(details.fixChecksPrompt == nil)
        #expect(PullRequests.parseDetails(Data("invalid JSON".utf8), url: pullURL) == nil)
    }

    @Test func storesReloadAfterExternalCLIWrite() throws {
        try withWorkspace { root in
            let metaURL = root.appendingPathComponent("session-meta.json")
            let meta = SessionMetaStore(url: metaURL)
            #expect(meta.entry(for: "s1") == nil)

            let externalMeta = SessionMetaStore(url: metaURL)
            externalMeta.setCheckpoint("Ready for review", for: "s1", now: 2_000)
            #expect(meta.entry(for: "s1")?.checkpoint == "Ready for review")

            let cmdURL = root.appendingPathComponent("quick-commands.json")
            let commands = QuickCommandsStore(url: cmdURL)
            #expect(commands.list().isEmpty)

            let externalCmds = QuickCommandsStore(url: cmdURL)
            try externalCmds.replace([QuickCommand(id: "cli", label: "Run tests", text: "swift test")])
            #expect(commands.list().map(\.id) == ["cli"])
        }
    }

    @Test func reviewHardeningCoversSubscriberCacheAndHiddenDirectoryTraversal() throws {
        #expect(PromptCache.info(agent: .claude, status: .finished, lastReplyAt: 1_000, poolMode: false, subscriber: true, now: 1_001)
                == PromptCacheInfo(expiresAt: 4_600, ttlSeconds: 3_600, poolExtended: true))
        try withWorkspace { root in
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".git/refs"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
            #expect(FileExplorer.list(".git", in: root.path) == .failure(.outside))
            #expect(FileExplorer.list(".git/refs", in: root.path) == .failure(.outside))
            #expect(FileExplorer.list("node_modules", in: root.path) == .failure(.outside))
        }
    }

    @Test func attentionPolicySuppressesMutedSnoozedCoordinatorAndActiveSurface() {
        let mutedQuiet = AttentionPolicy.evaluate(.init(status: .finished, settlesTurn: true, muted: true))
        #expect(mutedQuiet == .quiet(.muted))
        // Blocking approvals still surface even when a session is muted so agents don't silently stall.
        #expect(AttentionPolicy.evaluate(.init(status: .waiting, hasOpenRequest: true, muted: true)).deliverPush)

        let snoozedQuiet = AttentionPolicy.evaluate(.init(status: .finished, settlesTurn: true, snoozed: true))
        #expect(snoozedQuiet == .quiet(.snoozed))
        #expect(AttentionPolicy.evaluate(.init(status: .waiting, snoozed: true)).deliverPush)

        let childQuiet = AttentionPolicy.evaluate(.init(status: .finished, settlesTurn: true, coordinatorOwned: true))
        #expect(childQuiet == .quiet(.coordinatorOwned))
        #expect(AttentionPolicy.evaluate(.init(status: .working, hasOpenRequest: true, coordinatorOwned: true)).deliverPush)

        let macActive = AttentionPolicy.evaluate(.init(status: .finished, settlesTurn: true, viewedOnMac: true, macForeground: true))
        #expect(macActive == .quiet(.viewedOnActiveSurface))
        #expect(AttentionPolicy.evaluate(.init(status: .finished, settlesTurn: true, viewedOnMac: true, macForeground: false)).deliverPush)

        let phoneUrgent = AttentionPolicy.evaluate(.init(status: .waiting, hasOpenRequest: true, viewedOnPhone: true))
        #expect(phoneUrgent.deliverNotch && !phoneUrgent.deliverPush && !phoneUrgent.deliverMacBanner)
    }

    private let pullURL = "https://github.com/you/demo/pull/7"
    private let fakeSecret = "fixture-secret-value"

    private var rangeComment: WireDiffComment {
        WireDiffComment(id: "note-1", path: "Readme.md", scope: .branch, startLine: 2, endLine: 5,
                        side: .old, body: "Keep the example.", quote: " Old example ", at: 1_000)
    }

    private func withWorkspace(_ body: (URL) throws -> Void) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("sidea-workspace-tests-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do {
                try files.removeItem(at: root)
            } catch {
                Issue.record(error)
            }
        }
        try body(root)
    }
}
