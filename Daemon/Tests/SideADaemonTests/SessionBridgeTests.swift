import Foundation
import Testing
@testable import SideADaemonKit

/// A stand-in for `sidea_bridge.py sessions serve`: one reply per request line, saying which process answered. Told to stop,
/// it exits only once its replacement has a request in hand, as a bridge finishing a long read would; `after <pid>` is
/// answered once that process has gone.
private let fakeBridge = #"""
import json, os, signal, sys, time
marks = os.environ["SIDEA_TEST_MARKS"]
def stop(*_):
    for _ in range(500):
        if os.path.exists(os.path.join(marks, "asked")): break
        time.sleep(0.02)
    sys.exit(0)
signal.signal(signal.SIGTERM, stop)
for line in sys.stdin:
    request = json.loads(line)
    args = request["args"]
    if args[0] == "after":
        open(os.path.join(marks, "asked"), "w").close()
        for _ in range(500):
            try: os.kill(int(args[1]), 0)
            except OSError: break
            time.sleep(0.02)
    sys.stdout.write(json.dumps({"id": request["id"], "result": {"pid": os.getpid()}}) + "\n")
    sys.stdout.flush()
"""#

@Test func aStoppedBridgeThatExitsLateLeavesItsReplacementsRequestsAlone() async throws {
    let folder = try temporaryDirectory("br")
    defer { try? FileManager.default.removeItem(at: folder) }
    try fakeBridge.write(to: folder.appendingPathComponent("sidea_bridge.py"), atomically: true, encoding: .utf8)
    let python = try #require(Run.which("python3", extra: ["/usr/bin", "/usr/local/bin"]))
    let bridge = SessionBridge(location: BridgeLocation(python: python, directory: folder), root: folder.appendingPathComponent("root"),
                               environment: ["SIDEA_TEST_MARKS": folder.path])
    struct Answer: Decodable { let pid: Int }
    let first = try JSONDecoder().decode(Answer.self, from: try await bridge.result(["hello"]))
    await bridge.stop()
    // A new bridge starts for this request, and the old one exits while it waits for the answer.
    let second = try JSONDecoder().decode(Answer.self, from: try await bridge.result(["after", String(first.pid)]))
    #expect(second.pid != first.pid)
    await bridge.stop()
}
