import SwiftUI
import UIKit

/// A caption's words, which never move once shown. The system lays text out so a last line isn't one word alone, pulling
/// a word down from the line above to keep it company; as a caption grows word by word, that word drops a line and comes
/// back as the next arrives. SwiftUI's text can't be told otherwise, so captions are a label laid out plainly, a line
/// filled before the next begins.
struct CallCaptionText: UIViewRepresentable {
    let text: String
    let style: UIFont.TextStyle
    var weight: UIFont.Weight = .regular
    let alignment: NSTextAlignment
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.legibilityWeight) private var legibility

    /// What it was last given and how big that came out: the screen updates with every level the voices send, and laying
    /// the same words out again each time would cost a frame's work for nothing.
    final class Coordinator {
        var key: Key?
        var fitted: (width: CGFloat, size: CGSize)?
    }

    struct Key: Equatable {
        let text: String
        let style: UIFont.TextStyle
        let weight: UIFont.Weight
        let alignment: NSTextAlignment
        let size: DynamicTypeSize
        let legibility: LegibilityWeight?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.lineBreakStrategy = []
        label.textColor = .white
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        let key = Key(text: text, style: style, weight: weight, alignment: alignment, size: typeSize, legibility: legibility)
        guard key != context.coordinator.key else { return }
        context.coordinator.key = key
        context.coordinator.fitted = nil
        label.attributedText = Self.rendered(text, font: font, alignment: alignment)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        let width = proposal.width ?? .greatestFiniteMagnitude
        if let fitted = context.coordinator.fitted, fitted.width == width { return fitted.size }
        let laid = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let size = CGSize(width: min(width, ceil(laid.width)), height: ceil(laid.height))
        context.coordinator.fitted = (width, size)
        return size
    }

    private var font: UIFont {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        let size = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).pointSize
        // Bold Text: a step heavier, as SwiftUI's own text takes it.
        let heavier: UIFont.Weight = weight == .regular ? .semibold : .bold
        return .systemFont(ofSize: size, weight: legibility == .bold ? heavier : weight)
    }

    /// Lines filled one after the other: no word ever leaves a line for the next.
    static func rendered(_ text: String, font: UIFont, alignment: NSTextAlignment) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineBreakStrategy = []
        return NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: paragraph, .foregroundColor: UIColor.white])
    }
}
