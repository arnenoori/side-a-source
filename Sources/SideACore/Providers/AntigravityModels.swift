import Foundation
import SideAProtocol

public enum AntigravityModelsParser {
    private static let effortOrder: [Effort] = [.low, .medium, .high, .xhigh, .max]

    private struct Model {
        var title: String
        var efforts: Set<Effort>
    }

    public static func parse(_ text: String) -> [ModelOption] {
        var ids: [String] = []
        var models: [String: Model] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard columns.count == 2 else { continue }
            let fullID = columns[0].trimmingCharacters(in: .whitespaces)
            let title = columns[1].trimmingCharacters(in: .whitespaces)
            guard fullID.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._:\/-]*/) != nil, !title.isEmpty else { continue }
            let effort = effortOrder.first { fullID.hasSuffix("-" + $0.rawValue) }
            let id = effort.map { String(fullID.dropLast($0.rawValue.count + 1)) } ?? fullID
            if models[id] == nil {
                ids.append(id)
                models[id] = Model(title: baseTitle(title, effort: effort), efforts: [])
            }
            if let effort { models[id]?.efforts.insert(effort) }
            else { models[id]?.title = title }
        }
        return ids.compactMap { id in
            models[id].map { ModelOption(id: id, title: $0.title, agent: .antigravity, efforts: effortOrder.filter($0.efforts.contains)) }
        }
    }

    private static func baseTitle(_ title: String, effort: Effort?) -> String {
        guard let effort else { return title }
        for label in [effort.rawValue, effort.title.lowercased()] {
            for suffix in [" (\(label))", " - \(label)", " \(label)"] where title.lowercased().hasSuffix(suffix) {
                return String(title.dropLast(suffix.count))
            }
        }
        return title
    }
}
