import SideARemoteShared
import SwiftUI
import UIKit

enum HardwareKey: Equatable {
    case up, down, tab, escape
    case enter(shift: Bool)

    init?(_ key: UIKey) {
        switch key.keyCode {
        case .keyboardUpArrow: self = .up
        case .keyboardDownArrow: self = .down
        case .keyboardTab: self = .tab
        case .keyboardEscape: self = .escape
        case .keyboardReturnOrEnter, .keypadEnter: self = .enter(shift: key.modifierFlags.contains(.shift))
        default: return nil
        }
    }
}

final class ComposerTextView: UITextView {
    nonisolated deinit {}

    var onKey: ((HardwareKey) -> Bool)?
    var pasteboard: UIPasteboard = .general
    var pasteRoom: () -> Int = { 0 }
    var onPasteImage: (Data) -> Void = { _ in }
    let placeholderLabel = UILabel()

    /// What Paste does with the clipboard as it is now: only a clipboard that is nothing but a picture, with room for it,
    /// becomes a photo. Nothing is read until the user pastes; `hasImages` and `hasStrings` don't raise the system's banner.
    var pasteDecision: PasteDecision {
        PasteDecision.decide(hasText: pasteboard.hasStrings || pasteboard.hasURLs, hasImage: pasteboard.hasImages, room: pasteRoom())
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)), pasteDecision == .image { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if pasteDecision == .image, let data = pasteboard.image?.jpegData(compressionQuality: 0.95) {
            onPasteImage(data)
            return
        }
        super.paste(sender)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // A key during composition (an IME's candidate, dictation's marked text) belongs to the text system.
        if markedTextRange == nil, let key = presses.compactMap(\.key).first, let hardware = HardwareKey(key), onKey?(hardware) == true { return }
        super.pressesBegan(presses, with: event)
    }

    func updatePlaceholder() {
        placeholderLabel.isHidden = !text.isEmpty
    }

    /// Words a dictation just put in, faded in a few characters at a time in reading order while the glow's beam carries
    /// on under the card, so the beam ends as the last of them arrives. Read off the characters rather than their laid-out
    /// places: asking the layout where each one stands stalled the frames the fade needs.
    private var arriving: (range: NSRange, since: CFTimeInterval)?
    private var arrivalLink: CADisplayLink?
    /// While they arrive, how far into them the caret shows: at the front of what has come in, not at the end ahead of it.
    private var arrivedCaret: Int?

    func fadeIn(_ range: NSRange) {
        guard range.length > 0, NSMaxRange(range) <= textStorage.length, markedTextRange == nil else { return }
        arriving = (range, CACurrentMediaTime())
        arrivalLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(arrive))
        link.add(to: .main, forMode: .common)
        arrivalLink = link
        showArrival()
    }

    @objc private func arrive() { showArrival() }

    private func showArrival() {
        guard let arriving, markedTextRange == nil, NSMaxRange(arriving.range) <= textStorage.length else { return endArrival() }
        let progress = DictationArrival.progress(CACurrentMediaTime() - arriving.since)
        let count = arriving.range.length
        paint(arriving.range) { DictationArrival.alpha(of: $0, in: count, at: progress) }
        if progress >= 1 { return endArrival() }
        let caret = DictationArrival.caret(in: count, at: progress)
        if caret != arrivedCaret {
            arrivedCaret = caret
            showCaret()
        }
    }

    func endArrival() {
        arrivalLink?.invalidate()
        arrivalLink = nil
        if arrivedCaret != nil {
            arrivedCaret = nil
            showCaret()
        }
        guard let arriving else { return }
        self.arriving = nil
        if NSMaxRange(arriving.range) <= textStorage.length { paint(arriving.range) { _ in 1 } }
    }

    /// The caret the words left at their end is drawn at the front of those that have arrived; the selection itself, and
    /// so where typing goes, is already at their end.
    override func caretRect(for position: UITextPosition) -> CGRect {
        guard let arriving, let arrivedCaret, offset(from: beginningOfDocument, to: position) == NSMaxRange(arriving.range),
              let shown = self.position(from: beginningOfDocument, offset: arriving.range.location + arrivedCaret) else {
            return super.caretRect(for: position)
        }
        return super.caretRect(for: shown)
    }

    private func showCaret() {
        for case let display as UITextSelectionDisplayInteraction in interactions { display.setNeedsSelectionUpdate() }
    }

    /// Each character's colour at the opacity `alpha` gives for its place in the range.
    private func paint(_ range: NSRange, alpha: (Int) -> Double) {
        let saved = selectedRange
        textStorage.beginEditing()
        for offset in 0..<range.length {
            let character = NSRange(location: range.location + offset, length: 1)
            let color = textStorage.attribute(.foregroundColor, at: character.location, effectiveRange: nil) as? UIColor ?? .label
            textStorage.addAttribute(.foregroundColor, value: color.withAlphaComponent(alpha(offset)), range: character)
        }
        textStorage.endEditing()
        if selectedRange != saved { selectedRange = saved }
    }

    /// The words that are commands, tinted; everything else the text colour. Only the colour changes, so no glyph moves and
    /// the caret stays where it was; and never while the user is composing, when the text is not yet theirs to restyle.
    /// What is typed next is plain, so a word typed after a command doesn't join it.
    func restyle(_ ranges: [NSRange], tint: UIColor) {
        guard markedTextRange == nil else { return }
        let whole = NSRange(location: 0, length: textStorage.length)
        let saved = selectedRange
        textStorage.beginEditing()
        textStorage.addAttribute(.foregroundColor, value: UIColor.label, range: whole)
        for range in ranges where NSMaxRange(range) <= whole.length {
            textStorage.addAttribute(.foregroundColor, value: tint, range: range)
        }
        textStorage.endEditing()
        typingAttributes = [.font: font ?? UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label]
        if selectedRange != saved { selectedRange = saved }
        if arriving != nil { showArrival() }
    }
}

struct ComposerField: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    @Binding var isFocused: Bool
    let placeholder: String
    var label: String?
    var minLines = 1
    var maxLines: Int? = 6
    var insets = UIEdgeInsets(top: 13, left: Space.m, bottom: 13, right: 0)
    var field: FieldHandle?
    var paste: AttachTarget?
    var onKey: (HardwareKey) -> Bool = { _ in false }
    var highlights: (String) -> [NSRange] = { _ in [] }
    /// Words a dictation just put in, faded in as they arrive.
    var landing: DictationLanding?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// UIKit doesn't see SwiftUI's tint: the user's accent comes from here.
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ComposerTextView {
        let view = ComposerTextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = insets
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.lineBreakMode = .byWordWrapping
        view.isScrollEnabled = false
        view.autocorrectionType = .default
        view.returnKeyType = .default
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityLabel = label ?? placeholder
        // Styled text doesn't follow Dynamic Type by itself; the size is set again, and the tint put back, when it changes.
        let coordinator = context.coordinator
        view.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: ComposerTextView, _) in
            view.font = .preferredFont(forTextStyle: .body)
            view.restyle(coordinator.parent.highlights(view.text), tint: coordinator.parent.accent.uiColor)
        }

        let hint = view.placeholderLabel
        hint.text = placeholder
        hint.font = .preferredFont(forTextStyle: .body)
        hint.adjustsFontForContentSizeCategory = true
        hint.adjustsFontSizeToFitWidth = true
        hint.minimumScaleFactor = 0.85
        hint.textColor = .placeholderText
        hint.isAccessibilityElement = false
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: insets.left),
            hint.topAnchor.constraint(equalTo: view.topAnchor, constant: insets.top),
            // The text view is a scroll view: its own edges are the content's, so the frame's width is what a long hint must fit.
            hint.widthAnchor.constraint(lessThanOrEqualTo: view.frameLayoutGuide.widthAnchor, constant: -(insets.left + Space.xs))
        ])
        hint.lineBreakMode = .byTruncatingTail
        hint.numberOfLines = 1
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field?.view = view
        context.coordinator.view = view
        return view
    }

    func updateUIView(_ view: ComposerTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        view.onKey = onKey
        coordinator.syncEditable(isEnabled, of: view)
        view.pasteRoom = { [paste] in paste?.room ?? 0 }
        view.onPasteImage = { [paste] data in paste?.add(data) }
        if view.placeholderLabel.text != placeholder {
            view.placeholderLabel.text = placeholder
            view.accessibilityLabel = label ?? placeholder
        }
        view.tintColor = accent.uiColor
        coordinator.apply(text: text, selection: selection, to: view)
        if let landing, landing != coordinator.landed {
            coordinator.landed = landing
            if !reduceMotion { view.fadeIn(landing.range) }
        }
        view.restyle(highlights(view.text), tint: accent.uiColor)
        view.updatePlaceholder()
        coordinator.syncFocus(isFocused, of: view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: ComposerTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 320
        let fitting = ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let line = view.font?.lineHeight ?? 20
        let padding = insets.top + insets.bottom
        let least = ceil(line * CGFloat(minLines) + padding)
        let most = maxLines.map { ceil(line * CGFloat($0) + padding) }
        let height = min(max(fitting, least), most ?? .greatestFiniteMagnitude)
        view.isScrollEnabled = most.map { fitting > $0 } ?? false
        return CGSize(width: width, height: height)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        nonisolated deinit {}

        var parent: ComposerField
        weak var view: ComposerTextView?
        private var applying = false
        /// What the field last said it holds; a composer's text unlike it was changed under the field.
        private var reported: String?
        private var focusTask: Task<Void, Never>?
        private var editableTask: Task<Void, Never>?

        /// The last words faded in: a field made again for a composer that comes back doesn't fade them a second time.
        var landed: DictationLanding?

        init(_ parent: ComposerField) {
            self.parent = parent
            landed = parent.landing
            super.init()
        }

        func apply(text: String, selection: NSRange, to view: ComposerTextView) {
            applying = true
            defer { applying = false }
            // Never rewrite the text while the user is composing; it is theirs until they commit. Unless the composer changed
            // it meanwhile (Send emptied it): left as it is, the composition's next change would report the sent words back.
            if view.text != text, view.markedTextRange == nil || text != reported {
                if view.markedTextRange != nil { view.unmarkText() }
                view.text = text
            }
            let length = (view.text as NSString).length
            let wanted = NSRange(location: min(selection.location, length), length: min(selection.length, max(length - selection.location, 0)))
            if view.selectedRange != wanted, view.markedTextRange == nil { view.selectedRange = wanted }
        }

        func textViewDidChange(_ textView: UITextView) {
            // Typing as words arrive: they are all in at once.
            (textView as? ComposerTextView)?.endArrival()
            (textView as? ComposerTextView)?.updatePlaceholder()
            (textView as? ComposerTextView)?.restyle(parent.highlights(textView.text), tint: parent.accent.uiColor)
            guard !applying else { return }
            reported = textView.text
            parent.text = textView.text
            parent.selection = textView.selectedRange
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !applying, parent.selection != textView.selectedRange else { return }
            parent.selection = textView.selectedRange
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused { parent.isFocused = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused { parent.isFocused = false }
        }

        /// Editing turned off while the field has the keyboard resigns it there and then, and inside SwiftUI's update that
        /// asks SwiftUI's responder chain to update again, which never finished: a field disabled with the keyboard up froze
        /// the app. Off waits for the update to end, as focus does; on, or off without the keyboard, is immediate.
        func syncEditable(_ editable: Bool, of view: ComposerTextView) {
            editableTask?.cancel()
            guard view.isEditable != editable else { return }
            guard !editable, view.isFirstResponder else {
                view.isEditable = editable
                return
            }
            editableTask = Task { @MainActor [weak view] in
                guard let view, !Task.isCancelled else { return }
                view.resignFirstResponder()
                view.isEditable = false
            }
        }

        func syncFocus(_ wanted: Bool, of view: ComposerTextView) {
            guard wanted != view.isFirstResponder else { return }
            // Not inside the update that asked: first responder changes lay out, and SwiftUI is mid-layout.
            focusTask?.cancel()
            focusTask = Task { @MainActor [weak view] in
                guard let view, !Task.isCancelled else { return }
                if wanted { view.becomeFirstResponder() } else { view.resignFirstResponder() }
            }
        }
    }
}
