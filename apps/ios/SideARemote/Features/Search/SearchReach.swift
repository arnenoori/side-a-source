import Foundation
import SideAProtocol
import SideARemoteShared

/// Which Macs answered a search and which couldn't, so "No Results" is said only when every one of them looked.
struct SearchReach: Equatable {
    struct Missed: Equatable {
        enum Why: Equatable {
            /// Out of reach, in this state.
            case away(MacConnection.State)
            /// Its Side A is from before search, or its kind has none.
            case tooOld, cannot
            /// It was asked and answered with an error.
            case failed
        }

        let id: String
        let name: String
        let kind: HostOS
        let why: Why

        /// What brings it back to a search, where the phone can do it.
        var fix: ConnectionNotice.Action? {
            switch why {
            case .away(.offline(let reason)): reason.action
            case .away: .tryAgain
            case .tooOld, .cannot, .failed: nil
            }
        }

        /// Away in a way "offline" says in full; the rest (removed, too old to connect, Tailscale off on this phone) need their own words.
        fileprivate var isOffline: Bool {
            guard case .away(let state) = why else { return false }
            if case .offline(let reason) = state { return [.macAsleep, .macUnreachable, .noNetwork].contains(reason) }
            return true
        }

        fileprivate var isAsleep: Bool { why == .away(.offline(.macAsleep)) }
        fileprivate var noNetwork: Bool { why == .away(.offline(.noNetwork)) }

        fileprivate var trouble: String? {
            guard !isOffline, case .away(.offline(let reason)) = why else { return nil }
            let message = reason.message(mac: name)
            return message.hasSuffix(".") ? message : message + "."
        }

        fileprivate var symbol: String {
            switch why {
            case .away(.offline(let reason)): reason.symbol
            case .away: MacConnection.Offline.macUnreachable.symbol
            case .tooOld, .cannot: MacConnection.Offline.incompatible(installed: nil).symbol
            case .failed: "exclamationmark.triangle"
            }
        }
    }

    enum Action: Equatable {
        case searchAgain
        case fix(ConnectionNotice.Action)

        var title: String {
            switch self {
            case .searchAgain: "Try Again"
            case .fix(let fix): fix.title
            }
        }
    }

    struct Line: Equatable {
        let symbol: String
        let text: String
    }

    var searched: [String] = []
    var missed: [Missed] = []

    /// Over an empty list. With nothing searched it says why; with one Mac searched it says where nothing was found.
    func title(_ query: String) -> String {
        let noResults = "No Results for “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”"
        if searched.count == 1 { return "Nothing on \(searched[0])" }
        guard searched.isEmpty else { return noResults }
        if !missed.isEmpty, missed.allSatisfy(\.noNetwork) { return "Can't search while this \(ThisDevice.kind) is offline" }
        guard missed.count == 1, let only = missed.first else {
            return "Can't search your \(missed.map(\.kind).shared.plural)" + (missed.allSatisfy(\.isOffline) ? " while they're offline" : "")
        }
        switch only.why {
        case .tooOld: return "Update Side A on \(only.name) to search its past sessions"
        case .cannot: return noResults
        case .failed: return "Couldn't search \(only.name)"
        case .away: return "Can't search \(only.name)" + (only.isAsleep ? " while it's asleep" : only.isOffline ? " while it's offline" : "")
        }
    }

    /// Under the title, unless the title has said it all.
    var detail: String? {
        if searched.isEmpty {
            if missed.allSatisfy(\.isOffline) { return nil }
            if missed.count == 1, let only = missed.first, only.why != .cannot { return only.trouble }
        }
        let said = (lines + unable).map(\.text)
        return said.isEmpty ? nil : said.joined(separator: "\n")
    }

    /// A sentence for the Macs missed for one reason, under the results.
    var lines: [Line] {
        var lines: [Line] = []
        let offline = missed.filter(\.isOffline)
        if let first = offline.first {
            if offline.allSatisfy(\.noNetwork) {
                lines.append(Line(symbol: first.symbol, text: "This \(ThisDevice.kind) is offline, so past sessions weren't searched."))
            } else {
                let state = offline.allSatisfy(\.isAsleep) ? "asleep" : "offline"
                lines.append(Line(symbol: first.symbol, text: offline.count == 1
                    ? "\(first.name) is \(state), so its past sessions weren't searched."
                    : "\(Self.names(offline)) are \(state), so their past sessions weren't searched."))
            }
        }
        for mac in missed {
            if let trouble = mac.trouble { lines.append(Line(symbol: mac.symbol, text: "\(mac.name) wasn't searched. \(trouble)")) }
        }
        let old = missed.filter { $0.why == .tooOld }
        if let first = old.first {
            lines.append(Line(symbol: first.symbol, text: "Update Side A on \(Self.names(old)) to search \(old.count == 1 ? "its" : "their") past sessions."))
        }
        for mac in missed where mac.why == .failed {
            lines.append(Line(symbol: mac.symbol, text: "Past sessions on \(mac.name) couldn't be searched."))
        }
        return lines
    }

    /// Hosts with no search of past sessions at all: said where nothing was found, not under every search's results.
    private var unable: [Line] {
        missed.filter { $0.why == .cannot }.map { Line(symbol: $0.symbol, text: "\($0.name) can't search its past sessions.") }
    }

    var action: Action? {
        if missed.contains(where: { $0.why == .failed }) { return .searchAgain }
        let fixes = missed.compactMap(\.fix)
        // Pairing again starts from the computer's own capsule, which has the scanner.
        let fix = fixes.contains(.tryAgain) ? .tryAgain : fixes.first { $0 != .pairAgain }
        return fix.map(Action.fix)
    }

    private static func names(_ macs: [Missed]) -> String {
        macs.count > 2 ? "\(macs.count) \(macs.map(\.kind).shared.plural)" : macs.map(\.name).formatted(.list(type: .and))
    }
}
