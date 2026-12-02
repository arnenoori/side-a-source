import Foundation
@testable import SideA

extension AccountStore {
    /// A demo store with a folder of its own. `AccountStore(demo: true)` alone puts every store in the run in one folder,
    /// so what one test leaves there (a snooze, a pin, a queued reply) the next test's store reads as its own.
    static func forTest() -> AccountStore {
        AccountStore(demo: true, root: TestRoots.make())
    }
}

/// The folders `forTest` hands out, all inside one folder for this run that goes when the run ends. A test's store
/// can outlive its body (a task it started, a server still closing), so they aren't removed test by test.
enum TestRoots {
    static let run: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sa-run-\(getpid())")
        atexit { try? FileManager.default.removeItem(at: TestRoots.run) }
        return url
    }()

    /// Short, since sockets go under it (`runtime/island.sock`) and a socket's path is capped at 104 bytes.
    static func make() -> URL { run.appendingPathComponent(String(UUID().uuidString.prefix(8))) }
}
