import SideAProtocol
import SwiftUI

/// Browsable project File Explorer sheet on iPhone (#9): explore any directory inside the session's folder,
/// open files in `FileViewer`, or tap `@` to mention the path in the composer.
struct FileExplorerSheet: View {
    let sessionID: SessionKey
    let onMention: (String) -> Void
    let onOpenFile: (String) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var currentDir = ""
    @State private var listing: DirectoryListing?
    @State private var failure: String?
    @State private var loading = true

    var body: some View {
        NavigationStack {
            List {
                if !currentDir.isEmpty {
                    Button {
                        let parent = (currentDir as NSString).deletingLastPathComponent
                        currentDir = parent == "." ? "" : parent
                    } label: {
                        Label("Up one level", systemImage: "arrow.up.left")
                            .foregroundStyle(.secondary)
                    }
                }
                if loading && listing == nil {
                    ProgressView("Loading files…")
                } else if let failure, listing == nil {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else if let listing {
                    if listing.entries.isEmpty {
                        Text("Empty folder").foregroundStyle(.secondary)
                    } else {
                        ForEach(listing.entries) { entry in
                            HStack(spacing: Space.xs) {
                                Button {
                                    if entry.isDirectory {
                                        currentDir = entry.path
                                    } else {
                                        dismiss()
                                        onOpenFile(entry.path)
                                    }
                                } label: {
                                    HStack(spacing: Space.xs) {
                                        Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                                            .foregroundStyle(entry.isDirectory ? Color.accentColor : Color.secondary)
                                        Text(entry.name)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        if let bytes = entry.bytes {
                                            Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)

                                Button {
                                    onMention("@\(entry.path) ")
                                    dismiss()
                                } label: {
                                    Image(systemName: "at")
                                        .font(.caption.weight(.semibold))
                                        .padding(6)
                                        .background(Color(.tertiarySystemFill), in: .circle)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Mention \(entry.name) in message")
                            }
                        }
                    }
                }
            }
            .navigationTitle(currentDir.isEmpty ? "Files" : (currentDir as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: currentDir) { await load() }
        }
    }

    private func load() async {
        loading = true
        do {
            listing = try await model.tools.directoryListing(sessionID, dir: currentDir)
            failure = nil
        } catch {
            failure = MacTools.message(error)
        }
        loading = false
    }
}
