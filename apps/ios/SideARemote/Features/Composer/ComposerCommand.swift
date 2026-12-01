import Foundation

/// A command picked from the Commands sheet leads the field, ahead of what was already typed rather than in place of it,
/// and the caret waits right after it for its arguments. A command already leading the field gives way to the one picked.
enum ComposerCommand {
    static func put(_ command: String, before typed: String) -> (text: String, caret: Int) {
        let lead = command + " "
        var rest = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.hasPrefix("/") {
            rest = rest.firstIndex(where: \.isWhitespace).map { String(rest[$0...]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        }
        return (lead + rest, lead.utf16.count)
    }
}
