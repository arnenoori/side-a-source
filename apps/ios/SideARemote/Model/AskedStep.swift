import Foundation
import SideAProtocol
import SideASessionKit

/// A request answered before its notification was opened, and where in the chat it was: the line this phone folded it into,
/// or the step the agent waited on, which is the last one started when the Mac asked.
struct AskedStep: Hashable {
    let request: RequestID
    /// When the Mac asked, by the Mac's clock like the steps.
    let sent: Timestamp?
    /// When this phone opened the notification: a chat scrolled since then stays where its reader put it.
    var opened = Date.now

    enum Place: Equatable {
        /// `fold`: the turn to open first.
        case row(String, fold: String?)
        case earlier
        /// Among the steps an opening page left out, from this seq.
        case leftOut(Int)
    }

    /// nil while the messages held don't reach the answer yet: a cached page would name an older step.
    func place(in items: [TranscriptItem], of messages: [TranscriptMessage], earlier: Int) -> Place? {
        for case .answered(let answered) in items where answered.id == request { return .row(TranscriptItem.answered(answered).id, fold: nil) }
        guard let sent, messages.contains(where: { $0.reaches(past: sent) }) else { return nil }
        let asked = messages.prefix { ($0.at ?? 0) <= sent }
        // Steps can run side by side, and one that was over by then isn't the one that waited.
        guard let (index, tool) = asked.last(where: { $0.waited(at: sent) }) ?? asked.last(where: { $0.started(by: sent) }) else {
            return earlier > 0 ? .earlier : nil
        }
        for (row, next) in zip(messages[index...], messages[(index + 1)...]) {
            if next.seq > row.seq + 1 { return .leftOut(row.seq + 1) }
            if (next.at ?? 0) > sent { break }
        }
        return items.lazy.compactMap { $0.place(of: tool.id) }.first
    }
}

private extension TranscriptTool {
    func started(by sent: Timestamp) -> Bool { startedAt.map { $0 <= sent } ?? false }
    func waited(at sent: Timestamp) -> Bool { started(by: sent) && (endedAt.map { $0 > sent } ?? true) }
}

private extension ArraySlice<TranscriptMessage> {
    func last(where fits: (TranscriptTool) -> Bool) -> (Int, TranscriptTool)? {
        for index in indices.reversed() { if let tool = self[index].tools.last(where: fits) { return (index, tool) } }
        return nil
    }
}

private extension TranscriptMessage {
    func reaches(past sent: Timestamp) -> Bool { (at ?? 0) > sent || tools.contains { ($0.endedAt ?? 0) > sent } }
}

private extension TranscriptItem {
    func place(of tool: String) -> AskedStep.Place? {
        guard case .turn(let fold) = self else { return holds(tool) ? .row(id, fold: nil) : nil }
        for case .item(let item) in FoldRow.of(fold.items, live: fold.live) where item.holds(tool) { return .row(item.id, fold: fold.id) }
        return fold.items.contains { $0.holds(tool) } ? .row(fold.id, fold: fold.id) : nil
    }

    private func holds(_ tool: String) -> Bool {
        switch self {
        case .tool(let step), .subagent(let step), .thinking(let step), .images(let step), .diff(let step, _), .file(let step, _, _): step.id == tool
        case .group(let run): run.tools.contains { $0.id == tool }
        default: false
        }
    }
}
