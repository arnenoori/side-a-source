import SideAProtocol
import SideARemoteShared
import SwiftUI

struct RequestPayload: View {
    let request: RemoteRequest
    /// The most lines the code shows in brief, past which it ends in "…" and fades; nil shows all of it.
    var lines: Int?
    /// Told whether all of it shows within `lines`.
    var whole: Binding<Bool>?
    /// Its text can be selected and copied. A card's can't, so there a command's flags and names keep whole on a line.
    var selectable = true
    @State private var heights = Heights()
    /// A line of its code, and one character of it, as laid out: how many characters a line holds.
    @State private var lineWidth: CGFloat = 0
    @State private var advance: CGFloat = 0

    private var perLine: Int? { advance > 0 && lineWidth > 0 ? max(1, Int((lineWidth + 0.5) / advance)) : nil }

    private struct Heights: Equatable {
        var shown: CGFloat = 0
        var full: CGFloat = 0
    }

    /// In brief, a patch names this many files at most.
    private static let briefFiles = 3

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            switch request.action {
            case .edit(let path, let removed, let added):
                file(path)
                block(Self.change(removed: removed, added: added))
            case .write(let path, let content):
                file(path)
                block(Self.change(removed: "", added: content))
            case .patch(let files, let text):
                ForEach(lines == nil ? files : Array(files.prefix(Self.briefFiles)), id: \.self) { file($0) }
                if lines != nil, files.count > Self.briefFiles {
                    Text("\(files.count - Self.briefFiles) more files").font(.footnote).foregroundStyle(.secondary)
                }
                block(Self.patch(text))
            default:
                if !said.isEmpty {
                    block(Self.styled(said, mark: "", unbroken: selectable ? nil : perLine ?? InlineCodeBreaks.longest))
                }
            }
            RequestNotes(request: request)
        }
        .privacySensitive()
        .onChange(of: allShows, initial: true) { _, shows in whole?.wrappedValue = shows }
    }

    /// `detail` ends in the notes, for a phone that doesn't know them. Here they stand apart from what runs.
    private var said: String { request.notes?.isEmpty == false ? request.action.detail : request.detail }

    /// The Mac cut it short, or `lines` does: either way, not all of it is on screen.
    private var cut: Bool { request.truncated || !allShows }

    private var allShows: Bool {
        guard lines != nil else { return true }
        if case .patch(let files, _) = request.action, files.count > Self.briefFiles { return false }
        return heights.full <= heights.shown + 0.5
    }

    private func file(_ path: String) -> some View {
        Text(Self.styled(path.abbreviatingHome, mark: ""))
            .font(.footnote.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }

    private func block(_ text: AttributedString) -> some View {
        // What the Mac cut ends in "…" as a line `lines` cuts does, so it never reads as the whole command.
        let shown = request.truncated ? text + AttributedString("…") : text
        return Text(shown)
            .font(.callout.monospaced())
            .lineLimit(lines)
            .modifier(Copyable(enabled: selectable))
            // Up to `lines`, whatever height a dock or a call offers: squeezed, it would cut sooner than it says.
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.shown = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { lineWidth = $0 }
            .background {
                // Measured off the text as drawn, which a type size read here can disagree with.
                if !selectable {
                    Text(String(repeating: "0", count: 10))
                        .font(.callout.monospaced())
                        .fixedSize()
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width / 10 } action: { advance = $0 }
                }
            }
            .background(alignment: .top) {
                if lines != nil {
                    Text(shown)
                        .font(.callout.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.full = $0 }
                }
            }
            // The text fades, not its box: the box keeps its padding and corners.
            .fadesOut(cut, to: 0.3)
            .padding(Space.s)
            // A fill, not a colour: it reads on the card, the sheet's glass and a call's dark screen alike.
            .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: Radius.block, style: .continuous))
            .accessibilityTextContentType(.sourceCode)
    }

    static func change(removed: String, added: String) -> AttributedString {
        var text = AttributedString()
        let lines = (removed.isEmpty ? [] : RequestText.lines(removed).map { ("-", $0) })
            + (added.isEmpty ? [] : RequestText.lines(added).map { ("+", $0) })
        for (index, (mark, line)) in lines.enumerated() {
            text += styled("\(mark) \(line)", mark: mark)
            if index < lines.count - 1 { text += AttributedString("\n") }
        }
        return text
    }

    static func patch(_ patch: String) -> AttributedString {
        var text = AttributedString()
        let lines = RequestText.lines(patch)
        for (index, line) in lines.enumerated() {
            let mark = line.hasPrefix("+++") || line.hasPrefix("---") ? "" : String(line.prefix(1))
            text += styled(line, mark: mark)
            if index < lines.count - 1 { text += AttributedString("\n") }
        }
        return text
    }

    /// A command's words kept whole on a line (`CommandBreaks`); one longer than `longest` breaks where the line ends.
    static func unbroken(_ text: String, longest: Int = InlineCodeBreaks.longest) -> String {
        CommandBreaks.unbroken(text, longest: longest)
    }

    /// `unbroken`: keep words whole on a line that holds this many characters (see `unbroken(_:longest:)`).
    static func styled(_ line: String, mark: String, unbroken: Int? = nil) -> AttributedString {
        var text = AttributedString()
        for segment in RequestText.segments(line) {
            // Joined after hidden characters are made visible, so its own joiners are never taken for hidden ones.
            var part = AttributedString(unbroken.map { Self.unbroken(segment.text, longest: $0) } ?? segment.text)
            switch mark {
            case "+":
                part.foregroundColor = .green
                part.backgroundColor = .green.opacity(0.12)
            case "-":
                part.foregroundColor = .red
                part.backgroundColor = .red.opacity(0.12)
            case "@":
                part.foregroundColor = .secondary
            default:
                break
            }
            if segment.escaped {
                part.foregroundColor = .orange
                part.backgroundColor = .orange.opacity(0.2)
            }
            text += part
        }
        return text
    }
}

/// What a request asks for besides what its card shows: every match in the file, commands a plan lets through.
struct RequestNotes: View {
    let request: RemoteRequest

    var body: some View {
        if let notes = request.notes, !notes.isEmpty {
            VStack(alignment: .leading, spacing: Space.xs) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    Label(RequestText.visible(note), systemImage: "info.circle")
                }
            }
            .font(.subheadline.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension RemoteRequest {
    var allowsFromRow: Bool { !isQuestion && allowGate != .biometric && fitsRow }

    func allowsOnCard(whole: Bool) -> Bool { whole && !truncated && plan == nil }

    /// Words sent with a deny steer the session, so in one that runs without asking they take Face ID, as a reply there does.
    var wordsTakeFaceID: Bool { denyWords != nil && denyWords != .unlock }

    /// All of it reads on a session's row (`rowTitle`), so a swipe there allows nothing it doesn't show.
    var fitsRow: Bool {
        if truncated || notes != nil || [headline, detail, reason ?? ""].contains(where: RequestText.hasEscapes) { return false }
        // Any line break: `\r\n` is one Character, so looking for "\n" misses it.
        return switch action {
        case .command(let text), .fetch(let text), .search(let text): text.count <= 36 && !text.contains(where: \.isNewline)
        case .read(let path): path.abbreviatingHome.count <= 48 && !path.contains(where: \.isNewline)
        default: false
        }
    }
}

/// Selectable as text, or not at all: a card's payload can't be pressed, and its words carry joiners a copy mustn't.
private struct Copyable: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}
