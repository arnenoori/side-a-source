import SideAProtocol

/// One way to answer a request. Every surface that answers one draws these, with these words.
enum RequestButton: Hashable {
    case deny
    case allow
    /// Allow behind Face ID.
    case allowFaceID
    /// Opens the sheet, where all of it shows.
    case review
    case reviewPlan
    /// Allow, and switch the session to this mode.
    case allowMode(PermissionMode)
    /// The rule that ends with the session.
    case sessionRule(RemoteSuggestion)
    /// A rule kept past the session.
    case always(RemoteSuggestion)
    /// Deny the plan with what should change.
    case keepPlanning
    case approve
    case approveAcceptEdits

    var title: String {
        switch self {
        case .deny: "Deny"
        case .allow, .allowFaceID: "Allow"
        case .review: "Review"
        case .reviewPlan: "Review Plan"
        case .allowMode(let mode): mode == .acceptEdits ? "Allow + Accept Edits" : "Allow + \(mode.title)"
        case .sessionRule, .always: rule?.title ?? ""
        case .keepPlanning: "Keep Planning"
        case .approve: "Approve"
        case .approveAcceptEdits: "Approve + Accept Edits"
        }
    }

    /// What a rule covers, under where it holds: "swift test *" under "In This Project".
    var subtitle: String? { rule?.subtitle }

    /// A rule's words, for one that keeps a rule.
    var rule: RuleWords? {
        switch self {
        case .sessionRule(let rule): RuleWords(rule.title, session: true)
        case .always(let rule): RuleWords(rule.title)
        default: nil
        }
    }

    /// Goes ahead with the request, so it's the one a risk turns red.
    var allows: Bool {
        switch self {
        case .allow, .allowFaceID, .allowMode, .sessionRule, .always, .approve, .approveAcceptEdits: true
        case .deny, .review, .reviewPlan, .keepPlanning: false
        }
    }

    /// What it sends, or nil for one that opens or asks for something first.
    var answer: (answer: RemoteAnswer, mode: PermissionMode?)? {
        switch self {
        case .deny: (.deny(message: nil), nil)
        case .allow: (.allow(confirmDestructive: false), nil)
        case .allowMode(let mode): (.allow(confirmDestructive: false), mode)
        case .sessionRule(let rule), .always(let rule): (.always(suggestionID: rule.id), nil)
        case .approve: (.approvePlan(acceptEdits: false), nil)
        case .approveAcceptEdits: (.approvePlan(acceptEdits: true), nil)
        case .allowFaceID, .review, .reviewPlan, .keepPlanning: nil
        }
    }
}

/// Where a request is answered.
enum RequestSurface: Equatable {
    /// A session row in the list.
    case row
    /// The card over the transcript's composer, and the call's. `whole`: all of it shows there.
    case card(whole: Bool)
    /// The sheet. `cut`: its whole text hasn't loaded.
    case sheet(cut: Bool)
}

/// One row on every surface: the leading button is quiet, the trailing one goes ahead, and `more` sits behind the
/// trailing one's chevron. A risky one swaps their weight: Deny is the strong button and the way ahead is red.
struct RequestChoices: Equatable {
    var leading: RequestButton?
    var trailing: RequestButton
    var more: [RequestButton] = []
    /// False while the sheet waits for the whole text: it can be denied, not allowed.
    var trailingEnabled = true
    /// Destructive, or Allow asks for Face ID.
    var risky = false
}

extension RemoteRequest {
    /// Destructive, or Allow asks for Face ID: the card says why, and its Allow is drawn as a destructive action.
    var risky: Bool { risk == .destructive || allowGate == .biometric }

    func choices(on surface: RequestSurface) -> RequestChoices {
        var choices = plainChoices(on: surface)
        choices.risky = risky
        return choices
    }

    private func plainChoices(on surface: RequestSurface) -> RequestChoices {
        let deny: RequestButton? = answers.contains(.deny) ? .deny : nil
        if plan != nil {
            guard case .sheet(let cut) = surface else { return RequestChoices(trailing: .reviewPlan) }
            // A plan is approved only once all of it has shown, as a command is allowed.
            return RequestChoices(leading: .keepPlanning, trailing: .approve, more: cut ? [] : [.approveAcceptEdits], trailingEnabled: !cut)
        }
        switch surface {
        case .row:
            return RequestChoices(leading: deny, trailing: allowsFromRow ? .allow : .review)
        case .card(let whole):
            guard allowsOnCard(whole: whole) else { return RequestChoices(leading: deny, trailing: .review) }
            if allowGate == .biometric { return RequestChoices(leading: deny, trailing: .allowFaceID) }
            return RequestChoices(leading: deny, trailing: .allow, more: allowMore)
        case .sheet(let cut):
            if allowGate == .biometric { return RequestChoices(leading: deny, trailing: .allowFaceID, trailingEnabled: !cut) }
            // A rule is chosen only for what has all been read.
            return RequestChoices(leading: deny, trailing: .allow, more: cut ? [] : allowMore, trailingEnabled: !cut)
        }
    }

    /// What else Allow can do: switch mode, keep a rule for the session, or keep one past it.
    private var allowMore: [RequestButton] {
        let session = sessionRule
        let kept = answers.contains(.always) && allowGate != .biometric ? suggestions.filter { $0.id != session?.id } : []
        return [switchMode.map(RequestButton.allowMode), session.map(RequestButton.sessionRule)].compactMap { $0 } + kept.map(RequestButton.always)
    }
}

/// A rule's title in plain words, as the Allow menu lists it: where it holds, over what it covers.
/// "Always allow Bash(swift test:*) in this project" reads "In This Project" over "swift test *". A title it can't
/// read keeps the Mac's words, with no place.
struct RuleWords: Equatable {
    /// "In This Project". Nil when the title names no place it knows.
    let place: String?
    /// "swift test *": the Mac's own rule text where it can't be put plainly.
    let rule: String

    /// The menu item's title, and its subtitle.
    var title: String { place ?? rule }
    var subtitle: String? { place == nil ? nil : rule }

    /// Where the place sorts in the menu, narrowest first.
    var rank: Int { place.flatMap { place in Self.places.firstIndex { $0.1 == place } } ?? Self.places.count }

    /// Narrowest first, for `rank`. The longest that ends the title wins.
    private static let places = [(" for this session", "For This Session"), (" in this project", "In This Project"),
                                 (" in this project, for everyone", "For Everyone in This Project"), (" everywhere", "Everywhere")]

    /// `session`: the Mac says it ends with the session, whatever its title says.
    init(_ title: String, session: Bool = false) {
        let prefix = "Always allow "
        // Codex's own: "Allow edits to Sync.swift for the rest of the session".
        let codex = (prefix: "Allow ", suffix: " for the rest of the session")
        if title.hasPrefix(codex.prefix), title.hasSuffix(codex.suffix) {
            let what = title.dropFirst(codex.prefix.count).dropLast(codex.suffix.count)
            (place, rule) = ("For This Session", what.prefix(1).uppercased() + what.dropFirst())
            return
        }
        guard title.hasPrefix(prefix) else {
            (place, rule) = (session ? "For This Session" : nil, title)
            return
        }
        var rules = String(title.dropFirst(prefix.count))
        let place = Self.places.filter { rules.hasSuffix($0.0) }.max { $0.0.count < $1.0.count }
        if let place { rules = String(rules.dropLast(place.0.count)) }
        let parts = Self.split(rules).map(Self.plain)
        rule = parts.isEmpty || parts.contains(nil) ? rules : parts.compactMap { $0 }.joined(separator: ", ")
        self.place = place?.1 ?? (session ? "For This Session" : nil)
    }

    init(place: String?, rule: String) { (self.place, self.rule) = (place, rule) }

    /// "Bash(a, b:*), Read" splits at the commas between rules, not the ones inside one.
    private static func split(_ rules: String) -> [String] {
        var parts: [String] = []
        var depth = 0
        var current = ""
        for character in rules {
            if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
            if character == ",", depth == 0 {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        return parts.filter { !$0.isEmpty }
    }

    private static func plain(_ rule: String) -> String? {
        guard let open = rule.firstIndex(of: "("), rule.hasSuffix(")") else {
            return ["Bash": "Any command", "Edit": "Any edit", "Write": "Any new file", "Read": "Reading any file",
                    "WebFetch": "Any fetch", "WebSearch": "Any web search"][rule]
        }
        let tool = String(rule[..<open])
        let content = String(rule[rule.index(after: open)..<rule.index(before: rule.endIndex)])
        guard !content.isEmpty else { return nil }
        switch tool {
        // Claude's prefix rule, as a shell glob reads it.
        case "Bash": return content.hasSuffix(":*") ? "\(content.dropLast(2)) *" : content
        case "WebFetch": return content.hasPrefix("domain:") ? "Fetches from \(content.dropFirst(7))" : nil
        case "Read": return "Reading \(content)"
        case "Edit", "Write": return "Edits to \(content)"
        default: return nil
        }
    }
}
