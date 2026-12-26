import SideAProtocol
import SwiftUI
import XCTest
@testable import SideARemote

@MainActor
final class TerminalLookTests: XCTestCase {
    private func view(_ theme: TerminalTheme, _ text: String) -> PhoneTerminalView {
        let view = PhoneTerminalView(frame: CGRect(x: 0, y: 0, width: 393, height: 500), font: TerminalFont.sfMono.face(13))
        view.paint(theme)
        view.feed(byteArray: Array(text.utf8)[...])
        return view
    }

    /// Claude Code's dark theme: its answers in white of its own, its asides in grey.
    private let darkClaude = "\u{1B}[38;2;255;255;255mI'll wait for the socket instead of sleeping and hoping.\u{1B}[0m\r\n"
        + "\u{1B}[38;2;153;153;153m  (ctrl+o to expand)\u{1B}[0m\r\n❯ "

    func testTextDrawnForTheOtherBackgroundIsNoticed() {
        for theme in TerminalTheme.all {
            XCTAssertEqual(theme.hides(view(theme, darkClaude).fixedTextColours), !theme.isDark, theme.name)
            let lightClaude = darkClaude.replacingOccurrences(of: "255;255;255", with: "0;0;0")
            XCTAssertEqual(theme.hides(view(theme, lightClaude).fixedTextColours), theme.isDark, theme.name)
        }
    }

    func testTextTheThemeColoursIsNeverLost() {
        // The sixteen, bold, reversed, and spaces painted with a program's own background.
        let themed = view(.alucard, String(repeating: "plain \u{1B}[37mwhite\u{1B}[0m \u{1B}[7;38;2;255;255;255mreversed\u{1B}[0m\r\n", count: 6))
        XCTAssertTrue(themed.fixedTextColours.isEmpty)
        let filled = view(.alucard, String(repeating: "\u{1B}[48;2;40;40;40;38;2;255;255;255mon its own ground\u{1B}[0m\r\n", count: 6))
        XCTAssertTrue(filled.fixedTextColours.isEmpty)
        // A single white word on a page of readable text is the program's choice, not a wrong theme.
        XCTAssertFalse(TerminalTheme.alucard.hides(Array(repeating: .init(0x333333), count: 100) + Array(repeating: .init(0xFFFFFF), count: 10)))
    }

    func testThe256ColoursAreXtermsOwn() {
        XCTAssertEqual(TerminalTheme.RGB(fixed: .ansi256(code: 16)), .init(0x000000))
        XCTAssertEqual(TerminalTheme.RGB(fixed: .ansi256(code: 173)), .init(0xD7875F))
        XCTAssertEqual(TerminalTheme.RGB(fixed: .ansi256(code: 231)), .init(0xFFFFFF))
        XCTAssertEqual(TerminalTheme.RGB(fixed: .ansi256(code: 232)), .init(0x080808))
        XCTAssertEqual(TerminalTheme.RGB(fixed: .ansi256(code: 255)), .init(0xEEEEEE))
        XCTAssertNil(TerminalTheme.RGB(fixed: .ansi256(code: 15)))
        XCTAssertNil(TerminalTheme.RGB(fixed: .defaultColor))
    }

    func testACommandIsTypedOnlyAtAnEmptyPrompt() {
        func sent(_ text: String) -> [UInt8] {
            var typed: [UInt8] = []
            let commands = TerminalCommands()
            let terminal = view(.sideA, text)
            commands.view = terminal
            commands.send = { typed += $0 }
            commands.run("/theme")
            return typed
        }
        let rule = "\r\n─────"
        XCTAssertEqual(sent("❯\u{A0}" + rule), Array("/theme".utf8))
        XCTAssertEqual(sent("❯\u{A0}\u{1B}[7m \u{1B}[0m" + rule), Array("/theme".utf8), "the cursor Claude draws")
        XCTAssertEqual(sent("❯\u{A0}\u{1B}[2mTry \"fix the tests\"\u{1B}[0m" + rule), Array("/theme".utf8), "Claude's own suggestion")
        XCTAssertEqual(sent("❯\u{A0}\u{1B}[7mT\u{1B}[27;2mry this\u{1B}[0m" + rule), Array("/theme".utf8), "its first letter is that cursor")
        XCTAssertEqual(sent("❯\u{A0}\u{1B}[7mf\u{1B}[27mix the tests" + rule), [], "the same cursor on a draft")
        XCTAssertEqual(sent("❯\u{A0}fix the tests" + rule), [])
        XCTAssertEqual(sent("❯\u{A0}\r\n\r\n  third line" + rule), [], "a draft whose first lines are empty")
        XCTAssertEqual(sent("❯\u{A0}" + rule + "\r\nDo you want to proceed?\r\n❯ 1. Yes"), [], "a question below it")
        XCTAssertEqual(sent("❯ "), [], "a shell")
        XCTAssertEqual(sent(""), [])
    }

    func testReturnFollowsOnlyTheCommandItself() async throws {
        for (after, wanted) in [("\r❯\u{A0}/theme", "/theme\r"), ("\u{1B}[H\u{1B}[2JRun rm -rf build?\r\n❯ 1. Yes", "/theme")] {
            var typed: [UInt8] = []
            let commands = TerminalCommands(), terminal = view(.sideA, "\r\n─────\u{1B}[H❯\u{A0}")
            commands.view = terminal
            commands.send = { typed += $0 }
            commands.run("/theme")
            terminal.feed(byteArray: Array(after.utf8)[...])
            // Longer than it waits for the prompt to show the command.
            for _ in 0..<150 where typed.last != 0x0D { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(String(decoding: typed, as: UTF8.self), wanted)
        }
    }

    func testSelectedTextIsTheThemesOwn() {
        for theme in TerminalTheme.all { XCTAssertEqual(view(theme, "").selectedTextForegroundColor, UIColor(theme.text), theme.name) }
    }

    /// As published, black all but disappears on seven of the dark backgrounds, and on Alucard it is the background.
    func testBlackTextCanBeReadInEveryTheme() async throws {
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.isHidden = false
        defer { window.isHidden = true }
        for theme in TerminalTheme.all {
            let view = view(theme, "\u{1B}[?25l\u{1B}[30mMMMM\u{1B}[0m")
            window.addSubview(view)
            let wanted = max(3, theme.ansi[0].contrast(with: theme.background))
            var drawn = 0.0
            for _ in 0..<250 where abs(drawn / wanted - 1) > 0.1 {
                try await Task.sleep(for: .milliseconds(20))
                drawn = strongestContrast(in: view, with: theme.background)
            }
            XCTAssertEqual(drawn / wanted, 1, accuracy: 0.1, theme.name)
            view.removeFromSuperview()
        }
    }

    /// Of any pixel in the first line's start with the background.
    private func strongestContrast(in view: UIView, with background: TerminalTheme.RGB) -> Double {
        let size = CGSize(width: 40, height: 16), width = 120, height = 48
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }
        guard let picture = image.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else { return 0 }
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = UnsafeRawBufferPointer(start: data, count: width * height * 4)
        let seen = Set(stride(from: 0, to: pixels.count, by: 4).filter { pixels[$0 + 3] == 255 }.map {
            UInt32(pixels[$0]) << 16 | UInt32(pixels[$0 + 1]) << 8 | UInt32(pixels[$0 + 2])
        })
        return seen.map { TerminalTheme.RGB($0).contrast(with: background) }.max() ?? 0
    }

    func testAChoiceReachesWhatIsOnScreen() async throws {
        let suite = "terminal-look-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = expectation(description: "Side A until something is chosen"), chosen = expectation(description: "Alucard")
        // SwiftUI may report the same value again when it rebuilds the view.
        var last: TerminalTheme?
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.rootViewController = UIHostingController(rootView: Probe { theme in
            guard theme != last else { return }
            last = theme
            if theme == .sideA { first.fulfill() } else if theme == .alucard { chosen.fulfill() }
        }.defaultAppStorage(defaults))
        window.isHidden = false
        defer { window.isHidden = true }
        await fulfillment(of: [first], timeout: 20)
        defaults.set("alucard", forKey: PrefKey.terminalTheme)
        await fulfillment(of: [chosen], timeout: 20)
    }
}

private struct Probe: View {
    let saw: (TerminalTheme) -> Void
    private let look = TerminalLook()

    var body: some View {
        let theme = look.theme
        Text(theme.name).onChange(of: theme, initial: true) { saw(theme) }
    }
}
