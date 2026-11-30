import Foundation
import SideAProtocol

/// The session's recent transcript as the call is told it: newest kept, each line cut short, every word from the session
/// inside a JSON string so nothing in it can close the quote and read as the Mac's own text.
public enum LiveCallDigest {
    /// The whole digest, in characters: a few thousand tokens at most of the voice model's instructions.
    public static let budget = 4_000
    public static let perMessage = 600
    public static let perTool = 160

    /// `text` as a JSON string literal, at most `limit` characters of it, with "…" where it was cut.
    public static func quote(_ text: String, limit: Int) -> String {
        let flat = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cut = flat.count > limit ? String(flat.prefix(max(limit - 1, 0))) + "…" : flat
        guard let data = try? encoder.encode(cut) else { return "\"\"" }
        return String(decoding: data, as: UTF8.self)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }()

    /// One line per message worth saying, oldest first, within `budget`: what came last matters most, so lines are
    /// taken from the end until the budget runs out.
    public static func make(_ messages: [TranscriptMessage], budget: Int = budget) -> String {
        var lines: [String] = []
        var used = 0
        for message in messages.reversed() {
            guard let line = line(message) else { continue }
            guard used + line.count + 1 <= budget else { break }
            lines.append(line)
            used += line.count + 1
        }
        return lines.reversed().joined(separator: "\n")
    }

    static func line(_ message: TranscriptMessage) -> String? {
        switch message.role {
        case .user:
            guard let text = message.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return "the user wrote: \(quote(text, limit: perMessage))"
        case .assistant:
            guard let text = message.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return "the agent wrote: \(quote(text, limit: perMessage))"
        case .tools:
            let steps = message.tools.prefix(4).map { "\(quote($0.name, limit: 40)) \(quote($0.summary, limit: perTool)) (\($0.status.rawValue))" }
            guard !steps.isEmpty else { return nil }
            let more = message.tools.count > 4 ? " and \(message.tools.count - 4) more" : ""
            return "the agent ran: " + steps.joined(separator: "; ") + more
        case .error:
            guard let text = message.text, !text.isEmpty else { return nil }
            return "the session showed an error: \(quote(text, limit: 200))"
        default:
            return nil
        }
    }

    /// The agent's last words, for "turn finished": its last assistant message.
    public static func lastAgentText(_ messages: [TranscriptMessage]) -> String? {
        messages.last { $0.role == .assistant && !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.text
    }
}
