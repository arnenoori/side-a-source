import AppKit
import Foundation
import os
import SideACore
import SideAProtocol
import SideASessionKit
import SwiftUI

/// The Mac has no record yet of a request it answered or a message on its way out, so the shared layout is given
/// these, which are never built. They become real when the Mac's composer shows what it sent.
struct MacAnswer: Hashable, Identifiable { let id: String }
struct MacSent: OutgoingTurn {
    let id: String
    let at: Date
    let isPendingNote: Bool
}

typealias MacLayout = TranscriptLayout<MacAnswer, MacSent>
typealias MacItem = TranscriptItem<MacAnswer, MacSent>

/// A conversation as the phone reads it (steps with their status, output and diffs; thinking), held for the Mac's
/// window. Read through the same bridge call the phone's pages come from, in process.
struct WireWindow: Sendable {
    var messages: [TranscriptMessage]
    /// The user's and the agent's words, laid out for the Mac's message view, by seq.
    var prepared: [Int: SessionMessage]
    /// Where the page before this one ends; nil at the start of the conversation.
    var before: Cursor?
    var generation: String
    private(set) var revision = 0
    var after: Cursor
    private(set) var layout: WireRows
    private(set) var starts: Set<Int> = []
    private(set) var lastByUUID: [String: Int] = [:]

    static let page = 200

    init(_ page: TranscriptPage) {
        messages = page.messages
        prepared = Self.prepare(page.messages)
        before = page.before
        generation = page.generation
        after = page.after
        layout = WireRows(page.messages)
        indexMessages()
    }

    /// An earlier page joins the front. One from another generation (the transcript was rebuilt meanwhile) is left out:
    /// the next load brings a whole window of the new one.
    @discardableResult
    mutating func prepend(_ page: TranscriptPage) -> Bool {
        guard !page.reset, page.generation == generation else { return false }
        let have = Set(messages.map(\.seq))
        let new = page.messages.filter { !have.contains($0.seq) }
        messages = new + messages
        prepared.merge(Self.prepare(new)) { old, _ in old }
        before = page.before
        rebuildLayout()
        return true
    }

    /// Deltas carry both new rows and revisions to rows already shown; untouched Markdown stays prepared.
    @discardableResult
    mutating func append(_ page: TranscriptPage) -> Bool {
        guard !page.reset, page.generation == generation else { return false }
        let changes = page.replaced + page.messages
        var bySeq = Dictionary(messages.map { ($0.seq, $0) }, uniquingKeysWith: { _, new in new })
        let changed = changes.filter { bySeq[$0.seq] != $0 }
        for message in changed { bySeq[message.seq] = message; prepared[message.seq] = nil }
        messages = bySeq.values.sorted { $0.seq < $1.seq }
        prepared.merge(Self.prepare(changed)) { _, new in new }
        after = page.after
        revision += 1
        if !changed.isEmpty { rebuildLayout() }
        return true
    }

    private mutating func rebuildLayout() {
        revision += 1
        layout = WireRows(messages)
        indexMessages()
    }

    private mutating func indexMessages() {
        starts = []
        lastByUUID = [:]
        var previous: TranscriptRole?
        for message in messages {
            lastByUUID[message.uuid] = message.seq
            if message.role == .assistant, previous != .assistant { starts.insert(message.seq) }
            if message.role == .user || message.role == .assistant { previous = message.role }
        }
    }

    static func prepare(_ messages: [TranscriptMessage]) -> [Int: SessionMessage] {
        var prepared: [Int: SessionMessage] = [:]
        for message in messages {
            guard let role = classic(message.role) else { continue }
            let text = message.shownText ?? ""
            var segments: [MessageSegment] = []
            if role == "assistant" {
                segments = MessageText.segments(text).map { kind, text in
                    switch kind {
                    case .code: MessageSegment(kind: .code, text: AttributedString(text))
                    case .table: MessageSegment(kind: .table, rows: MessageText.table(text))
                    case .prose: MessageSegment(kind: .prose, text: MessageText.markdown(text))
                    }
                }
            }
            prepared[message.seq] = SessionMessage(role: role, text: text, tools: [], uuid: message.uuid, ts: message.at, inherited: message.inherited,
                                                   model: message.model, segments: segments, key: "w\(message.seq)")
        }
        return prepared
    }

    /// The Mac message view's name for a role it draws; nil for the ones the layout turns into steps.
    static func classic(_ role: TranscriptRole) -> String? {
        switch role {
        case .user: "user"
        case .assistant: "assistant"
        case .compact: "compact"
        case .error: "error"
        default: nil
        }
    }
}

extension SessionPrefs {
    /// The conversation drawn the old way, with each run of steps as one line of text.
    static let classicKey = "sessionsClassicTranscript"
}

extension SessionStore {
    nonisolated static let wireLog = Logger(subsystem: Perf.subsystem, category: "sessions")
}

extension SessionDesk {
    static let wireKept = 12

    /// The windows of the conversations opened most recently are kept, so going back to one paints at once.
    func keepWire(_ id: String) {
        wireOrder.removeAll { $0 == id }
        wireOrder.append(id)
        while wireOrder.count > Self.wireKept { wire[wireOrder.removeFirst()] = nil }
    }
}

/// A conversation with its steps in detail: each one a sentence with its state and how long it took, opening to its
/// output; edits as diffs; thinking; a finished turn's work folded behind "Worked for 4m".
struct WireConversation: View {
    let model: SessionStore
    let session: SessionInfo
    let window: WireWindow
    let working: Bool
    /// The conversations branched from this one, by the message each left at.
    var forks: [String: [SessionInfo]] = [:]
    var onResend: ((String) -> Void)?
    @State private var open: Set<String> = []

    var body: some View {
        let rows = working ? window.layout.working : window.layout.finished
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if window.before != nil {
                    Button { model.loadWireEarlier(session.id) } label: {
                        Divided(text: model.desk.wireLoading.contains(session.id) ? "Loading earlier messages…" : "Show earlier messages")
                    }
                    .buttonStyle(.plain)
                }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(row.items) { item in self.view(item) }
                    }
                }
                ForEach(model.desk.outgoing[session.id] ?? []) { sent in
                    MessageView(message: SessionMessage(role: "user", text: sent.text, tools: [], uuid: sent.id.uuidString, ts: nil, inherited: false, model: nil,
                                                        key: sent.id.uuidString), flashing: false)
                        .opacity(0.55)
                        .accessibilityLabel("Sending: \(sent.text)")
                }
                if working, let live = model.liveByID[session.id] {
                    WireLiveFooter(model: model, live: live)
                }
            }
            .frame(maxWidth: 700)
            .padding(.horizontal, 32).padding(.top, 24).padding(.bottom, 40)
            .frame(maxWidth: .infinity)
            .textSelection(.enabled)
        }
        .defaultScrollAnchor(.bottom)
    }

    private func toggle(_ id: String) { withAnimation(Ink.glide) { open.formSymmetricDifference([id]) } }

    private func view(_ item: MacItem) -> AnyView {
        switch item {
        case .separator(let date):
            return AnyView(Divided(text: Self.day(date)).padding(.vertical, 6))
        case .user(let message), .assistant(let message), .notice(let message):
            guard let prepared = window.prepared[message.seq] else { return AnyView(EmptyView()) }
            return AnyView(VStack(alignment: .leading, spacing: 8) {
                if case .assistant = item, window.starts.contains(message.seq) { AgentHeader(agent: session.provider).padding(.top, 4) }
                MessageView(message: prepared, flashing: false, onResend: onResend,
                            onRewind: model.canRewind(session, prepared) ? { model.rewind(session, at: prepared) } : nil)
                    .opacity(message.inherited ? 0.6 : 1)
                // A reply read as several messages shares one id: the branch hangs under the last of them.
                if let branched = forks[prepared.uuid], window.lastByUUID[message.uuid] == message.seq {
                    ForEach(branched) { fork in BranchMarker(text: "Branched into", name: fork.name) { model.open(fork.id) } }
                }
            })
        case .tool(let tool), .thinking(let tool), .subagent(let tool):
            return AnyView(WireStep(tool: tool, open: open.contains(item.id)) { toggle(item.id) })
        case .images(let tool):
            return AnyView(WireImageStrip(images: tool.images, model: model))
        case .file(let tool, let path, let bytes):
            return AnyView(WireFile(tool: tool, path: path, bytes: bytes))
        case .diff(_, let diff):
            return AnyView(WireDiff(diff: diff, whole: open.contains(item.id)) { toggle(item.id) })
        case .group(let group):
            let shown = open.contains(item.id) != group.running
            return AnyView(VStack(alignment: .leading, spacing: 6) {
                WireFoldHeader(title: group.title, working: group.running, open: shown) { toggle(item.id) }
                if shown {
                    ForEach(group.tools) { tool in
                        let id = "t-\(tool.id)"
                        WireStep(tool: tool, open: open.contains(id)) { toggle(id) }
                    }
                    .padding(.leading, 14)
                }
            })
        case .turn(let fold):
            // A live turn starts open and a finished one closed; a click flips whichever it is.
            let shown = open.contains(item.id) != fold.live
            let worked = fold.duration.flatMap { SessionFormat.duration($0) }.map { "Worked for \($0)" } ?? "Worked"
            return AnyView(VStack(alignment: .leading, spacing: 8) {
                WireFoldHeader(title: fold.live ? "Working" : worked, working: fold.live, open: shown) { toggle(item.id) }
                if shown {
                    VStack(alignment: .leading, spacing: 8) { ForEach(fold.items) { inner in self.view(inner) } }
                        .padding(.leading, 14)
                        .overlay(alignment: .leading) { Rectangle().fill(Ink.line).frame(width: 1) }
                }
            })
        case .turnEnd(let end):
            let line = [end.model, end.duration.flatMap { SessionFormat.duration($0) }].compactMap { $0 }.joined(separator: "  ·  ")
            return AnyView(Group { if !line.isEmpty { Text(line).font(.caption).foregroundStyle(.tertiary) } })
        case .earlier, .answered, .request, .question, .outgoing, .mail, .unloaded:
            return AnyView(EmptyView())
        }
    }

    static func day(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "Today, \(date.formatted(date: .omitted, time: .shortened))"
            : date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().hour().minute())
    }
}

/// The line a fold or a group of steps closes to.
struct WireFoldHeader: View {
    let title: String
    let working: Bool
    let open: Bool
    let toggle: () -> Void
    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                if working { WorkingMark() }
                Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }
}

/// One step: what it did, whether it worked and how long it took, opening to what it printed.
struct WireStep: View {
    let tool: TranscriptTool
    let open: Bool
    let toggle: () -> Void

    private var label: ToolLabel { ToolLabel(tool) }
    private var body_: String? { tool.output.flatMap { $0.isEmpty ? nil : $0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 7) {
                    glyph.frame(width: 14)
                    Text(label.verb).font(.callout).foregroundStyle(.secondary)
                    if let target = label.target {
                        Text(target).font(label.mono ? .system(.callout, design: .monospaced) : .callout).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if let duration = tool.duration, let text = SessionFormat.duration(duration) {
                        Text(text).font(.caption).monospacedDigit().foregroundStyle(.tertiary)
                    }
                    if body_ != nil {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(body_ == nil)
            .accessibilityLabel(label.accessibilityText)
            .accessibilityValue(state)
            if open, let text = body_ {
                ScrollView {
                    Text(text).font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .frame(maxHeight: 260)
                .background(Ink.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.leading, 21)
                if tool.outputTruncated { Text("The rest was left out.").font(.caption).foregroundStyle(.tertiary).padding(.leading, 21) }
            }
        }
    }

    private var state: String {
        switch tool.status {
        case .running: "Running"
        case .failed: "Failed"
        case .denied: "Denied"
        default: "Done"
        }
    }

    @ViewBuilder private var glyph: some View {
        switch tool.status {
        case .running: WorkingMark()
        case .failed: Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.red)
        case .denied: Image(systemName: "hand.raised.fill").font(.caption).foregroundStyle(.orange)
        default: Image(systemName: tool.name == TranscriptRules.thinkingTool ? "brain" : "checkmark").font(.caption).foregroundStyle(.tertiary)
        }
    }
}

/// A file the agent wrote whole.
struct WireFile: View {
    let tool: TranscriptTool
    let path: String
    let bytes: Int
    @State private var exists = false
    var body: some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } label: {
            HStack(spacing: 7) {
                Image(systemName: "doc.text").font(.caption).foregroundStyle(.secondary).frame(width: 14)
                Text(tool.status == .running ? "Writing" : "Wrote").font(.callout).foregroundStyle(.secondary)
                Text((path as NSString).lastPathComponent).font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)).font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show in Finder")
        .disabled(!exists)
        .task(id: path + " " + tool.status.rawValue) {
            let file = path
            let found = await Task.detached { FileManager.default.fileExists(atPath: file) }.value
            if !Task.isCancelled { exists = found }
        }
    }
}

/// An edit as the lines it took out and put in. Long ones show their start, as the phone's do.
struct WireDiff: View {
    let diff: FileDiff
    let whole: Bool
    let toggle: () -> Void

    static let preview = 40

    private var lines: [String] { diff.hunks.flatMap(\.lines) }

    var body: some View {
        let all = lines
        let shown = whole ? all : Array(all.prefix(Self.preview))
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text((diff.path as NSString).lastPathComponent).font(.system(.callout, design: .monospaced).weight(.medium)).lineLimit(1).truncationMode(.middle)
                if diff.additions > 0 { Text("+\(diff.additions)").font(.caption.monospacedDigit()).foregroundStyle(.green) }
                if diff.deletions > 0 { Text("−\(diff.deletions)").font(.caption.monospacedDigit()).foregroundStyle(.red) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .help(diff.path)
            Rectangle().fill(Ink.line).frame(height: 1)
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                        Text(line.isEmpty ? " " : line).font(.system(.caption, design: .monospaced))
                            .foregroundStyle(line.hasPrefix("\\") ? .tertiary : .primary)
                            .padding(.horizontal, 10).padding(.vertical, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(line.hasPrefix("+") ? Color.green.opacity(0.14) : line.hasPrefix("-") ? Color.red.opacity(0.14) : .clear)
                    }
                }
                .padding(.vertical, 4)
            }
            if all.count > Self.preview || diff.truncated {
                Rectangle().fill(Ink.line).frame(height: 1)
                HStack {
                    if all.count > Self.preview {
                        Button(whole ? "Show Less" : "Show All \(all.count.formatted()) Lines", action: toggle).buttonStyle(.plain).foregroundStyle(Color.accentColor)
                    }
                    if diff.truncated { Text("A very long change: the rest was left out.").foregroundStyle(.tertiary) }
                }
                .font(.caption).padding(.horizontal, 10).padding(.vertical, 6)
            }
        }
        .background(Ink.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Ink.line))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Changes to \((diff.path as NSString).lastPathComponent), \(diff.additions) added, \(diff.deletions) removed")
    }
}

/// The shared layout predates Sendable. These immutable rows contain only wire values and MacAnswer/MacSent values.
struct WireRows: @unchecked Sendable {
    let working: [TranscriptRow<MacAnswer, MacSent>]
    let finished: [TranscriptRow<MacAnswer, MacSent>]

    init(_ messages: [TranscriptMessage]) {
        working = MacLayout.rows(MacLayout.folded(MacLayout.items(messages: messages, earlier: 0, working: true), working: true, since: nil))
        finished = MacLayout.rows(MacLayout.folded(MacLayout.items(messages: messages, earlier: 0, working: false), working: false, since: nil))
    }
}

struct ClassicMarkers {
    var starts: Set<Int> = []
    var days: [Int: String] = [:]

    init(_ messages: [SessionMessage]) {
        var role: String?
        var at: Double?
        for (index, message) in messages.enumerated() {
            if ["assistant", "tool", "error"].contains(message.role), role == nil || role == "user" { starts.insert(index) }
            if message.role != "compact" { role = message.role }
            if let ts = message.ts {
                if at.map({ ts - $0 > 3600 }) ?? true { days[index] = WireConversation.day(Date(timeIntervalSince1970: ts)) }
                at = ts
            }
        }
    }
}

/// Real clickable image thumbnails inside Mac `WireConversation`, replacing dead `"1 image"` labels.
struct WireImageStrip: View {
    let images: [ImageRef]
    let model: SessionStore
    @State private var loaded: [String: NSImage] = [:]
    @State private var previewing: NSImage?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(images, id: \.id) { ref in
                    Button {
                        if let img = loaded[ref.id] { previewing = img }
                    } label: {
                        if let img = loaded[ref.id] {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 112, height: 84)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.line))
                        } else {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(0.05))
                                .frame(width: 112, height: 84)
                                .overlay(Image(systemName: "photo").foregroundStyle(.tertiary))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.line))
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Click to inspect image")
                    .task(id: ref.id) { await fetch(ref) }
                }
            }
            .padding(.leading, 22)
        }
        .sheet(isPresented: Binding(get: { previewing != nil }, set: { if !$0 { previewing = nil } })) {
            if let img = previewing {
                VStack(spacing: 0) {
                    HStack {
                        Text("Image Preview").font(.headline)
                        Spacer()
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.writeObjects([img])
                        }
                        .controlSize(.small)
                        Button("Done") { previewing = nil }.keyboardShortcut(.cancelAction)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    Divider()
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: img).resizable().scaledToFit().padding(16)
                    }
                }
                .frame(minWidth: 520, idealWidth: 720, minHeight: 400, idealHeight: 540)
            }
        }
    }

    private func fetch(_ ref: ImageRef) async {
        guard loaded[ref.id] == nil, RemoteImages.isID(ref.id) else { return }
        guard let reply = try? await model.remoteReply(["image", "--", ref.id]),
              let location = try? SessionBridge.decode(reply, as: RemoteImages.Location.self),
              location.error == nil,
              let data = await Task.detached(operation: { RemoteImages.read(location, id: ref.id) }).value,
              let image = NSImage(data: data) else { return }
        loaded[ref.id] = image
    }
}

/// Live ticking working-turn footer at the bottom of Mac `WireConversation` with a 1-click Stop control.
struct WireLiveFooter: View {
    let model: SessionStore
    let live: LiveSession

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let since = live.since.map { $0 > 1e11 ? $0 / 1000 : $0 }
            let elapsed = since.map { max(0, Int(context.date.timeIntervalSince1970 - $0)) }
            HStack(spacing: 8) {
                WorkingMark()
                Text(live.activity?.isEmpty == false ? (live.activity ?? "Working") : "Working")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let elapsed {
                    Text(String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button {
                    model.stop(live, now: true)
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Stop current turn (⌘.)")
            }
            .padding(.top, 4)
        }
    }
}
