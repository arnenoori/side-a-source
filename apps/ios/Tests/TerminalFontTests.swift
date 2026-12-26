import CoreText
import UIKit
import XCTest
@testable import SideARemote

@MainActor
final class TerminalFontTests: XCTestCase {
    private func faces(_ font: TerminalFont) -> [UIFont] {
        let faces = font.faces(size: 13)
        return [faces.normal, faces.bold, faces.italic, faces.boldItalic]
    }

    private func line(_ text: String, _ font: UIFont) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
    }

    private func width(_ text: String, _ font: UIFont) -> Double { CTLineGetTypographicBounds(line(text, font), nil, nil, nil) }

    private func fontsDrawing(_ text: String, _ font: UIFont) -> [String] {
        let runs = CTLineGetGlyphRuns(line(text, font)) as? [CTRun] ?? []
        return runs.compactMap { ((CTRunGetAttributes($0) as NSDictionary)[kCTFontAttributeName] as? UIFont)?.fontName }
    }

    /// SwiftTerm asks for the text form of a symbol that also exists as an emoji.
    private func drawn(_ symbol: String) -> String { symbol.unicodeScalars.allSatisfy(\.properties.isEmoji) ? symbol + "\u{FE0E}" : symbol }

    /// Claude's bullet, modes and spinner, its prompt, and the corner it draws under every command it runs.
    func testClaudesSymbolsFitTheirCells() {
        for font in TerminalFont.allCases {
            for face in faces(font) {
                for symbol in ["✳", "✻", "✽", "✢", "✶", "⏺", "⏵", "⏸", "⎿", "❯"] {
                    XCTAssertLessThanOrEqual(width(drawn(symbol), face), width("0", face) + 0.5, "\(symbol) in \(face.fontName)")
                }
            }
        }
    }

    func testAgentsMarksAreNeverEmojiOrMissing() {
        for font in TerminalFont.allCases {
            for face in faces(font) {
                for mark in ["⏺", "⏵", "⏸", "✳", "✔", "✓", "✗", "☐", "☑", "☒", "●", "○", "◯", "◐", "◆", "⚠", "→", "↓", "…", "⧉", "•", "·"] {
                    let used = fontsDrawing(drawn(mark), face)
                    XCTAssertFalse(used.isEmpty || used.contains { $0.contains("Emoji") || $0.contains("LastResort") }, "\(mark) in \(face.fontName): \(used)")
                }
            }
        }
    }

    func testEveryFaceIsItselfAndKeepsTheGrid() {
        for font in TerminalFont.allCases {
            let all = faces(font)
            XCTAssertEqual(Set(all.map(\.fontName)).count, 4, "\(font.name): \(all.map(\.fontName))")
            for face in all {
                XCTAssertEqual(width("i", face), width("M", face), accuracy: 0.01, face.fontName)
                XCTAssertEqual(width("M", face), width("M", all[0]), accuracy: 0.05, face.fontName)
            }
        }
        XCTAssertEqual(TerminalFont.jetBrainsMono.face(13).fontName, "JetBrainsMonoNL-Regular")
    }
}
