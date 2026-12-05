import CoreGraphics
import Foundation
import OSLog
import SwiftUI

/// The Claude and Codex SVG files beside this are the publishers' downloads byte for byte
/// (AgentMarkTests pins each SHA-256), drawn as vectors in the colour each file gives. Both publishers forbid recolouring
/// or altering their marks, so nothing here takes a tint. The Mac draws the same files (Sources/SideA/AgentMarkArt.swift).
enum AgentMarkArt: String, CaseIterable, Sendable {
    /// Claude's spark, "Anthropic logos/Claude logos/3 Claude Spark/SVG/Claude Spark - Clay.svg" in Anthropic's press kit:
    /// https://www.anthropic.com/press-kit (the newsroom's "Download press kit"). SHA-256 6d53db4be375e899….
    case claude = "claude-spark-clay"
    /// OpenAI's Blossom, "OpenAI-logos/SVGs/OAI_OpenAI-Blossom_Black.svg" in https://cdn.openai.com/brand/openai-logos.zip
    /// ("Download logos" on https://openai.com/brand/). Codex has no published mark of its own. SHA-256 75c1e9fffa5e8c43….
    case codexLight = "openai-blossom-black"
    /// The same kit's "OAI_OpenAI-Blossom_White.svg", for dark surfaces. SHA-256 01d158767c4eec0e….
    case codexDark = "openai-blossom-white"
    case antigravityLight, antigravityDark

    struct Drawing: Sendable {
        /// The file's outline scaled into a unit square and centred, its proportions kept.
        let path: Path
        let red: Double, green: Double, blue: Double
        var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }
        var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
    }

    enum ArtError: Error, Equatable { case noPath, noFill, malformed, unsupported(Character) }

    var url: URL? { Bundle.main.url(forResource: rawValue, withExtension: "svg") }

    /// Nil only if the file is missing from the build, which AgentMarkTests catches; the view then draws nothing.
    var drawing: Drawing? { Self.drawings[self] }

    /// How much of a symbol's frame the mark fills. The Blossom is a dense knot and the spark open rays, so the Blossom
    /// is drawn a little smaller to look the same size; what is left over is the mark's clear space.
    var share: CGFloat { self == .claude ? 0.92 : 0.8 }

    private static let drawings: [Self: Drawing] = Dictionary(uniqueKeysWithValues: allCases.compactMap { art in load(art).map { (art, $0) } })
    private static let log = Logger(subsystem: "com.arnenoori.sidea.remote", category: "marks")

    private static func load(_ art: Self) -> Drawing? {
        if art == .antigravityLight || art == .antigravityDark {
            let monochrome = Double(art == .antigravityDark ? 1 : 0)
            return Drawing(path: antigravityOutline, red: monochrome, green: monochrome, blue: monochrome)
        }
        do {
            guard let url = art.url else { throw CocoaError(.fileNoSuchFile) }
            return try parse(svg: String(contentsOf: url, encoding: .utf8))
        } catch {
            log.error("Can't draw \(art.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static var antigravityOutline: Path {
        Path { path in
            path.move(to: CGPoint(x: 0.05, y: 0.86))
            path.addCurve(to: CGPoint(x: 0.39, y: 0.14), control1: CGPoint(x: 0.21, y: 0.80), control2: CGPoint(x: 0.28, y: 0.24))
            path.addQuadCurve(to: CGPoint(x: 0.61, y: 0.14), control: CGPoint(x: 0.50, y: 0.04))
            path.addCurve(to: CGPoint(x: 0.95, y: 0.86), control1: CGPoint(x: 0.72, y: 0.24), control2: CGPoint(x: 0.79, y: 0.80))
            path.addQuadCurve(to: CGPoint(x: 0.78, y: 0.90), control: CGPoint(x: 0.93, y: 0.94))
            path.addCurve(to: CGPoint(x: 0.54, y: 0.48), control1: CGPoint(x: 0.66, y: 0.82), control2: CGPoint(x: 0.60, y: 0.54))
            path.addQuadCurve(to: CGPoint(x: 0.46, y: 0.48), control: CGPoint(x: 0.50, y: 0.44))
            path.addCurve(to: CGPoint(x: 0.22, y: 0.90), control1: CGPoint(x: 0.40, y: 0.54), control2: CGPoint(x: 0.34, y: 0.82))
            path.addQuadCurve(to: CGPoint(x: 0.05, y: 0.86), control: CGPoint(x: 0.07, y: 0.94))
            path.closeSubpath()
        }
    }

    /// Reads the one filled path the marks are made of. Only what these files use is understood (move, line, horizontal,
    /// vertical, cubic curve and close, absolute or relative); anything else throws rather than draw something else.
    static func parse(svg: String) throws -> Drawing {
        guard let element = svg.firstMatch(of: /<path\b[^>]*>/)?.output,
              let data = element.firstMatch(of: /\sd="([^"]+)"/)?.output.1 else { throw ArtError.noPath }
        guard let fill = element.firstMatch(of: /\sfill="([^"]+)"/)?.output.1, let rgb = Self.rgb(String(fill)) else { throw ArtError.noFill }
        let outline = try outline(String(data))
        let box = outline.boundingBoxOfPath
        guard box.width > 0, box.height > 0 else { throw ArtError.malformed }
        let scale = 1 / max(box.width, box.height)
        let fit = CGAffineTransform(translationX: (1 - box.width * scale) / 2, y: (1 - box.height * scale) / 2)
            .scaledBy(x: scale, y: scale).translatedBy(x: -box.minX, y: -box.minY)
        return Drawing(path: Path(outline).applying(fit), red: rgb.0, green: rgb.1, blue: rgb.2)
    }

    private static func rgb(_ fill: String) -> (Double, Double, Double)? {
        switch fill.lowercased() {
        case "black": return (0, 0, 0)
        case "white": return (1, 1, 1)
        default:
            guard fill.count == 7, fill.hasPrefix("#"), let value = UInt32(fill.dropFirst(), radix: 16) else { return nil }
            return (Double(value >> 16 & 0xFF) / 255, Double(value >> 8 & 0xFF) / 255, Double(value & 0xFF) / 255)
        }
    }

    private enum Token: Equatable { case command(Character), number(Double) }

    private static func outline(_ data: String) throws -> CGPath {
        let tokens = try tokenize(data)
        let path = CGMutablePath()
        var point = CGPoint.zero, start = CGPoint.zero
        var index = 0
        while index < tokens.count {
            guard case .command(var letter) = tokens[index] else { throw ArtError.malformed }
            index += 1
            repeat {
                let origin = letter.isLowercase ? point : .zero
                let count: Int
                switch letter.uppercased() {
                case "M", "L": count = 2
                case "H", "V": count = 1
                case "C": count = 6
                case "Z": count = 0
                default: throw ArtError.unsupported(letter)
                }
                var args: [CGFloat] = []
                while args.count < count, index < tokens.count, case .number(let value) = tokens[index] { args.append(value); index += 1 }
                guard args.count == count else { throw ArtError.malformed }
                func at(_ offset: Int) -> CGPoint { CGPoint(x: origin.x + args[offset], y: origin.y + args[offset + 1]) }
                switch letter.uppercased() {
                case "M": point = at(0); start = point; path.move(to: point); letter = letter.isLowercase ? "l" : "L"
                case "L": point = at(0); path.addLine(to: point)
                case "H": point.x = origin.x + args[0]; path.addLine(to: point)
                case "V": point.y = origin.y + args[0]; path.addLine(to: point)
                case "C": path.addCurve(to: at(4), control1: at(0), control2: at(2)); point = at(4)
                default: path.closeSubpath(); point = start
                }
                // A command's letter may be left out when it repeats: more numbers mean another of the same.
            } while letter.uppercased() != "Z" && index < tokens.count && !Self.isCommand(tokens[index])
        }
        return path
    }

    private static func isCommand(_ token: Token) -> Bool { if case .command = token { true } else { false } }

    private static func tokenize(_ data: String) throws -> [Token] {
        var tokens: [Token] = []
        var number = ""
        func flush() throws {
            guard !number.isEmpty else { return }
            guard let value = Double(number) else { throw ArtError.malformed }
            tokens.append(.number(value))
            number = ""
        }
        for char in data {
            switch char {
            case "0"..."9", "e", "E": number.append(char)
            case ".":
                // "0.5.5" is two numbers: a second point starts the next one.
                if number.contains("."), !number.contains(where: { $0 == "e" || $0 == "E" }) { try flush() }
                number.append(char)
            case "-", "+":
                if let last = number.last, last != "e", last != "E" { try flush() }
                number.append(char)
            case " ", ",", "\n", "\t", "\r": try flush()
            default:
                guard char.isLetter else { throw ArtError.malformed }
                try flush()
                tokens.append(.command(char))
            }
        }
        try flush()
        return tokens
    }
}
