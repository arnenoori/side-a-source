import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// The pairing flow around its one object: what to read above and below the lens, and the actions under it. Over the
/// camera it also dims the surround while aiming and veils the frozen frame after.
struct LensScreen: View {
    let model: LensModel
    let camera: Bool
    /// The hint over the viewfinder steps aside for the "not a pairing code" toast.
    var hintShown = true
    /// Cancel, Doesn't Match and Scan Again: back to the viewfinder, or out of a flow that has none.
    let back: () -> Void
    let finish: (PairedMac) -> Void

    @Environment(AppRoot.self) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @ScaledMetric(relativeTo: .largeTitle) private var digit: CGFloat = 50
    /// The viewfinder, in window points: the lens is laid out there and moved onto the code by the difference.
    @State private var home: CGRect = .zero
    @State private var window: ConfirmWindow?
    /// A first pairing, waiting on an accent.
    @State private var choosing: PairedMac?
    @State private var locks = 0
    @State private var failures = 0

    private var mac: String { RequestText.visible(model.run?.macName ?? "") }
    private var host: HostOS { model.run?.host ?? .macos }
    /// The digits grow with Dynamic Type until six of them would outgrow the tile.
    private var digitSize: CGFloat { min(digit, 76) }

    var body: some View {
        let stage = model.stage
        ZStack {
            if camera { surround(stage) }
            GeometryReader { proxy in
                ScrollView {
                    LensColumn(fraction: stage.aims ? 0.5 : 0.3, height: proxy.size.height) {
                        column(stage, width: proxy.size.width)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollClipDisabled()
                .scrollDisabled(stage.aims)
            }
            .safeAreaBar(edge: .bottom) { bar(stage) }
        }
        .animation(reduceMotion ? nil : stage.kind == .locked ? LensMotion.snap : LensMotion.morph, value: stage)
        .animation(reduceMotion ? nil : LensMotion.snap, value: model.code)
        .onChange(of: stage, initial: true) { old, new in react(old, new) }
        .task(id: stage.kind) { await settle(stage) }
    }

    // MARK: Column

    private func column(_ stage: LensStage, width: CGFloat) -> some View {
        VStack(spacing: Space.l) {
            above(stage)
            object(stage, width: width - 2 * Space.l)
            below(stage)
        }
        // Wrap rather than truncate at large Dynamic Type sizes; the column scrolls instead.
        .fixedSize(horizontal: false, vertical: true)
        .padding(Space.l)
        .frame(maxWidth: 480)
    }

    private var texts: AnyTransition { reduceMotion ? .opacity.animation(LensMotion.fade) : AnyTransition(.blurReplace) }

    @ViewBuilder
    private func above(_ stage: LensStage) -> some View {
        if stage.aims {
            // Kept in the layout while locked, so the viewfinder (and the lens offset from it) doesn't move.
            Text(LensCopy.hint(root.macs.map(\.mac.kind)))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.65), radius: 10, y: 1)
                .opacity(hintShown && stage == .scanning ? 1 : 0)
                .animation(LensMotion.fade, value: hintShown && stage == .scanning)
                .transition(texts)
        } else if stage.kind == .comparing {
            Text(LensCopy.question(host, mac))
                .font(.headline)
                .multilineTextAlignment(.center)
                .transition(texts)
        }
    }

    private func object(_ stage: LensStage, width: CGFloat) -> some View {
        let slot = slotSize(stage, width: width)
        var size = slot, offset = CGSize.zero
        if stage == .locked, let code = model.code, home != .zero {
            size = code.size
            offset = CGSize(width: code.midX - home.midX, height: code.midY - home.midY)
        }
        return LensObject(stage: stage, camera: camera, window: window, host: host, accent: accent.color, digit: digitSize,
                          locks: locks, failures: failures)
            .frame(width: size.width, height: size.height)
            .offset(offset)
            // Reduce Motion: each shape fades in where it belongs instead of morphing there.
            .id(reduceMotion ? stage.kind : .scanning)
            .transition(.opacity.animation(LensMotion.fade))
            .frame(width: slot.width, height: slot.height)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if model.stage == .scanning { home = frame }
            }
    }

    private func slotSize(_ stage: LensStage, width: CGFloat) -> CGSize {
        switch stage.kind {
        case .scanning, .locked:
            let side = min(LensGeometry.viewfinder, width)
            return CGSize(width: side, height: side)
        case .comparing:
            return CGSize(width: min(width, 380), height: (digitSize * 2.48).rounded())
        case .reaching, .sending, .paired, .failed:
            return CGSize(width: LensGeometry.disc, height: LensGeometry.disc)
        }
    }

    @ViewBuilder
    private func below(_ stage: LensStage) -> some View {
        switch stage {
        case .reaching, .sending:
            Text(mac)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .transition(texts)
        case .comparing:
            Text(LensCopy.confirm(host, mac))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .transition(texts)
        case .paired:
            VStack(spacing: Space.l) {
                Text("Connected to \(mac)")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                if choosing != nil {
                    VStack(spacing: Space.xs) {
                        Text("Choose an accent")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        AccentPicker()
                    }
                    .transition(texts)
                }
            }
            .transition(texts)
        case .failed(let failure):
            LensFailureText(failure: failure)
                .transition(texts)
        case .scanning, .locked:
            EmptyView()
        }
    }

    // MARK: Bar

    @ViewBuilder
    private func bar(_ stage: LensStage) -> some View {
        Group {
            switch stage {
            case .reaching, .sending:
                // `.primary` inside a button is the tint; these are neutral, so the label colour itself.
                Button(action: back) {
                    Text("Cancel").fontWeight(.semibold).foregroundStyle(Color(.label)).frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.glass)
            case .comparing:
                HStack(spacing: Space.m) {
                    Button(role: .destructive) {
                        model.haptics.play(.declined)
                        back()
                    } label: {
                        Text("Doesn't Match").fontWeight(.semibold).foregroundStyle(.red).frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.glass)
                    if let window { LensCountdown(window: window, haptics: model.haptics) }
                }
            case .paired:
                if let choosing {
                    Button {
                        SharedStorage.defaults.set(accent.rawValue, forKey: Accent.key)
                        finish(choosing)
                    } label: {
                        Text("Continue").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.glassProminent)
                }
            case .failed(let failure):
                LensFailureActions(failure: failure, act: act)
            case .scanning, .locked:
                EmptyView()
            }
        }
        .controlSize(.large)
        .padding(.horizontal, Space.l)
        .padding(.bottom, Space.s)
        .frame(maxWidth: 480)
        .transition(texts)
    }

    // MARK: Surround

    @ViewBuilder
    private func surround(_ stage: LensStage) -> some View {
        if model.frozen {
            LensVeil().transition(.opacity.animation(.easeOut(duration: 0.32)))
        }
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            LensCutout(hole: (model.code ?? home).offsetBy(dx: -origin.x, dy: -origin.y),
                       radius: model.code == nil ? LensGeometry.viewfinderRadius : LensGeometry.lockRadius)
                .fill(Color.black.opacity(0.4), style: FillStyle(eoFill: true))
        }
        .ignoresSafeArea()
        .opacity(stage.aims && home != .zero ? 1 : 0)
        .animation(.easeOut(duration: reduceMotion ? 0.2 : 0.32), value: stage.aims)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Moments

    private func react(_ old: LensStage, _ new: LensStage) {
        model.react(from: old, to: new, motion: !reduceMotion)
        if case .comparing(_, let deadline) = new, old.kind != .comparing {
            window = ConfirmWindow(start: .now, deadline: deadline)
        }
        guard !reduceMotion else { return }
        if new.kind == .locked, old.kind == .scanning { locks += 1 }
        if new.kind == .failed, old.kind != .failed { failures += 1 }
    }

    /// Paired: a first pairing asks for an accent; otherwise the check holds a beat and the flow closes.
    private func settle(_ stage: LensStage) async {
        guard stage == .paired, case .paired(let mac) = model.run?.phase else { return }
        guard Accent.chosen else {
            withAnimation(reduceMotion ? LensMotion.fade : LensMotion.morph) { choosing = mac }
            return
        }
        try? await Task.sleep(for: .seconds(1.2))
        guard !Task.isCancelled else { return }
        finish(mac)
    }

    private func act(_ action: PairingFailure.Action) {
        if let haptic = LensHaptic.on(action) { model.haptics.play(haptic) }
        switch action {
        case .tryAgain: model.run?.start()
        case .scanAgain, .scanNewCode: back()
        case .openTailscale: openURL(Tailscale.app)
        case .openSettings: if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        case .appStore: openURL(SideARemoteApp.appStore)
        }
    }
}

/// One view, `fraction` of the way down the room it doesn't fill, in at least `height`: the column sits centred while
/// aiming and higher after, and scrolls when Dynamic Type makes it taller than the screen.
struct LensColumn: Layout {
    var fraction: CGFloat
    var height: CGFloat

    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.first?.sizeThatFits(.unspecified).width ?? 0
        let content = subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: nil)) ?? .zero
        return CGSize(width: width, height: max(height, content.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let size = content.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        let free = max(0, bounds.height - size.height)
        content.place(at: CGPoint(x: bounds.midX, y: bounds.minY + free * fraction), anchor: .top,
                      proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}

/// The frozen frame behind the lens, blurred and dimmed.
struct LensVeil: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Color.black.opacity(0.45)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The time left to compare, beside Doesn't Match. Its tick at ten seconds left plays the warning.
struct LensCountdown: View {
    let window: ConfirmWindow
    let haptics: LensHaptics

    var body: some View {
        TimelineView(.periodic(from: window.firstTick, by: 1)) { context in
            Left(left: window.left(at: context.date), haptics: haptics)
        }
    }

    private struct Left: View {
        let left: Int
        let haptics: LensHaptics

        var body: some View {
            Text(Formatting.clock(Double(left)))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(left <= ConfirmWindow.warning ? AnyShapeStyle(Color.amberText) : AnyShapeStyle(.secondary))
                .contentTransition(.numericText(countsDown: true))
                .animation(.default, value: left)
                .frame(minWidth: 38, alignment: .trailing)
                .accessibilityLabel(Formatting.spokenClock(Double(left)))
                .onChange(of: left) { old, new in
                    if new == ConfirmWindow.warning + 1 { haptics.prepareWarning() }
                    if ConfirmWindow.warns(from: old, to: new) { haptics.play(.tenSeconds) }
                }
        }
    }
}

/// The failure's own words, and the addresses tried under Details where they help (`PairingFailure.Kind.showsProbe`).
struct LensFailureText: View {
    let failure: PairingFailure

    var body: some View {
        VStack(spacing: Space.m) {
            Text(failure.title)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = failure.detail {
                VStack(spacing: Space.xs) {
                    Divider()
                    DisclosureGroup("Details") {
                        Text(detail)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, Space.xxs)
                    }
                    .font(.subheadline)
                    .tint(.secondary)
                }
            }
        }
    }
}

/// A failure's actions: the primary in neutral glass (a failure isn't the accent's moment), and the secondary as text.
struct LensFailureActions: View {
    let failure: PairingFailure
    let act: (PairingFailure.Action) -> Void

    var body: some View {
        VStack(spacing: Space.xs) {
            Primary(action: failure.primary, waits: failure.retryAfter, act: act)
            if let secondary = failure.secondary {
                Button(secondary.title) { act(secondary) }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
            }
        }
    }

    /// Too many tries: the button counts down the Mac's Retry-After before it can be pressed.
    private struct Primary: View {
        let action: PairingFailure.Action
        let waits: Double?
        let act: (PairingFailure.Action) -> Void
        @State private var until: Date?

        var body: some View {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = until.map { max(0, Int($0.timeIntervalSince(context.date).rounded(.up))) } ?? 0
                Button { act(action) } label: {
                    Text(left > 0 ? "\(action.title) in \(left) s" : action.title)
                        .fontWeight(.semibold)
                        .foregroundStyle(Color(.label))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.glass)
                .disabled(left > 0)
            }
            .onAppear { until = waits.map { Date.now.addingTimeInterval($0) } }
        }
    }
}
