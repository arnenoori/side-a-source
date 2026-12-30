import SideAProtocol
import SideARemoteShared
import SwiftUI

struct ApprovalSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.windowSize) private var windowSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let request: RemoteRequest
    @State private var current: RequestID?
    @State private var failures = 0
    /// Face ID is up for the shown request.
    @State private var asking = false
    @State private var settled = 0
    /// The last request was answered here and the sheet is closing: nothing was answered elsewhere.
    @State private var leaving = false
    @State private var forward = true
    static var felt: Set<RequestID> = []
    @State private var feedback: String?
    @FocusState private var feedbackFocused: Bool
    @State private var fitted: CGFloat = 0
    @State private var detent: PresentationDetent = .medium
    @State private var whole: [RequestID: RemoteRequest] = [:]
    @State private var unreadable: Set<RequestID> = []
    /// Show All gave these the whole sheet.
    @State private var opened: Set<RequestID> = []
    /// Payloads too tall for their room: how tall all of it is, the room it has, and the ones scrolled to the end.
    @State private var natural: [RequestID: CGFloat] = [:]
    @State private var room: [RequestID: CGFloat] = [:]
    @State private var readToEnd: Set<RequestID> = []

    private var open: [RemoteRequest] { model.requests.open.filter { !$0.isQuestion } }
    private var shown: RemoteRequest? { Self.shown(current ?? request.id, in: open) }

    /// The request on screen, while it's open. One settled elsewhere shows as answered for a beat rather than giving
    /// way at once to the next, so a thumb already on Allow never lands on a request it didn't read.
    static func shown(_ id: RequestID, in open: [RemoteRequest]) -> RemoteRequest? { open.first { $0.id == id } }

    static func next(after id: RequestID, in open: [RemoteRequest]) -> RequestID? {
        guard let position = open.firstIndex(where: { $0.id == id }) else { return open.first?.id }
        return open.indices.contains(position + 1) ? open[position + 1].id : position > 0 ? open[position - 1].id : nil
    }

    static func neighbor(of id: RequestID, by offset: Int, in open: [RemoteRequest]) -> RequestID? {
        guard let position = open.firstIndex(where: { $0.id == id }), open.indices.contains(position + offset) else { return nil }
        return open[position + offset].id
    }

    static func pageOffset(for translation: CGSize) -> Int? {
        guard abs(translation.width) > 60, abs(translation.width) > abs(translation.height) * 2 else { return nil }
        return translation.width < 0 ? 1 : -1
    }

    private func swipe(_ drag: DragGesture.Value) {
        guard let offset = Self.pageOffset(for: drag.translation), let shown,
              let id = Self.neighbor(of: shown.id, by: offset, in: open) else { return }
        page(to: id, forward: offset > 0)
    }

    private func page(to id: RequestID, forward: Bool) {
        self.forward = forward
        withAnimation(Motion.snappy(reduceMotion)) { current = id }
    }

    var body: some View {
        Group {
            if let shown {
                content(whole[shown.id] ?? shown)
                    .id(shown.id)
                    .transition(reduceMotion ? .opacity : .push(from: forward ? .trailing : .leading))
            } else if !leaving {
                answeredElsewhere
            }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { swipe($0) })
        .presentationDetents(detents, selection: $detent)
        .onChange(of: detents) { _, detents in if !detents.contains(detent), let first = detents.first { detent = first } }
        .presentationDragIndicator(.visible)
        .closesOnEscape()
        .task(id: shown?.id) { await fetchWhole() }
        .sensoryFeedback(.error, trigger: failures)
        .sensoryFeedback(.success, trigger: settled)
        .sensoryFeedback(.selection, trigger: current)
    }

    private var detents: Set<PresentationDetent> {
        guard let shown, !opened.contains(shown.id) else { return [.large] }
        return fitted > 0 ? [.height(fitted), .large] : [.medium, .large]
    }

    private func content(_ request: RemoteRequest) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            RequestHeader(request: request) {
                if open.count > 1, let position = open.firstIndex(of: request) {
                    pager(position)
                }
            }
            .accessibilitySortPriority(1)

            RiskCallout(request: request)

            payload(request)
            buttons(request)
        }
        .padding(.horizontal, Space.l)
        .padding(.top, Space.xl)
        .padding(.bottom, Space.m)
        .fixedSize(horizontal: false, vertical: fits(request))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            guard fits(request), abs(height - fitted) > 1 else { return }
            let follow = detent != .large
            fitted = height
            if follow { detent = .height(height) }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .zoomDestination("request-\(request.id)")
    }

    /// The sheet sizes to what it shows, unless Show All gave it the whole height.
    private func fits(_ request: RemoteRequest) -> Bool { !opened.contains(request.id) }

    /// All of it, or as much as its room holds with Show All. What's past the room keeps Allow off until it has
    /// scrolled into view: the end of a long command is where a `--force` hides.
    private func payload(_ request: RemoteRequest) -> some View {
        let open = opened.contains(request.id)
        return ViewThatFits(in: .vertical) {
            payloadText(request)
            OverflowScroll(showsAll: open) {
                withAnimation(Motion.snappy(reduceMotion)) { _ = opened.insert(request.id) }
            } reachedEnd: {
                readToEnd.insert(request.id)
            } content: {
                payloadText(request)
            }
        }
        .frame(maxHeight: open ? .infinity : Self.payloadLimit(request, window: windowSize.height), alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room[request.id] = $0 }
        .background(alignment: .top) {
            payloadText(request)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { natural[request.id] = $0 }
        }
    }

    /// Some of it hasn't been on screen: unmeasured counts as unseen.
    private func unseen(_ request: RemoteRequest) -> Bool {
        guard let natural = natural[request.id], let room = room[request.id] else { return true }
        return natural > room + 1 && !readToEnd.contains(request.id)
    }

    static func payloadLimit(_ request: RemoteRequest, window: CGFloat) -> CGFloat {
        let share = switch request.action {
        case .edit, .write, .patch: 0.45
        case .plan: 0.55
        default: 1.0 / 3
        }
        return (window * share).rounded()
    }

    @ViewBuilder private func payloadText(_ request: RemoteRequest) -> some View {
        if let plan = request.plan {
            VStack(alignment: .leading, spacing: Space.s) {
                MarkdownView(RequestText.visible(plan), sourceID: "plan-\(request.id)")
                RequestNotes(request: request)
            }
        } else {
            VStack(alignment: .leading, spacing: Space.s) {
                if let reason = request.reason {
                    Text(RequestText.visible(reason)).font(.subheadline).foregroundStyle(.secondary)
                }
                RequestPayload(request: request)
            }
        }
    }

    private func pager(_ position: Int) -> some View {
        HStack(spacing: Space.xs) {
            Button("Previous", systemImage: "chevron.left") { page(to: open[max(position - 1, 0)].id, forward: false) }
                .disabled(position == 0)
            Text("\(position + 1) of \(open.count)").font(.footnote.monospacedDigit())
            Button("Next", systemImage: "chevron.right") { page(to: open[min(position + 1, open.count - 1)].id, forward: true) }
                .disabled(position == open.count - 1)
        }
        .labelStyle(IconTarget(horizontal: 12, vertical: 12))
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
    }

    /// A cut request can be denied, but not allowed until all of it shows.
    private func cut(_ request: RemoteRequest) -> Bool { request.truncated && whole[request.id] == nil }

    /// Allow waits: for the whole text from the Mac, or for the part of it that hasn't been on screen.
    private func held(_ request: RemoteRequest) -> Bool { cut(request) || unseen(request) }

    private func fetchWhole() async {
        guard let shown, shown.truncated, whole[shown.id] == nil, let engine = model.link?.engine else { return }
        unreadable.remove(shown.id)
        do {
            whole[shown.id] = try await engine.client.request(shown.id)
        } catch {
            RemoteLog.log(.app, "whole request not loaded: \(error)")
            unreadable.insert(shown.id)
        }
    }

    @ViewBuilder private func buttons(_ request: RemoteRequest) -> some View {
        if cut(request) {
            HStack(spacing: Space.xs) {
                if unreadable.contains(request.id) {
                    Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                    Text("Couldn't load the full \(request.wholeNoun)")
                    Button("Try Again") { Task { await fetchWhole() } }.fontWeight(.semibold)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Loading full \(request.wholeNoun)…")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
        if request.plan != nil {
            planButtons(request)
        } else {
            DecisionRow(choices: request.choices(on: .sheet(cut: held(request))), busy: asking) { act($0, request) }
                .needsMac()
        }
    }

    private func act(_ button: RequestButton, _ request: RemoteRequest) {
        // The row draws Allow disabled while it's held; this holds even if a tap gets through.
        if held(request), button.allows { return }
        switch button {
        case .allowFaceID: Task { await confirm(.allow(confirmDestructive: true), to: request) }
        case .keepPlanning: feedback = ""
        case .review, .reviewPlan: break
        default: if let sent = button.answer { answer(request, sent.answer, mode: sent.mode) }
        }
    }

    @ViewBuilder private func planButtons(_ request: RemoteRequest) -> some View {
        if let text = feedback {
            HStack(spacing: Space.xs) {
                TextField("What should change?", text: Binding { text } set: { feedback = $0 }, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($feedbackFocused)
                    .disabled(asking)
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, 14)
                    .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 25, style: .continuous))
                Button {
                    let reason = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let deny = RemoteAnswer.deny(message: reason.isEmpty ? nil : reason)
                    guard deny.words != nil, request.wordsTakeFaceID else {
                        feedback = nil
                        return answer(request, deny)
                    }
                    Task { await confirm(deny, to: request) }
                } label: {
                    Label("Send", systemImage: "arrow.up")
                        .labelStyle(.iconOnly)
                        .frame(width: 26)
                }
                .buttonStyle(AmberDecisionStyle())
                .frame(width: DecisionSize.regular.height)
                .disabled(asking)
                .needsMac()
            }
            .onAppear { feedbackFocused = true }
        } else {
            DecisionRow(choices: request.choices(on: .sheet(cut: held(request)))) { act($0, request) }
                .needsMac()
        }
    }

    static let settleHold = Duration.milliseconds(250)

    private var answeredElsewhere: some View {
        VStack(spacing: Space.s) {
            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(Color.done)
            Text("Answered").font(.headline)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { settled += 1 }
        .task {
            try? await Task.sleep(for: Self.settleHold)
            guard let next = open.first else { return dismiss() }
            page(to: next.id, forward: true)
        }
    }

    private func answer(_ request: RemoteRequest, _ answer: RemoteAnswer, mode: PermissionMode? = nil, confirm: String? = nil) {
        DecisionHaptics.answered(answer)
        Self.felt.insert(request.id)
        current = Self.next(after: request.id, in: open)
        leaving = open.allSatisfy { $0.id == request.id }
        model.requests.answer(request.id, answer, mode: mode, confirm: confirm)
        if open.isEmpty { dismiss() }
    }

    /// Face ID first. Not given, nothing is sent and what was typed stays.
    private func confirm(_ wanted: RemoteAnswer, to request: RemoteRequest) async {
        DecisionHaptics.confirming()
        asking = true
        defer { asking = false }
        switch await FaceIDAllow.ask(for: request, wanted, on: model) {
        case .granted(let confirm):
            guard model.requests.request(request.id) != nil else { return }
            feedback = nil
            answer(request, wanted, confirm: confirm)
        case .cancelled: break
        case .failed: failures += 1
        }
    }
}

private extension RemoteRequest {
    /// What the sheet waits to load: "Loading full command…".
    var wholeNoun: String {
        switch action {
        case .command: "command"
        case .edit, .write, .patch: "change"
        case .plan: "plan"
        default: "request"
        }
    }
}
