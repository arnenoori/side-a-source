import SideAProtocol
import SideARemoteKit
import SwiftTerm
import SwiftUI
import UIKit
import XCTest
@testable import SideARemote

/// The computer's end of a terminal: live as soon as it's opened, and it keeps what the phone sends.
actor FakeTerminal {
    nonisolated let events: AsyncStream<TerminalSession.Event>
    nonisolated let yield: AsyncStream<TerminalSession.Event>.Continuation
    private(set) var sent: [Data] = []
    private(set) var lives = 0
    private(set) var closed = false

    init() { (events, yield) = AsyncStream.makeStream() }

    private(set) var opened: [TermTheme?] = []
    func open(cols: Int, rows: Int, theme: TermTheme?) {
        opened.append(theme)
        yield.yield(.size(cols: cols, rows: rows, owner: "phone"))
    }

    /// How much it takes before the phone has to wait for `confirm`, as `TerminalSession` does.
    private var room = Int.max
    private(set) var unconfirmed = 0

    func limit(_ bytes: Int) { room = bytes }

    func confirm() {
        unconfirmed = 0
        yield.yield(.drained)
    }

    func input(_ bytes: Data) -> Bool {
        guard unconfirmed + bytes.count <= room else { return false }
        if room < .max { unconfirmed += bytes.count }
        sent.append(bytes)
        return true
    }
    func resize(cols: Int, rows: Int) {}
    func live() { lives += 1 }
    func close() { closed = true }

    func clear() { sent = [] }

    var text: String { String(decoding: sent.reduce(Data(), +), as: UTF8.self) }
}

extension FakeTerminal: TerminalPipe {}

@MainActor
final class TerminalTests: XCTestCase {
    private let pipe = FakeTerminal()
    private var model: TerminalModel?
    private var coordinator: TerminalHost.Coordinator?
    private var window: UIWindow?

    /// The app's own terminal view in a window, connected to `pipe`.
    private func terminal(output: String) async throws -> PhoneTerminalView {
        let model = TerminalModel(name: "sa-app", session: pipe, unlock: TerminalUnlock { _, _ in true })

        let host = TerminalHost(terminal: model, look: TerminalLook(), commands: TerminalCommands(), onFocus: {}, onTyped: {}, onPinch: { _ in },
                                onClipboard: { _ in }, onLostText: { _ in })
        let coordinator = host.makeCoordinator()
        let view = TerminalHost.view(TerminalLook())
        view.terminalDelegate = coordinator
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.makeKeyAndVisible()
        self.model = model; self.coordinator = coordinator; self.window = window
        model.start()
        for _ in 0..<500 where model.phase != .live { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.phase, .live)
        view.feed(text: output)
        return view
    }

    override func tearDown() async throws {
        model?.stop()
        window?.isHidden = true
        window = nil
    }

    private func tap(_ view: PhoneTerminalView) {
        view.perform(NSSelectorFromString("singleTap:"), with: Tap(on: view))
    }

    /// Everything sent so far, so a tap that sends nothing shows as nothing. SwiftTerm hands over clicks and answers a moment later,
    /// in order, so this asks the terminal whether it's well and takes what came before the answer.
    private func sent(by view: PhoneTerminalView) async throws -> String {
        let answer = "\u{1B}[0n"
        view.feed(text: "\u{1B}[5n")
        for _ in 0..<500 {
            if await pipe.text.hasSuffix(answer) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let text = await pipe.text
        XCTAssertTrue(text.hasSuffix(answer), "the terminal never answered: \(text.debugDescription)")
        return String(text.dropLast(answer.count))
    }

    /// tmux pastes its last copied text on a middle click, into whatever is running.
    func testATapIsALeftClickAndNeverAMiddleOne() async throws {
        let view = try await terminal(output: "\u{1B}[?1000h\u{1B}[?1006h")
        XCTAssertTrue(view.becomeFirstResponder())
        tap(view)
        let sent = try await sent(by: view)
        XCTAssertTrue(sent.hasPrefix("\u{1B}[<0;"), sent.debugDescription)
        XCTAssertFalse(sent.contains("\u{1B}[<1;"), sent.debugDescription)
    }

    func testATapSendsNothingToAProgramThatNeverAskedForTheMouse() async throws {
        let view = try await terminal(output: "$ ")
        XCTAssertTrue(view.becomeFirstResponder())
        tap(view)
        let sent = try await sent(by: view)
        XCTAssertEqual(sent, "")
    }

    func testATapBringsTheKeyboardBackWithoutClicking() async throws {
        let view = try await terminal(output: "\u{1B}[?1000h\u{1B}[?1006h")
        XCTAssertTrue(view.becomeFirstResponder())
        XCTAssertTrue(view.resignFirstResponder())
        tap(view)
        XCTAssertTrue(view.isFirstResponder)
        let sent = try await sent(by: view)
        XCTAssertEqual(sent, "")
    }

    /// Only `TerminalScroller` scrolls: it knows when the computer is able to come back.
    func testTheLibrarysOwnWheelStepsNeverLeaveThePhone() async throws {
        let view = try await terminal(output: "\u{1B}[?1000h\u{1B}[?1006h")
        coordinator?.send(source: view, data: ArraySlice("\u{1B}[<64;4;4M".utf8))
        coordinator?.send(source: view, data: ArraySlice("\u{1B}[A".utf8))
        let sent = try await sent(by: view)
        XCTAssertEqual(sent, "\u{1B}[A")
    }

    func testTheBackgroundIsPainted() {
        let view = TerminalHost.view(TerminalLook())
        XCTAssertEqual(view.layer.backgroundColor?.components?.prefix(3).map { ($0 * 255).rounded() }, [15, 19, 18])
    }

    /// Asks the terminal itself, the way a program does.
    func testTheTerminalShowsEveryThemesSixteenColors() async throws {
        let view = try await terminal(output: "")
        for theme in TerminalTheme.all {
            view.paint(theme)
            await pipe.clear()
            view.feed(text: theme.ansi.indices.map { "\u{1B}]4;\($0);?\u{07}" }.joined())
            let answer = try await sent(by: view).lowercased()
            for (index, color) in theme.ansi.enumerated() {
                let parts = [color.red, color.green, color.blue].map { String(format: "%02x%02x", $0, $0) }.joined(separator: "/")
                XCTAssertTrue(answer.contains("4;\(index);rgb:" + parts), "\(theme.name) \(index): wanted \(parts) in \(answer.debugDescription)")
            }
        }
    }

    func testEveryColorReadsOnTheBackground() {
        let theme = TerminalTheme.sideA
        for color in theme.ansi.dropFirst() + [theme.text] {
            XCTAssertGreaterThan(color.contrast(with: theme.background), 4.5, "\(color)")
        }
        // Grey is for what may be skipped.
        XCTAssertGreaterThan(theme.ansi[0].contrast(with: theme.background), 3)
    }

    /// A program that follows the terminal's colours asks again only when it's attached again.
    func testAttachesAgainOnlyWhenLightTurnsToDarkOrBack() async throws {
        _ = try await terminal(output: "")
        let model = try XCTUnwrap(model)
        XCTAssertFalse(model.use(TerminalTheme.named("dracula").reported))
        XCTAssertTrue(model.use(TerminalTheme.named("alucard").reported))
        XCTAssertFalse(model.use(TerminalTheme.named("alucard").reported))
        for _ in 0..<500 {
            if await pipe.opened.count > 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let opened = await pipe.opened
        XCTAssertEqual(opened, [TerminalTheme.sideA.reported, TerminalTheme.named("alucard").reported])
    }

    /// Choosing a theme must not bring up Face ID.
    func testNeverAttachesAgainWhenThatWouldAskForFaceID() async throws {
        let model = TerminalModel(name: "sa-app", session: pipe, unlock: TerminalUnlock { _, _ in true })
        self.model = model
        model.start()
        for _ in 0..<500 where model.phase != .live { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.phase, .live)
        model.unlock.leftTheApp()
        XCTAssertFalse(model.use(TerminalTheme.named("alucard").reported))
        let opened = await pipe.opened
        XCTAssertEqual(opened.count, 1)
    }

    func testTheKeyboardLeavesCommandsAsTyped() {
        let view = TerminalHost.view(TerminalLook())
        XCTAssertEqual(view.autocorrectionType, .no)
        XCTAssertEqual(view.autocapitalizationType, .none)
        XCTAssertEqual(view.spellCheckingType, .no)
        XCTAssertEqual(view.smartQuotesType, .no)
        XCTAssertEqual(view.smartDashesType, .no)
        XCTAssertEqual(view.smartInsertDeleteType, .no)
    }
}

/// A finished tap in the middle of a view, which UIKit only makes for a real finger.
private final class Tap: UITapGestureRecognizer {
    private let tapped: UIView

    init(on view: UIView) {
        tapped = view
        super.init(target: nil, action: nil)
    }

    override var view: UIView? { tapped }
    override var state: UIGestureRecognizer.State { get { .ended } set {} }
    override func location(in view: UIView?) -> CGPoint { CGPoint(x: tapped.bounds.midX, y: 40) }
}
