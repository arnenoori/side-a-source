import Foundation
import SideAProtocol
import Testing
@testable import SideA

/// What `GET /v1/sessions/{id}/changes` hands a phone, whose token alone reads it: a secret's name, never its text.
@Suite struct PhoneChangesTests {
    private static let secret = "sk-made-up-value"

    @Test func aSecretFileIsANameWithoutLines() async throws {
        try await withRepository { repo in
            try repo.write([".env": "OLD=1", "main.swift": "let a = 1", "deploy/prod.pem": "old"])
            try repo.commit("First")
            try repo.write([".env": "KEY=\(Self.secret)", "main.swift": "let a = 2", "deploy/prod.pem": Self.secret,
                            ".netrc": Self.secret, "terraform.tfvars": Self.secret, ".ENV.local": Self.secret, "notes.md": "hello"])

            let raw = try await GitChanges.uncommitted(in: repo.path)
            #expect(text(raw).contains(Self.secret), "the Mac's own sheet still shows them")

            let shown = await GitChanges.forPhone(try await GitChanges.uncommitted(in: repo.path, forPhone: true), in: repo.path)
            #expect(!text(shown).contains(Self.secret))
            #expect(Set(shown.map(\.path)) == [".env", "main.swift", "deploy/prod.pem", ".netrc", "terraform.tfvars", ".ENV.local", "notes.md"])
            #expect(text(shown.filter { $0.path == "main.swift" }).contains("let a = 2"))
            #expect(text(shown.filter { $0.path == "notes.md" }).contains("hello"))
        }
    }

    @Test func soIsOneInACommitOrOnTheBranch() async throws {
        try await withRepository { repo in
            try repo.write(["main.swift": "let a = 1"])
            try repo.commit("First")
            try repo.git("switch", "--quiet", "--create", "work")
            try repo.write([".env": "KEY=\(Self.secret)", "main.swift": "let a = 2"])
            try repo.commit("Second")

            let commit = try #require(try await GitChanges.commits(in: repo.path).first)
            for raw in [try await GitChanges.commit(commit.id, in: repo.path), try await GitChanges.sinceBase(in: repo.path)] {
                #expect(text(raw).contains(Self.secret))
                let shown = await GitChanges.forPhone(raw, in: repo.path)
                #expect(!text(shown).contains(Self.secret))
                #expect(text(shown).contains("let a = 2"))
            }
        }
    }

    /// Renaming a secret to a harmless name, or linking one, doesn't make its text readable.
    @Test func aNewNameOrALinkDoesNotHelp() async throws {
        try await withRepository { repo in
            let body = (0..<20).map { "LINE\($0)=\(Self.secret)" }.joined(separator: "\n")
            try repo.write([".env": body, "main.swift": "let a = 1"])
            try repo.commit("First")
            try repo.git("mv", ".env", "sample.txt")
            try repo.write(["sample.txt": body + "\nMORE=\(Self.secret)", ".netrc": Self.secret])
            try FileManager.default.linkItem(atPath: repo.path + "/.netrc", toPath: repo.path + "/readme.txt")
            try FileManager.default.createSymbolicLink(atPath: repo.path + "/linked.txt", withDestinationPath: repo.path + "/.netrc")

            let shown = await GitChanges.forPhone(try await GitChanges.uncommitted(in: repo.path, forPhone: true), in: repo.path)
            #expect(!text(shown).contains(Self.secret))
        }
    }

    /// The file before a secret ends its lines the Windows way: the secret is still a file of its own.
    @Test func aSecretAfterAFileWithWindowsLineEndingsIsStillFound() async throws {
        try await withRepository { repo in
            try repo.write(["app.js": "one\r\ntwo\r", "server.key": "old"])
            try repo.commit("First")
            try repo.write(["app.js": "one\r\n2\r", "server.key": Self.secret, "win.txt": "a\r\nb\r"])
            try repo.git("add", "server.key")

            let shown = await GitChanges.forPhone(try await GitChanges.uncommitted(in: repo.path, forPhone: true), in: repo.path)
            #expect(!text(shown).contains(Self.secret))
            #expect(shown.map(\.path) == ["app.js", "server.key", "win.txt"])
            #expect(shown.first?.hunks.first?.lines == [" one", "-two", "+2"])
            #expect(shown.last?.hunks.first?.lines == ["+a", "+b"])
            #expect(shown.last?.additions == 2)
        }
    }

    /// A user's `diff.relative` leaves the session's own folder off the names, `.ssh` here.
    @Test func aFolderLeftOffTheNamesStillCounts() async throws {
        try await withRepository { repo in
            try repo.write([".ssh/work/config": "Host a", "main.swift": "let a = 1"])
            try repo.commit("First")
            try repo.git("config", "diff.relative", "true")
            try repo.write([".ssh/work/config": "Host \(Self.secret)"])

            let folder = repo.path + "/.ssh/work"
            let shown = await GitChanges.forPhone(try await GitChanges.uncommitted(in: folder, forPhone: true, home: repo.path), in: folder, home: repo.path)
            #expect(!text(shown).contains(Self.secret))
            #expect(shown.map(\.path) == [".ssh/work/config"])
        }
    }

    /// Dotfiles kept in a repository over the home folder: nothing hidden, and nothing untracked outside the session's folder.
    @Test func aRepositoryOverTheHomeFolderShowsOnlyTheSessionsOwnFiles() async throws {
        try await withRepository { repo in
            try repo.write([".zshrc": "alias a=b", "work/main.swift": "let a = 1"])
            try repo.commit("First")
            try repo.write([".zshrc": "export KEY=\(Self.secret)", "diary.txt": Self.secret, "work/new.swift": "let b = 1"])

            let work = repo.path + "/work"
            let shown = await GitChanges.forPhone(try await GitChanges.uncommitted(in: work, forPhone: true, home: repo.path), in: work, home: repo.path)
            #expect(!text(shown).contains(Self.secret))
            #expect(Set(shown.map(\.path)) == [".zshrc", "work/new.swift"])
            #expect(text(shown).contains("let b = 1"))
        }
    }

    private func text(_ files: [FileDiff]) -> String { files.flatMap(\.hunks).flatMap(\.lines).joined(separator: "\n") }

    private struct Repository {
        let path: String

        func write(_ files: [String: String]) throws {
            for (name, text) in files {
                let url = URL(fileURLWithPath: path).appendingPathComponent(name)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data((text + "\n").utf8).write(to: url)
            }
        }

        func commit(_ subject: String) throws {
            try git("add", "--all", "--force")
            try git("-c", "user.name=alex", "-c", "user.email=alex@example.com", "-c", "commit.gpgsign=false", "commit", "--quiet", "--message", subject)
        }

        func git(_ arguments: String...) throws {
            let run = Process()
            run.executableURL = URL(fileURLWithPath: GitChanges.git)
            run.arguments = ["-C", path, "-c", "core.hooksPath=/dev/null"] + arguments
            run.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin"]
            try run.run()
            run.waitUntilExit()
            #expect(run.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        }
    }

    private func withRepository(_ body: (Repository) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidea-changes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let repository = Repository(path: try #require(FileReads.real(folder.path)))
        try repository.git("init", "--quiet", "--initial-branch=main")
        try await body(repository)
    }
}
