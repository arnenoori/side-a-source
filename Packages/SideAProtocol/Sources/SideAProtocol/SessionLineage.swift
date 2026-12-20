import Foundation

/// Groups flat session lists into parent-child trees using explicit `parentSessionID` (from CLI/meta)
/// or `handoffFrom` lineage, guarding against cycles and missing parents.
public enum SessionLineage {
    public struct Node<Item>: Identifiable where Item: Identifiable {
        public let item: Item
        public let children: [Item]
        public var id: Item.ID { item.id }

        public init(item: Item, children: [Item] = []) {
            self.item = item
            self.children = children
        }
    }

    /// Groups items while preserving root order and attaching any item whose parent is also present in `items`.
    /// Orphaned children (whose parent is absent) or cyclic links stay at top level so nothing disappears.
    public static func group<Item: Identifiable>(
        _ items: [Item],
        id: (Item) -> String,
        parentID: (Item) -> String?
    ) -> [Node<Item>] {
        let present = Set(items.map(id))
        let parentPairs: [(String, String)] = items.compactMap { item in
            let key = id(item)
            guard let raw = parentID(item), !raw.isEmpty, raw != key, present.contains(raw) else { return nil }
            return (key, raw)
        }
        let parentByID = Dictionary(parentPairs, uniquingKeysWith: { first, _ in first })

        // Resolve each child to its nearest non-cyclic ancestor in `present` (flatten grandchildren one level under root).
        var rootForChild: [String: String] = [:]
        for item in items {
            let key = id(item)
            guard parentByID[key] != nil else { continue }
            var current = key
            var visited: Set<String> = [key]
            var cycle = false
            while let next = parentByID[current] {
                if !visited.insert(next).inserted { cycle = true; break }
                current = next
            }
            if !cycle, current != key {
                rootForChild[key] = current
            }
        }

        var childrenByRoot: [String: [Item]] = [:]
        for item in items {
            if let root = rootForChild[id(item)] {
                childrenByRoot[root, default: []].append(item)
            }
        }

        return items.compactMap { item in
            let key = id(item)
            guard rootForChild[key] == nil else { return nil }
            return Node(item: item, children: childrenByRoot[key] ?? [])
        }
    }

    /// Concise summary label for collapsed child workers (e.g. "2 workers · 1 working" or "3 workers · all done").
    public static func summary(working: Int, waiting: Int, total: Int) -> String {
        let noun = total == 1 ? "worker" : "workers"
        if waiting > 0 { return "\(total) \(noun) · \(waiting) needs you" }
        if working > 0 { return "\(total) \(noun) · \(working) working" }
        return "\(total) \(noun) · all done"
    }
}
