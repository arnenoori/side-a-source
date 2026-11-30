import SwiftUI

/// The lens's outline: a rounded rectangle with circular corners that starts at the top centre and runs clockwise,
/// so a trimmed stroke drains like a timer. With a radius of half its side it's a circle.
nonisolated struct LensOutline: Shape {
    var radius: CGFloat

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path { Self.path(in: rect, radius: radius) }

    static func path(in rect: CGRect, radius: CGFloat) -> Path {
        let r = max(0, min(radius, rect.width / 2, rect.height / 2))
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: r)
        path.closeSubpath()
        return path
    }
}

/// `length` of the outline from `start`, both fractions of it, wrapping past the top centre: the arc that orbits
/// while the Mac is reached, the closed ring, and the border that drains.
nonisolated struct LensRing: Shape {
    var radius: CGFloat
    var length: Double
    /// Not animated: the orbit sets it every frame, and the ring closes from wherever it stopped.
    var start: Double

    var animatableData: AnimatablePair<CGFloat, Double> {
        get { AnimatablePair(radius, length) }
        set { radius = newValue.first; length = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let outline = LensOutline.path(in: rect, radius: radius)
        let length = min(1, max(0, length))
        guard length < 1 else { return outline }
        guard length > 0 else { return Path() }
        let from = start - start.rounded(.down)
        let to = from + length
        guard to > 1 else { return outline.trimmedPath(from: from, to: to) }
        var path = outline.trimmedPath(from: from, to: 1)
        path.addPath(outline.trimmedPath(from: 0, to: to - 1))
        return path
    }
}

/// The viewfinder's four corners: each a quarter of the outline's corner and an arm along both sides.
nonisolated struct LensCorners: Shape {
    var radius: CGFloat
    var arm: CGFloat

    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let r = max(0, min(radius, rect.width / 2, rect.height / 2))
        let a = max(r, min(arm, rect.width / 2, rect.height / 2))
        var path = Path()
        // Each corner: its point, then which way the arms run down (`v`) and across (`h`).
        let corners = [(CGPoint(x: rect.minX, y: rect.minY), 1.0, 1.0), (CGPoint(x: rect.maxX, y: rect.minY), 1.0, -1.0),
                       (CGPoint(x: rect.maxX, y: rect.maxY), -1.0, -1.0), (CGPoint(x: rect.minX, y: rect.maxY), -1.0, 1.0)]
        for (point, v, h) in corners {
            path.move(to: CGPoint(x: point.x, y: point.y + v * a))
            path.addArc(tangent1End: point, tangent2End: CGPoint(x: point.x + h * a, y: point.y), radius: r)
            path.addLine(to: CGPoint(x: point.x + h * a, y: point.y))
        }
        return path
    }
}

/// Everything but the lens: the dimmed surround while aiming.
nonisolated struct LensCutout: Shape {
    var hole: CGRect
    var radius: CGFloat

    var animatableData: AnimatablePair<CGRect.AnimatableData, CGFloat> {
        get { AnimatablePair(hole.animatableData, radius) }
        set { hole.animatableData = newValue.first; radius = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addPath(LensOutline.path(in: hole, radius: radius))
        return path
    }
}

/// The check that draws on when pairing is done, on a 24-point grid.
nonisolated struct LensCheck: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * x / 24, y: rect.minY + rect.height * y / 24)
        }
        var path = Path()
        path.move(to: point(5.5, 12.6))
        path.addLine(to: point(9.8, 16.9))
        path.addLine(to: point(18.6, 7.9))
        return path
    }
}
