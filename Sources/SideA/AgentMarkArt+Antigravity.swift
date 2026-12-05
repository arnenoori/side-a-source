import SwiftUI

extension AgentMarkArt {
    var antigravityDrawing: Drawing? {
        switch self {
        case .antigravityLight: Self.antigravityInk(0.12)
        case .antigravityDark: Self.antigravityInk(0.96)
        case .claude, .codexLight, .codexDark: nil
        }
    }

    private static func antigravityInk(_ ink: Double) -> Drawing {
        // Normalized to match Claude and Codex's full unit-square optical weight across Mac and iOS.
        let shape = Path { path in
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
        return Drawing(path: shape, red: ink, green: ink, blue: ink)
    }
}
