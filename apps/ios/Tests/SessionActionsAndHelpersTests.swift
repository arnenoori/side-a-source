import Foundation
import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class SessionActionsAndHelpersTests: XCTestCase {
    nonisolated deinit {}
    func testMacToolsMessageUsesExplicitHostOS() {
        let macText = MacTools.message(ToolError.gone, host: .macos)
        let linuxText = MacTools.message(ToolError.gone, host: .linux)
        XCTAssertTrue(macText.contains("Mac"))
        XCTAssertTrue(linuxText.contains("Linux") || linuxText.contains("computer"))
        XCTAssertNotEqual(macText, linuxText)
    }

    func testTempFileDownloaderSanitizesPathAndWritesData() throws {
        let payload = Data("hello world".utf8)
        let normal = try TempFileDownloader.save(payload, originalPath: "/tmp/notes/report.txt")
        defer { try? FileManager.default.removeItem(at: normal.deletingLastPathComponent()) }
        XCTAssertEqual(normal.lastPathComponent, "report.txt")
        XCTAssertEqual(try Data(contentsOf: normal), payload)

        let dotDot = try TempFileDownloader.save(payload, originalPath: "..")
        defer { try? FileManager.default.removeItem(at: dotDot.deletingLastPathComponent()) }
        XCTAssertEqual(dotDot.lastPathComponent, "file")
    }

    func testTargetedPinAndSnoozeDoNotHijackStickyMac() {
        let macA = AppModel.demo()
        let macB = AppModel.demoSecond()
        let actions = SessionActions()
        _ = actions.on(macB)
        let session = RemoteSession(id: "s1", conversationID: "c1", agent: .claude, title: "Work", project: "app", status: .idle)
        actions.setPinned(session, true, undoable: false, on: macA)
        actions.snooze(session, nil, undoable: false, on: macA)
        XCTAssertTrue(actions.mac === macB)
    }
}
