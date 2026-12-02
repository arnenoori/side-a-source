import AppKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import SwiftUI
import Testing

/// Pictures of Settings, light and dark, for design review and for pixel comparisons between rounds:
/// `SIDEA_SETTINGS_SHOTS=~/scratch/shots SIDEA_SETTINGS_PREFIX=sidebar swift test --filter settingsShots`. Skipped
/// otherwise. The window is a titled one with the sidebar and toolbar SwiftUI gives it, drawn far off screen; each
/// pane is also drawn alone at full height, so rows below the fold are pictured too.
private let shots = ProcessInfo.processInfo.environment["SIDEA_SETTINGS_SHOTS"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
/// Names a round of pictures, so a later round sits beside an earlier one.
private let prefix = ProcessInfo.processInfo.environment["SIDEA_SETTINGS_PREFIX"] ?? "settings"

@MainActor private func png(_ view: NSView) throws -> Data {
    view.layoutSubtreeIfNeeded()
    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: rep)
    return try #require(rep.representation(using: .png, properties: [:]))
}

private func write(_ data: Data, _ name: String, dark: Bool) throws {
    guard let shots else { return }
    try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
    try data.write(to: shots.appendingPathComponent("\(prefix)-\(name)-\(dark ? "dark" : "light").png"))
}

/// The view alone, in a borderless window.
@MainActor private func shoot(_ view: some View, _ name: String, size: CGSize) async throws {
    guard shots != nil else { return }
    _ = NSApplication.shared
    for dark in [false, true] {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- a screenshot, not an assertion: AppKit gives no signal that the window has drawn
        try await Task.sleep(for: .milliseconds(1200))
        try write(try png(host), name, dark: dark)
        window.orderOut(nil)
    }
}

/// Settings in a titled window like the one the Settings scene opens, toolbar and title bridged from SwiftUI, with its
/// title bar drawn too. With `sheet`, what the window presents is drawn over it where AppKit attached it.
@MainActor private func shootWindow(_ store: AccountStore, _ name: String, updates: Updates, defaults: UserDefaults, search: String = "",
                                    submit: Bool = false, sheet: String? = nil, zoom: Bool = false, before: () -> Void = {}) async throws {
    guard shots != nil else { return }
    _ = NSApplication.shared
    for dark in [false, true] {
        before()
        let root = SettingsView(store: store, updates: updates)
            .sheet(isPresented: .constant(sheet != nil)) { if let sheet { AccountSheet(store: store, id: sheet) } }
            .defaultAppStorage(defaults)
        let controller = NSHostingController(rootView: root)
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: SettingsWindow.width, height: SettingsWindow.height),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentViewController = controller
        window.toolbarStyle = .unified
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        if !search.isEmpty {
            let before = store.settingsTab
            let field = try type(search, in: window)
            // Return once the highlighted result is the pane shown beside it.
            if submit {
                try #require(await eventually { store.settingsTab != before })
                try press(.insertNewline, in: field)
            }
        }
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- a screenshot, not an assertion: AppKit gives no signal that the window has drawn
        try await Task.sleep(for: .milliseconds(1500))
        let frame = try #require(window.contentView?.superview)
        var data = try drawSidebar(of: frame, over: try png(frame), dimmed: window.attachedSheet != nil)
        // The sidebar alone at four pixels to a point, to check the icons against their labels.
        if zoom { try write(try drawSidebar(of: frame, over: data, zoom: 4), "\(name)-zoom", dark: dark) }
        if sheet != nil, let attached = window.attachedSheet, let sheetFrame = attached.contentView?.superview {
            data = try composite(data, over: window.frame, sheet: try png(sheetFrame), at: attached.frame)
        }
        try write(data, name, dark: dark)
        window.attachedSheet.map { window.endSheet($0) }
        window.orderOut(nil)
    }
}

/// AppKit draws a window's views into a bitmap, but not the glass the sidebar floats on, and draws the list inside it
/// only when asked for the list itself. So the sidebar is drawn piece by piece over the window's picture: the window's
/// background where the glass is, a flat panel for the glass, then the search field, the list and the window buttons
/// as AppKit draws each. The selected row is drawn as in a window in front, since a window off screen is never key.
@MainActor private func drawSidebar(of frame: NSView, over base: Data, zoom: CGFloat? = nil, dimmed: Bool = false) throws -> Data {
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    func named(_ view: NSView, _ part: String) -> Bool { String(describing: type(of: view)).contains(part) }
    guard let glass = all(frame).first(where: { named($0, "NSGlassEffectView") && $0.frame.height > 200 }),
          let list = all(glass).compactMap({ $0 as? NSTableView }).first else { return base }
    let under = try #require(NSBitmapImageRep(data: base))
    func place(_ view: NSView) -> CGRect {
        let rect = view.convert(view.bounds, to: frame)
        return frame.isFlipped ? CGRect(x: rect.minX, y: frame.bounds.height - rect.maxY, width: rect.width, height: rect.height) : rect
    }
    let glassRect = place(glass)
    // With `zoom`, the sidebar alone, that many pixels to a point; otherwise the whole window at its own scale.
    let area = zoom == nil ? CGRect(origin: .zero, size: frame.bounds.size) : glassRect
    let scale = zoom ?? CGFloat(under.pixelsWide) / frame.bounds.width
    let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(area.width * scale), pixelsHigh: Int(area.height * scale),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0))
    rep.size = area.size
    let dark = frame.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    func draw(_ view: NSView, clip: CGRect? = nil, vibrant: Bool = false, selected: [CGRect] = []) throws {
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * scale),
                                                  pixelsHigh: Int(view.bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        if vibrant {
            lighten(image, from: 42 * scale, badge: 40 * scale, dark: dark, selected: selected.map { Int($0.minY * scale)..<Int($0.maxY * scale) })
        }
        NSGraphicsContext.saveGraphicsState()
        if let clip { NSBezierPath(rect: clip).addClip() }
        image.draw(in: place(view), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }
    // What's beside the sidebar at the bottom is the window's own background.
    let sample = under.colorAt(x: Int((glassRect.maxX + 12) * CGFloat(under.pixelsWide) / frame.bounds.width), y: under.pixelsHigh - 8)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSAffineTransform(transform: AffineTransform(translationByX: -area.minX, byY: -area.minY)).concat()
    if zoom == nil { under.draw(in: area) }
    (sample ?? .windowBackgroundColor).setFill()
    glassRect.fill()
    let panel = NSBezierPath(roundedRect: glassRect.insetBy(dx: 6, dy: 6), xRadius: 16, yRadius: 16)
    NSColor(white: dark ? 0.19 : 0.945, alpha: 1).setFill()
    panel.fill()
    NSColor(white: dark ? 1 : 0, alpha: dark ? 0.1 : 0.08).setStroke()
    panel.lineWidth = 1
    panel.stroke()
    for field in all(glass) where named(field, "SettingsSearchField") { try draw(field) }
    let selected = list.selectedRowIndexes.compactMap { list.rowView(atRow: $0, makeIfNecessary: false) }
    let materials = selected.flatMap { all($0).compactMap { $0 as? NSVisualEffectView } }
    for row in selected {
        row.isEmphasized = true
        for material in materials { material.isHidden = true }
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: place(row).insetBy(dx: 10, dy: 0), xRadius: 8, yRadius: 8).fill()
    }
    try draw(list, clip: list.enclosingScrollView.map(place), vibrant: true, selected: selected.map(\.frame))
    for material in materials { material.isHidden = false }
    for button in all(frame) where named(button, "ThemeWidgetView") { try draw(button) }
    // A sheet dims the window behind it, by as much as the detail darkens with one up: 16% light, 21% dark.
    if dimmed {
        NSColor(white: 0, alpha: dark ? 0.21 : 0.16).setFill()
        glassRect.fill(using: .sourceOver)
    }
    NSGraphicsContext.restoreGraphicsState()
    return try #require(rep.representation(using: .png, properties: [:]))
}

/// Vibrancy, which only the window server applies, turns a dark sidebar's grey labels light and a selected row's label
/// white; drawn into a bitmap they stay dark, and the selected one pale and part transparent. Right of the icons, this
/// turns the grey (not the colour) of each pixel from dark to light in dark mode, and a selected label white, each pixel
/// by its share of the label's most opaque one, so strokes keep their width. The badge's slot at the end is left as drawn.
private func lighten(_ image: NSBitmapImageRep, from left: CGFloat, badge: CGFloat, dark: Bool, selected: [Range<Int>]) {
    func label(_ color: NSColor) -> Bool {
        let (r, g, b) = (color.redComponent, color.greenComponent, color.blueComponent)
        return b > r + 0.1 || (r + g + b) / 3 > 0.55
    }
    let column = Int(left)..<max(Int(left), image.pixelsWide - Int(badge))
    var peak: CGFloat = 0
    for range in selected {
        for y in range.clamped(to: 0..<image.pixelsHigh) {
            for x in column {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), label(color) else { continue }
                peak = max(peak, color.alphaComponent)
            }
        }
    }
    for y in 0..<image.pixelsHigh {
        let chosen = selected.contains { $0.contains(y) }
        guard dark || chosen else { continue }
        for x in chosen ? column : Int(left)..<image.pixelsWide {
            guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0 else { continue }
            let (r, g, b) = (color.redComponent, color.greenComponent, color.blueComponent)
            let light = (r + g + b) / 3
            let value: CGFloat, alpha: CGFloat
            if chosen {
                guard label(color) else { continue }
                (value, alpha) = (1, min(1, color.alphaComponent / max(peak, 0.01)))
            } else {
                guard max(r, g, b) - min(r, g, b) < 0.08, light < 0.6 else { continue }
                (value, alpha) = (1 - light, color.alphaComponent)
            }
            image.setColor(NSColor(deviceRed: value, green: value, blue: value, alpha: alpha), atX: x, y: y)
        }
    }
}

/// Types into the sidebar's search field the way AppKit tells its delegate about a keystroke.
@MainActor private func type(_ text: String, in window: NSWindow) throws -> NSSearchField {
    func field(in view: NSView) -> NSSearchField? {
        (view as? NSSearchField) ?? view.subviews.lazy.compactMap(field).first
    }
    let search = try #require(window.contentView.flatMap(field), "the search field")
    search.stringValue = text
    search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
    return search
}

/// A key the search field passes its delegate as a command, Return say.
@MainActor private func press(_ command: Selector, in field: NSSearchField) throws {
    let delegate = try #require(field.delegate as? NSControlTextEditingDelegate)
    _ = delegate.control?(field, textView: NSTextView(), doCommandBy: command)
}

private extension Selector {
    static let insertNewline = #selector(NSResponder.insertNewline(_:))
}

/// Draws a sheet's picture onto its window's, where the sheet sits in screen coordinates.
@MainActor private func composite(_ base: Data, over frame: CGRect, sheet: Data, at sheetFrame: CGRect) throws -> Data {
    let under = try #require(NSBitmapImageRep(data: base)), over = try #require(NSBitmapImageRep(data: sheet))
    let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: under.pixelsWide, pixelsHigh: under.pixelsHigh, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                            bitsPerPixel: 0))
    rep.size = frame.size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    under.draw(in: CGRect(origin: .zero, size: frame.size))
    let rect = CGRect(origin: CGPoint(x: sheetFrame.minX - frame.minX, y: sheetFrame.minY - frame.minY), size: sheetFrame.size)
    // The sheet's window rounds its corners and casts a shadow, neither of which its views draw.
    let corners = NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowBlurRadius = 24
    shadow.shadowOffset = CGSize(width: 0, height: -6)
    shadow.shadowColor = NSColor(white: 0, alpha: 0.3)
    shadow.set()
    NSColor.black.setFill()
    corners.fill()
    NSGraphicsContext.restoreGraphicsState()
    corners.addClip()
    over.draw(in: rect)
    NSGraphicsContext.restoreGraphicsState()
    return try #require(rep.representation(using: .png, properties: [:]))
}

/// A demo store whose scan for Python, Claude Code, Codex and tmux has answered, so its result can't land between
/// two pictures.
@MainActor private func scanned() async throws -> AccountStore {
    let store = AccountStore.forTest()
    try #require(await eventually { store.dependencies.claude.state != .checking })
    return store
}

/// Remote on, on a keychain file of the test's own, serving on loopback, with `phones` paired and one linked computer.
@MainActor private func remoteOn(_ store: AccountStore, phones: Int) async throws -> (TestKeychain, RemoteController) {
    let keychain = try TestKeychain()
    let endpoint = Endpoint(macID: "studio", baseURL: try #require(URL(string: "https://127.0.0.1:1")), serverKeyHash: "pin", name: "Studio Mac")
    try keychain.store.writeComputers(JSONEncoder().encode([LinkedComputer(id: "studio", name: "Studio Mac", endpoint: endpoint, token: "t", linked: 0)]))
    let remote = RemoteController(store: store, keychain: keychain.store, addresses: ["127.0.0.1"], port: freePort())
    store.remote = remote
    remote.signs = { _ in true }
    remote.on = true
    remote.start()
    try #require(await eventually { remote.pairReadiness == .ready })
    for n in 0..<phones {
        try remote.devices.add(RemoteDevice(id: "phone\(n)", name: "Alex's iPhone", model: "iPhone", system: "", app: "", build: 1, hash: Data(count: 32),
                                            secretHash: "s", created: 1, lastSeen: Date().timeIntervalSince1970 - 3_600), replacing: nil)
    }
    return (keychain, remote)
}

@MainActor @ViewBuilder private func pane(_ tab: SettingsTab, store: AccountStore, updates: Updates) -> some View {
    switch tab {
    case .accounts: AccountsSettings(store: store)
    case .autopilot: AutopilotSettings(store: store)
    case .pool: PoolSettings(store: store)
    case .usage: UsageSettings(store: store)
    case .sessions: SessionsSettings(store: store)
    case .terminal: TerminalSettings(store: store)
    case .notch: NotchSettings(store: store)
    case .notifications: NotificationSettings(store: store)
    case .iphone: RemoteSettings(store: store)
    case .computers: ComputersPane(store: store)
    case .general: GeneralSettings(store: store, updates: updates)
    }
}

@MainActor @Test(.enabled(if: shots != nil), .timeLimit(.minutes(15))) func settingsShots() async throws {
    let updates = Updates()
    let defaults = temporaryDefaults()
    for key in [Island.onKey, Island.finishedKey] { defaults.set(true, forKey: key) }

    // One account to sign in to again, a paired iPhone and a linked computer, the notch on: each pane as it looks in use.
    let store = try await scanned()
    let saved = store.settingsTab
    defer { store.settingsTab = saved }
    store.config.accounts[2].ready = false
    store.island.installed[.claude] = true
    let (keychain, remote) = try await remoteOn(store, phones: 1)
    defer { remote.server?.stop(); _ = keychain }
    store.settingsRoute.markFor = .seconds(600)
    for (index, tab) in SettingsTab.allCases.enumerated() {
        store.settingsTab = tab
        try await shootWindow(store, "\(index + 1)-\(tab.rawValue)", updates: updates, defaults: defaults)
        try await shoot(pane(tab, store: store, updates: updates).defaultAppStorage(defaults).environment(store.settingsRoute),
                        "\(index + 1)-\(tab.rawValue)-full", size: CGSize(width: 520, height: 1_800))
    }

    // Search: the results for a query, the pane of the highlighted one beside them, then where Return on it lands.
    // Each from Accounts, in light and in dark.
    for query in ["notch", "sleep"] {
        try await shootWindow(store, "search-\(query)", updates: updates, defaults: defaults, search: query) { store.settingsTab = .accounts }
    }
    try await shootWindow(store, "search-landed", updates: updates, defaults: defaults, search: "updates", submit: true) { store.settingsTab = .accounts }

    // The account sheet, from the ⓘ on an account's row: one in use, one to sign in to again.
    store.settingsTab = .accounts
    try await shootWindow(store, "account", updates: updates, defaults: defaults, sheet: store.config.accounts[0].id)
    try await shootWindow(store, "account-signin", updates: updates, defaults: defaults, sheet: store.config.accounts[2].id)

    // Remote on with no iPhone paired: the badges and the pair row they stand for.
    let unpaired = try await scanned()
    unpaired.config.accounts[1].ready = false
    let (keychain2, remote2) = try await remoteOn(unpaired, phones: 0)
    defer { remote2.server?.stop(); _ = keychain2 }
    unpaired.settingsTab = .iphone
    try await shootWindow(unpaired, "badges", updates: updates, defaults: defaults, zoom: true)

    // Remote off: Computers offers the way to it.
    let off = try await scanned()
    off.settingsTab = .computers
    try await shootWindow(off, "computers-remote-off", updates: updates, defaults: defaults)

    // States a pane shows only after a click: Notch with finished sessions off, and Pool's question before it turns on.
    defaults.set(false, forKey: Island.finishedKey)
    try await shoot(pane(.notch, store: store, updates: updates).defaultAppStorage(defaults).environment(store.settingsRoute),
                    "7-notch-finish-off-full", size: CGSize(width: 520, height: 1_100))
    defaults.set(true, forKey: Island.finishedKey)
    try await shootPresenting(PoolSettings(store: off, confirming: true), "pool-confirm", size: CGSize(width: 520, height: 420))

    // Every tile at 80 pt, side by side, to measure each glyph against its tile.
    try await shoot(HStack(spacing: 20) { ForEach(SettingsTab.allCases, id: \.self) { SettingsTile(tab: $0, size: 80) } }.padding(20),
                    "tiles", size: CGSize(width: 1_140, height: 120))
}

/// A view in a titled window, with what it presents (an alert, say) drawn over it where AppKit attached it.
@MainActor private func shootPresenting(_ view: some View, _ name: String, size: CGSize) async throws {
    guard shots != nil else { return }
    _ = NSApplication.shared
    for dark in [false, true] {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: view.frame(width: size.width, height: size.height))
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- a screenshot, not an assertion: AppKit gives no signal that the window has drawn
        try await Task.sleep(for: .milliseconds(1500))
        let frame = try #require(window.contentView?.superview)
        var data = try png(frame)
        if let attached = window.attachedSheet, let sheetFrame = attached.contentView?.superview {
            data = try composite(data, over: window.frame, sheet: try png(sheetFrame), at: attached.frame)
        }
        try write(data, name, dark: dark)
        window.attachedSheet.map { window.endSheet($0) }
        window.orderOut(nil)
    }
}
