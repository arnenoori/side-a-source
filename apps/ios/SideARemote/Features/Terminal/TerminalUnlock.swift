import SideARemoteShared
import SwiftUI

/// Whether the owner said who they are for one terminal. It opens with that check, and a line that drops and comes back
/// while the app stays in front asks nothing more: nothing about the person changed. Leaving the app, which locking the
/// phone does too, ends it here and ends `OwnerAuth`'s own grace, so the next connection asks again however recent the last check.
@MainActor
final class TerminalUnlock {
    nonisolated deinit {}

    typealias Confirm = (_ reason: String, _ grace: TimeInterval) async -> Bool

    private let confirm: Confirm
    private(set) var held = false
    /// How often the app was left.
    private var left = 0

    init(confirm: @escaping Confirm = { await OwnerAuth.confirm(reason: $0, grace: $1) }) { self.confirm = confirm }

    func pass(_ reason: String) async -> Bool {
        if held { return true }
        let left = left
        let passed = await confirm(reason, OwnerAuth.grace)
        // Left while the question was up: that answer was for before.
        held = passed && left == self.left
        return held
    }

    func leftTheApp() {
        held = false
        left += 1
    }
}

/// What the terminal's questions call its session and its computer.
struct TerminalWords: Equatable {
    /// nil until the session has one.
    var title: String?
    var mac: String

    private var session: String { title.map { "\u{201C}\(Self.short($0))\u{201D}" } ?? "the new session" }

    var unlock: String { "Type into \(session) on \(mac)" }
    var copyTitle: String { "Let \(session) copy to your \(ThisDevice.kind)?" }
    static let copyMessage = "It won't ask again until you close the terminal."

    /// The agent writes titles, so anything hidden in one shows, and it stays on one line of the system's sheet.
    static func short(_ title: String, to limit: Int = 40) -> String {
        let line = RequestText.visible(title.split(whereSeparator: \.isNewline).joined(separator: " "))
        guard line.count > limit else { return line }
        return line.prefix(limit / 2 - 1).trimmingCharacters(in: .whitespaces) + "\u{2026}" + line.suffix(limit / 2).trimmingCharacters(in: .whitespaces)
    }
}
