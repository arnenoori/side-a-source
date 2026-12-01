import AppKit
import Foundation
@testable import SideA
import SwiftUI
import Testing

/// Replace Key… asks for the cursor in the key field from a menu, while another field may hold it. The SwiftUI focus
/// binding the field once had was seen to leave it in the field below.
@MainActor @Observable private final class Ask {
    var focus = false
    var text = ""
    var submitted = 0
    var cancelled = 0
}

@MainActor private struct KeyForm: View {
    @Bindable var ask: Ask
    @State private var other = ""

    var body: some View {
        Form {
            KeyField(text: $ask.text, wantsFocus: $ask.focus, prompt: "Paste key", onSubmit: { ask.submitted += 1 }, onCancel: { ask.cancelled += 1 })
            TextField("Model ID", text: $other)
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 300)
    }
}

@MainActor private func fields(in view: NSView) -> [NSTextField] {
    view.subviews.flatMap { subview -> [NSTextField] in
        if let field = subview as? NSTextField, field.isEditable { return [field] }
        return fields(in: subview)
    }
}

@MainActor @Test func askingForTheKeyFieldTakesTheCursorFromAnotherField() async throws {
    _ = NSApplication.shared
    let ask = Ask()
    let host = NSHostingView(rootView: KeyForm(ask: ask))
    host.frame = CGRect(x: 0, y: 0, width: 520, height: 300)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }

    #expect(await eventually { fields(in: host).contains { $0 is KeyField.Field } && fields(in: host).count >= 2 })
    let key = try #require(fields(in: host).first { $0 is KeyField.Field })
    let model = try #require(fields(in: host).first { !($0 is NSSecureTextField) })
    window.makeFirstResponder(model)
    ask.focus = true
    #expect(await eventually { (window.firstResponder as? NSText)?.delegate === key })
    #expect(await eventually { !ask.focus })
    // Bordered, and asking for the key in words: a grey "sk-…" in it would read as a key already saved.
    #expect(key.stringValue.isEmpty && key.isBezeled && key.placeholderString == "Paste key")

    // Return adds the key and Escape goes back, from the field editor that receives the keys.
    let editor = try #require(window.firstResponder as? NSTextView)
    editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    #expect(ask.submitted == 1 && ask.cancelled == 1)
}
