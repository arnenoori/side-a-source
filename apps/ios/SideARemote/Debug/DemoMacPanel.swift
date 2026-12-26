#if DEBUG
import Foundation
import SideAProtocol

/// Launch flags for the computer panel, beside `--mac-state`, so each state a card can show has a screenshot.
/// `--mac-panel` opens the panel at launch: on the cards, with `--mac-panel-rename <n>` the n-th computer's Rename sheet over
/// them, or on that computer's page (`--mac-panel-detail <n>`) or its name's (`--mac-panel-name <n>`). The rest change the last
/// computer: `--mac-route wifi|tailscale|relay`, `--mac-pressure warning|critical`, `--mac-battery <percent>`
/// (a laptop off power), `--mac-state <state>` (`applyState`), and `--mac-unseen-days <n>` (last seen that long ago).
/// `--mac-shown <n>` filters the list to the n-th computer. A Linux host (`--demo-linux`) reports no power, memory or
/// Keep Awake, as `sidead` doesn't.
/// `--demo-screen` and `--mac-needs-keys` live in `MacTools`.
enum DemoMacPanel {
    private static let arguments = ProcessInfo.processInfo.arguments
    private static var opened = false

    private static func value(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// True once, for the first chip that asks: Sessions and Accounts each have one.
    static func takeOpen() -> Bool {
        guard arguments.contains("--mac-panel"), !opened else { return false }
        opened = true
        return true
    }

    static func detail(in root: AppRoot) -> String? { mac(after: "--mac-panel-detail", in: root) }
    static func nameEditor(in root: AppRoot) -> String? { mac(after: "--mac-panel-name", in: root) }
    static func renaming(in root: AppRoot) -> String? { mac(after: "--mac-panel-rename", in: root) }

    private static func mac(after flag: String, in root: AppRoot) -> String? {
        guard let index = value(after: flag).flatMap(Int.init), root.macs.indices.contains(index) else { return nil }
        return root.macs[index].macID
    }

    static func apply(to root: AppRoot) {
        let macs = root.macs
        // `--mac-shown <n>`: the list, and the chip, show the n-th computer alone.
        if let index = value(after: "--mac-shown").flatMap(Int.init), macs.indices.contains(index) { root.shown = macs[index].macID }
        // `--mac-names "A,B"`, `--mac-routes relay,wifi`, `--mac-kinds macos,linux`, `--mac-tags "Work:blue,Server:orange"`,
        // and `--mac-nicknames "Work,,Build"` configure each computer in order; `--mac-laptops` makes every Mac a laptop.
        let names = value(after: "--mac-names")?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
        let routes = value(after: "--mac-routes")?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
        let kinds = value(after: "--mac-kinds")?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
        let tags = value(after: "--mac-tags")?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
        let nicknames = value(after: "--mac-nicknames")?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
        for (index, model) in macs.enumerated() {
            if index < names.count, !names[index].isEmpty { model.mac.reportedName = names[index] }
            if index < routes.count { model.mac.route = route(routes[index]) ?? model.mac.route }
            if index < kinds.count, let kind = kind(kinds[index]) { model.mac.kind = kind }
            if index < nicknames.count, !nicknames[index].isEmpty { model.mac.nickname = nicknames[index] }
            if index < tags.count, !tags[index].isEmpty { applyTag(tags[index], to: model.mac) }
            if arguments.contains("--mac-laptops"), model.mac.kind.isMac { model.mac.portable = true }
        }
        for model in macs where !model.mac.kind.isMac {
            model.mac.onPower = nil
            model.mac.memoryUsed = nil
            model.mac.memoryTotal = nil
            model.mac.keepAwake = nil
        }
        guard let mac = macs.last?.mac else { return }
        mac.route = value(after: "--mac-route").flatMap(route) ?? mac.route
        applyVitals(to: mac)
        applyState(to: mac)
        if let days = value(after: "--mac-unseen-days").flatMap(Double.init) { mac.lastSeen = .now.addingTimeInterval(-days * 86_400) }
    }

    private static func kind(_ name: String) -> HostOS? {
        switch name.lowercased() {
        case "macos", "mac": .macos
        case "linux": .linux
        case "wsl": .wsl
        case "windows": .windows
        default: nil
        }
    }

    private static func applyTag(_ spec: String, to mac: MacConnection) {
        let parts = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        if !parts[0].isEmpty { mac.tagLabel = parts[0] }
        if parts.count > 1, let color = MacTagColor(rawValue: parts[1].lowercased()) { mac.tagColor = color }
    }

    private static func route(_ name: String) -> MacConnection.Route? {
        switch name {
        case "wifi": .wifi
        case "tailscale": .tailscale
        case "relay": .relay
        default: nil
        }
    }

    /// `--mac-state`: last seen four minutes ago, in one of these states, or out of reach for any other word.
    private static func applyState(to mac: MacConnection) {
        guard let state = value(after: "--mac-state") else { return }
        mac.lastSeen = .now.addingTimeInterval(-4 * 60)
        switch state {
        case "stale":
            mac.state = .offline(.macUnreachable)
            mac.state = .reconnecting(since: mac.lastSeen)
        // Trying, for a screenshot: it reads as on its way back for a minute rather than eight seconds, and at once, as
        // after a computer that couldn't be reached.
        case "reconnecting":
            mac.state = .offline(.macUnreachable)
            mac.state = .reconnecting(since: .now.addingTimeInterval(60))
        case "connecting": mac.state = .connecting
        case "tailscale": mac.state = .offline(.tailscaleOff)
        case "local-network": mac.state = .offline(.localNetworkOff)
        case "no-network": mac.state = .offline(.noNetwork)
        case "revoked": mac.state = .offline(.revoked)
        case "relay-refused": mac.state = .offline(.relayRefused)
        case "key": mac.state = .offline(.keyChanged)
        case "asleep": mac.state = .offline(.macAsleep)
        case "quit": mac.state = .offline(.macQuit)
        case "off": mac.state = .offline(.remoteOff)
        case "not-responding": mac.state = .offline(.notResponding)
        case "incompatible": mac.state = .offline(.incompatible(installed: "0.5.12"))
        case "outdated": mac.state = .offline(.appOutdated)
        // The reconnect every return to the app makes: down for a second and a half, then back.
        case "blip":
            mac.lastSeen = .now
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                mac.state = .reconnecting(since: .now)
                try? await Task.sleep(for: .seconds(1.5))
                mac.state = .live
            }
        default: mac.state = .offline(.macUnreachable)
        }
    }

    private static func applyVitals(to mac: MacConnection) {
        switch value(after: "--mac-pressure") {
        case "warning": mac.memoryPressure = .warning; mac.memoryUsed = 33.1
        case "critical": mac.memoryPressure = .critical; mac.memoryUsed = 35.2
        default: break
        }
        if let battery = value(after: "--mac-battery").flatMap(Int.init) {
            mac.onPower = false
            mac.battery = battery
            mac.portable = true
        }
    }
}
#endif
