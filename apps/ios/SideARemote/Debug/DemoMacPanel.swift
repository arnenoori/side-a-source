#if DEBUG
import Foundation
import SideAProtocol

/// Launch flags for the computer panel, beside `--mac-state`, so each state a card can show has a screenshot.
/// `--mac-panel` opens the panel at launch and `--mac-panel-detail <n>` the n-th computer's page in it. The rest change
/// the last computer: `--mac-route wifi|tailscale|relay`, `--mac-pressure warning|critical`, `--mac-battery <percent>`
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

    static func detail(in root: AppRoot) -> String? {
        guard let index = value(after: "--mac-panel-detail").flatMap(Int.init), root.macs.indices.contains(index) else { return nil }
        return root.macs[index].macID
    }

    static func apply(to root: AppRoot) {
        let macs = root.macs
        // `--mac-shown <n>`: the list, and the chip, show the n-th computer alone.
        if let index = value(after: "--mac-shown").flatMap(Int.init), macs.indices.contains(index) { root.shown = macs[index].macID }
        for model in macs where !model.mac.kind.isMac {
            model.mac.onPower = nil
            model.mac.memoryUsed = nil
            model.mac.memoryTotal = nil
            model.mac.keepAwake = nil
        }
        // `--mac-names "A,B"` and `--mac-routes relay,wifi` name and route each computer in order; `--mac-laptops` makes
        // every one a laptop, for two that look alike.
        let names = value(after: "--mac-names")?.split(separator: ",").map(String.init) ?? []
        let routes = value(after: "--mac-routes")?.split(separator: ",").map(String.init) ?? []
        for (index, model) in macs.enumerated() {
            if index < names.count { model.mac.reportedName = names[index] }
            if index < routes.count { model.mac.route = route(routes[index]) ?? model.mac.route }
            if arguments.contains("--mac-laptops") { model.mac.portable = true }
        }
        guard let mac = macs.last?.mac else { return }
        mac.route = value(after: "--mac-route").flatMap(route) ?? mac.route
        applyVitals(to: mac)
        applyState(to: mac)
        if let days = value(after: "--mac-unseen-days").flatMap(Double.init) { mac.lastSeen = .now.addingTimeInterval(-days * 86_400) }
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
        case "stale": mac.state = .reconnecting(since: mac.lastSeen)
        // Trying, for a screenshot: it reads as on its way back for a minute rather than eight seconds.
        case "reconnecting": mac.state = .reconnecting(since: .now.addingTimeInterval(60))
        case "connecting": mac.state = .connecting
        case "tailscale": mac.state = .offline(.tailscaleOff)
        case "no-network": mac.state = .offline(.noNetwork)
        case "revoked": mac.state = .offline(.revoked)
        case "relay-refused": mac.state = .offline(.relayRefused)
        case "key": mac.state = .offline(.keyChanged)
        case "asleep": mac.state = .offline(.macAsleep)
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
