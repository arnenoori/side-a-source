import SideAProtocol
import SwiftUI

struct ProjectPicker: View {
    @Binding var selection: RemoteProject?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var matching: [RemoteProject] {
        let all = model.tools.projects
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.path.localizedCaseInsensitiveContains(query) }
    }

    /// A full path typed into the search: the computer starts a session in any folder that exists, listed or not.
    private var typed: RemoteProject? {
        let path = query.trimmingCharacters(in: .whitespaces)
        guard path.hasPrefix("/"), path.count > 1, !model.tools.projects.contains(where: { $0.path == path }) else { return nil }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return RemoteProject(path: trimmed, name: URL(fileURLWithPath: trimmed).lastPathComponent)
    }

    private var recent: [RemoteProject] {
        query.isEmpty ? Array(matching.filter { $0.lastUsedAt != nil }.sorted { $0.lastUsedAt! > $1.lastUsedAt! }.prefix(5)) : []
    }

    var body: some View {
        List {
            if let typed {
                Section { row(typed) }
            }
            if !recent.isEmpty {
                Section("Recent") { ForEach(recent) { row($0) } }
            }
            Section(recent.isEmpty ? "" : "All Folders") {
                ForEach(matching.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { row($0) }
            }
        }
        .overlay {
            if query.isEmpty, model.tools.projects.isEmpty {
                ContentUnavailableView("No Folders Yet", systemImage: "folder", description: Text("Type a folder's full path above."))
            } else if matching.isEmpty, typed == nil {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Folder or full path")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle("Folder")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ project: RemoteProject) -> some View {
        Button {
            selection = project
            dismiss()
        } label: {
            HStack {
                ProjectRow(project: project)
                if selection?.id == project.id {
                    Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                }
            }
        }
        .tint(.primary)
    }
}

struct ProjectRow: View {
    let project: RemoteProject

    var body: some View {
        HStack(spacing: Space.s) {
            Image(systemName: Self.symbol(project))
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Space.xs) {
                    Text(project.name).font(.body)
                    if let branch = project.branch {
                        Text(branch)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color(.tertiarySystemFill), in: .capsule)
                    }
                }
                Text(project.path.abbreviatingHome)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// A repository as GitHub draws one, so the branch glyph keeps meaning New Worktree.
    static func symbol(_ project: RemoteProject) -> String { project.gitRoot == nil ? "folder" : "book.closed" }
}

extension String {
    var abbreviatingHome: String {
        let parts = split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 2, parts[1] == "Users" else { return self }
        return (["~"] + parts.dropFirst(3)).joined(separator: "/")
    }
}
