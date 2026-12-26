import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftTerm
import SwiftUI
import Synchronization
import UIKit

struct TerminalScreen: View {
    let name: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.verticalSizeClass) private var tallness
    private let look = TerminalLook()
    @State private var terminal: TerminalModel
    @State private var chromeVisible = true
    @State private var hud: String?
    @State private var lastTyped = Date.distantPast
    @State private var clipboardRequest: String?
    @State private var copied = 0
    @State private var attached = false
    @State private var choosesLook = false
    @State private var height: CGFloat = 0
    @State private var lostText: LostText?
    @State private var commands = TerminalCommands()

    init(name: String, model terminal: TerminalModel) {
        self.name = name
        _terminal = State(initialValue: terminal)
    }

    var body: some View {
        ZStack(alignment: .top) {
            look.background.ignoresSafeArea()
            TerminalHost(terminal: terminal, look: look, commands: commands, onFocus: { choosesLook = false }, onTyped: typed, onPinch: showSize,
                         onClipboard: clipboard, onLostText: { lostText = $0 })
                .ignoresSafeArea(.container, edges: .bottom)
                .padding(.top, 52)
                // The sheet takes the lower half: the prompt moves up above it, as it does for the keyboard.
                .padding(.bottom, choosesLook && width == .compact && tallness == .regular ? height / 2 : 0)
                .opacity(terminal.phase == .attaching ? 0.4 : 1)
            topBar
            if let banner { bannerView(banner) } else if let lostText, !choosesLook, session?.agent == .claude { line(for: lostText) }
        }
        .overlay(alignment: .bottom) {
            if terminal.canReturn { backToLive }
        }
        .animation(Motion.snappy(reduceMotion), value: terminal.canReturn)
        .onGeometryChange(for: CGFloat.self) { $0.size.height + $0.safeAreaInsets.top + $0.safeAreaInsets.bottom } action: { height = $0 }
        .animation(Motion.smooth(reduceMotion), value: banner)
        .animation(Motion.smooth(reduceMotion), value: lostText)
        .onChange(of: choosesLook) { _, choosing in
            commands.pauseTyping(choosing)
            if !choosing, terminal.use(look.theme.reported) { lostText = nil }
        }
        .overlay {
            if let hud {
                Text(hud)
                    .font(.callout.monospacedDigit())
                    .contentTransition(.numericText())
                    .foregroundStyle(look.text)
                    .padding(.horizontal, Space.l)
                    .padding(.vertical, Space.s)
                    .glassEffect(.regular, in: .capsule)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .overlay {
            if case .ended(let end) = terminal.phase {
                ContentUnavailableView {
                    Label(end.title, systemImage: end.systemImage)
                } description: {
                    Text(end.message)
                } actions: {
                    if end.canRetry {
                        Button("Try Again") { terminal.retry() }.buttonStyle(.glassProminent)
                        Button("Back to Chat") { dismiss() }.buttonStyle(.glass)
                    } else {
                        Button("Back to Chat") { dismiss() }.buttonStyle(.glassProminent)
                    }
                }
                .foregroundStyle(look.text)
                .background(look.background.opacity(0.85))
            }
        }
        .confirmationDialog(words.copyTitle,
                            isPresented: Binding { clipboardRequest != nil } set: { if !$0 { clipboardRequest = nil } },
                            titleVisibility: .visible, presenting: clipboardRequest) { text in
            Button("Allow") {
                terminal.clipboard = .allowed
                UIPasteboard.general.string = text
                copied += 1
            }
            Button("Don't Allow", role: .cancel) { terminal.clipboard = .denied }
        } message: { _ in
            Text(TerminalWords.copyMessage)
        }
        .statusBarHidden()
        .preferredColorScheme(look.scheme)
        .sensoryFeedback(.success, trigger: copied)
        .sensoryFeedback(.start, trigger: attached) { _, new in new }
        .onChange(of: terminal.phase) { old, new in
            if old == .attaching, new == .live { attached = true }
        }
        .onChange(of: words, initial: true) { terminal.words = $1 }
        .onChange(of: scenePhase) { _, phase in if phase == .background { terminal.leftTheApp() } else if phase == .active { terminal.cameBack() } }
        .onAppear {
            terminal.use(look.theme.reported)
            terminal.start()
        }
        .onDisappear { terminal.stop() }
        #if DEBUG
        .task {
            guard LaunchLinks.look else { return }
            // The terminal takes the keyboard as it opens, which would close the sheet again.
            try? await Task.sleep(for: .seconds(1))
            choosesLook = true
        }
        #endif
        .task(id: lastTyped) {
            guard lastTyped != .distantPast else { return }
            try? await Task.sleep(for: .seconds(3))
            withAnimation(Motion.smooth(reduceMotion)) { chromeVisible = false }
        }
        .task(id: hud) {
            guard hud != nil else { return }
            try? await Task.sleep(for: .seconds(1))
            withAnimation(Motion.smooth(reduceMotion)) { hud = nil }
        }
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Label("Chat", systemImage: "chevron.left")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, Space.xs)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Back to chat")
            Spacer()
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, Space.s)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
            Spacer()
            Button { choosesLook = true } label: {
                Image(systemName: "textformat")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, Space.xxs)
                    .padding(.vertical, Space.xs)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Theme and font")
            .popover(isPresented: $choosesLook) {
                TerminalLookSheet()
                    .frame(idealWidth: 380, idealHeight: 560)
                    .presentationCompactAdaptation(.sheet)
            }
        }
        .foregroundStyle(look.text)
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.xs)
        .opacity(chromeVisible ? 1 : 0)
        .background(alignment: .top) {
            if !chromeVisible {
                Color.clear.frame(height: 56).contentShape(.rect)
                    .onTapGesture { withAnimation(Motion.smooth(reduceMotion)) { chromeVisible = true } }
            }
        }
    }

    private var sessionTitle: String? { session.map(model.tools.title(for:)) }
    private var words: TerminalWords { TerminalWords(title: sessionTitle, mac: model.mac.name) }

    /// The session's own title; the tmux name only while no session owns it yet.
    private var title: String { sessionTitle ?? name }

    private var session: RemoteSession? { model.sessions.sessions.first { $0.hosted == name } }

    private var banner: String? {
        switch terminal.phase {
        case .attaching: return "Attaching…"
        case .reconnecting: return "Reconnecting…"
        case .live:
            if let notice = terminal.notice { return notice }
            if terminal.pasting { return "Pasting…" }
            if terminal.copyMode, !terminal.canReturn { return "\(model.mac.name) is scrolling back" }
            if let size = terminal.size, size.owner == "mac" { return "Sized for \(model.mac.name)" }
            return nil
        case .ended: return nil
        }
    }

    private var backToLive: some View {
        Button { terminal.backToLive() } label: {
            VStack(spacing: 2) {
                Label("Back to Live", systemImage: "arrow.down").font(.subheadline.weight(.semibold))
                if terminal.keysHeld > 0 {
                    Text("^[\(terminal.keysHeld) key](inflect: true) waiting")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }
            .padding(.horizontal, Space.s)
            .padding(.vertical, Space.xs)
            .frame(minHeight: 44)
        }
        .buttonStyle(.glass)
        .foregroundStyle(look.text)
        .keyboardShortcut(.downArrow, modifiers: .command)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.bottom, Space.s)
        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
    }

    private func bannerView(_ text: String) -> some View {
        HStack(spacing: Space.xs) {
            if terminal.phase != .live || (terminal.pasting && terminal.notice == nil) {
                ProgressView().controlSize(.small)
                    .tint(look.text)
            }
            Text(text).font(.footnote).contentTransition(.opacity)
            if terminal.notice == text {
                Button("Dismiss", systemImage: "xmark") { terminal.notice = nil }
                    .labelStyle(.iconOnly)
                    .font(.footnote.weight(.semibold))
            }
        }
        .foregroundStyle(look.text)
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.xs)
        .glassEffect(.regular, in: .capsule)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.top, 60)
        .transition(.opacity)
    }

    /// Claude Code paints most of its screen in its own colours, so a phone theme can't fix this: only its `/theme` can.
    private func line(for lost: LostText) -> some View {
        VStack(spacing: Space.xs) {
            Text("Claude is drawing for a \(look.theme.isDark ? "light" : "dark") background.")
            if lost.promptIsFree, session?.status != .waiting {
                Button("Change Claude's Theme") { commands.run("/theme") }.buttonStyle(.glass)
            } else {
                Text("Type /theme in Claude to change it.")
            }
        }
        .font(.footnote)
        .foregroundStyle(look.text)
        .padding(Space.s)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.top, 60)
        .transition(.opacity)
    }

    /// OSC 52 from the remote side: never silently onto the clipboard.
    private func clipboard(_ text: String) {
        switch terminal.clipboard {
        case .allowed: UIPasteboard.general.string = text
        case .denied: break
        case .ask: if clipboardRequest == nil { clipboardRequest = text }
        }
    }

    private func typed() {
        lastTyped = .now
    }

    private func showSize(_ text: String) {
        withAnimation(Motion.snappy(reduceMotion)) { hud = text }
    }
}

/// tmux always asks its terminal for the mouse, so SwiftTerm would take every tap as a click and leave a hidden keyboard hidden.
/// Clicks count only while the keyboard is up; a tap brings it back.
final class PhoneTerminalView: TerminalView {
    nonisolated deinit {}

    /// VoiceOver's page up or down. The library's own knows only the lines the phone holds, and tmux leaves it one screen.
    var page: ((_ up: Bool) -> Bool)?

    /// ⇧Return adds a line instead of sending the message, as in every chat.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let newline = presses.contains {
            $0.key?.keyCode == .keyboardReturnOrEnter && $0.key?.modifierFlags.subtracting(.alphaShift) == .shift
        }
        guard newline else { return super.pressesBegan(presses, with: event) }
        terminalDelegate?.send(source: self, data: BarKey.newline.bytes(control: false)[...])
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard direction == .up || direction == .down else { return super.accessibilityScroll(direction) }
        return page?(direction == .up) ?? false
    }

    var onFocus: (() -> Void)?
    private var shownFont: (font: TerminalFont, size: Double)?
    private var shownTheme: TerminalTheme?
    private var shownCursor: TerminalCursor?
    /// What a program gets that asks for the default cursor, which tmux passes on as a steady block. The terminal may ask from its own thread.
    private nonisolated let defaultCursor = Mutex(CursorStyle.blinkBlock)

    /// Only what changed: with a new font SwiftTerm measures its cells again and drops the selection. True for a new theme.
    @discardableResult func show(_ look: TerminalLook) -> Bool {
        if shownFont?.font != look.font || shownFont?.size != look.size {
            shownFont = (look.font, look.size)
            let faces = look.font.faces(size: look.size)
            setFonts(normal: faces.normal, bold: faces.bold, italic: faces.italic, boldItalic: faces.boldItalic)
        }
        if shownCursor != look.cursor {
            shownCursor = look.cursor
            let style = look.cursor.style
            defaultCursor.withLock { $0 = style }
            // SwiftTerm does nothing when asked for the style it already has.
            setCursorStyle(style == .steadyBlock ? .blinkBlock : .steadyBlock)
            setCursorStyle(style)
        }
        guard shownTheme != look.theme else { return false }
        shownTheme = look.theme
        paint(look.theme)
        return true
    }

    nonisolated override func cursorStyleChanged(source: Terminal, newStyle: CursorStyle) {
        super.cursorStyleChanged(source: source, newStyle: newStyle == .blinkBlock || newStyle == .steadyBlock ? defaultCursor.withLock { $0 } : newStyle)
    }

    override func becomeFirstResponder() -> Bool {
        let up = super.becomeFirstResponder()
        allowMouseReporting = isFirstResponder
        if up { onFocus?() }
        return up
    }

    override func resignFirstResponder() -> Bool {
        let down = super.resignFirstResponder()
        allowMouseReporting = isFirstResponder
        return down
    }
}

struct TerminalHost: UIViewRepresentable {
    let terminal: TerminalModel
    let look: TerminalLook
    let commands: TerminalCommands
    let onFocus: () -> Void
    let onTyped: () -> Void
    let onPinch: (String) -> Void
    let onClipboard: (String) -> Void
    let onLostText: (LostText?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func view(_ look: TerminalLook) -> PhoneTerminalView {
        let view = PhoneTerminalView(frame: .zero, font: look.font.face(look.size))
        view.show(look)
        view.optionAsMetaKey = true
        view.allowMouseReporting = false
        return view
    }

    func makeUIView(context: Context) -> PhoneTerminalView {
        let view = Self.view(look)
        view.terminalDelegate = context.coordinator
        view.onFocus = { [weak coordinator = context.coordinator] in coordinator?.parent.onFocus() }
        commands.view = view
        commands.send = { [weak coordinator = context.coordinator] in coordinator?.key($0) }
        let bar = UIHostingController(rootView: KeyBar(keys: context.coordinator))
        bar.view.backgroundColor = .clear
        bar.view.frame = CGRect(x: 0, y: 0, width: 0, height: 52)
        bar.view.autoresizingMask = [.flexibleWidth]
        bar.sizingOptions = []
        view.inputAccessoryView = bar.view
        context.coordinator.view = view
        context.coordinator.scroller = TerminalScroller(view: view, terminal: terminal)
        context.coordinator.bar = bar
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch(_:))))
        terminal.output = { [weak view, weak coordinator = context.coordinator] bytes in
            coordinator?.lastOutput = .now
            view?.feed(byteArray: bytes)
            coordinator?.lookForLostText()
        }
        terminal.grid = { [weak view] in
            guard let grid = view?.terminalDimensions else { return (80, 24) }
            return (grid.cols, grid.rows)
        }
        DispatchQueue.main.async { view.becomeFirstResponder() }
        return view
    }

    func updateUIView(_ view: PhoneTerminalView, context: Context) {
        context.coordinator.parent = self
        if case .ended = terminal.phase, view.isFirstResponder { view.resignFirstResponder() }
        if view.show(look) { context.coordinator.lookForLostText() }
        if let size = terminal.size, terminal.phase == .live {
            let grid = view.terminalDimensions
            if grid.cols != size.cols || grid.rows != size.rows, size.owner == "mac" {
                context.coordinator.applyingMacSize = true
                view.resize(cols: size.cols, rows: size.rows)
                context.coordinator.applyingMacSize = false
            }
        }
    }

    static func dismantleUIView(_ view: PhoneTerminalView, coordinator: Coordinator) {
        coordinator.parent.terminal.output = nil
        coordinator.scroller?.stop()
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate, KeyBarKeys {
        nonisolated deinit {}

        var parent: TerminalHost
        weak var view: PhoneTerminalView?
        var bar: UIHostingController<KeyBar>?
        var scroller: TerminalScroller?
        var applyingMacSize = false
        /// The terminal answers some output itself (cursor position, device attributes); that isn't typing.
        var lastOutput = Date.distantPast
        private var resizeTask: Task<Void, Never>?
        private var pinchStart = 13.0
        private var lostTextCheck: Task<Void, Never>?

        init(_ parent: TerminalHost) { self.parent = parent }

        /// A while after the last change, and once however much arrives meanwhile: a program that follows the terminal has
        /// drawn itself again by then.
        func lookForLostText() {
            guard lostTextCheck == nil else { return }
            lostTextCheck = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                self.lostTextCheck = nil
                guard let view = self.view else { return }
                self.parent.onLostText(self.parent.look.theme.hides(view.fixedTextColours) ? LostText(promptIsFree: view.promptIsFree) : nil)
            }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            // The library writes a wheel step for every row a finger passes. TerminalScroller sends ours, which can also be stopped.
            if TermMouse.isReport(data), TermMouse.isWheel(data) || parent.terminal.holdsKeys { return }
            parent.terminal.send(Data(data))
            if Date.now.timeIntervalSince(lastOutput) > 0.1 { parent.onTyped() }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard !applyingMacSize else { return }
            resizeTask?.cancel()
            resizeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                self?.parent.terminal.resize(cols: newCols, rows: newRows)
            }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
            guard let url = URL(string: request.link), AgentLink.opens(url) else { return }
            UIApplication.shared.open(url)
        }
        func bell(source: TerminalView) {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        func clipboardCopy(source: TerminalView, content: Data) {
            parent.onClipboard(String(decoding: content, as: UTF8.self))
        }
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

        var control: Bool {
            get { view?.controlModifier ?? false }
            set { view?.controlModifier = newValue }
        }

        func key(_ bytes: [UInt8]) {
            parent.terminal.send(bytes)
            parent.onTyped()
        }

        func hideKeyboard() { view?.resignFirstResponder() }

        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began: pinchStart = parent.look.size
            case .changed:
                let size = min(TerminalLook.sizes.upperBound, max(TerminalLook.sizes.lowerBound, (pinchStart * gesture.scale).rounded()))
                guard size != parent.look.size else { return }
                parent.look.size = size
                if let grid = view?.terminalDimensions { parent.onPinch("\(Int(size)) pt · \(grid.cols)×\(grid.rows)") }
            default: break
            }
        }
    }
}
