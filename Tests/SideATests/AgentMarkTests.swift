import AppKit
import CryptoKit
import Foundation
@testable import SideA
import SideAProtocol
import SwiftUI
import Testing

/// The SHA-256 of each file as its publisher ships it (see AgentMarkArt for where from).
private let published: [AgentMarkArt: String] = [
    .claude: "6d53db4be375e899c937c26cf16684a80d6e869b1928d72b37748bef2560e219",
    .codexLight: "75c1e9fffa5e8c437bec1d67197a73992bca45d166c6ff23215185dea8fae92a",
    .codexDark: "01d158767c4eec0e47bd617e67759c33da0accd1438be1a8d29dfdb99ce87285",
]

@Test func agentMarksAreThePublishersFilesUnchanged() throws {
    for art in AgentMarkArt.allCases {
        let url = try #require(AppResources.resource(art.file), "\(art.file) ships")
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == published[art], "\(art.file) is the file as published")
        #expect(art.drawing != nil, "\(art.file) draws")
    }
}

@Test func agentMarksTakeTheColourEachFileGives() throws {
    let clay = try #require(AgentMarkArt.claude.drawing)
    #expect([clay.red, clay.green, clay.blue] == [0xD9, 0x77, 0x57].map { Double($0) / 255 })
    let black = try #require(AgentMarkArt.codexLight.drawing), white = try #require(AgentMarkArt.codexDark.drawing)
    #expect([black.red, black.green, black.blue] == [0, 0, 0])
    #expect([white.red, white.green, white.blue] == [1, 1, 1])
}

@Test func agentMarkOutlineReadsRelativeAndRepeatedCommands() throws {
    // A 10 by 5 box written four ways: relative lines, repeated pairs after a move, H and V, and a curve that is a line.
    let paths = ["M0 0l10 0l0 5l-10 0z", "M0 0 10 0 10 5 0 5Z", "M0,0H10V5H0Z", "M0 0C0 0 10 0 10 0L10 5L0 5Z"]
    for data in paths {
        let drawing = try AgentMarkArt.parse(svg: "<svg><path d=\"\(data)\" fill=\"#D97757\"/></svg>")
        let box = drawing.path.boundingRect
        #expect(abs(box.width - 1) < 0.0001 && abs(box.height - 0.5) < 0.0001 && abs(box.minY - 0.25) < 0.0001, "\(data) → \(box)")
    }
    #expect(throws: AgentMarkArt.ArtError.unsupported("A")) { try AgentMarkArt.parse(svg: "<path d=\"M0 0A5 5 0 0 1 10 0Z\" fill=\"black\"/>") }
    #expect(throws: AgentMarkArt.ArtError.noFill) { try AgentMarkArt.parse(svg: "<path d=\"M0 0L1 1Z\"/>") }
    #expect(throws: AgentMarkArt.ArtError.noPath) { try AgentMarkArt.parse(svg: "<svg/>") }
}

/// Both marks take exactly the room the asterisk symbol took at the same font and scale, so swapping one in moves nothing.
@MainActor @Test func agentMarkTakesASymbolsFrame() {
    func size(_ view: some View) -> CGSize { NSHostingView(rootView: view).fittingSize }
    for font in [Font.system(size: 8.5, weight: .bold), .system(size: 12, weight: .bold), .body, .caption, .title2] {
        for scale in [Image.Scale.small, .medium] {
            let symbol = size(Image(systemName: "asterisk").font(font).imageScale(scale))
            #expect(size(AgentMark(.claude).font(font).imageScale(scale)) == symbol)
            #expect(size(AgentMark(.codex).font(font).imageScale(scale)) == symbol)
        }
    }
}

/// Every fully covered pixel is the publisher's colour, even under a tint and on a coloured background.
@MainActor @Test func agentMarkIsNeverTinted() throws {
    let cases: [(AgentProvider, ColorScheme, [UInt8])] = [(.claude, .light, [0xD9, 0x77, 0x57]), (.claude, .dark, [0xD9, 0x77, 0x57]),
                                                          (.codex, .light, [0, 0, 0]), (.codex, .dark, [255, 255, 255])]
    for (agent, scheme, expected) in cases {
        let view = AgentMark(agent).font(.system(size: 120)).foregroundStyle(.red).tint(.green).environment(\.colorScheme, scheme)
        let pixels = try opaquePixels(view)
        #expect(pixels.count > 1000, "\(agent) \(scheme) draws")
        let off = pixels.filter { pixel in zip(pixel, expected).contains { abs(Int($0) - Int($1)) > 1 } }
        #expect(off.isEmpty, "\(agent) \(scheme): \(off.count) of \(pixels.count) pixels are not \(expected), e.g. \(off.prefix(3))")
    }
}

/// On a selection filled with the accent colour the Blossom is OpenAI's white file, as a symbol turns white there; the
/// spark keeps Clay, the one colour it is published in.
@Test func aFilledSelectionTakesTheWhiteBlossomAndKeepsTheSpark() {
    #expect(AgentMark.art(.codex, scheme: .light, filled: true) == .codexDark)
    #expect(AgentMark.art(.codex, scheme: .light) == .codexLight)
    #expect(AgentMark.art(.claude, scheme: .light, filled: true) == .claude)
    #expect(AgentMark.art(.unknown, scheme: .dark, filled: true) == nil)
}

/// A mark or status glyph gives way to the next in under 200 ms, easing out, and at once under Reduce Motion.
@MainActor @Test func aSwapIsShortAndStillUnderReduceMotion() {
    #expect(AgentMark.swapAnimation(false) == .easeOut(duration: 0.16))
    #expect(AgentMark.swapAnimation(true) == nil)
}

/// A menu highlights its item in the accent colour and turns its words white; an image can't follow, so the agent menus
/// name agents in words only, and the chip that opens them carries the mark.
@available(macOS 14.4, *)
@MainActor @Test func agentMenusCarryNoImages() {
    let menu = NSHostingMenu(rootView: ChoiceItems(choices: [AgentProvider.claude, .codex], selected: .claude, title: NewSessionSheet.name) { _ in })
    menu.update()
    #expect(menu.items.map(\.title) == ["Claude", "Codex"])
    #expect(menu.items.allSatisfy { $0.image == nil })
}

@MainActor private func opaquePixels(_ view: some View) throws -> [[UInt8]] {
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    return try opaquePixels(of: try #require(renderer.cgImage))
}

/// The RGB of each pixel the drawing fully covers, read back in sRGB.
private func opaquePixels(of image: CGImage) throws -> [[UInt8]] {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    try bytes.withUnsafeMutableBytes { buffer in
        let context = try #require(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return stride(from: 0, to: bytes.count, by: 4).compactMap { bytes[$0 + 3] == 255 ? Array(bytes[$0..<$0 + 3]) : nil }
}
