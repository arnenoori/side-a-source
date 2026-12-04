import SideASessionKit
import SideACore
import SideAProtocol
import SwiftUI

// The model, effort and permission mode, chosen from the same three chips wherever the Mac asks for them: New Session,
// Start There, Restart Fresh and a running session's header. A chip is a menu; what it picks is handed back at once.

/// A choice in a row of chips: what is chosen now, opening to the others.
struct OptionChip: View {
    let symbol: String?
    let text: String
    var menu = true
    /// Its change is on its way: a spinner stands where the chevron was.
    var busy = false
    /// Its menu can't open now. The chevron goes but keeps its room, as it does under the spinner: a session's chips
    /// keep one width while it works, or the chips after them would move every turn.
    var closed = false
    var tint: Color?
    /// Shows rather than chooses: secondary, as the facts beside the choices are.
    var quiet = false
    /// The agents it picks, each by its own mark, where the symbol would be. A pick changes the mark with its words, at
    /// once: a mark that eased in after them stood a moment beside the other agent's name.
    var agents: [AgentProvider] = []

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10.5)) }
            if let only = agents.first, agents.count == 1 {
                AgentMark(only, swaps: false).font(.system(size: 10.5))
            } else {
                ForEach(agents, id: \.self) { AgentMark($0, swaps: false).font(.system(size: 10.5)) }
            }
            Text(text).font(.system(size: 12)).lineLimit(1)
            if menu {
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold)).foregroundStyle(.tertiary)
                    .opacity(busy || closed ? 0 : 1)
                    .overlay { if busy { ProgressView().controlSize(.mini).frame(width: 9, height: 9) } }
            } else if busy {
                ProgressView().controlSize(.mini).frame(width: 9, height: 9)
            }
        }
        .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(quiet ? HierarchicalShapeStyle.secondary : .primary))
        .padding(.horizontal, 8).frame(height: 24)
        .background(Ink.field, in: Capsule())
        // A filled ring rather than a stroke: AppKit's own redraw of a view (cacheDisplay, as the render tests take)
        // draws a stroked capsule with a square sliver past each end. A fill comes out the same everywhere.
        .overlay(ChipRim().fill(Ink.line, style: FillStyle(eoFill: true)))
        .contentShape(Capsule())
    }
}

/// A chip's one-point edge: its capsule less the capsule a point inside it.
struct ChipRim: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Capsule().path(in: rect)
        path.addPath(Capsule().path(in: rect.insetBy(dx: 1, dy: 1)))
        return path
    }
}

/// A choice that can't change now: shown, not offered. Not a disabled menu, which shows no tooltip: the reason is on
/// hover and is VoiceOver's hint.
struct LockedChip: View {
    let name: String
    var symbol: String?
    let text: String
    let reason: String
    var tint: Color?
    /// A menu that opens again later (once the agent is idle): its chip keeps its size and dims as a disabled one
    /// does. Otherwise a quiet fact, without a chevron.
    var menu = false

    var body: some View {
        Group {
            if menu {
                // Half, as a plain button draws itself disabled, so it matches the chips waiting beside a change.
                OptionChip(symbol: symbol, text: text, closed: true, tint: tint).opacity(0.5)
            } else {
                OptionChip(symbol: symbol, text: text, menu: false, tint: tint, quiet: true)
            }
        }
        .help(reason)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(text)
        .accessibilityHint(reason)
    }
}

/// An on/off chip, with a checkbox so on and off differ by more than colour and neither reads as a locked menu.
struct ToggleChip: View {
    let text: String
    @Binding var isOn: Bool
    var help: String
    /// Why it can't be switched now; nil when it can.
    var locked: String?

    var body: some View {
        let symbol = isOn ? "checkmark.square.fill" : "square"
        if let locked {
            LockedChip(name: text, symbol: symbol, text: text, reason: locked)
                .accessibilityValue(isOn ? "On" : "Off")
        } else {
            Toggle(isOn: $isOn) { OptionChip(symbol: symbol, text: text, menu: false) }
                .toggleStyle(.button).buttonStyle(.plain)
                .help(help)
        }
    }
}

/// Chips in a row that wraps onto the next line rather than squeezing a chip's words.
struct ChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(proposal.width ?? .infinity, subviews)
        let height = lines.map(\.height).reduce(0, +) + spacing * CGFloat(max(lines.count - 1, 0))
        return CGSize(width: proposal.width ?? lines.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(bounds.width, subviews) {
            var x = bounds.minX
            for index in line.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (line.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += line.height + spacing
        }
    }

    private struct Line {
        var items: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func lines(_ width: CGFloat, _ subviews: Subviews) -> [Line] {
        var lines = [Line()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            // An empty view (a chip with nothing to show) takes no room and no gap.
            guard size.width > 0 else { continue }
            let last = lines[lines.count - 1]
            if !last.items.isEmpty, last.width + spacing + size.width > width { lines.append(Line()) }
            let gap = lines[lines.count - 1].items.isEmpty ? 0 : spacing
            lines[lines.count - 1].items.append(index)
            lines[lines.count - 1].width += gap + size.width
            lines[lines.count - 1].height = max(lines[lines.count - 1].height, size.height)
        }
        return lines
    }
}

extension View {
    /// A chip's menu, drawn by SwiftUI: a borderless pop-up button keeps only the label's icon and text, so the capsule
    /// and the spinner would be lost. It is one control to the keyboard (Tab, then Space) and to VoiceOver.
    func chipMenu(_ name: String, value: String, help: String, disabled: Bool = false) -> some View {
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .disabled(disabled)
            .help(help)
            .accessibilityLabel(name)
            .accessibilityValue(value)
    }
}

/// Menu items with the chosen one checked. Toggles, not a Picker: a choice the list doesn't hold (a mode this build
/// doesn't offer) checks nothing instead of leaving a picker with no matching tag.
struct ChoiceItems<Value: Hashable>: View {
    let choices: [Value]
    let selected: Value?
    let title: (Value) -> String
    var tint: Color?
    let pick: (Value) -> Void

    var body: some View {
        ForEach(choices, id: \.self) { choice in
            Toggle(isOn: Binding(get: { choice == selected }, set: { if $0 { pick(choice) } })) {
                // Only a tint is set: a plain item keeps the menu's own colour, which turns white when highlighted.
                if let tint {
                    Text(title(choice)).foregroundStyle(tint)
                } else {
                    Text(title(choice))
                }
            }
        }
    }
}

/// How a running session's chip stands while a change is on its way: the chip whose change it is keeps its full
/// colour and shows a spinner, its menu offering nothing; the others wait, dimmed.
struct ChipState {
    var note: String?
    var locked: String?
    var waiting = false
    var busy = false

    func value(_ title: String) -> String { [title, busy ? "changing" : nil, note].compactMap { $0 }.joined(separator: ", ") }
    func help(_ title: String, _ help: String) -> String { busy ? "Changing…" : note.map { "\(title) \($0)" } ?? help }
    var disabled: Bool { waiting && !busy }
}

/// The model chip.
struct ModelMenu: View {
    let models: [ModelOption]
    /// The model's id; empty for the one `standard` names.
    let selection: String
    /// The choice that sends no model, offered first, as the menu and the chip say it; nil where there is none.
    var standard: (item: String, chip: String)? = ("Default", "Default model")
    var help = "Model"
    var state = ChipState()
    let pick: (String) -> Void

    var title: String {
        if let model = models.first(where: { $0.id == selection }) { return model.title }
        return selection.isEmpty ? standard?.chip ?? "Model" : ModelName.short(selection)
    }

    var body: some View {
        if let locked = state.locked {
            LockedChip(name: "Model", text: title, reason: locked, menu: true)
        } else {
            Menu {
                Group {
                    if let standard { ChoiceItems(choices: [""], selected: selection, title: { _ in standard.item }, pick: pick) }
                    ChoiceItems(choices: models.map(\.id), selected: selection, title: { id in models.first { $0.id == id }?.title ?? id }, pick: pick)
                }
                .disabled(state.busy)
            } label: {
                OptionChip(symbol: nil, text: title, busy: state.busy)
            }
            .chipMenu("Model", value: state.value(title), help: state.help(title, help), disabled: state.disabled)
        }
    }
}

/// The effort chip: the levels the chosen model takes.
struct EffortMenu: View {
    let efforts: [Effort]
    /// The level chosen; nil for the choice `standard` names, or for a level that isn't known.
    let selection: Effort?
    /// A choice that sends no level of its own, offered first, and the level it stands for: Restart's "Same effort".
    var standard: (item: String, chip: String)?
    var standardLevel: Effort?
    var help = "Effort"
    var state = ChipState()
    /// Nil for the `standard` choice.
    let pick: (Effort?) -> Void

    var title: String {
        guard let selection else { return standard?.chip ?? "Effort" }
        return selection == .auto ? "Default effort" : selection.title
    }

    var body: some View {
        let symbol = Self.symbol(selection ?? standardLevel)
        if let locked = state.locked {
            LockedChip(name: "Effort", symbol: symbol, text: title, reason: locked, menu: true)
        } else {
            Menu {
                Group {
                    if let standard {
                        Toggle(standard.item, isOn: Binding(get: { selection == nil }, set: { if $0 { pick(nil) } }))
                    }
                    ChoiceItems(choices: efforts, selected: selection, title: { $0 == .auto ? "Default" : $0.title }, pick: pick)
                }
                .disabled(state.busy)
            } label: {
                OptionChip(symbol: symbol, text: title, busy: state.busy)
            }
            .chipMenu("Effort", value: state.value(title), help: state.help(title, help), disabled: state.disabled)
        }
    }

    static func symbol(_ effort: Effort?) -> String {
        switch effort {
        case .none?, .minimal?: "gauge.with.dots.needle.0percent"
        case .low?: "gauge.with.dots.needle.33percent"
        case .high?: "gauge.with.dots.needle.67percent"
        case .xhigh?, .max?, .ultra?: "gauge.with.dots.needle.100percent"
        default: "gauge.with.dots.needle.50percent"
        }
    }
}

/// The permission mode chip. Bypass sits apart, in red. On a running session a mode that lifts the agent's checks is
/// asked about at the chip; New Session asks once, at Start, when it takes effect.
struct ModeMenu: View {
    let modes: [PermissionMode]
    let selection: PermissionMode?
    let agent: AgentProvider
    var help = "Permission mode"
    var state = ChipState()
    var confirms = true
    let pick: (PermissionMode) -> Void
    @State private var asking: PermissionMode?

    var title: String {
        guard let selection else { return "Mode" }
        switch selection {
        case .default: return "Ask"
        // Red and marked, one word is enough on the chip, which has to fit a narrow header; the menu says it in full.
        case .bypassPermissions: return "Bypass"
        default: return selection.title
        }
    }

    var body: some View {
        let symbol = selection?.raises == true ? "exclamationmark.shield" : "shield"
        let tint: Color? = selection == .bypassPermissions ? .red : nil
        if let locked = state.locked {
            LockedChip(name: "Permission mode", symbol: symbol, text: title, reason: locked, tint: tint, menu: true)
        } else {
            Menu {
                ModeItems(modes: modes, selection: selection) { mode in
                    if confirms, mode.raises { asking = mode } else { pick(mode) }
                }
                .disabled(state.busy)
            } label: {
                OptionChip(symbol: symbol, text: title, busy: state.busy, tint: tint)
            }
            .chipMenu("Permission mode", value: state.value(selection?.title ?? title), help: state.help(title, help), disabled: state.disabled)
            .raiseConfirmation($asking, agent: agent, pick: pick)
        }
    }
}

/// The mode menu's items: Bypass in a section of its own and red, as it lets the agent run anything without asking.
struct ModeItems: View {
    let modes: [PermissionMode]
    let selection: PermissionMode?
    let choose: (PermissionMode) -> Void

    var body: some View {
        ChoiceItems(choices: modes.filter { $0 != .bypassPermissions }, selected: selection, title: Self.item, pick: pick)
        if modes.contains(.bypassPermissions) {
            // One divider, not a Section each: SwiftUI closes and opens every section with a separator of its own.
            Divider()
            ChoiceItems(choices: [PermissionMode.bypassPermissions], selected: selection, title: Self.item, tint: .red, pick: pick)
        }
    }

    static func item(_ mode: PermissionMode) -> String { mode == .default ? "Ask before acting" : mode.title }

    private func pick(_ mode: PermissionMode) { if mode != selection { choose(mode) } }
}

extension View {
    /// "Switch to Auto?" before a mode that lifts the checks is handed back, saying who will do what. The button is
    /// destructive, so Return doesn't press it: only the Cancel the dialog adds has a key, Esc.
    func raiseConfirmation(_ asking: Binding<PermissionMode?>, agent: AgentProvider, pick: @escaping (PermissionMode) -> Void) -> some View {
        confirmationDialog("Switch to \(asking.wrappedValue?.title ?? "")?", isPresented: Binding(get: { asking.wrappedValue != nil }, set: { if !$0 { asking.wrappedValue = nil } }),
                           presenting: asking.wrappedValue) { mode in
            Button("Switch", role: .destructive) { pick(mode) }
        } message: { mode in
            Text(mode.warning(agent))
        }
    }
}

extension PermissionMode {
    /// What this mode lets the agent do unasked, said before it is switched on: who acts, and how far.
    func warning(_ agent: AgentProvider, in folder: String? = nil) -> String {
        let name = agent.title, place = folder.map { " in \($0)" } ?? ""
        return switch self {
        case .auto: "\(name) will edit files and run commands\(place) without asking, unless its safety check flags one."
        case .bypassPermissions: "\(name) will edit files and run any command\(place) without asking."
        case .never: "\(name) will run commands\(place) without asking for approval."
        case .dangerFullAccess: "\(name) will run commands\(place) with full access to this Mac, outside its sandbox."
        default: "\(name) will act\(place) without asking first."
        }
    }
}
