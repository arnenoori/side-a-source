import AppKit
import Foundation
@testable import SideA
import SwiftUI
import Testing

/// Calls' Add OpenAI Key asks for the cursor in Dictation's key field, while another field may hold it. The SwiftUI
/// focus binding the field had was seen to leave it in the Model field below.
@MainActor @Observable private final class Ask {
    var focus = false
}

@MainActor private struct DictationForm: View {
    let transcription: RemoteTranscription
    @Bindable var ask: Ask

    var body: some View {
        Form { TranscriptionSection(transcription: transcription, keyFocus: $ask.focus) }
            .formStyle(.grouped)
            .frame(width: 520, height: 420)
    }
}

@MainActor private func fields(in view: NSView) -> [NSTextField] {
    view.subviews.flatMap { subview -> [NSTextField] in
        if let field = subview as? NSTextField, field.isEditable { return [field] }
        return fields(in: subview)
    }
}

@MainActor @Test func addOpenAIKeyPutsTheCursorInTheKeyFieldNotTheModels() async throws {
    _ = NSApplication.shared
    let keychain = try TestKeychain()
    let transcription = RemoteTranscription(keychain: keychain.store)
    let ask = Ask()
    let host = NSHostingView(rootView: DictationForm(transcription: transcription, ask: ask))
    host.frame = CGRect(x: 0, y: 0, width: 520, height: 420)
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
    let focused = await eventually { (window.firstResponder as? NSText)?.delegate === key }
    #expect(focused)
    #expect(await eventually { !ask.focus })
    // Empty, it reads as a field to fill in, not as a key already saved.
    #expect(key.stringValue.isEmpty && key.isBezeled && (key.placeholderString ?? "").isEmpty)
}
