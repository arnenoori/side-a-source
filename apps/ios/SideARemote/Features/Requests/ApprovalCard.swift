import SideAProtocol
import SideARemoteShared
import SwiftUI

/// A request, drawn one way wherever it's answered: who asks and what, its risk, the payload, one row of answers. The
/// sheet is this at a fitted detent; the transcript and a call show it in brief, where Review opens the sheet.
struct ApprovalCard: View {
    enum Style {
        /// Over the transcript's composer.
        case dock
        /// On a call's dark screen.
        case call
    }

    let request: RemoteRequest
    var style = Style.dock
    /// Opens the sheet; the transcript's presenter when nil.
    var review: (() -> Void)?
    @Environment(ApprovalPresenter.self) private var approvals: ApprovalPresenter?
    @State private var whole = true
    /// On a call, its words run past the room it has and scroll.
    @State private var scrolls = false
    /// A plan's room in brief; a payload's is in lines.
    @ScaledMetric(relativeTo: .callout) private var planLimit: CGFloat = 112

    static let radius: CGFloat = 26

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            // A call may have little room left: there what's asked scrolls, and the answers under it stay in view. Allow
            // waits for all of it to be on screen at once; until then Review shows it whole.
            if style == .call {
                CallCardText(overflows: $scrolls) { summary }
            } else {
                summary
            }
            RequestDecision(request: request, surface: .card(whole: whole && !scrolls), review: open)
        }
        .padding(Space.m)
        .background {
            let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
            if style == .call {
                shape.fill(Color.white.opacity(0.08))
            } else {
                // A touch of amber over the grey: waiting on you, as the row says, apart from the transcript's own cards.
                shape.fill(Color(.secondarySystemBackground)).overlay { shape.fill(Color.amber.opacity(0.07)) }
            }
        }
        .zoomSource("request-\(request.id)")
        .accessibilityElement(children: .contain)
    }

    private var summary: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: Space.s) {
                // A call's own header names the session, so its card says what's asked in a line, and the captions
                // and the orb keep their room.
                if style == .call {
                    CallRequestHeader(request: request)
                } else {
                    RequestHeader(request: request)
                    RiskCallout(request: request)
                }
                preview
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the request")
    }

    private func open() {
        if let review { review() } else { approvals?.request = request }
    }

    /// As much as fits; past that it ends in "…" and fades, and Allow gives way to Review, which shows all of it. On a
    /// call all of it, which scrolls where there's no room: cut short, a command reads as one it isn't.
    @ViewBuilder private var preview: some View {
        if let plan = request.plan {
            MarkdownView(RequestText.visible(plan), sourceID: "plan-card-\(request.id)")
                .font(.subheadline)
                .frame(maxHeight: planLimit, alignment: .top)
                .clipped()
                .fadesOut(true)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            RequestPayload(request: request, lines: style == .call ? nil : 4, whole: $whole, selectable: false)
                .allowsHitTesting(false)
        }
    }
}

/// A call card's header: what's asked and its risk, in a line, with no glyph.
private struct CallRequestHeader: View {
    let request: RemoteRequest

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.xs) {
                title
                Spacer(minLength: 0)
                if let risk = request.riskText { RiskLabel(text: risk) }
            }
            VStack(alignment: .leading, spacing: 1) {
                title
                if let risk = request.riskText { RiskLabel(text: risk) }
            }
        }
    }

    private var title: some View {
        Text(RequestText.visible(request.cardHeadline))
            .font(.headline)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Who asks, and what: the agent's mark, "Allow Bash?", and where.
struct RequestHeader<Trailing: View>: View {
    let request: RemoteRequest
    @ViewBuilder var trailing: Trailing

    var body: some View {
        DecisionHeader(agent: request.agent, title: RequestText.visible(request.cardHeadline),
                       subtitle: request.place.isEmpty ? request.agent.title : request.place,
                       spoken: [request.agent.title, request.project, request.accountName].compactMap { $0 }.joined(separator: ", ")) {
            trailing
        }
    }
}

extension RequestHeader where Trailing == EmptyView {
    init(request: RemoteRequest) { self.init(request: request) { EmptyView() } }
}

/// The top of every card that asks for an answer, a question's too.
struct DecisionHeader<Trailing: View>: View {
    let agent: AgentProvider
    let title: String
    let subtitle: String?
    /// The subtitle as VoiceOver says it, with the agent the glyph shows.
    var spoken: String?
    @ViewBuilder var trailing: Trailing
    @ScaledMetric(relativeTo: .headline) private var tile: CGFloat = 36

    var body: some View {
        HStack(alignment: .center, spacing: Space.s) {
            // On a plain tile, not the amber one the symbol had: the publishers allow their marks on no colour but their own.
            AgentMark(agent)
                .font(.title3)
                .frame(width: tile, height: tile)
                .background(Color(.systemBackground), in: .rect(cornerRadius: tile * 0.3, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityLabel(spoken ?? subtitle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
    }
}

/// What makes this one dangerous, in red, when it's destructive or Allow asks for Face ID.
struct RiskCallout: View {
    let request: RemoteRequest

    var body: some View {
        if let risk = request.riskText {
            RiskLabel(text: risk)
                .padding(.horizontal, Space.s)
                .padding(.vertical, Space.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.riskText.opacity(0.12), in: .rect(cornerRadius: Radius.block, style: .continuous))
        }
    }
}

private struct RiskLabel: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.riskText)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Risk: \(text)")
    }
}

extension RemoteRequest {
    /// Where it asks from: project and account, as the header's second line.
    var place: String { [project, accountName].compactMap { $0 }.joined(separator: " · ") }

    /// Why it's dangerous, when it's destructive or Allow asks for Face ID.
    var riskText: String? {
        guard risky else { return nil }
        return RequestText.visible(riskReason ?? (risk == .destructive ? "Destructive" : "Needs \(Biometry.current.name)"))
    }
}

extension View {
    /// The bottom of what's cut fades out, so a cut line reads as more to come. `floor`: how far it fades, where the
    /// last line ends in "…" that should still read.
    func fadesOut(_ cut: Bool, to floor: Double = 0) -> some View {
        mask {
            VStack(spacing: 0) {
                Rectangle()
                LinearGradient(colors: [.black, .black.opacity(cut ? floor : 1)], startPoint: .top, endPoint: .bottom)
                    .frame(height: floor > 0 ? 24 : 36)
            }
        }
    }
}
