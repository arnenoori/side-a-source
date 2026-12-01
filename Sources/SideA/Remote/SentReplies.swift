import Foundation
import SideACore
import SideAProtocol
import SideASessionKit

/// The replies phones sent, kept so the user row each one became in a transcript can say which it was (`TranscriptMessage.replyID`).
/// The Mac pairs them, once and for good: the words and the time are only how it finds the row, and the phone then settles by id,
/// whichever way the words reached the agent. Memory only: a row paired before a relaunch is simply unpaired after it, and the
/// phone falls back to matching words as it always has.
final class SentReplies: @unchecked Sendable {
    struct Entry { let id: String; let text: String; let at: Double }

    /// One for the process, as the Mac has one Remote.
    static let shared = SentReplies()
    static let kept = 100
    static let window: Double = 24 * 3_600
    /// The phone's clock and the transcript's differ by a little.
    static let skew: Double = 30

    private let lock = NSLock()
    private var entries: [String: [Entry]] = [:]
    private var claimed: [String: [String: String]] = [:]

    func record(conversation: String, key: String?, text: String, at: Double = Date().timeIntervalSince1970) {
        guard let key, !key.isEmpty, !text.isEmpty else { return }
        lock.withLock {
            var list = entries[conversation, default: []]
            let id = ReplyReceipt.family(key)
            guard !list.contains(where: { $0.id == id }) else { return }
            list.append(Entry(id: id, text: text.trimmingCharacters(in: .whitespacesAndNewlines), at: at))
            list.removeAll { at - $0.at > Self.window }
            if list.count > Self.kept { list.removeFirst(list.count - Self.kept) }
            entries[conversation] = list
            if entries.count > 64, let oldest = entries.min(by: { ($0.value.last?.at ?? 0) < ($1.value.last?.at ?? 0) })?.key {
                entries[oldest] = nil
                claimed[oldest] = nil
            }
        }
    }

    /// The key of a reply with exactly these words recorded for the conversation at or after `since`: a call's proposal that
    /// the phone sent, whether or not its acknowledgement arrived.
    func key(conversation: String, text: String, since: Double) -> String? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return lock.withLock { entries[conversation]?.last { $0.text == words && $0.at >= since }?.id }
    }

    /// `messages` (ascending) with `replyID` on each user row a recorded reply became. Oldest reply to oldest row, one row for each.
    func annotate(_ messages: [TranscriptMessage], conversation: String) -> [TranscriptMessage] {
        lock.withLock {
            guard let list = entries[conversation], !list.isEmpty else { return messages }
            var taken = claimed[conversation, default: [:]]
            var used = Set(taken.values)
            let out = messages.map { message -> TranscriptMessage in
                guard message.role == .user else { return message }
                var row = message
                if let id = taken[message.uuid] {
                    row.replyID = id
                    return row
                }
                let text = message.shownText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !text.isEmpty, let entry = list.first(where: { entry in
                    !used.contains(entry.id) && (message.at ?? .infinity) >= entry.at - Self.skew
                        && (entry.text == text || (message.textTruncated && entry.text.hasPrefix(text)) || Self.ends(text, with: entry.text))
                }) else { return message }
                used.insert(entry.id)
                taken[message.uuid] = entry.id
                row.replyID = entry.id
                return row
            }
            claimed[conversation] = taken
            return out
        }
    }

    /// A reply typed after a draft left in a prompt Side A couldn't see went in as one prompt that ends with it. Only a
    /// reply long enough to tell apart: "yes" ends a great many prompts.
    static func ends(_ prompt: String, with reply: String) -> Bool {
        let prompt = prompt.filter { !$0.isWhitespace }, reply = reply.filter { !$0.isWhitespace }
        return reply.count >= 24 && prompt.count > reply.count && prompt.hasSuffix(reply)
    }

    func annotate(_ page: TranscriptPage, conversation: String) -> TranscriptPage {
        // The older rows first, as a reply is matched to the first row its words and time fit.
        let context = page.context.map { annotate($0, conversation: conversation) }
        return TranscriptPage(sessionID: page.sessionID, generation: page.generation, messages: annotate(page.messages, conversation: conversation),
                              replaced: annotate(page.replaced, conversation: conversation), before: page.before, after: page.after,
                              hasMoreAfter: page.hasMoreAfter, count: page.count, inheritedBefore: page.inheritedBefore, reset: page.reset,
                              agentID: page.agentID, context: context)
    }
}
