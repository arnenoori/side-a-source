import AppKit
import SwiftUI

/// A secure field the window makes first responder itself. Replace Key… asks for it from a menu, and the SwiftUI focus
/// binding the field once had was seen to leave the cursor in another field instead.
struct KeyField: NSViewRepresentable {
    @Binding var text: String
    /// Set to ask for the cursor; the field clears it once it has it. A grouped form makes a row only as it scrolls into
    /// view, so a request can come before the field exists, and waits for it.
    @Binding var wantsFocus: Bool
    /// What it asks for while empty. Never anything shaped like a key, which would read as one already saved.
    var prompt = ""
    var onSubmit: () -> Void
    /// Escape, when there is something to go back to.
    var onCancel: (() -> Void)?

    /// A push button's own height, which is what a bordered SwiftUI button draws.
    @MainActor static let buttonHeight = NSButton(title: "Add", target: nil, action: nil).intrinsicContentSize.height

    /// As tall as the Add button beside it. From macOS 26 the field's border is drawn a point outside its frame, top
    /// and bottom, while a button's bezel stays inside its own (measured in the Settings renders), so the frame is two
    /// points shorter there.
    @MainActor static var height: CGFloat {
        if #available(macOS 26, *) { return buttonHeight - 2 }
        return buttonHeight
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 200, height: Self.height)
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.bezelStyle = .roundedBezel
        field.isBezeled = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.setAccessibilityLabel("OpenAI key")
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if field.placeholderString != prompt { field.placeholderString = prompt }
        guard wantsFocus else { return }
        // The binding changes after this update, not during it.
        field.focusWhenShown { [coordinator = context.coordinator] in Task { @MainActor in coordinator.parent.wantsFocus = false } }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: KeyField

        init(_ parent: KeyField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                guard let cancel = parent.onCancel else { return false }
                cancel()
                return true
            default:
                return false
            }
        }
    }

    final class Field: NSSecureTextField {
        private var focused: (() -> Void)?

        func focusWhenShown(then done: @escaping () -> Void) {
            focused = done
            // After the click that asked has finished with the window.
            Task { @MainActor [weak self] in self?.takeFocus() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            takeFocus()
        }

        private func takeFocus() {
            guard let done = focused, let window else { return }
            focused = nil
            window.makeFirstResponder(self)
            scrollToVisible(bounds)
            done()
        }
    }
}
