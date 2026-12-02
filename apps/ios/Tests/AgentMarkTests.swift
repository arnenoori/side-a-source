import CryptoKit
import SideAProtocol
import SwiftUI
import UIKit
import XCTest
@testable import SideARemote

/// Claude and Codex are drawn with their publishers' own marks, unchanged and in their own colours.
@MainActor
final class AgentMarkTests: XCTestCase {
    /// The SHA-256 of each file as its publisher ships it (see AgentMarkArt for where from).
    private let published: [AgentMarkArt: String] = [
        .claude: "6d53db4be375e899c937c26cf16684a80d6e869b1928d72b37748bef2560e219",
        .codexLight: "75c1e9fffa5e8c437bec1d67197a73992bca45d166c6ff23215185dea8fae92a",
        .codexDark: "01d158767c4eec0e47bd617e67759c33da0accd1438be1a8d29dfdb99ce87285",
    ]

    func testTheMarksAreThePublishersFilesUnchanged() throws {
        for art in AgentMarkArt.allCases {
            let url = try XCTUnwrap(art.url, "\(art.rawValue).svg ships in the app")
            let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, published[art], "\(art.rawValue).svg is the file as published")
            XCTAssertNotNil(art.drawing, "\(art.rawValue).svg draws")
        }
        let clay = try XCTUnwrap(AgentMarkArt.claude.drawing)
        XCTAssertEqual([clay.red, clay.green, clay.blue], [0xD9, 0x77, 0x57].map { Double($0) / 255 })
    }

    /// Both marks take exactly the room the asterisk symbol took at the same font and scale, so swapping one in moves nothing.
    func testAMarkTakesASymbolsFrame() {
        func size(_ view: some View) -> CGSize { UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 400, height: 400)) }
        for font in [Font.caption2, .footnote.weight(.semibold), .subheadline, .body, .title3] {
            for scale in [Image.Scale.small, .medium] {
                let symbol = size(Image(systemName: "asterisk").font(font).imageScale(scale))
                XCTAssertEqual(size(AgentMark(.claude).font(font).imageScale(scale)), symbol)
                XCTAssertEqual(size(AgentMark(.codex).font(font).imageScale(scale)), symbol)
            }
        }
    }

    /// Every fully covered pixel is the publisher's colour, under a tint too: the spark Clay in both appearances, the
    /// Blossom black in light and white in dark.
    func testAMarkIsNeverTinted() throws {
        let cases: [(AgentProvider, ColorScheme, [UInt8])] = [(.claude, .light, [0xD9, 0x77, 0x57]), (.claude, .dark, [0xD9, 0x77, 0x57]),
                                                              (.codex, .light, [0, 0, 0]), (.codex, .dark, [255, 255, 255])]
        for (agent, scheme, expected) in cases {
            let renderer = ImageRenderer(content: AgentMark(agent).font(.system(size: 120)).foregroundStyle(.red).tint(.green)
                .environment(\.colorScheme, scheme))
            renderer.scale = 1
            let pixels = try opaquePixels(of: try XCTUnwrap(renderer.cgImage))
            XCTAssertGreaterThan(pixels.count, 1000, "\(agent) \(scheme) draws")
            let off = pixels.filter { pixel in zip(pixel, expected).contains { abs(Int($0) - Int($1)) > 1 } }
            XCTAssertTrue(off.isEmpty, "\(agent) \(scheme): \(off.count) of \(pixels.count) pixels are not \(expected)")
        }
        let menu = try XCTUnwrap(AgentMark.image(.codex, scheme: .dark, side: 64).cgImage)
        XCTAssertTrue(try opaquePixels(of: menu).allSatisfy { $0 == [255, 255, 255] }, "a dark menu's Blossom is white")
        XCTAssertEqual(AgentMark.image(.claude, scheme: .light).renderingMode, .alwaysOriginal, "a menu doesn't tint it")
    }

    /// On a selection filled with the accent colour the Blossom is OpenAI's white file, as a symbol turns white there; the
    /// spark keeps Clay, the one colour it is published in.
    func testAFilledSelectionTakesTheWhiteBlossomAndKeepsTheSpark() {
        XCTAssertEqual(AgentMark.art(.codex, scheme: .light, filled: true), .codexDark)
        XCTAssertEqual(AgentMark.art(.codex, scheme: .light), .codexLight)
        XCTAssertEqual(AgentMark.art(.claude, scheme: .light, filled: true), .claude)
    }

    /// A mark or status glyph gives way to the next in under 200 ms, easing out, and at once under Reduce Motion.
    func testASwapIsShortAndStillUnderReduceMotion() {
        XCTAssertEqual(AgentMark.swapAnimation(false), .easeOut(duration: 0.16))
        XCTAssertNil(AgentMark.swapAnimation(true))
    }

    /// The RGB of each pixel the drawing fully covers, read back in sRGB.
    private func opaquePixels(of image: CGImage) throws -> [[UInt8]] {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                                  bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return stride(from: 0, to: bytes.count, by: 4).compactMap { bytes[$0 + 3] == 255 ? Array(bytes[$0..<$0 + 3]) : nil }
    }
}
