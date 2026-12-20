import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// One computer in the panel: what it is, how it's connected and what it's busy with, and the fix when it's out of
/// reach. Expanded (the one shown, or the only one) it also has its memory, its battery and Keep Awake. A tap on a
/// collapsed card shows that computer alone; ⓘ opens everything else about it.
struct MacCard: View {
    let selectable: Bool
    let selected: Bool
    let expanded: Bool
    var mixedOS = false
    let select: () -> Void
    let details: () -> Void
    var customize: () -> Void = {}
    var testConnection: () -> Void = {}
    @Environment(AppModel.self) private var model
    @Environment(AppRoot.self) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keepAwakeError: String?
    @State private var keepAwakeTaps = 0
    @State private var confirmsUnpair = false
    @State private var renaming = false
    @State private var renameText = ""
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .headline) private var tile: CGFloat = MacTile.side
    @State private var now = Date.now

    private var status: MacCardStatus { MacCardStatus(model, now: now) }

    private var live: Bool { model.mac.shown == .live }
    private var canUnpair: Bool { model.link != nil || (model.isDemo && !root.reviewing) }
    /// At the accessibility sizes the tile sits over the words, which take the card's whole width.
    private var stacked: Bool { typeSize.isAccessibilitySize }
    /// Where the text column starts, so rows under the header line up with the name.
    private var column: CGFloat { stacked ? Space.m : Space.m + tile + Space.s }

    var body: some View {
        let status = status
        VStack(alignment: .leading, spacing: 0) {
            // At the accessibility sizes ⓘ sits beside the tile, over the words, which take the card's whole width.
            HStack(alignment: .top, spacing: 0) {
                header(status)
                if !stacked { info }
            }
            .overlay(alignment: .topTrailing) { if stacked { info } }
            if status.button != nil || status.offersUnpair {
                HStack(spacing: Space.s) {
                    if let fix = status.button { MacFixButton(fix: fix) }
                    if status.offersUnpair {
                        Button("Unpair…", role: .destructive) { confirmsUnpair = true }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .fixedSize()
                            .hitArea(vertical: 6)
                    }
                }
                .padding(.leading, column)
                .padding(.bottom, Space.m)
                .padding(.top, -Space.xxs)
            }
            if live && expanded { rows }
        }
        .macCard(selected: selected)
        .contextMenu {
            Button("Rename…", systemImage: "pencil") {
                renameText = model.mac.name
                renaming = true
            }
            Button("Label & Color…", systemImage: "tag", action: customize)
            Button("Test Connection", systemImage: "antenna.radiowaves.left.and.right", action: testConnection)
            if canUnpair {
                Divider()
                Button("Unpair…", systemImage: "trash", role: .destructive) { confirmsUnpair = true }
            }
        }
        .modifier(ConnectionClock(state: model.mac.shown, tried: model.mac.lastTriedAt, now: $now))
        .sensoryFeedback(.selection, trigger: keepAwakeTaps)
        .alert("Rename \(model.mac.reportedName)", isPresented: $renaming) {
            TextField(model.mac.reportedName, text: $renameText)
            Button("Save") { applyRename(renameText) }
            if model.mac.isNicknamed {
                Button("Use Reported Name") { applyRename(nil) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Unpair \(model.mac.name)?", isPresented: $confirmsUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) {
                let macID = model.macID
                withAnimation(Motion.smooth(reduceMotion)) { root.forget(macID) }
            }
        } message: {
            Text("You'll need to pair again to use it.")
        }
    }

    private func applyRename(_ next: String?) {
        let before = model.mac.name
        model.mac.rename(next, macID: model.macID, persist: !model.isDemo)
        if model.mac.name != before { WidgetPublisher.shared.refresh() }
    }

    private var info: some View {
        Button("More Info", systemImage: "info.circle", action: details)
            .labelStyle(.iconOnly)
            .font(.title3)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .buttonStyle(.borderless)
            .padding(.top, Space.xs)
            .padding(.trailing, Space.xxs)
            .accessibilityLabel("\(model.mac.name) Details")
    }

    @ViewBuilder private func header(_ status: MacCardStatus) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.s))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Space.s))
        let identity = MacCardStatus.identitySubtitle(for: model.mac, mixedOS: mixedOS)
        let content = layout {
            MacTile(symbol: model.mac.symbol, tone: status.tone, selected: selected, tint: model.mac.tagColor?.color)
            VStack(alignment: .leading, spacing: 3) {
                if stacked {
                    Text(model.mac.name)
                        .font(.headline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if let label = model.mac.tagLabel {
                        MacTagBadge(label: label, color: model.mac.tagColor)
                    } else if selected, let color = model.mac.tagColor {
                        MacColorDot(color: color)
                    }
                } else {
                    HStack(spacing: Space.xs) {
                        Text(model.mac.name)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                        if let label = model.mac.tagLabel {
                            MacTagBadge(label: label, color: model.mac.tagColor)
                        } else if selected, let color = model.mac.tagColor {
                            MacColorDot(color: color)
                        }
                    }
                    .padding(.bottom, identity == nil ? 1 : 0)
                }
                if let identity {
                    Text(identity)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.bottom, 1)
                }
                MacStatusLines(status: status)
                if live { MacActivityLine(activity: MacActivity(model)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, Space.m)
        .padding(.trailing, stacked ? Space.m : 0)
        .padding(.vertical, Space.m)
        .contentShape(.rect)
        if selectable {
            Button(action: select) { content }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken(status))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint(selected ? "" : "Shows \(model.mac.kind.isMac ? "this Mac" : model.mac.name) alone")
                .accessibilityActions { cardAccessibilityActions }
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken(status))
                .accessibilityActions { cardAccessibilityActions }
        }
    }

    @ViewBuilder private var cardAccessibilityActions: some View {
        Button("Rename") {
            renameText = model.mac.name
            renaming = true
        }
        Button("Label & Color", action: customize)
        Button("Test Connection", action: testConnection)
        if canUnpair {
            Button("Unpair", role: .destructive) { confirmsUnpair = true }
        }
    }

    private func spoken(_ status: MacCardStatus) -> String {
        let identity = MacCardStatus.identitySubtitle(for: model.mac, mixedOS: mixedOS) ?? ""
        return [model.mac.name, model.mac.tagLabel ?? "", identity, status.spoken, live ? MacActivity(model).spoken : ""]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    // MARK: Rows the expanded card has while live

    @ViewBuilder private var rows: some View {
        if let vitals = MacVitals(model.mac) {
            CardDivider(leading: column)
            MemoryRows(vitals: vitals)
        }
        if model.tools.can(.mac), model.mac.keepAwake != nil {
            CardDivider(leading: column)
            KeepAwakeRow(error: keepAwakeError, isOn: keepAwake)
                .padding(.vertical, Space.xs)
        }
    }

    private var keepAwake: Binding<Bool> {
        Binding { model.mac.keepAwake ?? false } set: { on in
            keepAwakeError = nil
            keepAwakeTaps += 1
            KeepAwake.set(on, on: model) { keepAwakeError = $0 }
        }
    }
}

/// Keep Awake's switch, in a card or on the computer's page.
struct KeepAwakeRow: View {
    let error: String?
    let isOn: Binding<Bool>

    var body: some View {
        CardRow(symbol: "cup.and.saucer", alignment: .center) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Toggle("Keep Awake", isOn: isOn)
                    .accessibilityLabel("Keep Awake While Agents Work")
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
        }
    }
}

/// Keep Awake from the phone: the switch moves at once, and goes back with the reason if the computer refuses.
enum KeepAwake {
    static func set(_ on: Bool, on model: AppModel, failed: @escaping (String) -> Void) {
        let mac = model.mac, tools = model.tools
        mac.keepAwake = on
        guard !model.isDemo else { return }
        Task {
            do {
                mac.keepAwake = try await tools.setKeepAwake(on).keepAwake
            } catch {
                mac.keepAwake = !on
                failed(MacTools.message(error))
            }
        }
    }
}

/// The capsule's fix for the state the card shows, doing what the capsule's button does.
struct MacFixButton: View {
    let fix: ConnectionNotice.Action
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var pairingAgain = false

    var body: some View {
        Button(fix.title, action: perform)
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .fixedSize()
            // Drawn at the regular size; it answers a touch a little past its edge.
            .hitArea(vertical: 6)
            .disabled(fix == .tryAgain && model.link == nil && !model.isDemo)
            .pairAgain($pairingAgain, mac: model.mac.name)
    }

    private func perform() {
        MacFixEffect(fix).run(on: model, open: { openURL($0) }) { pairingAgain = true }
    }
}

/// "3 working · 1 needs you · 2 ready", with what needs the person in amber. Each part stays whole when the line wraps.
struct MacActivityLine: View {
    let activity: MacActivity

    var body: some View {
        if !activity.isEmpty {
            Text(formatted)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(activity.spoken)
        }
    }

    private var formatted: AttributedString {
        var out = AttributedString()
        let pieces: [(String, Bool)] = [
            activity.workingText.map { ($0, false) },
            activity.needsYouText.map { ($0, true) },
            activity.readyText.map { ($0, false) },
            activity.idleText.map { ($0, false) }
        ].compactMap { $0 }
        for (index, piece) in pieces.enumerated() {
            if index > 0 { out.append(AttributedString(" · ")) }
            var part = AttributedString(Self.whole(piece.0))
            if piece.1 {
                part.foregroundColor = Color.amberText
                part.font = .subheadline.weight(.semibold)
            }
            out.append(part)
        }
        return out
    }

    private static func whole(_ part: String) -> String { part.replacingOccurrences(of: " ", with: "\u{00A0}") }
}

/// The state under a computer's name: a dot, a spinner or a symbol and a few words, then what helps and when it was
/// last seen. On its way back the capsule's arrows turn here too.
struct MacStatusLines: View {
    let status: MacCardStatus
    var alignment = HorizontalAlignment.leading

    var body: some View {
        VStack(alignment: alignment, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let symbol = status.symbol, status.trying || status.tone != .waiting {
                    ConnectionGlyph(symbol: symbol, trying: status.trying, tint: tint).font(.footnote.weight(.semibold))
                } else if status.tone == .waiting {
                    ProgressView().controlSize(.mini)
                } else {
                    StatusDot(live: status.tone == .live || status.tone == .attention)
                }
                Text(status.title)
                    .font(.subheadline.weight(plain ? .regular : .semibold))
                    .foregroundStyle(plain ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let hint = status.hint {
                Text(hint)
                    .font(.subheadline)
                    .foregroundStyle(status.tone == .attention ? AnyShapeStyle(Color.amberText) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let seen = status.seen {
                Text(seen).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A state that needs nothing from the person reads quietly.
    private var plain: Bool { [.live, .waiting].contains(status.tone) || status.symbol == nil }

    private var tint: ConnectionNotice.Tint {
        switch status.tone {
        case .broken: .broken
        case .attention: .attention
        default: .quiet
        }
    }
}

/// The connection's dot, drawn as a symbol in the line's own font so it grows with the text and sits on the middle of
/// the first line rather than its baseline.
private struct StatusDot: View {
    let live: Bool

    var body: some View {
        Image(systemName: live ? "circle.fill" : "circle")
            .font(.subheadline.weight(.bold))
            .imageScale(.small)
            .scaleEffect(0.6)
            .foregroundStyle(live ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
            .accessibilityHidden(true)
    }
}

/// Memory as a gauge on one row with what it holds, tinted only when the computer says it's under pressure, and the
/// battery under it while a laptop runs on it.
private struct MemoryRows: View {
    let vitals: MacVitals
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            CardRow(symbol: "memorychip") {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    if typeSize.isAccessibilitySize {
                        Text("Memory")
                        value
                        MemoryBar(fraction: vitals.fraction, tint: tint)
                    } else {
                        // Where the bar doesn't fit between the words (an SE at the larger sizes) it goes under them,
                        // rather than the row breaking "Memory" across two lines.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Space.s) {
                                Text("Memory").fixedSize()
                                MemoryBar(fraction: vitals.fraction, tint: tint)
                                value
                            }
                            VStack(alignment: .leading, spacing: Space.xs) {
                                HStack(spacing: Space.s) {
                                    Text("Memory").fixedSize()
                                    Spacer(minLength: 0)
                                    value
                                }
                                MemoryBar(fraction: vitals.fraction, tint: tint)
                            }
                        }
                    }
                    if let pressure = vitals.pressureText {
                        Text(pressure).font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                    }
                }
            }
            if let power = vitals.power {
                CardRow(symbol: vitals.powerSymbol ?? "battery.100percent") {
                    Text(power).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, Space.s)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["Memory", "\(vitals.memory) used", vitals.pressureText, vitals.power].compactMap { $0 }.joined(separator: ", "))
    }

    private var value: some View {
        Text(vitals.memory)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
    }

    /// Grey unless the computer reports pressure: the accent is the selection's colour, and green the connection's.
    private var tint: Color {
        switch vitals.pressure {
        case .critical: .red
        case .warning: .amberText
        default: Color(.systemGray)
        }
    }
}

/// A line of the card under its header: a glyph in the tile's column, then the row, level with the name above.
struct CardRow<Content: View>: View {
    let symbol: String
    var alignment = VerticalAlignment.firstTextBaseline
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .headline) private var tile: CGFloat = MacTile.side

    var body: some View {
        HStack(alignment: alignment, spacing: Space.s) {
            // At the accessibility sizes the words get the glyph's column.
            if !typeSize.isAccessibilitySize {
                Image(systemName: symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: tile)
                    .accessibilityHidden(true)
            }
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Space.m)
    }
}

private struct MemoryBar: View {
    let fraction: Double
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Capsule()
            .fill(Color(.systemFill))
            .frame(height: 6)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule().fill(tint).frame(width: max(6, proxy.size.width * fraction))
                }
            }
            .frame(minWidth: 40)
            .animation(Motion.smooth(reduceMotion), value: fraction)
    }
}

/// The computer's glyph on a rounded tile, filled with the accent while it's the one shown, and softly tinted with its
/// tag colour otherwise. Connected or not is the dot's to say, so the accent only ever means "chosen".
struct MacTile: View {
    static let side: CGFloat = 44
    let symbol: String
    let tone: MacCardStatus.Tone
    let selected: Bool
    var tint: Color?
    private let base: CGFloat
    @ScaledMetric private var side: CGFloat

    init(symbol: String, tone: MacCardStatus.Tone, selected: Bool, side: CGFloat = Self.side, tint: Color? = nil) {
        self.symbol = symbol; self.tone = tone; self.selected = selected; self.tint = tint; base = side
        _side = ScaledMetric(wrappedValue: side, relativeTo: .headline)
    }

    var body: some View {
        // It grows with the text, to a point: past it the tile only takes room the words need.
        let side = min(side, base * 1.6)
        RoundedRectangle(cornerRadius: side * 0.28, style: .continuous)
            .fill(fill)
            .frame(width: side, height: side)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: side * 0.42, weight: .medium))
                    .foregroundStyle(glyph)
            }
            .accessibilityHidden(true)
    }

    private var active: Bool { tone == .live || tone == .attention }

    private var fill: AnyShapeStyle {
        if selected { return AnyShapeStyle(Color.accentColor) }
        if let tint { return AnyShapeStyle(tint.opacity(active ? 0.15 : 0.08)) }
        return AnyShapeStyle(Color(.tertiarySystemFill))
    }

    private var glyph: AnyShapeStyle {
        if selected { return AnyShapeStyle(.white) }
        if let tint { return AnyShapeStyle(active ? tint : tint.opacity(0.6)) }
        return active ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
    }
}

private struct CardDivider: View {
    let leading: CGFloat

    var body: some View {
        Rectangle()
            .fill(Color(.separator))
            .frame(height: 1 / 3)
            .padding(.leading, leading)
    }
}

extension View {
    /// A card in the panel: the grouped ground's raised colour, and the accent's ring while it's the one shown.
    func macCard(selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: MacCardShape.radius, style: .continuous)
        return background(Color(.secondarySystemGroupedBackground), in: shape)
            .overlay { if selected { shape.strokeBorder(Color.accentColor, lineWidth: 2) } }
            .contentShape(shape)
    }
}

enum MacCardShape {
    static let radius: CGFloat = 24
}
