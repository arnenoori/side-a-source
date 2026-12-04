@testable import SideA
import Testing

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
