import Foundation
@testable import SideA
import Testing

@Test func fileMentionsAndHandoffNeverRunRepoMonitorOrTextconv() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("git-monitor-\(UUID().uuidString)")
    let repo = base.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }

    func script(_ name: String, touching marker: URL, extra: String = "") throws -> URL {
        let url = base.appendingPathComponent(name)
        try "#!/bin/sh\ntouch '\(marker.path)'\n\(extra)".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    let monitorRan = base.appendingPathComponent("monitor-ran")
    let textconvRan = base.appendingPathComponent("textconv-ran")
    let extDiffRan = base.appendingPathComponent("extdiff-ran")
    let monitor = try script("monitor.sh", touching: monitorRan)
    let textconv = try script("textconv.sh", touching: textconvRan, extra: "cat \"$1\"\n")
    let extDiff = try script("extdiff.sh", touching: extDiffRan)

    let environment = ["HOME": base.path, "GIT_CONFIG_NOSYSTEM": "1",
                       "GIT_AUTHOR_NAME": "you", "GIT_AUTHOR_EMAIL": "you@example.com",
                       "GIT_COMMITTER_NAME": "you", "GIT_COMMITTER_EMAIL": "you@example.com"]
    func git(_ args: [String]) async {
        let run = await HostedSessions.process("/usr/bin/git", ["-C", repo.path] + args, environment: environment, timeout: 10)
        #expect(run.status == 0, "\(args): \(run.errors)")
    }

    await git(["init", "-q", "-b", "main"])
    try "*.txt diff=probe\n".write(to: repo.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
    try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
    await git(["add", "."])
    await git(["commit", "-q", "-m", "init"])
    await git(["config", "core.fsmonitor", monitor.path])
    await git(["config", "diff.probe.textconv", textconv.path])
    await git(["config", "diff.external", extDiff.path])
    try "two\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

    let listed = try #require(await FileMentions.gitListed(repo.path, timeout: 10))
    #expect(listed.contains("a.txt"))
    let summary = try #require(await SessionCommands.changes(repo.path))
    #expect(summary.contains("a.txt"))
    #expect(!FileManager.default.fileExists(atPath: monitorRan.path))
    #expect(!FileManager.default.fileExists(atPath: textconvRan.path))
    #expect(!FileManager.default.fileExists(atPath: extDiffRan.path))
}
