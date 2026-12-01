import Foundation

/// A command's words kept whole on a line: `--filter` broken after its dashes reads as two things. A word joiner goes
/// either side of each mark inside a word that fits on a line. One longer than `longest` characters can't, and breaks
/// where the line ends, as a terminal breaks it: left to itself the system would hyphenate it, adding a dash the command
/// doesn't have. Only for text that can't be copied, which would carry the joiners with it. The app's request sheet and
/// the expanded notification set commands the same way.
nonisolated enum CommandBreaks {
    static func unbroken(_ text: String, longest: Int) -> String {
        var result = ""
        var word: [Character] = []
        func flush() {
            let fits = word.count <= longest
            for (index, character) in word.enumerated() {
                if index > 0, !fits {
                    result.append("\u{200B}")
                } else if index > 0, !(word[index - 1].isLetter || word[index - 1].isNumber) || !(character.isLetter || character.isNumber) {
                    result.append("\u{2060}")
                }
                result.append(character)
            }
            word = []
        }
        for character in text {
            if character.isWhitespace {
                flush()
                result.append(character)
            } else {
                word.append(character)
            }
        }
        flush()
        return result
    }
}
