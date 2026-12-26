import SideACore

/// What Settings › iPhone › Connection says about reaching this Mac, worked out in one place from what is up. While the
/// relay works nothing else is needed, so nothing is asked for.
struct Reach: Equatable {
    enum Way: Equatable {
        case anywhere, tailscale, wifi, tailscaleAndWiFi, unreachable

        var text: String {
            switch self {
            case .anywhere: "Reachable from anywhere"
            case .tailscale: "Reachable over Tailscale"
            case .wifi: "Reachable on this Wi-Fi"
            case .tailscaleAndWiFi: "Reachable over Tailscale and on this Wi-Fi"
            case .unreachable: "This Mac can't be reached"
            }
        }
    }
    /// `asks`: the row has a button to press. `says`: it only states how it is.
    enum Row: Equatable { case hidden, says, asks }

    /// Nil while Remote starts, and while the row in place of the pairing button, or the firewall's, says what is wrong.
    let way: Way?
    let tailscale: Row
    let tailscaleOnPhone: Row
    let firewall: Row

    init(readiness: RemoteController.PairReadiness, relayOn: Bool, relay: TunnelClient.Status, tailscale status: TailscaleStatus?,
         tailnet: Bool, wifi: Bool, firewallBlocks: Bool) {
        let relayWorks = relay == .connected
        let relayFails = if case .waiting = relay { true } else { false }
        way = switch (relayWorks, tailnet && !firewallBlocks, wifi && !firewallBlocks) {
        case (true, _, _): .anywhere
        case (_, true, true): .tailscaleAndWiFi
        case (_, true, false): .tailscale
        case (_, false, true): .wifi
        default: relayFails && readiness == .starting ? .unreachable : nil
        }
        tailscale = switch status?.state {
        case nil: relayOn ? .hidden : .asks
        case .notInstalled: relayOn && !relayFails ? .hidden : .asks
        case .stopped, .needsLogin: relayWorks ? .says : .asks
        case .noAddress, .ready: .says
        }
        tailscaleOnPhone = !relayOn && status?.state == .ready && status?.phones.isEmpty == true ? .asks : .hidden
        firewall = !firewallBlocks || (relayWorks && !tailnet && !wifi) ? .hidden : relayWorks ? .says : .asks
    }
}

extension RemoteController {
    var reach: Reach {
        Reach(readiness: pairReadiness, relayOn: anywhereOn && relayURL != nil, relay: tunnelStatus, tailscale: tailscale,
              tailnet: boundTailnet.contains { listening[$0] == .ready }, wifi: boundLAN.contains { listening[$0] == .ready },
              firewallBlocks: firewall?.blocksPhones == true)
    }
}
