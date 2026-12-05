import AppKit
import SwiftUI

/// The sidebar: a search field over the panes in their groups, each with a badge when something in it needs the
/// person. While there is a query, what matches takes the panes' place: panes by name first, then settings, the best
/// pane's first, each with its pane's icon. The highlighted one is the one shown beside it.
struct SettingsSidebar: View {
    @Bindable var store: AccountStore
    @Binding var query: String
    @Binding var picked: Int
    let selected: SettingsTab
    let pick: (SettingsTab) -> Void
    let focus: Int
    /// Shows a result while it's highlighted, the search still open.
    let show: (SettingsHit) -> Void
    /// Return on a result: shows it and ends the search.
    let open: (SettingsHit) -> Void

    /// A row of the one list: a pane, or the result at an index while searching.
    private enum Row: Hashable {
        case pane(SettingsTab)
        case hit(Int)
    }

    var body: some View {
        let found = SettingsHit.matching(query)
        let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let index = min(max(picked, 0), max(found.count - 1, 0))
        let highlighted = searching && !found.isEmpty ? found[index] : nil
        // One list for panes and results alike: a second list in its place would take the search field with it, and the
        // cursor too, at the first key typed.
        List(selection: Binding<Row?>(get: { searching ? highlighted.map { _ in .hit(index) } : .pane(selected) }, set: { row in
            switch row {
            case .pane(let tab): pick(tab)
            case .hit(let index): picked = index
            case nil: break
            }
        })) {
            if searching { results(found) } else { panes }
        }
        .accessibilityLabel(searching ? "Results" : "Settings")
        .safeAreaInset(edge: .top, spacing: 0) {
            SettingsSearchField(text: $query, focus: focus, move: { by in
                guard !found.isEmpty else { return }
                picked = min(max(picked + by, 0), found.count - 1)
            }, submit: {
                if let highlighted { open(highlighted) }
            })
            .frame(height: 28)
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .onChange(of: query) { picked = 0 }
        .onChange(of: highlighted) { _, result in if let result { show(result) } }
    }

    @ViewBuilder private var panes: some View {
        let issuesByTab = Dictionary(grouping: store.settingsIssues, by: \.tab)
        ForEach(Array(SettingsTab.groups.enumerated()), id: \.offset) { _, group in
            Section {
                ForEach(group, id: \.self) { tab in
                    let count = issuesByTab[tab]?.count ?? 0
                    HStack {
                        Label { Text(tab.title) } icon: { SettingsTile(tab: tab) }
                        Spacer(minLength: 4)
                        SettingsBadge(count: count, selected: tab == selected)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(count == 0 ? "" : count == 1 ? "Needs attention" : "\(count) need attention")
                    .tag(Row.pane(tab))
                }
            }
        }
    }

    @ViewBuilder private func results(_ found: [SettingsHit]) -> some View {
        if found.isEmpty { Text("No Results").foregroundStyle(.secondary) }
        ForEach(Array(found.enumerated()), id: \.element) { index, result in
            Button { open(result) } label: {
                Label {
                    Text(result.highlighted(query)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    SettingsTile(tab: result.tab)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .tag(Row.hit(index))
            .accessibilityLabel(result.spoken)
        }
    }
}

/// A search result: a pane, by its name, or one setting in a pane.
enum SettingsHit: Hashable {
    case pane(SettingsTab)
    case entry(SettingsEntry)

    var tab: SettingsTab {
        switch self {
        case .pane(let tab): tab
        case .entry(let entry): entry.tab
        }
    }

    /// Panes whose name matches every term, then the settings that match, grouped by pane, the best pane first. A
    /// setting named like a pane that matched (the Autopilot switch) is left to the pane.
    static func matching(_ query: String) -> [SettingsHit] {
        let terms = SettingsEntry.words(query)
        guard !terms.isEmpty else { return [] }
        let entries = SettingsEntry.matching(query)
        let exact = entries.contains { entry in terms.allSatisfy { entry.score($0, allowingTypos: false) != nil } }
        let panes = SettingsTab.allCases.filter { tab in
            let words = SettingsEntry.words(tab.title)
            return terms.allSatisfy { term in words.contains { SettingsEntry.quality(term, $0, allowingTypos: !exact) != nil } }
        }
        let names = Set(panes.map { $0.title.lowercased() })
        let hits = SettingsEntry.grouped(entries).flatMap(\.entries).filter { !names.contains($0.title.lowercased()) }
        return panes.map(SettingsHit.pane) + hits.map(SettingsHit.entry)
    }

    func highlighted(_ query: String) -> AttributedString {
        switch self {
        case .pane(let tab): SettingsEntry.highlighted(tab.title, query)
        case .entry(let entry): entry.highlighted(query)
        }
    }

    var spoken: String {
        switch self {
        case .pane(let tab): "\(tab.title) settings"
        case .entry(let entry): "\(entry.title), \(entry.tab.title)"
        }
    }
}

/// The red count on a pane that needs the person. On the selected row it turns white, the number cut out of it so
/// the selection shows through. Its slot is kept when there is none, so the label never moves as a count comes and goes.
struct SettingsBadge: View {
    let count: Int
    var selected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .trailing) {
            if count > 0 {
                let number = Text("\(count)")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(count)))
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                // Gradients, like the tiles: a sidebar draws a flat system colour behind text as vibrant, which washes it out.
                Group {
                    if selected {
                        ZStack {
                            Capsule().fill(Color.white.gradient)
                            number.foregroundStyle(.black).blendMode(.destinationOut)
                        }
                        .compositingGroup()
                        .fixedSize()
                    } else {
                        number.foregroundStyle(.white).background(Color.red.gradient, in: .capsule)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .frame(minWidth: 24, minHeight: 18, maxHeight: 18, alignment: .trailing)
        .padding(.horizontal, 4)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: count)
        .accessibilityHidden(true)
    }
}

extension SettingsEntry {
    /// Results by pane, the pane of the best result first, so Return opens the best one.
    static func grouped(_ results: [SettingsEntry]) -> [(tab: SettingsTab, entries: [SettingsEntry])] {
        var order: [SettingsTab] = []
        var byTab: [SettingsTab: [SettingsEntry]] = [:]
        for entry in results {
            if byTab[entry.tab] == nil { order.append(entry.tab) }
            byTab[entry.tab, default: []].append(entry)
        }
        return order.map { ($0, byTab[$0] ?? []) }
    }
}

/// AppKit's search field, for what SwiftUI's sidebar search can't do on macOS 14: take the cursor on ⌘F in a window
/// with no menu bar, and move through the results with the arrow keys while typing.
struct SettingsSearchField: NSViewRepresentable {
    @Binding var text: String
    /// Changes to put the cursor in the field.
    let focus: Int
    let move: (Int) -> Void
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.setAccessibilityLabel("Search settings")
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.focus != focus {
            context.coordinator.focus = focus
            field.window?.makeFirstResponder(field)
        }
    }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SettingsSearchField
        var focus: Int

        init(_ parent: SettingsSearchField) {
            self.parent = parent
            focus = parent.focus
        }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)):
                guard !parent.text.isEmpty else { return false }
                parent.text = ""
            default: return false
            }
            return true
        }
    }
}
