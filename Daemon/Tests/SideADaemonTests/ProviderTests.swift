import Foundation
import SideACore
import SideAProtocol
import Testing
@testable import SideADaemonKit

@Test func antigravityTmuxUsesAgyAndPassesItsInteractivePromptAsOneArgument() async throws {
    let folder = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let tmux = HostedTmux(root: folder)
    let fake = folder.appendingPathComponent("agy")
    try Data("#!/bin/sh\nprintf '<%s>\\n' \"$@\"\n".utf8).write(to: fake)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
    var start = HostedTmux.Start(agent: .antigravity, cwd: folder.path, mode: .new(model: "gemini"))
    start.arguments = Hosting.arguments(start.agent, start.mode)
    start.prompt = "Explain 'this'\nwithout changes"
    let launcher = try await tmux.launchScript(start, folder: folder)
    let result = await Run.process("/bin/sh", ["-c", launcher], environment: ["PATH": "\(folder.path):/usr/bin:/bin"])
    #expect(result.status == 0)
    #expect(result.output == "<--model>\n<gemini>\n<-i>\n<Explain 'this'\nwithout changes>\n")

    let fork = HostedTmux.Start(agent: .antigravity, cwd: folder.path, mode: .fork("conversation"))
    await #expect(throws: HostedTmux.Failure.refused("Antigravity doesn't support forking.")) { try await tmux.start(fork) }
}

@Test func unsupportedProvidersNeverSelectOrReceiveClaudeLogins() throws {
    let home = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let book = AccountBook(state: home.appendingPathComponent("state"), home: home)
    let logins = DaemonLogins(book: book, selector: .configDir, home: home, environment: [:], held: home.appendingPathComponent("held"))
    let login = #"{"claudeAiOauth":{"accessToken":"fixture","expiresAt":4102444800000}}"#
    try FileManager.default.createDirectory(at: logins.ownFolder, withIntermediateDirectories: true)
    try Data(login.utf8).write(to: logins.ownFolder.appendingPathComponent(".credentials.json"))
    try Data(#"{"oauthAccount":{"emailAddress":"you@example.com"}}"#.utf8).write(to: home.appendingPathComponent(".claude.json"))
    #expect(logins.hasAny(.claude))
    #expect(logins.account(of: .claude, slot: nil)?.wire.email == "you@example.com")
    let arrival = MoveLogin(email: "you@example.com", name: "Work", login: login)
    for agent in [AgentProvider.antigravity, .custom, .unknown] {
        #expect(logins.account(of: agent, slot: nil) == nil)
        #expect(logins.signedIn(agent, email: arrival.email) == nil)
        #expect(logins.fallback(agent) == nil)
        #expect(!logins.hasAny(agent))
        #expect(throws: MoveFailure.self) { try logins.receive(arrival, agent: agent) }
    }
    #expect(book.load().isEmpty)
}

@Test(.timeLimit(.minutes(1))) func daemonACPLauncherRoundTripsStdioAndReportsExit() async throws {
    let folder = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
    let inherited = fcntl(file.fileDescriptor, F_DUPFD, 64)
    try #require(inherited >= 64)
    defer { close(inherited) }
    let config = ACPProcessLaunchConfig(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", #"""
        trap '' TERM
        [ "$ROUND_TRIP" = "enabled" ] && [ . -ef "$1" ] && [ ! -e "/dev/fd/$2" ] || exit 2
        IFS= read -r request || exit 3
        printf '%s\n' "$request"
        printf 'ok' >&2
        exit 7
        """#, "sh", folder.path, String(inherited)], environment: ["ROUND_TRIP": "enabled"], workingDirectory: folder)
    let transport = try ProcessACPTransport(config: config, launcher: DaemonACPProcessLauncher.launch)
    let request = ACPMessage.request(id: .number(1), method: "initialize", params: nil)
    try await transport.send(request)
    var events = transport.events.makeAsyncIterator()
    #expect(await events.next() == .message(request))
    #expect(await events.next() == .disconnected(ACPDisconnect(exitStatus: 7, stderrBytes: 2)))
    #expect(await events.next() == nil)
    await transport.close()
}
