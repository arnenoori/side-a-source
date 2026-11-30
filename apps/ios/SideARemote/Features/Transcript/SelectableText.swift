import SideARemoteShared
import SwiftUI
import UIKit

/// Text the user can select part of, as in Notes or Safari: long-press for handles, the magnifier and the system's
/// Copy, Look Up and Share. SwiftUI's `.textSelection` selects whole blocks, and a context menu on top lifts the
/// view instead, so transcript prose sits on a read-only UITextView. A tap can show `menu` as an edit-menu callout
/// anchored to the text, with no lifted preview.
struct SelectableText: UIViewRepresentable {
    struct Style: Equatable {
        var textStyle: UIFont.TextStyle = .body
        var weight: UIFont.Weight = .regular
        var monospaced = false
        var secondary = false
        var lineSpacing: CGFloat = 3
        var wraps = true
        var highlights: [NSRange] = []
    }

    struct Action {
        let title: String
        let image: String
        var destructive = false
        let perform: () -> Void
    }

    let text: AttributedString
    var style = Style()
    var menu: [Action] = []

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @Environment(\.openFile) private var openFile
    /// UIKit doesn't see SwiftUI's tint: the selection handles and highlight take the accent from here.
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.delegate = context.coordinator
        context.coordinator.view = view
        context.coordinator.breaks.inner = view.textLayoutManager?.delegate
        view.textLayoutManager?.delegate = context.coordinator.breaks
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.addInteraction(context.coordinator.editMenu)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        view.tintColor = accent.uiColor
        let rendered = Self.render(text, style: style, size: typeSize, accent: accent.uiColor)
        // Reassigning the same text drops a selection the user is making.
        if view.attributedText != rendered { view.attributedText = rendered }
        view.textContainer.widthTracksTextView = style.wraps
        view.textContainer.lineBreakMode = style.wraps ? .byWordWrapping : .byClipping
        if !style.wraps { view.textContainer.size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        if !style.wraps {
            let bounds = uiView.attributedText.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                                                            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            return CGSize(width: ceil(bounds.width) + 1, height: ceil(bounds.height))
        }
        let width = proposal.width ?? UIView.layoutFittingExpandedSize.width
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: proposal.width == nil ? fitted.width : min(width, fitted.width), height: Self.withSlack(fitted.height))
    }

    /// A text view's height with a hundredth of a point to spare. The height SwiftUI hands back can come out a
    /// floating-point hair under the one asked for, and snapped to the pixel grid that hair costs a whole pixel at some
    /// positions; TextKit then leaves out the last line rather than draw it partly, so a two-line message showed one
    /// line at some scroll offsets. The spare is far below a pixel, so nothing moves.
    static func withSlack(_ height: CGFloat) -> CGFloat { height + 0.01 }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func clearSelection(except keep: UITextView? = nil) {
        NotificationCenter.default.post(name: .selectableTextClear, object: keep)
    }

    static func render(_ text: AttributedString, style: Style, size: DynamicTypeSize, accent: UIColor = .tintColor) -> NSAttributedString {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let base = UIFont.preferredFont(forTextStyle: style.textStyle, compatibleWith: traits)
        let body = style.monospaced ? UIFont.monospacedSystemFont(ofSize: base.pointSize, weight: style.weight)
            : UIFont.systemFont(ofSize: base.pointSize, weight: style.weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        let result = NSMutableAttributedString()
        for run in text.runs {
            let piece = String(text[run.range].characters)
            var font = body
            var attributes: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraph,
                                                             .foregroundColor: style.secondary ? UIColor.secondaryLabel : UIColor.label]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    font = .monospacedSystemFont(ofSize: base.pointSize * 0.94, weight: style.weight)
                    attributes[.backgroundColor] = UIColor.tertiarySystemFill
                    attributes[.inlineCode] = true
                }
                var symbolic: UIFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { symbolic.insert(.traitBold) }
                if intent.contains(.emphasized) { symbolic.insert(.traitItalic) }
                if !symbolic.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(symbolic)) {
                    font = UIFont(descriptor: descriptor, size: font.pointSize)
                }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            if let link = run.link {
                attributes[.link] = link
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            attributes[.font] = font
            result.append(NSAttributedString(string: piece, attributes: attributes))
        }
        for range in style.highlights where NSMaxRange(range) <= result.length {
            result.addAttribute(.foregroundColor, value: accent, range: range)
        }
        return result
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
        nonisolated deinit {}

        var parent: SelectableText
        weak var view: UITextView?
        lazy var editMenu = UIEditMenuInteraction(delegate: self)
        /// The text view's layout manager holds its delegate weakly.
        let breaks = InlineCodeBreaks()

        init(_ parent: SelectableText) {
            self.parent = parent
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(clear(_:)), name: .selectableTextClear, object: nil)
        }

        @objc private func clear(_ note: Notification) {
            guard let view, note.object as? UITextView !== view, view.selectedRange.length > 0 else { return }
            view.selectedRange = NSRange(location: 0, length: 0)
            view.resignFirstResponder()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard textView.selectedRange.length > 0 else { return }
            SelectableText.clearSelection(except: textView)
            // A double-tap's first tap showed `menu`, and its second selects a word, which brings the system's own
            // callout: without this the two sit together, each with a Copy.
            editMenu.dismissMenu()
        }

        @objc func tapped(_ tap: UITapGestureRecognizer) {
            guard !parent.menu.isEmpty, let view = tap.view as? UITextView, view.selectedRange.length == 0 else { return }
            let point = tap.location(in: view)
            editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
        }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                                 suggestedActions: [UIMenuElement]) -> UIMenu? {
            UIMenu(children: parent.menu.map { action in
                UIAction(title: action.title, image: UIImage(systemName: action.image),
                         attributes: action.destructive ? .destructive : []) { _ in action.perform() }
            })
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            // A file opens in the app's viewer or not at all: the system would hand `sidea-file:` to whatever claims it.
            if let path = FileLink.path(url) { return UIAction { [parent] _ in parent.openFile?.open(path) } }
            return UIAction { [parent] _ in parent.openURL(url) }
        }

        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            guard case .link(let url) = textItem.content, let path = FileLink.path(url) else { return UITextItem.MenuConfiguration(menu: defaultMenu) }
            var actions = [UIAction(title: "Copy Path", image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = path }]
            if let open = parent.openFile {
                actions.insert(UIAction(title: "Open", image: UIImage(systemName: "doc.text")) { _ in open(path) }, at: 0)
            }
            return UITextItem.MenuConfiguration(preview: nil, menu: UIMenu(children: actions))
        }
    }
}

/// Short inline code stays on one line: `fix/sync-race` broken at its hyphen reads as two names. Longer code breaks as
/// any text does, so it never runs past the edge. UIKit's own layout controller is the layout manager's delegate, so
/// this stands in front of it and hands it everything else.
nonisolated final class InlineCodeBreaks: NSObject, NSTextLayoutManagerDelegate {
    static let longest = 32
    /// The text view's own delegate, which the text view keeps.
    weak var inner: NSTextLayoutManagerDelegate?

    override func responds(to selector: Selector?) -> Bool {
        super.responds(to: selector) || inner?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector?) -> Any? {
        inner?.responds(to: selector) == true ? inner : nil
    }

    func textLayoutManager(_ textLayoutManager: NSTextLayoutManager, shouldBreakLineBefore location: any NSTextLocation, hyphenating: Bool) -> Bool {
        if let text = (textLayoutManager.textContentManager as? NSTextContentStorage)?.attributedString,
           Self.joins(text, at: textLayoutManager.offset(from: textLayoutManager.documentRange.location, to: location)) {
            return false
        }
        return inner?.textLayoutManager?(textLayoutManager, shouldBreakLineBefore: location, hyphenating: hyphenating) ?? true
    }

    /// A break before `offset` would fall inside a short run of inline code.
    static func joins(_ text: NSAttributedString, at offset: Int) -> Bool {
        guard offset > 0, offset < text.length else { return false }
        var span = NSRange()
        guard text.attribute(.inlineCode, at: offset, longestEffectiveRange: &span, in: NSRange(location: 0, length: text.length)) != nil else { return false }
        return span.location < offset && span.length <= longest
    }
}

extension NSAttributedString.Key {
    nonisolated static let inlineCode = NSAttributedString.Key("SideAInlineCode")
}

extension Notification.Name {
    fileprivate static let selectableTextClear = Notification.Name("SelectableText.clear")
}

private extension UIContentSizeCategory {
    init(_ size: DynamicTypeSize) {
        self = switch size {
        case .xSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .large: .large
        case .xLarge: .extraLarge
        case .xxLarge: .extraExtraLarge
        case .xxxLarge: .extraExtraExtraLarge
        case .accessibility1: .accessibilityMedium
        case .accessibility2: .accessibilityLarge
        case .accessibility3: .accessibilityExtraLarge
        case .accessibility4: .accessibilityExtraExtraLarge
        case .accessibility5: .accessibilityExtraExtraExtraLarge
        @unknown default: .large
        }
    }
}

struct EditMenuArea: UIViewRepresentable {
    let menu: [SelectableText.Action]

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.addInteraction(context.coordinator.editMenu)
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:))))
        view.addGestureRecognizer(UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.held(_:))))
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.menu = menu }

    func makeCoordinator() -> Coordinator { Coordinator(menu) }

    final class Coordinator: NSObject, UIEditMenuInteractionDelegate {
        nonisolated deinit {}

        var menu: [SelectableText.Action]
        lazy var editMenu = UIEditMenuInteraction(delegate: self)

        init(_ menu: [SelectableText.Action]) { self.menu = menu }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            if gesture.state == .ended { present(from: gesture) }
        }

        /// On the press, as a long press shows its menu; its `.ended` on lifting would present it a second time.
        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { present(from: gesture) }
        }

        private func present(from gesture: UIGestureRecognizer) {
            guard !menu.isEmpty, let view = gesture.view else { return }
            SelectableText.clearSelection()
            let point = CGPoint(x: view.bounds.midX, y: view.bounds.minY)
            editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
        }

        func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                                 suggestedActions: [UIMenuElement]) -> UIMenu? {
            UIMenu(children: menu.map { action in
                UIAction(title: action.title, image: UIImage(systemName: action.image),
                         attributes: action.destructive ? .destructive : []) { _ in action.perform() }
            })
        }
    }
}
