import LocalAuthentication
import Observation
import SideAProtocol
import SideARemoteShared
import SwiftUI

@Observable
final class NotificationCardModel {
    nonisolated deinit {}

    enum Sending: Equatable { case idle, sending, sent, answeredElsewhere, queued(String), kept(String), failed(String) }

    let category: String
    let payload: PushPayload?
    let title: String
    let subtitle: String
    let body: String
    private(set) var page = 0
    private(set) var picked: [Int: Set<String>] = [:]
    private(set) var sending = Sending.idle
    private var typedText: [Int: String] = [:]

    @ObservationIgnored var onWriteOwn: () -> Void = {}
    @ObservationIgnored var onOpen: () -> Void = {}
    @ObservationIgnored var onSent: () -> Void = {}
    @ObservationIgnored var onHeight: (CGFloat) -> Void = { _ in }

    init(category: String, payload: PushPayload?, computer: String? = nil) {
        self.category = category
        self.payload = payload
        let words = payload.map { PushOpener.words($0, computer: computer) }
        title = words?.title ?? "Side A"
        subtitle = words?.subtitle ?? ""
        body = words?.body ?? ""
    }

    /// Why it's dangerous, as the app's callout says it: when it's destructive or Allow asks for Face ID.
    var riskText: String? {
        guard let payload, payload.kind == .request,
              payload.risk == .destructive || payload.gate == .biometric || category == PushCategory.requestDestructive.rawValue else { return nil }
        return RequestText.visible(payload.riskReason ?? (payload.risk == .destructive ? "Destructive" : "Needs \(Self.biometry)"))
    }

    private static var biometry: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return switch context.biometryType {
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        default: "Face ID"
        }
    }

    var questions: [IslandQuestion] { payload?.full == false ? [] : payload?.questions ?? [] }
    var question: IslandQuestion? { questions.indices.contains(page) ? questions[page] : nil }

    func tap(_ option: IslandQuestion.Option) {
        guard let question, sending == .idle || sending.isRetryable else { return }
        if question.multiSelect {
            picked[page, default: []].formSymmetricDifference([option.label])
        } else {
            picked[page] = [option.label]
            advance()
        }
    }

    func advance() {
        if page + 1 < questions.count {
            page += 1
        } else {
            send(.answers(questions.indices.map { index in
                let options = questions[index].options.map(\.label).filter { picked[index]?.contains($0) == true }
                return QuestionAnswer(question: questions[index].question, picked: options, other: typedText[index])
            }))
        }
    }

    func back() {
        guard page > 0, sending == .idle else { return }
        page -= 1
    }

    func typed(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        typedText[page] = text
        if question?.multiSelect == false { picked[page] = [] }
        advance()
    }

    func send(_ answer: RemoteAnswer) {
        guard let payload, let request = payload.rid, sending == .idle || sending.isRetryable else { return }
        sending = .sending
        Task {
            // Expanded from a locked Lock Screen: the owner first, as the Allow button's unlock would ask.
            if DeviceLock.isLocked, !(await OwnerAuth.confirm(reason: "Answer \(payload.title ?? "the question")")) {
                sending = .failed("Unlock your \(ThisDevice.kind) to answer.")
                return
            }
            let typed = questions.indices.compactMap { typedText[$0] }.joined(separator: "\n\n")
            let result = await NotificationAnswer.send(answer, to: request, macID: payload.mac, typed: payload.sid.map { (text: typed, session: $0) })
            switch result {
            case .sent: sending = .sent
            case .answeredElsewhere: sending = .answeredElsewhere
            case .queued(let mac), .held(let mac): sending = .queued(mac)
            case .kept(let message): sending = .kept(message)
            case .failed(let message): sending = .failed(message)
            case .noMac: sending = .failed("This \(ThisDevice.kind) isn't paired with that Mac any more.")
            }
            if case .sent = sending { onSent() }
        }
    }
}

extension NotificationCardModel.Sending {
    var isRetryable: Bool { if case .failed = self { true } else { false } }
}

struct NotificationCard: View {
    let card: NotificationCardModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                // Who asks, as the app's card says it with the agent's mark beside the question.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let agent = card.payload?.agent { AgentMark(agent).accessibilityHidden(true) }
                    Text(card.title)
                }
                .font(.headline)
                if !card.subtitle.isEmpty {
                    Text(card.subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { card.onHeight($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(reduceMotion ? nil : .smooth, value: card.page)
        .animation(reduceMotion ? nil : .smooth, value: card.sending)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .tint(Accent.current.color)
    }

    @ViewBuilder private var content: some View {
        switch card.sending {
        case .sent:
            Outcome(symbol: "checkmark.circle.fill", tint: StatusColor.ready.color, line: "Sent")
        case .answeredElsewhere:
            Outcome(symbol: "checkmark.circle", tint: .secondary, line: "Answered on \(card.payload.flatMap { PairedMac.load($0.mac) }?.endpoint.kind.the() ?? "the Mac")")
        case .queued(let mac):
            Outcome(symbol: "clock", tint: .secondary, line: "Couldn't reach \(mac). Open Side A Remote to send it.")
        case .kept(let line):
            Outcome(symbol: "square.and.pencil", tint: .secondary, line: line)
        default:
            switch card.payload == nil ? "" : card.category {
            case "": OpenToAnswer(line: "Open Side A Remote", open: card.onOpen)
            case "QUESTION", "QUESTION_OPEN": QuestionBody(card: card)
            case "PLAN": PlanBody(card: card)
            default: RequestBody(card: card)
            }
            if case .failed(let message) = card.sending {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
        }
    }
}

private struct Outcome: View {
    let symbol: String
    let tint: Color
    let line: String

    var body: some View {
        Label {
            Text(line).font(.body.weight(.medium))
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint).symbolEffect(.bounce, value: line)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .leading)))
    }
}

private struct OpenToAnswer: View {
    let line: String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack {
                Text(line)
                Spacer()
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct QuestionBody: View {
    let card: NotificationCardModel

    var body: some View {
        if let question = card.question {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    header(question)
                    Text(question.question).font(.headline).fixedSize(horizontal: false, vertical: true)
                }
                .id(card.page)
                .transition(.push(from: .trailing))
                rows(question)
                if question.multiSelect {
                    let count = card.picked[card.page]?.count ?? 0
                    Button(card.page + 1 < card.questions.count ? "Continue" : "Send", action: card.advance)
                        .buttonStyle(AmberCardButton())
                        .disabled(count == 0 || (card.sending != .idle && !card.sending.isRetryable))
                }
            }
        } else {
            OpenToAnswer(line: "Open to answer", open: card.onOpen)
        }
    }

    @ViewBuilder private func header(_ question: IslandQuestion) -> some View {
        HStack(spacing: 6) {
            if card.page > 0 {
                Button("Back", systemImage: "chevron.backward", action: card.back)
                    .labelStyle(.iconOnly)
                    .font(.caption.weight(.semibold))
                    .accessibilityLabel("Previous question")
            }
            if card.questions.count > 1 {
                Text("Question \(card.page + 1) of \(card.questions.count)").monospacedDigit()
            } else if let header = question.header {
                Text(header)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func rows(_ question: IslandQuestion) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(question.options.enumerated()), id: \.element.label) { index, option in
                OptionRow(number: index + 1, option: option, multiSelect: question.multiSelect,
                          picked: card.picked[card.page]?.contains(option.label) == true,
                          sending: card.sending == .sending && card.picked[card.page]?.contains(option.label) == true) {
                    card.tap(option)
                }
                Divider().padding(.leading, 48)
            }
            Button(action: card.onWriteOwn) {
                HStack(spacing: 12) {
                    Image(systemName: "pencil").frame(width: 20).foregroundStyle(.secondary)
                    Text("Write your own…")
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .disabled(card.sending != .idle && !card.sending.isRetryable)
        .id(card.page)
        .transition(.push(from: .trailing))
        .sensoryFeedback(.selection, trigger: card.picked)
    }
}

private struct OptionRow: View {
    let number: Int
    let option: IslandQuestion.Option
    let multiSelect: Bool
    let picked: Bool
    let sending: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(number)")
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(option.title)
                        if option.recommended {
                            Text("Recommended").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        }
                    }
                    if let description = option.description, !description.isEmpty {
                        Text(description).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if sending {
                    ProgressView().controlSize(.small)
                } else if picked || multiSelect {
                    Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 48)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}

private struct PlanBody: View {
    let card: NotificationCardModel
    @State private var height: CGFloat = 0

    var body: some View {
        if let plan = card.payload?.plan, card.payload?.full != false {
            ScrollView {
                PlanMarkdown(blocks: MarkdownParser.blocks(RequestText.visible(plan)))
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(height, 1), 400))
            .padding(12)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        } else {
            OpenToAnswer(line: "Open to review the plan", open: card.onOpen)
        }
    }
}

private struct PlanMarkdown: View {
    let blocks: [MarkdownBlock]

    init(blocks: [MarkdownBlock]) {
        self.blocks = blocks.map { block in
            var text = block.text
            for run in text.runs where run.inlinePresentationIntent?.contains(.code) == true {
                text[run.range].font = .footnote.monospaced()
            }
            return MarkdownBlock(id: block.id, kind: block.kind, text: text)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                switch block.kind {
                case .paragraph:
                    Text(block.text).font(.subheadline)
                case .heading(let level):
                    Text(block.text).font(level <= 2 ? .headline : .subheadline.weight(.semibold)).padding(.top, level <= 2 ? 4 : 0)
                case .code:
                    Text(String(block.text.characters).trimmingCharacters(in: .newlines))
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 8, style: .continuous))
                case .listItem(let marker, let depth):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(marker).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 16, alignment: .trailing)
                        Text(block.text)
                    }
                    .font(.subheadline)
                    .padding(.leading, CGFloat(depth - 1) * 16)
                case .quote:
                    Text(block.text).font(.subheadline).foregroundStyle(.secondary)
                case .rule:
                    Divider()
                case .table(let header, let rows):
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                        GridRow { ForEach(header.indices, id: \.self) { Text(header[$0]).fontWeight(.semibold) } }
                        ForEach(rows.indices, id: \.self) { row in
                            GridRow { ForEach(rows[row].indices, id: \.self) { Text(rows[row][$0]) } }
                        }
                    }
                    .font(.caption)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RequestBody: View {
    let card: NotificationCardModel
    @State private var size = CGSize.zero

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let risk = card.riskText {
                CardRiskCallout(text: risk)
            }
            if !card.body.isEmpty {
                // All of it, as the plan: the Allow under the card is for this command, so none of it is cut; a long
                // one scrolls.
                ScrollView {
                    Text(CardCommand.unbroken(card.body, perLine: CardCommand.perLine(size.width)))
                        .font(.callout.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
                        .accessibilityLabel(card.body)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(size.height, 1), 400))
                .padding(12)
                // A fill, not a background colour: it reads on the light card as on the dark one.
                .background(.fill.tertiary, in: .rect(cornerRadius: 12, style: .continuous))
            }
        }
    }
}

/// The command as the app sets it (`CommandBreaks`), for as many characters as a line of the card holds.
private enum CardCommand {
    static func perLine(_ width: CGFloat) -> Int {
        let font = UIFont.monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
        let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
        return advance > 0 ? Int(width / advance) : 0
    }

    /// As it came until the card has a width.
    static func unbroken(_ text: String, perLine: Int) -> String {
        perLine > 0 ? CommandBreaks.unbroken(text, longest: perLine) : text
    }
}

/// The app's risk callout: red words on a red wash, above what it's about.
private struct CardRiskCallout: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(cardRisk)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardRisk.opacity(0.12), in: .rect(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Risk: \(text)")
    }
}

/// The app's way ahead: amber with a dark label, which reads at 9:1 or more where white would be about 2:1.
private struct AmberCardButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(isEnabled ? AnyShapeStyle(.black) : AnyShapeStyle(.tertiary))
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(isEnabled ? StatusColor.waitingFill.color : Color(.tertiarySystemFill), in: .capsule)
            .overlay { Capsule().fill(.primary.opacity(configuration.isPressed ? 0.15 : 0)) }
            .contentShape(.capsule)
            .animation(configuration.isPressed ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The app's risk red: the system red in dark, deeper in light, where the system red is under 4:1 on the card.
private let cardRisk = Color(UIColor { $0.userInterfaceStyle == .dark ? .systemRed : UIColor(red: 0.84, green: 0, blue: 0.08, alpha: 1) })
