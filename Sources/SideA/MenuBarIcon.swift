import AppKit

/// The gauge in the menu bar while sessions wait: the same gauge, with their number in an orange dot on its corner.
enum MenuBarIcon {
    /// Drawn afresh each time, in the menu bar's own appearance: it can be dark while the rest of the Mac is light.
    static func image(_ symbol: String, waiting: Int) -> NSImage {
        let count = waiting > 9 ? "9+" : "\(waiting)"
        let digits = NSAttributedString(string: count, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold), .foregroundColor: NSColor.black,
        ])
        let look = NSImage.SymbolConfiguration(pointSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
            .applying(.init(paletteColors: [.labelColor]))
        let gauge = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(look) ?? NSImage()
        let dot = CGSize(width: max(12, digits.size().width + 5), height: 12)
        let size = CGSize(width: gauge.size.width + dot.width - 5, height: 18)
        let image = NSImage(size: size, flipped: false) { bounds in
            let layer = NSGraphicsContext.current?.cgContext
            layer?.beginTransparencyLayer(auxiliaryInfo: nil)
            defer { layer?.endTransparencyLayer() }
            gauge.draw(in: CGRect(x: 0, y: (bounds.height - gauge.size.height) / 2 - 1, width: gauge.size.width, height: gauge.size.height))
            let place = CGRect(x: bounds.maxX - dot.width, y: bounds.maxY - dot.height, width: dot.width, height: dot.height)
            // A gap between the two, so the gauge's rim doesn't run into the number. In a layer of its own, or it would cut
            // through the highlight behind an open menu too.
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(roundedRect: place.insetBy(dx: -1.5, dy: -1.5), xRadius: dot.height / 2 + 1.5, yRadius: dot.height / 2 + 1.5).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.systemOrange.setFill()
            NSBezierPath(roundedRect: place, xRadius: dot.height / 2, yRadius: dot.height / 2).fill()
            let text = digits.size()
            digits.draw(at: CGPoint(x: place.midX - text.width / 2, y: place.midY - text.height / 2))
            return true
        }
        image.cacheMode = .never
        image.isTemplate = false
        image.accessibilityDescription = label(waiting: waiting)
        return image
    }

    static func label(waiting: Int) -> String {
        switch waiting {
        case 0: "Side A"
        case 1: "Side A, 1 session waiting"
        default: "Side A, \(waiting) sessions waiting"
        }
    }
}
