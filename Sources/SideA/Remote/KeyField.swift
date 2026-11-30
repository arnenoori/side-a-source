import AppKit
import SwiftUI

/// A secure field the window makes first responder itself. Calls' Add OpenAI Key asks for it from another section, and
/// the SwiftUI focus binding it had was seen to leave the cursor in the Model field below it instead.
struct KeyField: NSViewRepresentable {
    @Binding var text: String
    /// Set to ask for the cursor; the field clears it once it has it. A grouped form makes a row only as it scrolls into
    /// view, so a request can come before the field exists, and waits for it.
    @Binding var wantsFocus: Bool
    var onSubmit: () -> Void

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
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.onSubmit()
            return true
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
