import Foundation
import SideACore
import SideAProtocol

/// The Live Activity's sends (relay-and-release, Live Activity). A phone that draws the focus, behind a relay that takes
/// it, is sent the focus as the tag its own push key makes; any other is sent the counts alone, as before.
extension RemotePush {
    var relayTakesFocus: Bool {
        guard let heard = relayFeatures, heard != focusRefused else { return false }
        return heard.split(separator: " ").contains(Substring(RelayClient.focusFeature))
    }

    var canSendActivities: Bool {
        #if DEBUG
        if activityTransmit != nil { return true }
        #endif
        return relay != nil
    }

    func drawsFocus(_ device: RemoteDevice) -> Bool { relayTakesFocus && device.activityFocus == true && Self.key(device) != nil }

    func activityDevices() -> [LiveActivities.Device] {
        targets { $0.push != nil }.map {
            LiveActivities.Device(id: $0.id, wanted: $0.push?.prefs.liveActivity == true, canStart: $0.push?.pushToStartToken != nil,
                                  focus: drawsFocus($0))
        }
    }

    /// What `device` is sent of its card: the session id never, only the tag its own push key makes of it.
    func sentState(_ shown: LiveActivities.Shown, to device: String) -> ActivityContentState {
        guard let record = controller?.devices.devices.first(where: { $0.id == device }), drawsFocus(record), let key = Self.key(record) else {
            return shown.state
        }
        return shown.wire(tag: ActivityFocusTag.maker(key))
    }

    func activitySend(_ device: String, _ event: String, id: String?, shown: LiveActivities.Shown, priority: Int = 5, dismissal: Double? = nil,
                      alert: Bool = false) {
        let content = sentState(shown, to: device)
        var body = RelayClient.Activity(devices: [device], event: event, activityId: id, contentState: content,
                                        staleDate: event == "end" ? nil : Date().timeIntervalSince1970 + ActivityContentState.staleAfter, dismissalDate: dismissal, priority: priority)
        if alert, event == "update", content.focus != nil { body.alert = "done" }
        let doing = "\(event) the Live Activity"
        activitySends[device, default: 0] += 1
        let ticket = activitySends[device]
        // The card that first shows a turn done goes behind that turn's FINISHED notification: once the relay has handed that
        // to APNs, the Service Extension has the words the card shows.
        if event == "update", let behind = finishedCollapse[device], shown.focus?.phase == .done, shown.focus?.session == behind.session {
            finishedCollapse[device] = nil
            delivery.enqueue(behind.collapse) { [weak self] in
                // A newer card went while this one waited, and the relay stamps each as it sends: this one would replace it.
                guard let self, activitySends[device] == ticket else { return }
                await deliverActivity(body, doing: doing)
            }
        } else {
            Task { [weak self] in await self?.deliverActivity(body, doing: doing) }
        }
    }

    func deliverActivity(_ body: RelayClient.Activity, doing: String) async {
        let relay = relay
        do {
            let results: [RelayClient.Result]
            #if DEBUG
            if let activityTransmit { results = try await activityTransmit(body) } else { results = try await relay?.send(body) ?? [] }
            #else
            results = try await relay?.send(body) ?? []
            #endif
            if let heard = relay?.featuresHeader { hear(heard) }
            for result in results { note(result.device, result.result) }
            relayAnswered()
        } catch {
            if let heard = relay?.featuresHeader { hear(heard) }
            failed(error, device: nil, doing: doing)
            // A relay that doesn't take the focus refuses the whole send: say it all again without, and send it none until
            // its `sidea-features` says something else. A refusal about anything else is that send's alone.
            guard let failure = error as? RelayClient.Failure, Self.refusesFocus(failure), body.contentState.focus != nil else { return }
            focusRefused = relayFeatures ?? ""
            refreshActivities()
        }
    }

    /// A relay before the focus names the field it doesn't know; one that knows it, the field it can't take.
    nonisolated static func refusesFocus(_ failure: RelayClient.Failure) -> Bool {
        failure.status == 400 && (failure.message.contains("focus") || failure.message.contains("alert"))
    }

    /// Who `state` goes to now, after `before`. Until this run has heard what the relay takes, a phone that draws the focus
    /// waits for the answer (one request, asked at most once a minute), so its first card can already carry the focus. A
    /// phone that doesn't draw it, and any card with a request waiting or fewer waiting than `before`, goes at once, with
    /// the counts, and the focus follows with the answer: a card must never go on asking for what was just answered. An
    /// answer that doesn't come lets them all go without it.
    func activityDevicesNow(for state: ActivityContentState, after before: ActivityContentState) -> [LiveActivities.Device] {
        let devices = activityDevices()
        guard askFeatures() else { return devices }
        awaitingFeatures = true
        guard state.waiting == 0, before.waiting == 0 else { return devices }
        let drawing = Set(targets { $0.activityFocus == true }.map(\.id))
        return devices.filter { !drawing.contains($0.id) }
    }

    /// True while the relay's answer is awaited, asking for it if it's due.
    private func askFeatures() -> Bool {
        guard relayFeatures == nil, canAskFeatures, !targets({ $0.push != nil && $0.activityFocus == true }).isEmpty else { return false }
        if askingFeatures { return true }
        guard relayAsked.map({ Date().timeIntervalSince($0) >= 60 }) ?? true else { return false }
        relayAsked = Date()
        askingFeatures = true
        let relay = relay
        Task { [weak self] in
            let heard = await self?.probeFeatures(relay)
            guard let self else { return }
            askingFeatures = false
            if let heard { hear(heard) }
            // Remote turned off meanwhile: nothing waits any more, and nothing goes.
            guard awaitingFeatures else { return }
            awaitingFeatures = false
            refreshActivities()
        }
        return true
    }

    private var canAskFeatures: Bool {
        #if DEBUG
        if featuresProbe != nil { return true }
        #endif
        return relay != nil
    }

    private func probeFeatures(_ relay: RelayClient?) async -> String? {
        #if DEBUG
        if let featuresProbe { return await featuresProbe() }
        #endif
        guard let relay else { return nil }
        _ = try? await relay.registered()
        return relay.featuresHeader
    }

    /// What the relay says it takes. One that says anything other than what it said when it refused the focus is tried
    /// again, so a relay rolled back and then deployed again gets the focus once more.
    func hear(_ heard: String) {
        if heard != focusRefused { focusRefused = nil }
        relayFeatures = heard
    }
}
