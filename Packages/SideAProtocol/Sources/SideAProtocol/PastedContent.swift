import Foundation

/// Claude Code (2.1.289 and later) writes each paste into its prompt, the `[Pasted text #1 +4 lines]` of its composer and so
/// every multi-line reply Side A types, into the transcript between tags:
///
///     <pasted_content id="d05e">
///     what was pasted
///     </pasted_content id="d05e">
///
/// Read from real transcripts (179 blocks in 164 messages, 2.1.289 to 2.1.332): each tag is a whole line, the closing
/// tag repeats the opening one's id, a message can hold several blocks with typed text around them, and the blocks of one
/// session share an id. Only that shape is unwrapped, so a tag quoted in a sentence stays as written, and so does one inside
/// a pasted block (a paste of a transcript). Here rather than in SideASessionKit so the Mac's receipts (SideACore, Linux
/// too) read a transcript by the same rule the phone shows it by; `bridge/sessions.py` (`unwrap_pastes`) is its copy.
public enum PastedContent {
    static let opening = "<pasted_content id=\""
    static let closing = "</pasted_content id=\""

    /// `text` with each block replaced by what was pasted. `truncated`: the text was cut short (`textTruncated`), so a block
    /// still open at the end lost its closing tag rather than never having one.
    public static func unwrapped(_ text: String, truncated: Bool = false) -> String {
        guard text.contains(opening) else { return text }
        // Split on the scalar, as Python does: "\r\n" is one Character, so a line typed with it would hide the tag line after
        // it. A "\r" stays with the user's line; a tag line with one isn't a shape Claude Code writes.
        let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map(Substring.init)
        var dropped = Set<Int>()
        var block: (line: Int, id: Substring)?
        var nested = 0
        for (index, line) in lines.enumerated() {
            if let id = tagID(line, after: opening) {
                if block == nil { block = (index, id) } else { nested += 1 }
            } else if let id = tagID(line, after: closing), let open = block {
                if nested > 0 {
                    nested -= 1
                } else if id == open.id {
                    dropped.formUnion([open.line, index])
                    block = nil
                }
            }
        }
        if truncated, let open = block {
            dropped.insert(open.line)
            if let last = lines.indices.last, last != open.line, !lines[last].isEmpty,
               "\(closing)\(open.id)\">".hasPrefix(lines[last]) { dropped.insert(last) }
        }
        guard !dropped.isEmpty else { return text }
        return lines.indices.filter { !dropped.contains($0) }.map { lines[$0] }.joined(separator: "\n")
    }

    /// The id of a line that is exactly one tag: `prefix`, a word of ASCII letters and digits, `">`. Only four hex digits have
    /// been seen; a longer id still counts, since the line and the matching close are what keep prose out.
    private static func tagID(_ line: Substring, after prefix: String) -> Substring? {
        guard line.hasPrefix(prefix), line.hasSuffix("\">") else { return nil }
        let id = line.dropFirst(prefix.count).dropLast(2)
        guard !id.isEmpty, id.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return id
    }
}
