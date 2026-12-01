#if DEBUG
import ActivityKit
import Foundation
import SideAProtocol
import SideARemoteShared

/// `--demo-activity`: starts the Live Activity locally, as a push-to-start would, with one waiting
/// request whose words sit in the push cache like the Service Extension leaves them.
enum DemoActivity {
    static func start() {
        let payload = PushPayload(t: "request", mac: NotificationAnswer.demoMac, sent: Date.now.timeIntervalSince1970, rid: "demo-r1",
                                  sid: "s1", title: "Allow Bash", subtitle: "side-a · Work", body: "swift test --filter SyncEngineTests",
                                  gate: .unlock, agent: .claude)
        if let data = try? JSONEncoder().encode(payload) { PushCache.store(data, for: "demo-r1") }
        let state = MacActivityAttributes.ContentState(working: 3, waiting: 1, topRequest: "demo-r1",
                                                       soonestReset: .now.addingTimeInterval(2 * 3600 + 14 * 60), tightestPercent: 82)
        // ActivityKit only starts one for an app in the foreground, so after launch settles.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            await endEarlier()
            do {
                _ = try Activity.request(attributes: MacActivityAttributes(macID: "demo"),
                                         content: ActivityContent(state: state, staleDate: .now.addingTimeInterval(30 * 60)))
            } catch {
                // swiftlint:disable:next print_in_app -- debug-only demo helper, compiled out of release builds.
                print("DemoActivity: \(error)")
            }
        }
    }

    /// `--demo-activity-focus [seconds]`: the activity with a working focus whose words sit in the demo's own focus store as
    /// the app leaves them; after `seconds`, that turn finishes with an update that alerts silently, as a phone with Finished
    /// notifications off is sent one.
    static func focus(doneAfter seconds: Double?) {
        let now = Date.now
        let started = now.addingTimeInterval(-(4 * 60 + 12))
        let root = ActivityFocusCache.root(demo: true)
        let mac = NotificationAnswer.demoMac
        ActivityFocusCache.keep(macs: [mac], in: root)
        ActivityFocusCache.removeDone("demo-focus", mac: mac, in: root)
        ActivityFocusCache.write(ActivityFocusCache.Entry(mac: mac, session: "s1", title: "Fix the flaky sync test",
                                                          step: "Running swift test --filter SyncEngineTests", stepAt: now),
                                 tag: "demo-focus", in: root)
        let working = MacActivityAttributes.ContentState(working: 2, waiting: 0, soonestReset: now.addingTimeInterval(2 * 3600 + 14 * 60), tightestPercent: 82,
                                                         focus: "demo-focus", focusPhase: "working", focusSince: started)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            await endEarlier()
            let activity: Activity<MacActivityAttributes>
            do {
                activity = try Activity.request(attributes: MacActivityAttributes(macID: "demo"),
                                                content: ActivityContent(state: working, staleDate: .now.addingTimeInterval(30 * 60)))
            } catch {
                // swiftlint:disable:next print_in_app -- debug-only demo helper, compiled out of release builds.
                print("DemoActivity: \(error)")
                return
            }
            guard let seconds else { return }
            try? await Task.sleep(for: .seconds(seconds))
            let finished = Date.now
            ActivityFocusCache.write(ActivityFocusCache.Entry(mac: mac, session: "s1", title: "Fix the flaky sync test"), tag: "demo-focus", in: root)
            ActivityFocusCache.write(ActivityFocusCache.Done(mac: mac, session: "s1", title: "Fix the flaky sync test",
                                                             summary: "The race was in SyncEngine's retry; it waits for the last write now, and the test passes 50 runs in a row.",
                                                             finishedAt: finished),
                                     tag: "demo-focus", in: root)
            var done = working
            done.working = 1
            done.focusPhase = "done"
            done.focusSince = finished
            await activity.update(ActivityContent(state: done, staleDate: .now.addingTimeInterval(30 * 60)),
                                  alertConfiguration: AlertConfiguration(title: "ACTIVITY_DONE_TITLE", body: "ACTIVITY_DONE_BODY", sound: .named("Silence.caf")))
        }
    }

    /// `--demo-activity-stale`: a working card from a Mac that last updated it `ActivityContentState.staleAfter` ago, which
    /// goes stale a few seconds after launch, as one does when its Mac stops sending.
    static func stale() {
        let now = Date.now
        let state = MacActivityAttributes.ContentState(working: 2, waiting: 0, soonestReset: now.addingTimeInterval(2 * 3600), tightestPercent: 82,
                                                       focus: "demo-focus", focusPhase: "working", focusSince: now.addingTimeInterval(-ActivityContentState.staleAfter - 300))
        let root = ActivityFocusCache.root(demo: true)
        ActivityFocusCache.keep(macs: [NotificationAnswer.demoMac], in: root)
        ActivityFocusCache.write(ActivityFocusCache.Entry(mac: NotificationAnswer.demoMac, session: "s1", title: "Fix the flaky sync test"), tag: "demo-focus", in: root)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            await endEarlier()
            do {
                _ = try Activity.request(attributes: MacActivityAttributes(macID: "demo"), content: ActivityContent(state: state, staleDate: .now.addingTimeInterval(6)))
            } catch {
                // swiftlint:disable:next print_in_app -- debug-only demo helper, compiled out of release builds.
                print("DemoActivity: \(error)")
            }
        }
    }

    /// A demo launched again would leave the last run's card beside the new one, and the island would swap between them,
    /// empty while it does: the Mac ends extras in real use (`LiveActivities.reported`), so the demo does too.
    private static func endEarlier() async {
        for activity in Activity<MacActivityAttributes>.activities { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}
#endif
