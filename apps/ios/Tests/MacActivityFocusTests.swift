import CryptoKit
import SideAProtocol
import SideARemoteShared
import XCTest
@testable import SideARemote

/// The Live Activity's state → what it shows, and how its words get onto the phone: never from the push, always from what
/// the app or the Service Extension already decrypted, under the tag only this phone's push key makes.
@MainActor
final class MacActivityFocusTests: XCTestCase {
    private typealias State = MacActivityAttributes.ContentState
    private typealias Entry = ActivityFocusCache.Entry
    private typealias Done = ActivityFocusCache.Done
    private typealias Words = ActivityFocusCache.Words

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var started: Date { now.addingTimeInterval(-600) }
    private let key = PushKey(key: SymmetricKey(data: Data(repeating: 7, count: 32)), keyID: Data([1, 2, 3, 4]))
    /// XCTest makes a new instance for each test, so each has its own store.
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("activity-focus-\(UUID().uuidString)", isDirectory: true)

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func words(step: String? = "Running swift build", stepAt: Date? = nil, summary: String? = nil, finishedAt: Date? = nil) -> Words {
        Words(entry: Entry(mac: "m1", session: "s1", title: "Fix the flaky sync test", step: step, stepAt: step == nil ? nil : stepAt ?? now.addingTimeInterval(-30)),
              done: finishedAt.map { Done(mac: "m1", session: "s1", title: "Fix the flaky sync test", summary: summary, finishedAt: $0) })
    }

    private func working(_ count: Int = 1) -> State { State(working: count, waiting: 0, focus: "t1", focusPhase: "working", focusSince: started) }

    func testWorkingShowsTheTitleItsFreshStepAndATimerFromTheTurnsStart() {
        let shown = ActivityShown(state: working(3), words: words(), now: now)
        XCTAssertEqual(shown.mode, .working)
        XCTAssertEqual(shown.headline(working: 3), "Fix the flaky sync test")
        XCTAssertEqual(shown.line, "Running swift build · 2 more working")
        XCTAssertEqual(shown.detail, "Running swift build", "the island says the count above it")
        XCTAssertEqual(shown.since, started)
        XCTAssertEqual(shown.session, URL(string: "sidea-remote://session/m1/s1"))
        XCTAssertNil(shown.reply)
    }

    func testATimerNeverStartsInTheFuture() {
        let ahead = State(working: 1, waiting: 0, focus: "t1", focusPhase: "working", focusSince: now.addingTimeInterval(90))
        XCTAssertEqual(ActivityShown(state: ahead, words: nil, now: now).since, now)
    }

    func testAStepFromAnEarlierTurnOrSeenTooLongAgoIsLeftOut() {
        XCTAssertNil(ActivityShown(state: working(), words: words(stepAt: started.addingTimeInterval(-60)), now: now).step)
        XCTAssertNil(ActivityShown(state: working(), words: words(stepAt: now.addingTimeInterval(-ActivityShown.stepFresh - 1)), now: now).step)
        XCTAssertEqual(ActivityShown(state: working(), words: words(stepAt: now.addingTimeInterval(-ActivityShown.stepFresh)), now: now).step,
                       "Running swift build")
        XCTAssertEqual(ActivityShown(state: working(), words: words(), now: now).line, "Running swift build", "alone, no count")
    }

    func testDoneSaysWhichSessionAndRepliesInItsComposer() {
        let state = State(working: 2, waiting: 0, focus: "t1", focusPhase: "done", focusSince: now)
        let shown = ActivityShown(state: state, words: words(step: nil, summary: "Fixed the race in SyncEngine.", finishedAt: now.addingTimeInterval(1)), now: now)
        XCTAssertEqual(shown.mode, .done)
        XCTAssertEqual(shown.headline(working: 2), "Done · Fix the flaky sync test")
        XCTAssertEqual(shown.line, "Fixed the race in SyncEngine. · 2 working")
        XCTAssertEqual(shown.detail, "Fixed the race in SyncEngine.", "the island's summary carries no count")
        XCTAssertEqual(shown.reply, URL(string: "sidea-remote://compose/m1/s1"))
    }

    func testASummaryFromTheTurnBeforeIsNotThisOnes() {
        let state = State(working: 0, waiting: 0, focus: "t1", focusPhase: "done", focusSince: now)
        let slack = ActivityShown.summarySlack
        XCTAssertNil(ActivityShown(state: state, words: words(step: nil, summary: "Old.", finishedAt: now.addingTimeInterval(-slack - 1)), now: now).summary)
        XCTAssertEqual(ActivityShown(state: state, words: words(step: nil, summary: "This.", finishedAt: now.addingTimeInterval(-slack)), now: now).summary,
                       "This.")
    }

    func testWithoutWordsItStillSaysWhatHappenedAndOpensTheApp() {
        let done = ActivityShown(state: State(working: 0, waiting: 0, focus: "t1", focusPhase: "done", focusSince: now), words: nil, now: now)
        XCTAssertEqual(done.headline(working: 0), "Done")
        XCTAssertNil(done.reply)
        XCTAssertNil(done.line)
        let working = ActivityShown(state: working(2), words: nil, now: now)
        XCTAssertEqual(working.headline(working: 2), "2 working")
        XCTAssertEqual(working.line, "1 more working")
        XCTAssertNil(working.detail)
    }

    func testARequestWinsAndAnOlderMacOrUnknownPhaseShowsTheCounts() {
        XCTAssertEqual(ActivityShown(state: State(working: 1, waiting: 1, topRequest: "r1", focus: "t1", focusPhase: "working", focusSince: started),
                                     words: words(), now: now).mode, .needsYou)
        XCTAssertEqual(ActivityShown(state: State(working: 3, waiting: 0), words: nil, now: now).mode, .counts)
        XCTAssertEqual(ActivityShown(state: State(working: 1, waiting: 0, focus: "t1", focusPhase: "paused", focusSince: started), words: words(), now: now).mode,
                       .counts)
        // What a phone before this decodes from the Mac's newer state, and this one from an older Mac's.
        let older = try? JSONDecoder().decode(State.self, from: Data(#"{"working":2,"waiting":0}"#.utf8))
        XCTAssertEqual(older, State(working: 2, waiting: 0))
        let newer = try? JSONDecoder().decode(State.self, from: Data(#"{"working":2,"waiting":0,"focus":"t1","focusPhase":"done","focusSince":10}"#.utf8))
        XCTAssertEqual(newer?.focusSince, Date(timeIntervalSinceReferenceDate: 10))
    }

    func testASessionIdTheMacMadeUpStaysOneSessionThroughTheLink() throws {
        let made = Words(entry: Entry(mac: "m1", session: "tmux-fix login", title: "t"), done: nil)
        let link = try XCTUnwrap(ActivityShown(state: working(), words: made, now: now).session)
        XCTAssertEqual(DeepLink(link), .session("tmux-fix login", mac: "m1"))
        let reply = try XCTUnwrap(ActivityShown(state: State(working: 0, waiting: 0, focus: "t1", focusPhase: "done", focusSince: now),
                                                words: made, now: now).reply)
        XCTAssertEqual(DeepLink(reply), .compose("tmux-fix login", mac: "m1"))
    }

    func testTheAppKeepsEverySessionUnderItsTagAndOnlyWorkingOnesWithASteps() {
        let model = AppModel.demo(now: now)
        let entries = ActivityFocusPublisher.entries([model], now: now) { $0 == model.macID ? self.key : nil }
        XCTAssertEqual(entries.count, model.sessions.sessions.count)
        for session in model.sessions.sessions {
            let fresh = entries[ActivityFocusTag.make(session: session.id, key: key)]
            XCTAssertEqual(fresh?.entry.session, session.id)
            XCTAssertEqual(fresh?.entry.mac, model.macID)
            XCTAssertEqual(fresh?.workingSince != nil, session.status == .working && session.statusAt != nil)
            XCTAssertEqual(fresh?.entry.step != nil, session.status == .working && session.step?.isEmpty == false)
        }
        XCTAssertTrue(ActivityFocusPublisher.entries([model], now: now) { _ in nil }.isEmpty, "no push key, no words")
    }

    func testASameStepSeenAgainSoonKeepsItsStamp() {
        let kept = Entry(mac: "m1", session: "s1", title: "t", step: "Building", stepAt: now)
        let soon = now.addingTimeInterval(ActivityFocusPublisher.restamp - 1)
        XCTAssertEqual(ActivityFocusPublisher.merged(kept, fresh: Entry(mac: "m1", session: "s1", title: "t", step: "Building", stepAt: soon), now: soon).stepAt,
                       now)
        let later = now.addingTimeInterval(ActivityFocusPublisher.restamp)
        XCTAssertEqual(ActivityFocusPublisher.merged(kept, fresh: Entry(mac: "m1", session: "s1", title: "t", step: "Building", stepAt: later), now: later).stepAt,
                       later, "seen again after a while, it is stamped as seen now")
    }

    private func fresh(_ session: String = "s1", workingSince: Date? = nil) -> [String: ActivityFocusPublisher.Fresh] {
        [ActivityFocusTag.make(session: session, key: key):
            ActivityFocusPublisher.Fresh(entry: Entry(mac: "m1", session: session, title: "Fix the flaky sync test"), workingSince: workingSince)]
    }

    func testTheStoreKeepsWordsOnlyForAMacWhoseLiveActivityIsOn() throws {
        let tag = ActivityFocusTag.make(session: "s1", key: key)
        _ = ActivityFocusPublisher.store(fresh(), on: ["m1"], now: now, root: root)
        XCTAssertEqual(ActivityFocusCache.words(tag, in: root)?.session, "s1")
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // Turned off: its folder goes, and the Service Extension has nowhere to write.
        _ = ActivityFocusPublisher.store(fresh(), on: [], now: now, root: root)
        XCTAssertNil(ActivityFocusCache.words(tag, in: root))
        ActivityFocusCache.write(Done(mac: "m1", session: "s1", title: "t", summary: "s", finishedAt: now), tag: tag, in: root)
        XCTAssertNil(ActivityFocusCache.words(tag, in: root))
    }

    func testAnOfflineMacsWordsStayWhileItIsPaired() {
        let tag = ActivityFocusTag.make(session: "s1", key: key)
        _ = ActivityFocusPublisher.store(fresh(), on: ["m1"], now: now, root: root)
        _ = ActivityFocusPublisher.store([:], on: ["m1"], now: now, root: root)
        XCTAssertNotNil(ActivityFocusCache.words(tag, in: root))
    }

    func testASummaryGoesOnlyWhenItsSessionWentWorkingAfterIt() {
        let tag = ActivityFocusTag.make(session: "s1", key: key)
        ActivityFocusCache.keep(macs: ["m1"], in: root)
        ActivityFocusCache.write(Done(mac: "m1", session: "s1", title: "t", summary: "Fixed the race.", finishedAt: now), tag: tag, in: root)
        // A launch restores the state the app kept, from before the turn finished: its working start is the turn's own.
        _ = ActivityFocusPublisher.store(fresh(workingSince: now.addingTimeInterval(-600)), on: ["m1"], now: now, root: root)
        XCTAssertEqual(ActivityFocusCache.words(tag, in: root)?.done?.summary, "Fixed the race.")
        // Not from a connected Mac: nothing says it started again.
        _ = ActivityFocusPublisher.store(fresh(), on: ["m1"], now: now, root: root)
        XCTAssertNotNil(ActivityFocusCache.words(tag, in: root)?.done)
        // The Mac says it went working after that finish: a new turn.
        _ = ActivityFocusPublisher.store(fresh(workingSince: now.addingTimeInterval(5)), on: ["m1"], now: now, root: root)
        XCTAssertNil(ActivityFocusCache.words(tag, in: root)?.done)
        XCTAssertNotNil(ActivityFocusCache.words(tag, in: root)?.entry)
    }

    func testOnlyAConnectedMacsWorkingStartCanDropASummary() throws {
        let model = AppModel.demo(now: now)
        let session = try XCTUnwrap(model.sessions.sessions.first { $0.status == .working && $0.statusAt != nil })
        let live = ActivityFocusPublisher.entries([model], now: now) { _ in self.key }[ActivityFocusTag.make(session: session.id, key: key)]
        XCTAssertEqual(live?.workingSince, session.statusAt.map { Date(timeIntervalSince1970: $0) })
        model.mac.state = .connecting
        let kept = ActivityFocusPublisher.entries([model], now: now) { _ in self.key }[ActivityFocusTag.make(session: session.id, key: key)]
        XCTAssertNotNil(kept)
        XCTAssertNil(kept?.workingSince)
    }

    func testTheServiceExtensionKeepsAFinishedTurnsWordsUnderItsTagApart() throws {
        let keychain = SharedKeychain(service: "test.activityfocus.\(UUID().uuidString)")
        defer { keychain.set(nil, for: "pushKey.m1") }
        XCTAssertTrue(keychain.set(key.keyID + key.data, for: "pushKey.m1"))
        ActivityFocusCache.keep(macs: ["m1"], in: root)
        let tag = ActivityFocusTag.make(session: "s1", key: key)
        ActivityFocusCache.write(Entry(mac: "m1", session: "s1", title: "Fix the flaky sync test", step: "Building", stepAt: now), tag: tag, in: root)
        let finished = PushPayload(t: "finished", mac: "m1", sent: now.timeIntervalSince1970, sid: "s1", title: "Fix the flaky sync test", turnID: "turn-1",
                                   summary: "Fixed the race.")
        ActivityFocusNotes.note(finished, keychain: keychain, root: root)
        let kept = try XCTUnwrap(ActivityFocusCache.words(tag, in: root))
        XCTAssertEqual(kept.done, Done(mac: "m1", session: "s1", title: "Fix the flaky sync test", summary: "Fixed the race.", finishedAt: now))
        XCTAssertEqual(kept.entry?.step, "Building", "the app's file is the app's: the extension never writes it")
        // A request's title is a headline, not the session's: only a finished turn names it.
        ActivityFocusNotes.note(PushPayload(t: "request", mac: "m1", sent: 0, rid: "r1", sid: "s2", title: "Allow Bash"), keychain: keychain, root: root)
        XCTAssertNil(ActivityFocusCache.words(ActivityFocusTag.make(session: "s2", key: key), in: root))
        // Another Mac's key never names it, and a Mac with no folder gets no file.
        ActivityFocusNotes.note(PushPayload(t: "finished", mac: "m2", sent: 0, sid: "s3", title: "x"), keychain: keychain, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("m2").path))
    }

    func testTheServiceExtensionForgetsWhatNothingWroteForADayWhenItWrites() throws {
        let keychain = SharedKeychain(service: "test.activityfocus.\(UUID().uuidString)")
        defer { keychain.set(nil, for: "pushKey.m1") }
        XCTAssertTrue(keychain.set(key.keyID + key.data, for: "pushKey.m1"))
        ActivityFocusCache.keep(macs: ["m1"], in: root)
        ActivityFocusCache.write(Entry(mac: "m1", session: "old", title: "t"), tag: "t-old", in: root)
        let old = root.appendingPathComponent("m1/t-old.json")
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-ActivityFocusCache.keep - 60)], ofItemAtPath: old.path)
        ActivityFocusNotes.note(PushPayload(t: "finished", mac: "m1", sent: Date.now.timeIntervalSince1970, sid: "s1", title: "t"), keychain: keychain, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertNotNil(ActivityFocusCache.words(ActivityFocusTag.make(session: "s1", key: key), in: root)?.done)
    }

    func testTheStoreForgetsWhatNothingWroteForADayAndDoesNotRewriteWhatDidNotChange() throws {
        ActivityFocusCache.keep(macs: ["m1"], in: root)
        let entry = Entry(mac: "m1", session: "s1", title: "t")
        ActivityFocusCache.write(entry, tag: "t1", in: root)
        ActivityFocusCache.write(entry, tag: "t2", in: root)
        let file = root.appendingPathComponent("m1/t1.json")
        let marked = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: marked], ofItemAtPath: file.path)
        ActivityFocusCache.write(entry, tag: "t1", now: marked.addingTimeInterval(60), in: root)
        XCTAssertEqual(try modified(file), marked)
        ActivityFocusCache.prune(now: marked.addingTimeInterval(ActivityFocusCache.keep + 1), in: root)
        XCTAssertNil(ActivityFocusCache.words("t1", in: root))
        XCTAssertNotNil(ActivityFocusCache.words("t2", in: root), "written since, so kept")
    }

    private func modified(_ file: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
    }

    func testAnEntrySeenUnchangedIsWrittenAgainOnlyOnceItIsHalfAKeepOld() throws {
        ActivityFocusCache.keep(macs: ["m1"], in: root)
        let entry = Entry(mac: "m1", session: "s1", title: "t")
        ActivityFocusCache.write(entry, tag: "t1", now: now, in: root)
        let file = root.appendingPathComponent("m1/t1.json")
        let recent = now.addingTimeInterval(-ActivityFocusCache.refresh + 60)
        try FileManager.default.setAttributes([.modificationDate: recent], ofItemAtPath: file.path)
        ActivityFocusCache.write(entry, tag: "t1", now: now, in: root)
        XCTAssertEqual(try modified(file), recent, "not rewritten for every state the app hears")
        let aging = now.addingTimeInterval(-ActivityFocusCache.refresh - 60)
        try FileManager.default.setAttributes([.modificationDate: aging], ofItemAtPath: file.path)
        ActivityFocusCache.write(entry, tag: "t1", now: now, in: root)
        XCTAssertNotEqual(try modified(file), aging)
        XCTAssertEqual(ActivityFocusCache.entry("t1", mac: "m1", in: root), entry)
    }

    /// A session left idle since the day before is still listed: once the app has published, its title outlasts half a day
    /// of the app being closed, through the prune the Service Extension runs on any FINISHED, so the card has it when that
    /// session goes working again.
    func testAListedSessionIdleForADayKeepsItsTitleThroughTheExtensionsPrune() throws {
        // The file system stamps what it writes with the real time, so this clock starts there.
        let opened = Date.now
        let tag = ActivityFocusTag.make(session: "s1", key: key)
        _ = ActivityFocusPublisher.store(fresh(), on: ["m1"], now: opened, root: root)
        let file = root.appendingPathComponent("m1/\(tag).json")
        try FileManager.default.setAttributes([.modificationDate: opened.addingTimeInterval(-20 * 3600)], ofItemAtPath: file.path)
        _ = ActivityFocusPublisher.store(fresh(), on: ["m1"], now: opened, root: root)
        ActivityFocusCache.prune(now: opened.addingTimeInterval(ActivityFocusCache.keep - ActivityFocusCache.refresh - 60), in: root)
        XCTAssertEqual(ActivityFocusCache.words(tag, in: root)?.title, "Fix the flaky sync test")
    }

    func testTheDemoNeverWritesTheRealStore() {
        XCTAssertNotEqual(ActivityFocusCache.root(demo: true), ActivityFocusCache.root())
    }
}
