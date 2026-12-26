import AppKit
import SideACore
import SwiftUI

/// What a key does to the request the Sessions window shows: ⌘↩ accepts it, ⌘⌫ denies it, 1 to 4 pick an answer.
enum AnswerKey: Equatable {
    case accept, deny, pick(Int)

    struct Press {
        enum Cursor { case nowhere, request, elsewhere }
        var code: UInt16
        var characters = ""
        var flags: NSEvent.ModifierFlags = []
        var repeats = false
        /// The text field with the cursor, if one has it: the request's own, or another.
        var cursor = Cursor.nowhere
        /// Comments on the session's changes wait for "Add to Message", which has ⌘↩ too.
        var commenting = false

        /// A character of something else being typed: where nothing takes it, as when the request replaced the field someone
        /// was typing in, or in another field.
        var isTyping: Bool {
            cursor != .request && flags.isDisjoint(with: [.command, .control])
                && characters.unicodeScalars.contains { $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }
        }
    }

    /// Nil leaves the key to whatever has the keyboard. ⌘⌫ deletes a line in a text field, so it never denies from one.
    static func of(_ press: Press) -> AnswerKey? {
        guard !press.repeats else { return nil }
        let flags = press.flags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        switch (press.code, flags) {
        case (36, .command), (76, .command):
            return press.cursor == .request || press.cursor == .nowhere && !press.commenting ? .accept : nil
        case (51, .command):
            return press.cursor == .nowhere ? .deny : nil
        default:
            // A French keyboard needs Shift for its digits.
            guard flags.subtracting(.shift).isEmpty, press.cursor == .nowhere, let number = Int(press.characters), (1...9).contains(number) else { return nil }
            return .pick(number - 1)
        }
    }
}

/// Since when keys count. A request takes the message field's place, and ⌘↩ sends a message too: someone still typing
/// one hasn't looked at the request yet.
@MainActor struct AnswerWait {
    enum Verdict: Equatable { case pass, tooSoon, take(AnswerKey) }

    /// How long after the last character: long enough for the ⌘↩ that was to send the sentence.
    static let afterTyping: TimeInterval = 1.5
    private var opens: Date

    /// `typed`: how long ago the last key was pressed, anywhere. The message field took the ones before the request came.
    init(now: Date = Date(), typed: TimeInterval = .infinity) {
        opens = now.addingTimeInterval(max(Island.arrivalGuard, Self.afterTyping - typed))
    }

    mutating func judge(_ press: AnswerKey.Press, now: Date = Date()) -> Verdict {
        guard let key = AnswerKey.of(press) else {
            if press.isTyping { opens = now.addingTimeInterval(Self.afterTyping) }
            return .pass
        }
        guard now < opens else { return .take(key) }
        // A second try at once was meant for the same thing as the first, and so is the rest of a longer number.
        opens = max(opens, now.addingTimeInterval(Island.arrivalGuard))
        return .tooSoon
    }
}

extension Island {
    /// ⌘↩ on a request, or `clicked`, its button: Allow, Approve or Send Answers. Never `confirmed`, so a destructive one
    /// stays, and says that it needs a click.
    func accept(_ item: Pending, _ answers: QuestionAnswers = .init(), clicked: Bool = false) {
        // Blank lines or a very long one can push the rest of a command out of sight.
        if !clicked, item.request.hidesText {
            Sounds.beep()
            return announce("Not all of this request shows. Read it, then click to answer.", high: true)
        }
        switch item.request.action {
        case .question(let questions):
            guard answers.complete(questions) else { return Sounds.beep() }
            answer(.answers(answers.answers(questions), input: item.request.input), item.id)
        case .plan: answer(.approvePlan(input: item.request.input, acceptEdits: false), item.id)
        default: answer(.allow, item.id)
        }
    }
}

/// Watches the keys while a request is on screen. `take` says whether it used one; the window gets the rest.
struct AnswerKeys: NSViewRepresentable {
    let commenting: Bool
    let take: @MainActor (AnswerKey) -> Bool

    func makeNSView(context: Context) -> Watcher { Watcher() }

    func updateNSView(_ view: Watcher, context: Context) {
        view.commenting = commenting
        view.take = take
    }

    static func dismantleNSView(_ view: Watcher, coordinator: ()) { view.stop() }

    final class Watcher: NSView {
        var commenting = false
        var take: @MainActor (AnswerKey) -> Bool = { _ in false }
        private var monitor: Any?
        private let observers = NotificationBag()
        private var wait = AnswerWait()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            wait = AnswerWait(typed: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown))
            // A request that came while another app or a sheet was in front hasn't been seen until now.
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.wait = AnswerWait() }
            })
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.takes(event) == true ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            observers.clear()
        }

        private func takes(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil else { return false }
            let press = AnswerKey.Press(code: event.keyCode, characters: event.charactersIgnoringModifiers ?? "", flags: event.modifierFlags,
                                        repeats: event.isARepeat, cursor: cursor(in: window), commenting: commenting)
            switch wait.judge(press) {
            case .pass: return false
            case .tooSoon:
                Sounds.beep()
                return true
            case .take(let key): return take(key)
            }
        }

        private func cursor(in window: NSWindow) -> AnswerKey.Press.Cursor {
            guard let text = window.firstResponder as? NSText, text.isEditable else { return .nowhere }
            let field = text.convert(text.bounds, to: nil)
            return convert(bounds, to: nil).contains(CGPoint(x: field.midX, y: field.midY)) ? .request : .elsewhere
        }
    }
}
