import SideACore
import SwiftUI

/// Mad Max, beside the requests it answers. Turning it on asks first; turning it off doesn't.
struct MadMaxSettings: View {
    let store: AccountStore
    @State private var confirming = false
    @State private var showingLog = false
    /// The user's own lines as typed. Half a line would guard far more than the whole one, so they count once typing stops.
    @State private var patterns = ""
    @FocusState private var typing: Bool

    private var mode: MadMaxMode { store.island.madMax }

    var body: some View {
        Section {
            Toggle("Mad Max", isOn: Binding(get: { mode.settings.on }, set: { value in
                if value { confirming = true } else { mode.update { $0.on = false } }
            }))
            .settingsRow(.madMax)
            .alert("Turn on Mad Max?", isPresented: $confirming) {
                Button("Turn On") { mode.update { $0.on = true } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Side A accepts every new request from Claude Code, Codex and Antigravity at once, on this Mac and without asking you or your iPhone. Questions and plans still come to you. Guards stop what you choose, but they read commands and can miss one: they are not a sandbox. Mad Max turns off when Side A quits.")
            }
            if mode.settings.on {
                Picker("Guarded calls", selection: Binding(get: { mode.settings.guarded }, set: { value in mode.update { $0.guarded = value } })) {
                    Text("Block").tag(MadMax.Guarded.block)
                    Text("Ask me (Claude Code)").tag(MadMax.Guarded.ask)
                }
                ForEach(MadMaxGuard.allCases, id: \.self) { kind in
                    Toggle(kind.title, isOn: Binding(get: { mode.settings[kind] }, set: { value in mode.update { $0[kind] = value } }))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Also guard")
                    TextEditor(text: $patterns)
                        .font(.body.monospaced())
                        .focused($typing)
                        .onAppear { patterns = mode.settings.patterns }
                        .onDisappear(perform: savePatterns)
                        .onChange(of: typing) { _, now in if !now { savePatterns() } }
                        .task(id: patterns) {
                            guard patterns != mode.settings.patterns, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
                            savePatterns()
                        }
                        .frame(height: 58)
                        .accessibilityLabel("Also guard")
                    if let unused = mode.settings.unusedPattern {
                        Text("Not used, too long or past line \(MadMax.patternLimit): \(String(unused.prefix(60)))").font(.callout).foregroundStyle(.orange)
                    } else {
                        Text("One per line, such as terraform destroy or npm publish *").font(.callout).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Recent") {
                    Button("Show Recent") { showingLog = true }
                        .popover(isPresented: $showingLog, arrowEdge: .trailing) { MadMaxRecent(entries: mode.log.entries) }
                }
            }
        }
        .settingsAnimation(value: mode.settings.on)
    }

    private func savePatterns() { mode.update { $0.patterns = patterns } }
}

/// What Mad Max accepted and blocked since Side A opened.
private struct MadMaxRecent: View {
    let entries: [MadMaxLog.Entry]

    var body: some View {
        if entries.isEmpty {
            Text("Nothing yet").foregroundStyle(.secondary).padding(16)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(entries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: entry.blocked == nil ? "checkmark.circle" : "hand.raised.fill")
                                .foregroundStyle(entry.blocked == nil ? Color.secondary : Color.orange)
                                .accessibilityLabel(entry.blocked == nil ? "Accepted" : "Blocked")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.text).font(.system(size: 12).monospaced()).lineLimit(2).textSelection(.enabled)
                                Text([entry.session, entry.blocked, entry.at.formatted(date: .omitted, time: .shortened)].compactMap(\.self).joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 420, height: 300)
        }
    }
}
