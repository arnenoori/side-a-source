import Foundation
import Testing
@testable import SideADaemonKit

@Test func aRefusedOptionIsNamedAndNothingElse() {
    #expect(DaemonCLI.refusal(["run", "--port", "4", "--prot", "5"]) == "there's no option \"--prot\".")
    #expect(DaemonCLI.refusal(["--bogus"]) == "there's no option \"--bogus\".")
    #expect(DaemonCLI.refusal(["run", "--account-selector", "nope"]) == "--account-selector takes configdir or securestorage.")
    #expect(DaemonCLI.refusal(["run", "--account-selector", "configdir", "--bogus"]) == "there's no option \"--bogus\".")
}

/// A second `sidead run` used to take the control socket away from the one that runs, also on another port.
@Test func aSecondDaemonLeavesTheRunningOnesSocketAlone() async throws {
    try await withDaemon { daemon, directory in
        let paths = DaemonPaths(state: directory, socket: directory.appendingPathComponent("c.sock"))
        let control = try await ControlServer.start(daemon: daemon, path: paths.socket.path)
        let options = try #require(DaemonCLI.parse(["run", "--port", "0", "--no-relay", "--no-discover"]))
        #expect(await DaemonCLI.run(options, paths) == 1)
        let client = try ControlClient(path: paths.socket.path)
        client.send(["cmd": "status"])
        #expect((client.receive()?["status"] as? [String: String])?["port"] == String(daemon.port))
        try await control.stop()
    }
}
