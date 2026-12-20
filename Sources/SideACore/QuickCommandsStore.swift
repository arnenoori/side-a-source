import Foundation
import SideAProtocol

/// Persistent, synced store for user-defined Quick Commands (reusable prompts and shell macros) scoped globally
/// or to a specific project, plus ranked search shared by Mac and Side A Remote.
public final class QuickCommandsStore: @unchecked Sendable {
    public static let maxCommands = 100
    public static let maxLabelChars = 80
    public static let maxTextChars = 4000

    private struct DiskStamp: Equatable {
        let modified: Date?
        let size: UInt64?
        let inode: UInt64?
    }

    private let url: URL
    private let lock = NSLock()
    private var cached: [QuickCommand]?
    private var loadedStamp: DiskStamp?

    public init(url: URL) {
        self.url = url
    }

    public func list() -> [QuickCommand] {
        lock.lock()
        defer { lock.unlock() }
        let stamp = Self.diskStamp(for: url)
        if let cached, stamp == loadedStamp { return cached }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([QuickCommand].self, from: data) else {
            cached = []
            loadedStamp = stamp
            return []
        }
        let cleaned = Self.sanitize(decoded)
        cached = cleaned
        loadedStamp = stamp
        return cleaned
    }

    @discardableResult
    public func replace(_ commands: [QuickCommand]) throws -> [QuickCommand] {
        let cleaned = Self.sanitize(commands)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(cleaned)
        lock.lock()
        defer { lock.unlock() }
        try PrivateFiles.writePrivate(data, to: url)
        cached = cleaned
        loadedStamp = Self.diskStamp(for: url)
        return cleaned
    }

    private static func diskStamp(for url: URL) -> DiskStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return DiskStamp(
            modified: attrs[.modificationDate] as? Date,
            size: (attrs[.size] as? NSNumber)?.uint64Value,
            inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    public static func sanitize(_ commands: [QuickCommand]) -> [QuickCommand] {
        var seen: Set<String> = []
        var kept: [QuickCommand] = []
        for command in commands {
            let id = command.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = command.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = command.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !label.isEmpty, !text.isEmpty,
                  label.count <= maxLabelChars, text.count <= maxTextChars,
                  seen.insert(id).inserted else { continue }
            if command.kind == .shell,
               (label + text).unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                continue
            }
            let project = command.scope == .project
                ? command.project?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            kept.append(QuickCommand(
                id: id,
                label: label,
                text: text,
                kind: command.kind,
                scope: project?.isEmpty == false ? .project : .global,
                project: project?.isEmpty == false ? project : nil,
                agent: command.agent,
                submitImmediately: command.submitImmediately
            ))
            if kept.count >= maxCommands { break }
        }
        return kept
    }

    /// Filter commands applicable to a given project & agent, then rank by query match (project-scoped first).
    public static func matching(_ commands: [QuickCommand], project: String?, agent: AgentProvider?, query: String = "") -> [QuickCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let applicable = commands.filter { cmd in
            let projectOK = cmd.scope == .global || project.flatMap { p in cmd.project.map { $0.caseInsensitiveCompare(p) == .orderedSame } } == true
            let agentOK = cmd.agent == nil || agent == nil || cmd.agent == agent
            return projectOK && agentOK
        }
        let filtered = trimmed.isEmpty ? applicable : applicable.filter {
            $0.label.lowercased().contains(trimmed) || $0.text.lowercased().contains(trimmed)
        }
        return filtered.sorted { lhs, rhs in
            let lProj = lhs.scope == .project ? 0 : 1
            let rProj = rhs.scope == .project ? 0 : 1
            if lProj != rProj { return lProj < rProj }
            if !trimmed.isEmpty {
                let lPrefix = lhs.label.lowercased().hasPrefix(trimmed) ? 0 : 1
                let rPrefix = rhs.label.lowercased().hasPrefix(trimmed) ? 0 : 1
                if lPrefix != rPrefix { return lPrefix < rPrefix }
            }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }
    }
}
