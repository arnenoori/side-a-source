import CryptoKit
import Foundation
import SideAProtocol
import SideARemoteShared
import UserNotifications

enum PushOpener {
    static let demoMac = "demo"

    enum Opened {
        case opened(PushPayload, Data)
        case noKey
        case unreadable
    }

    /// The key and device id from pairing; the AAD binds the category and collapse id APNs delivered.
    /// The sealed push doesn't say which Mac sent it, so each paired Mac's key is tried; only its own opens it.
    static func open(_ sealed: String, category: PushCategory, collapseID: String) -> Opened {
        var result = Opened.noKey
        for mac in PairedMac.all() {
            guard let stored = SharedKeychain.shared.data("pushKey.\(mac.endpoint.macID)"), stored.count == 4 + 32 else { continue }
            let key = PushKey(key: SymmetricKey(data: stored.dropFirst(4)), keyID: Data(stored.prefix(4)))
            result = open(sealed, key: key, deviceID: mac.deviceID, macID: mac.endpoint.macID, category: category, collapseID: collapseID)
            if case .opened = result { return result }
        }
        return result
    }

    /// A payload sealed for another device, category, request or Mac doesn't open.
    static func open(_ sealed: String, key: PushKey, deviceID: String, macID: String, category: PushCategory, collapseID: String) -> Opened {
        guard let data = try? PushEnvelope.open(sealed, with: key, category: category, collapseID: collapseID, deviceID: deviceID),
              let payload = try? JSONDecoder.reader().decode(PushPayload.self, from: data),
              payload.mac == macID else { return .unreadable }
        return .opened(payload, data)
    }

    /// `keychain` and `nicknames` say which computers are paired and what they're called here.
    static func fill(_ content: UNMutableNotificationContent, with payload: PushPayload, data: Data, category: PushCategory,
                     identifier: String, keychain: SharedKeychain = .shared, nicknames: UserDefaults = SharedStorage.defaults) {
        let computer = computer(payload.mac, keychain: keychain, nicknames: nicknames)
        let shown = words(payload, computer: computer)
        content.title = shown.title
        content.subtitle = shown.subtitle
        content.body = shown.body
        content.threadIdentifier = thread(payload)
        content.relevanceScore = payload.kind.asks ? 1 : 0.3
        var local = offersOnlyOpen(payload) ? PushCategory.open : category.local(for: payload)
        if local == .finished, payload.faceID == true { local = .finishedFaceID }
        if local == .question, !answersTyped(payload) { local = .questionOpen }
        // Anything hidden in it needs an unlock and a look at the escapes, never the Lock Screen's Allow.
        content.categoryIdentifier = (local == .requestSafe && !allowsLocked(payload) ? PushCategory.request : local).rawValue
        var info = content.userInfo
        info.removeValue(forKey: "e")
        info["p"] = try? JSONSerialization.jsonObject(with: data)
        // Only the opened payload's ids, never ones the push carried in the clear.
        for key in ["rid", "sid", "turnID"] { info.removeValue(forKey: key) }
        if let rid = payload.rid { info["rid"] = rid }
        if let sid = payload.sid { info["sid"] = sid }
        if let turnID = payload.turnID { info["turnID"] = turnID }
        let digest = digest(data, computer: computer)
        info["h"] = digest
        info[computerKey] = computer
        content.userInfo = info
        if payload.quiet == true { content.sound = nil }
        // Only what was opened here is acted on: the app and the card look it up by the notification's id, and this
        // notification by its own payload's digest too, which a later push under the same id can't replace.
        PushCache.store(data, for: identifier)
        PushCache.store(data, for: own(identifier, digest))
        if let rid = payload.rid, rid != identifier { PushCache.store(data, for: rid) }
    }

    /// The stack a notification joins: its project, the subtitle's first part ("side-a · Work"), else its kind. The app's
    /// own notices about a payload join the same one.
    nonisolated static func thread(_ payload: PushPayload) -> String {
        payload.subtitle?.components(separatedBy: " · ").first ?? payload.t
    }

    /// Which computer a notification is from, in the words it leads with; none while one is paired, since every
    /// notification is from it. The name as it is now: one already up keeps the name it went up with (`computer(on:)`).
    static func computer(_ macID: String, keychain: SharedKeychain = .shared, nicknames: UserDefaults = SharedStorage.defaults) -> String? {
        let macs = PairedMac.all(keychain)
        guard macs.count > 1, let mac = macs.first(where: { $0.endpoint.macID == macID }) else { return nil }
        let name = RequestText.visible(mac.displayName(in: nicknames))
        return name.isEmpty ? nil : name
    }

    private static let computerKey = "computer"

    /// The name `fill` put on this notification. Only a notification `verified` took is sure to be one `fill` wrote.
    static func computer(on content: UNNotificationContent) -> String? { content.userInfo[computerKey] as? String }

    /// Names one opened payload and the computer's name shown with it: Ready reuses one notification id per Mac, so the id
    /// alone can name a later turn's, and a name put on, changed or taken off since doesn't match.
    static func digest(_ data: Data, computer: String? = nil) -> String {
        var shown = data
        if let computer { shown.append(contentsOf: [0] + Array(computer.utf8)) }
        return Data(SHA256.hash(data: shown).prefix(16)).base64URL
    }

    private static func own(_ identifier: String, _ digest: String) -> String { identifier + "_" + digest }

    /// The payload `fill` put on this very notification: by its digest, so one that replaced the cache under the same
    /// id doesn't stand in for it; and naming the request, session and turn the notification says it's about.
    private static func opened(_ request: UNNotificationRequest) -> PushPayload? {
        let info = request.content.userInfo
        guard let payload = filled(request), info["rid"] as? String == payload.rid, info["turnID"] as? String == payload.turnID,
              (info["sid"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) == payload.sid else { return nil }
        return payload
    }

    private static func filled(_ request: UNNotificationRequest) -> PushPayload? {
        // `fill` puts a digest on every notification; only the review demo's own goes without.
        guard let named = request.content.userInfo["h"] as? String else { return cached(request.identifier).flatMap { $0.mac == demoMac ? $0 : nil } }
        guard let data = PushCache.load(own(request.identifier, named)), digest(data, computer: computer(on: request.content)) == named else { return nil }
        return try? JSONDecoder.reader().decode(PushPayload.self, from: data)
    }

    static func cached(_ id: String) -> PushPayload? {
        PushCache.load(id).flatMap { try? JSONDecoder.reader().decode(PushPayload.self, from: $0) }
    }

    /// The payload a notification action may act on: the one this phone opened from a sealed push, never the
    /// cleartext `userInfo`, which anyone who can send a push could write. Nil when it wasn't opened here, or when the
    /// notification isn't what `fill` made of it: a later push under the same collapse id, with no `mutable-content`,
    /// replaces the words and category without the Service Extension running.
    static func verified(_ request: UNNotificationRequest, keychain: SharedKeychain = .shared) -> PushPayload? {
        let info = request.content.userInfo
        #if DEBUG
        if let p = info["p"] as? [String: Any], p["mac"] as? String == demoMac,
           let data = try? JSONSerialization.data(withJSONObject: p) { return try? JSONDecoder.reader().decode(PushPayload.self, from: data) }
        #endif
        // A paired Mac's, or the review demo's own request ("demo"): only this app and its Service Extension write the
        // cache, and a sealed push opens only with its own Mac's id, never the demo's.
        guard let payload = opened(request), payload.mac == demoMac || PairedMac.load(payload.mac, keychain: keychain) != nil else { return nil }
        return shows(payload, on: request.content) ? payload : nil
    }

    /// Against the name the notification went up with, not the computer's name now, so a rename leaves it answerable.
    /// The answer goes to the payload's own ids; no name is ever looked up to find a computer.
    static func shows(_ payload: PushPayload, on content: UNNotificationContent) -> Bool {
        words(payload, computer: computer(on: content)) == Words(title: content.title, subtitle: content.subtitle, body: content.body)
            && content.categoryIdentifier == category(of: payload)
    }

    struct Words: Equatable {
        let title: String
        let subtitle: String
        let body: String
    }

    /// The only words a notification for this payload may show, on the notification and on its card. The computer goes
    /// first in the subtitle, where a long project can't push it out of sight: "Work · side-a · Personal".
    static func words(_ payload: PushPayload, computer: String? = nil) -> Words {
        var text = body(payload)
        if payload.kind == .request, cutOff(payload) { text += "\nOpen to see the full command." }
        var title = payload.title ?? defaultTitle(payload)
        // Asked as the request's card and sheet ask it: "Allow Bash?".
        if payload.kind == .request, !title.isEmpty, !title.hasSuffix("?") { title += "?" }
        let subtitle = [computer, payload.subtitle.map(RequestText.visible)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return Words(title: RequestText.visible(title), subtitle: subtitle, body: RequestText.visible(text))
    }

    /// The card can't show all of it. Judged here too, so a Mac that says `full` for what a card would lose isn't believed.
    nonisolated static func cutOff(_ payload: PushPayload) -> Bool {
        payload.full == false || (payload.kind == .request && !RequestText.fitsCard(payload.body ?? ""))
    }

    nonisolated static func answersTyped(_ payload: PushPayload) -> Bool {
        payload.kind == .question && payload.full != false && payload.questions?.count == 1
    }

    /// A request or plan whose detail was cut to fit can't be approved from a notification: Approve would sign it unseen.
    nonisolated static func offersOnlyOpen(_ payload: PushPayload) -> Bool {
        (payload.kind == .request || payload.kind == .plan) && cutOff(payload) || grouped(payload)
    }

    nonisolated static func grouped(_ payload: PushPayload) -> Bool { payload.kind == .finished && payload.sid == nil }

    nonisolated static func allowsLocked(_ payload: PushPayload) -> Bool {
        payload.gate == .lockScreen && !cutOff(payload)
            && ![payload.title, payload.subtitle, payload.body].contains { $0.map(RequestText.hasEscapes) == true }
    }

    private static func category(of payload: PushPayload) -> String? {
        switch payload.kind {
        case .request:
            if cutOff(payload) { return PushCategory.open.rawValue }
            if payload.gate == .biometric { return PushCategory.requestDestructive.rawValue }
            return (allowsLocked(payload) ? PushCategory.requestSafe : PushCategory.request).rawValue
        case .question: return (answersTyped(payload) ? PushCategory.question : PushCategory.questionOpen).rawValue
        case .plan: return (cutOff(payload) ? PushCategory.open : PushCategory.plan).rawValue
        case .finished:
            if grouped(payload) { return PushCategory.open.rawValue }
            return (payload.faceID == true ? PushCategory.finishedFaceID : PushCategory.finished).rawValue
        case .limit: return PushCategory.limit.rawValue
        case .health: return PushCategory.health.rawValue
        case .rotation: return PushCategory.rotation.rawValue
        case .test: return PushCategory.test.rawValue
        default: return nil
        }
    }

    static func generic(_ content: UNMutableNotificationContent, body: String?) {
        content.title = "Side A"
        content.subtitle = ""
        content.body = body ?? "Open Side A Remote to see what \(PairedMac.all().map(\.endpoint.kind).shared.your()) sent."
        content.categoryIdentifier = "OPEN"
        content.userInfo.removeValue(forKey: "e")
    }

    static func defaultTitle(_ payload: PushPayload) -> String {
        switch payload.kind {
        case .question: "\(payload.agent?.title ?? "A session") has a question"
        case .plan: "Plan ready"
        case .finished: "Finished"
        case .limit: "\(payload.account ?? "An account") is at \(payload.percent ?? 0)%"
        case .health: "A session looks stuck"
        case .rotation: "Autopilot moved your sessions"
        case .test: "Notifications work"
        default: "Side A"
        }
    }

    static func body(_ payload: PushPayload) -> String {
        if cutOff(payload) { return "Open to answer." }
        switch payload.kind {
        case .question: return payload.body ?? payload.questions?.first?.question ?? ""
        case .plan: return payload.body ?? payload.plan.map { String($0.prefix(240)) } ?? ""
        case .finished: return payload.summary ?? payload.body ?? ""
        case .limit:
            let reset = payload.resetsAt.map { "Resets \(Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .shortened))" }
            return [payload.window, reset].compactMap { $0 }.joined(separator: " · ")
        case .rotation:
            if let body = payload.body { return body }
            guard let account = payload.account else { return "" }
            return payload.resetsAt.map { "\(account) back \(Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .shortened))" } ?? account
        default: return payload.body ?? ""
        }
    }
}

extension PushPayload {
    /// The decrypted payload, which the Service Extension puts in the notification's `userInfo`
    /// under `p`. The demo's pushes carry it there in the clear.
    nonisolated init?(userInfo: [AnyHashable: Any]) {
        guard let object = userInfo["p"], JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let payload = try? JSONDecoder.reader().decode(PushPayload.self, from: data) else { return nil }
        self = payload
    }
}

extension PushPayload {
    /// `sidea-remote://request/<mac>/<rid>?session=<sid>&sent=<time>`: the session, for a request that is settled by the
    /// time it's opened, and when the Mac asked, which finds the step it was about.
    var requestLink: URL? {
        guard let rid, var link = URLComponents(string: "sidea-remote://request/\(mac)/\(rid)") else { return nil }
        if let sid { link.queryItems = [URLQueryItem(name: "session", value: sid), URLQueryItem(name: "sent", value: String(sent))] }
        return link.url
    }
}
