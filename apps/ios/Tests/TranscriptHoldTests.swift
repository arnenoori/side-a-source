import SideAProtocol
import SwiftUI
import XCTest
@testable import SideARemote

@MainActor
final class TranscriptHoldTests: XCTestCase {
    /// The transcript's scrolling around one running turn: messages, the turn's rows with its newest words, its line last, the
    /// stall banner under it, and a composer over the bottom.
    @MainActor @Observable fileprivate final class Page {
        nonisolated deinit {}
        let hold = TranscriptHold()
        var unfolded: Set<String> = []
        var rows: [Row] = [Row(id: "more", height: 32), Row(id: "s1"), Row(id: "s2"), Row(id: "s3"), Row(id: "words", height: 60, keeps: true)]
        var atEnd = true
        var endInView = true
        var taps = 0
        var scrollTo: CGFloat?
        var offset: CGFloat = 0
        var ended = false
        let trailing: CGFloat
        @ObservationIgnored let line = UIView()
        @ObservationIgnored let banner = UIView()
        @ObservationIgnored let above = UIView()

        init(trailing: CGFloat = 100) { self.trailing = trailing }

        func tap() { taps += 1 }

        /// The agent says more: its words so far join the steps, the new ones show with the turn closed.
        func say(_ id: String) {
            rows = rows.map { Row(id: $0.id, height: $0.height) } + [Row(id: id, height: 60, keeps: true)]
        }

        /// The turn ends, as the model says it: no animation of its own.
        func end() { ended = true }
    }

    fileprivate struct Row: Identifiable, Equatable {
        let id: String
        var height: CGFloat = 44
        var keeps = false
    }

    fileprivate struct Marker: UIViewRepresentable {
        let view: UIView
        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ uiView: UIView, context: Context) {}
    }

    fileprivate struct Harness: View {
        @Bindable var page: Page
        @State private var position = ScrollPosition(edge: .bottom)

        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<30, id: \.self) { index in
                        tracked("m\(index)") {
                            Text("Message \(index)")
                                .frame(height: 60)
                                .overlay(alignment: .topLeading) { if index == 29 { Marker(view: page.above).frame(width: 1, height: 1) } }
                        }
                    }
                    // One row, as a turn is: its rows in order, the line last. Once it ends, its newest words fold away and
                    // its answer comes in under it, in one motion.
                    tracked("turn") {
                        VStack(alignment: .leading, spacing: 0) {
                            let expanded = page.unfolded.contains("turn")
                            ForEach(page.rows) { row in
                                Text(row.id)
                                    .frame(height: row.height)
                                    .unfolded(expanded || row.keeps && !page.ended, from: page.ended ? .top : .bottom)
                                    .transition(.unfold(from: .bottom))
                            }
                            Text(page.ended ? "Worked for 31m" : "Working")
                                .frame(height: 44)
                                .overlay(alignment: .topLeading) { Marker(view: page.line).frame(width: 1, height: 1) }
                        }
                        .animation(Motion.smooth(false), value: page.rows.count)
                        .transaction(value: page.ended) { $0.animation = Motion.smooth(false) }
                    }
                    if page.ended {
                        tracked("answer") { Text("The answer").frame(height: 120, alignment: .top) }
                            .transition(.unfold(from: .top))
                    }
                    Text("No progress for 12 minutes")
                        .frame(height: page.trailing, alignment: .top)
                        .overlay(alignment: .topLeading) { Marker(view: page.banner).frame(width: 1, height: 1) }
                }
                .animation(Motion.smooth(false), value: page.ended)
                .coordinateSpace(.named(TranscriptHold.page))
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .safeAreaInset(edge: .bottom) { Color.gray.frame(height: 90) }
            .onScrollGeometryChange(for: Bool.self, of: TranscriptHold.atEnd) { _, end in page.atEnd = end }
            .onScrollGeometryChange(for: Bool.self, of: TranscriptHold.endInView) { _, inView in page.endInView = inView }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in page.offset = y }
            // As the transcript does.
            .onScrollGeometryChange(for: TranscriptHold.End.self, of: TranscriptHold.End.init) { old, new in
                page.hold.latest = new
                guard let y = page.hold.target(from: old, to: new) else { return }
                withTransaction(\.disablesAnimations, true) { position.scrollTo(y: y) }
            }
            .onChange(of: page.taps) {
                withAnimation(Motion.smooth(false)) { page.hold.toggle("turn", in: &page.unfolded, above: true, endInView: page.endInView) }
            }
            .onChange(of: page.scrollTo) { _, y in if let y { position.scrollTo(y: y) } }
        }

        /// A row whose place in the page the hold keeps, as the transcript's rows are.
        private func tracked(_ id: String, @ViewBuilder _ row: () -> some View) -> some View {
            row().onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(TranscriptHold.page)).minY } action: { top in
                guard let y = page.hold.row(id, at: top) else { return }
                withTransaction(\.disablesAnimations, true) { position.scrollTo(y: y) }
            }
        }
    }

    /// The app's own turn row at a page's end, its words drawn by a view that counts how often it is built: a view built
    /// again is a second copy, cross-faded or dissolved into the first.
    @MainActor @Observable fileprivate final class FoldPage {
        nonisolated deinit {}
        let hold = TranscriptHold()
        @ObservationIgnored let model = AppModel.unpaired()
        var fold: TurnFold
        var answer: TranscriptItem?
        var atEnd = true
        var offset: CGFloat = 0
        @ObservationIgnored let above = UIView()
        @ObservationIgnored let banner = UIView()
        @ObservationIgnored private var views: [Int: UIView] = [:]
        @ObservationIgnored var built: [Int: Int] = [:]

        init(_ items: [TranscriptItem]) { fold = TurnFold(id: "turn", items: items, started: nil, duration: nil, live: true) }

        func words(_ seq: Int) -> UIView {
            if let view = views[seq] { return view }
            let view = UIView()
            views[seq] = view
            return view
        }

        /// What the turn has done, as the model says it: no animation of its own.
        func run(_ items: [TranscriptItem]) { fold = TurnFold(id: "turn", items: items, started: nil, duration: nil, live: true) }

        /// The turn ends with `answer` under it.
        func end(_ items: [TranscriptItem], answer: TranscriptItem) {
            fold = TurnFold(id: "turn", items: items, started: nil, duration: 60, live: false)
            self.answer = answer
        }
    }

    fileprivate struct Words: UIViewRepresentable {
        let page: FoldPage
        let seq: Int

        func makeUIView(context: Context) -> UIView {
            page.built[seq, default: 0] += 1
            return page.words(seq)
        }

        func updateUIView(_ uiView: UIView, context: Context) {}
    }

    fileprivate struct FoldHarness: View {
        @Bindable var page: FoldPage
        @State private var position = ScrollPosition(edge: .bottom)

        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<30, id: \.self) { index in
                        Text("Message \(index)")
                            .frame(height: 60)
                            .overlay(alignment: .topLeading) { if index == 29 { Marker(view: page.above).frame(width: 1, height: 1) } }
                    }
                    TurnFoldRow(fold: page.fold, answer: page.answer, expanded: false,
                                live: page.fold.live ? LiveTurnContext(agent: .claude) : nil) { _ in } step: { item in
                        if case .assistant(let message) = item {
                            Words(page: page, seq: message.seq).frame(maxWidth: .infinity).frame(height: 60)
                        } else {
                            Text(item.id).frame(height: 44)
                        }
                    }
                    // As the transcript does.
                    .transaction(value: page.fold.live) { $0.animation = Motion.smooth(false) }
                    Text("No progress for 12 minutes")
                        .frame(height: 100, alignment: .top)
                        .overlay(alignment: .topLeading) { Marker(view: page.banner).frame(width: 1, height: 1) }
                }
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .safeAreaInset(edge: .bottom) { Color.gray.frame(height: 90) }
            .onScrollGeometryChange(for: Bool.self, of: TranscriptHold.atEnd) { _, end in page.atEnd = end }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in page.offset = y }
            .onScrollGeometryChange(for: TranscriptHold.End.self, of: TranscriptHold.End.init) { old, new in
                page.hold.latest = new
                guard let y = page.hold.target(from: old, to: new) else { return }
                withTransaction(\.disablesAnimations, true) { position.scrollTo(y: y) }
            }
            .environment(page.model)
        }
    }

    /// A view's place on screen, a value for each frame drawn, with how many display frames went by before each.
    fileprivate struct Path: RandomAccessCollection {
        var values: [CGFloat] = []
        /// 1 for a frame drawn on time; more when a busy main thread left frames undrawn before it.
        var frames: [Int] = []
        var startIndex: Int { values.startIndex }
        var endIndex: Int { values.endIndex }
        subscript(index: Int) -> CGFloat { values[index] }

        func since(_ start: Int) -> Path { Path(values: Array(values[start...]), frames: Array(frames[start...])) }
    }

    /// Where the markers are drawn, frame by frame: what the screen shows, mid-animation included.
    @MainActor fileprivate final class Track: NSObject {
        private let views: [UIView]
        private var link: CADisplayLink?
        private var drawn: CFTimeInterval?
        private(set) var paths: [Path]

        init(_ views: [UIView]) {
            self.views = views
            paths = views.map { _ in Path() }
        }

        func start() {
            link = CADisplayLink(target: self, selector: #selector(frame(_:)))
            link?.add(to: .main, forMode: .common)
        }

        func stop() { link?.invalidate() }

        @objc private func frame(_ link: CADisplayLink) {
            // The clock the positions are read at: after a stall the link's own timestamp lags it.
            let now = CACurrentMediaTime()
            let frames = drawn.map { min(60, max(1, Int(((now - $0) / max(link.duration, 1.0 / 120)).rounded()))) } ?? 1
            drawn = now
            for (index, view) in views.enumerated() {
                guard let layer = view.layer.presentation(), let root = view.window?.layer.presentation() else { continue }
                paths[index].values.append(layer.convert(layer.bounds, to: root).minY)
                paths[index].frames.append(frames)
            }
        }

        /// Until nothing has moved for a third of a second.
        var resting: Bool {
            paths.allSatisfy { path in path.count > 20 && Set(path.suffix(20).map { ($0 * 2).rounded() }).count == 1 }
        }
    }

    private func host(_ page: Page) throws -> UIWindow { try host(Harness(page: page)) }

    private func host(_ view: some View) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene, "the test host has a window scene")
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        return window
    }

    /// The page has landed at its end and come to rest.
    private func landed(_ page: Page) async throws {
        let track = Track([page.line, page.banner])
        track.start()
        defer { track.stop() }
        try await eventually("landed at its end") { page.offset > 0 && page.atEnd && track.resting }
    }

    /// Tracks the line, the banner under it and the message over the turn through `change`, until they come to rest.
    private func track(_ page: Page, _ change: () -> Void) async throws -> (line: Path, banner: Path, above: Path) {
        let paths = try await follow([page.line, page.banner, page.above], change)
        return (paths[0], paths[1], paths[2])
    }

    /// Where each view is drawn through `change`, frame by frame, until they come to rest; one put in by the change from when
    /// it shows. `midway` runs once the first view has started to move.
    private func follow(_ views: [UIView], midway: (() -> Void)? = nil, _ change: () -> Void) async throws -> [Path] {
        let track = Track(views)
        track.start()
        defer { track.stop() }
        try await eventually("at rest") { track.resting }
        let rested = track.paths.map(\.count)
        change()
        if let midway, let first = track.paths.first?.last {
            try await eventually("moving") { track.paths.first.map { abs(($0.last ?? first) - first) > 8 } ?? false }
            midway()
        }
        try await eventually("moved and came to rest") { zip(track.paths, rested).allSatisfy { $0.count > $1 + 20 } && track.resting }
        return zip(track.paths, rested).map { $0.since(max(0, $1 - 1)) }
    }

    private func still(_ path: Path, within points: CGFloat, _ message: String) {
        guard let low = path.min(), let high = path.max() else { return XCTFail("no frames: \(message)") }
        XCTAssertLessThanOrEqual(high - low, points, "\(message): \(path.map { Int($0.rounded()) })")
    }

    /// No frame takes much of the way, however far it goes: one motion, not a jump. A busy simulator leaves frames undrawn
    /// while the motion goes on, and what moved meanwhile shows within the next few frames drawn: a step there is measured
    /// over the frames it covers.
    private func gentle(_ path: Path, _ message: String) {
        let largest = path.indices.dropFirst().map { index in
            let undrawn = path.frames[max(1, index - 2)...index].reduce(0) { $0 + $1 - 1 }
            return abs(path[index] - path[index - 1]) / CGFloat(1 + undrawn)
        }.max() ?? 0
        let way = (path.max() ?? 0) - (path.min() ?? 0)
        XCTAssertLessThanOrEqual(largest, max(4, way / 5), "\(message): \(path.map { Int($0.rounded()) })")
    }

    private func monotonic(_ path: Path, _ message: String) {
        let steps = zip(path, path.dropFirst()).map { $1 - $0 }
        let up = steps.filter { $0 > 0.5 }, down = steps.filter { $0 < -0.5 }
        XCTAssertTrue(up.isEmpty || down.isEmpty, "\(message), one way: \(path.map { Int($0.rounded()) })")
    }

    func testAtTheEndTheStepsOpenOverTheLineAndNothingUnderItMoves() async throws {
        let page = Page()
        let window = try host(page)
        defer { window.isHidden = true }
        try await landed(page)

        let opened = try await track(page) { page.tap() }
        XCTAssertTrue(page.hold.quiet, "the follow button stays away while the steps open")
        still(opened.banner, within: 2, "the banner under the line keeps its place as the steps open")
        still(opened.line, within: 2, "and so does the line, under the finger")
        monotonic(opened.above, "the conversation over the turn goes up to make room")
        XCTAssertLessThan(try XCTUnwrap(opened.above.last), try XCTUnwrap(opened.above.first) - 100)
        XCTAssertTrue(page.atEnd, "the page is still at its end")

        let closed = try await track(page) { page.tap() }
        still(closed.banner, within: 2, "and as they close")
        still(closed.line, within: 2, "the line too")
        monotonic(closed.above, "the conversation comes back down")
    }

    func testAFewPointsShortOfTheEndTheLineStillKeepsItsPlace() async throws {
        let page = Page()
        let window = try host(page)
        defer { window.isHidden = true }
        try await landed(page)
        // Where a step arriving can leave a page: the scroll view's bottom anchor holds only a page exactly at the end.
        page.scrollTo = page.offset - 9
        try await eventually("a few points short") { (page.hold.latest?.below ?? 0) > 8 }

        let opened = try await track(page) { page.tap() }
        still(opened.line, within: 8, "the line stays under the finger")
        still(opened.banner, within: 8, "and the banner under it")
        monotonic(opened.above, "the conversation over the turn goes up to make room")
    }

    func testReadingAwayTheLineStaysUnderTheFingerAsTheStepsOpenAndClose() async throws {
        let page = Page(trailing: 500)
        let window = try host(page)
        defer { window.isHidden = true }
        try await landed(page)
        page.scrollTo = page.offset - 200
        try await eventually("reading away") { !page.atEnd }

        let opened = try await track(page) { page.tap() }
        still(opened.line, within: 8, "the steps open over the line and it stays under the finger")
        XCTAssertLessThan(try XCTUnwrap(opened.above.last), try XCTUnwrap(opened.above.first) - 100, "what was over the turn made room")
        monotonic(opened.above, "in one motion")

        let closed = try await track(page) { page.tap() }
        still(closed.line, within: 8, "and as they close")
        monotonic(closed.above, "in one motion")
    }

    func testWordsArrivingWhileOpenGoUnderTheEarlierOnesAndTheEndKeepsItsPlace() async throws {
        let page = Page()
        let window = try host(page)
        defer { window.isHidden = true }
        try await landed(page)
        _ = try await track(page) { page.tap() }

        let arrived = try await track(page) { page.say("more words") }
        XCTAssertEqual(page.rows.map(\.id), ["more", "s1", "s2", "s3", "words", "more words"], "the newest words come last, over the line")
        still(arrived.banner, within: 2, "the page follows them at its end, without a jump")
        still(arrived.line, within: 2, "the line stays last, where it was")
        monotonic(arrived.above, "the conversation goes up to make room")
    }

    func testWordsArrivingWhileReadingAwayLeaveWhatIsReadStill() async throws {
        let page = Page(trailing: 500)
        let window = try host(page)
        defer { window.isHidden = true }
        try await landed(page)
        page.scrollTo = page.offset - 200
        try await eventually("reading away") { !page.atEnd }
        _ = try await track(page) { page.tap() }
        try await eventually("the line let go") { !page.hold.keepsLine }

        let arrived = try await track(page) { page.say("more words") }
        still(arrived.above, within: 1, "what the reader is on stays where it is")
        XCTAssertEqual(try XCTUnwrap(arrived.line.last) - (try XCTUnwrap(arrived.line.first)), 60, accuracy: 1, "the words go in over the line")
        monotonic(arrived.line, "pushing it down once")
    }

    func testATurnEndingAtTheEndIsOneMotionAndNothingUnderItMoves() async throws {
        for open in [false, true] {
            let page = Page()
            let window = try host(page)
            defer { window.isHidden = true }
            try await landed(page)
            if open { _ = try await track(page) { page.tap() } }

            let ended = try await track(page) { page.end() }
            let how = open ? "open" : "closed"
            still(ended.banner, within: 2, "\(how), the end keeps its place as the turn ends")
            monotonic(ended.above, "\(how), the conversation over the turn goes up once")
            gentle(ended.above, "\(how), and smoothly")
            monotonic(ended.line, "\(how), the line goes up once, as its answer comes in under it")
            gentle(ended.line, "\(how), smoothly too")
        }
    }

    /// A machine too busy to draw some frames of a motion skips them: still one motion, not a jump.
    func testFramesABusyMachineSkipsAreNoJump() async throws {
        let page = Page()
        let window = try host(page)
        defer { window.isHidden = true }
        try await landed(page)
        let paths = try await follow([page.line, page.above], midway: { usleep(90_000) }) { page.end() }
        monotonic(paths[0], "the line goes up once")
        gentle(paths[0], "smoothly, over the frames it couldn't draw too")
        gentle(paths[1], "and the conversation over it")
    }

    /// What `gentle` forgives is only frames the machine didn't draw: a jump with every frame drawn is still a jump.
    func testAJumpWithEveryFrameDrawnIsStillAJump() {
        let moves: [CGFloat] = [300, 300, 296, 290, 240, 232, 226, 222, 220, 220]
        XCTExpectFailure("a move made within one frame") {
            gentle(Path(values: moves, frames: Array(repeating: 1, count: moves.count)), "drawn on time")
        }
        gentle(Path(values: moves, frames: [1, 1, 1, 6, 1, 1, 1, 1, 1, 1]), "after five frames went undrawn")
    }

    func testATurnEndingWhileReadingAwayLeavesWhatIsReadStill() async throws {
        for open in [false, true] {
            let page = Page(trailing: 500)
            let window = try host(page)
            defer { window.isHidden = true }
            try await landed(page)
            page.scrollTo = page.offset - 200
            try await eventually("reading away") { !page.atEnd }
            if open {
                _ = try await track(page) { page.tap() }
                try await eventually("the line let go") { !page.hold.keepsLine }
            }

            let ended = try await track(page) { page.end() }
            still(ended.above, within: 1, "\(open ? "open" : "closed"), what the reader is on stays where it is")
            monotonic(ended.banner, "and what comes in under the turn pushes the rest down once")
        }
    }

    func testNewWordsWithTheStepsClosedPushTheLastOnesUpInOneMotion() async throws {
        let first = message(1, "Pointing staging first.")
        let page = FoldPage([first, tool("read"), tool("edit")])
        let window = try host(FoldHarness(page: page))
        defer { window.isHidden = true }
        try await eventually("landed at its end") { page.offset > 0 && page.atEnd }

        let paths = try await follow([page.above, page.banner]) {
            page.run([first, tool("read"), tool("edit"), message(4, "One test failed."), tool("fix")])
        }
        monotonic(paths[0], "the conversation over the turn goes up as the new words come in")
        gentle(paths[0], "smoothly: the words came in whole and the page went up by them in a frame")
        still(paths[1], within: 2, "the end keeps its place")
        XCTAssertEqual(page.built, [1: 1, 4: 1], "each words built once: no copy cross-faded into another")
    }

    func testAnAnswerThatCameBeforeTheEndMovesUnderTheLineAsItself() async throws {
        let answer = message(5, "LAN mode works.")
        let steps = [message(1, "Pointing staging first."), tool("read"), tool("edit")]
        let page = FoldPage(steps + [answer])
        let window = try host(FoldHarness(page: page))
        defer { window.isHidden = true }
        try await eventually("landed at its end") { page.offset > 0 && page.atEnd }

        let paths = try await follow([page.words(5), page.above, page.banner]) { page.end(steps, answer: answer) }
        XCTAssertEqual(page.built[5], 1, "the answer is one view, moved under the line: built again, it showed twice")
        monotonic(paths[0], "it goes down once")
        gentle(paths[0], "smoothly")
        monotonic(paths[1], "the conversation over the turn goes one way")
        gentle(paths[1], "smoothly")
        still(paths[2], within: 2, "the end keeps its place")
    }

    private func message(_ seq: Int, _ text: String) -> TranscriptItem {
        .assistant(TranscriptMessage(seq: seq, uuid: "a\(seq)", role: .assistant, at: Double(seq), text: text))
    }

    private func tool(_ id: String) -> TranscriptItem {
        .tool(TranscriptTool(id: id, name: "Bash", summary: id, action: .command(id), status: .ok, startedAt: 1, endedAt: 2))
    }

    func testTheFollowButtonWaitsUntilTheEndIsOutOfView() async throws {
        let page = Page()
        let window = try host(page)
        defer { window.isHidden = true }
        try await landed(page)
        let end = page.offset
        page.scrollTo = end - 80
        try await eventually("off the end") { !page.atEnd }
        XCTAssertTrue(page.endInView, "a little way up, the end and the card's buttons are still in view: no button over them")
        page.scrollTo = end - 200
        try await eventually("the end out of view") { !page.endInView }
        XCTAssertFalse(page.atEnd)
    }

    func testOpeningKeepsTheLineOnlyAwayFromTheEndAndTheReaderTakesOver() async throws {
        let hold = TranscriptHold()
        hold.settles = .milliseconds(40)
        var unfolded: Set<String> = []
        hold.latest = TranscriptHold.End(height: 2000, below: 0, offset: 1200)
        hold.toggle("turn", in: &unfolded, above: true, endInView: true)
        XCTAssertFalse(hold.keepsLine, "at its end the scroll view keeps the end itself")
        XCTAssertTrue(hold.quiet)
        XCTAssertEqual(hold.target(from: TranscriptHold.End(height: 2000, below: 9, offset: 1200),
                                   to: TranscriptHold.End(height: 2044, below: 53, offset: 1200)), 1253, "a few points short, growth takes it to the end")
        XCTAssertNil(hold.target(from: TranscriptHold.End(height: 2044, below: 53, offset: 1200),
                                 to: TranscriptHold.End(height: 2044, below: 244, offset: 1009)), "the reader scrolls up")
        XCTAssertNil(hold.target(from: TranscriptHold.End(height: 2044, below: 244, offset: 1009),
                                 to: TranscriptHold.End(height: 2088, below: 288, offset: 1009)), "a page being read is left where it is")
        XCTAssertNil(hold.target(from: TranscriptHold.End(height: 2088, below: 288, offset: 1009),
                                 to: TranscriptHold.End(height: 1850, below: 30, offset: 1009)), "rows measured short for a frame")
        XCTAssertNil(hold.target(from: TranscriptHold.End(height: 1850, below: 30, offset: 1009),
                                 to: TranscriptHold.End(height: 2110, below: 310, offset: 1009)),
                     "bring the end near only for that frame: the page being read stays where it is")
        XCTAssertEqual(hold.target(from: TranscriptHold.End(height: 1700, below: -100, offset: 1009),
                                   to: TranscriptHold.End(height: 2110, below: 0, offset: 1319)), 1009,
                       "or past where it was read, and the scroll view took it to the end as it grew back")

        hold.latest = TranscriptHold.End(height: 2000, below: 200, offset: 1000)
        hold.toggle("turn", in: &unfolded, above: true, endInView: false)
        XCTAssertTrue(hold.keepsLine)
        XCTAssertEqual(hold.target(from: TranscriptHold.End(height: 2000, below: 200, offset: 1000),
                                   to: TranscriptHold.End(height: 1990, below: 190, offset: 1000)), 990, "closing takes back what it added, frame by frame")
        hold.readerScrolled()
        XCTAssertFalse(hold.keepsLine, "a reader's scroll is theirs")
        XCTAssertFalse(hold.quiet)

        hold.toggle("turn", in: &unfolded, above: false, endInView: false)
        XCTAssertFalse(hold.keepsLine, "a finished turn's steps open under its line, which stays without help")
        hold.toggle("turn", in: &unfolded, above: true, endInView: false)
        try await eventually("let go once the steps have opened") { !hold.keepsLine }
    }

    func testReadAwayFromTheEndWhatIsReadStaysPutAsTheRowsOverItChange() {
        let hold = TranscriptHold()
        _ = hold.row("earlier", at: 0)
        _ = hold.row("read", at: 900)
        _ = hold.row("turn", at: 1300)
        let away = TranscriptHold.End(height: 2000, below: 200, offset: 1000)
        hold.latest = away
        XCTAssertNil(hold.target(from: TranscriptHold.End(height: 2000, below: 0, offset: 1200), to: away), "the reader scrolls up")
        XCTAssertNil(hold.row("turn", at: 1350), "rows under the one read leave it where it is")
        XCTAssertEqual(hold.row("read", at: 872), 972, "rows over it guessed shorter: the page moves up with them")
        hold.latest = TranscriptHold.End(height: 1972, below: 200, offset: 972)
        XCTAssertNil(hold.row("read", at: 872), "once")
        XCTAssertNil(hold.row("read", at: nil))
        XCTAssertNil(hold.row("read", at: 900), "a row gone and back is no move")

        let end = TranscriptHold()
        _ = end.row("read", at: 900)
        let atEnd = TranscriptHold.End(height: 2000, below: 0, offset: 1200)
        end.latest = atEnd
        XCTAssertNil(end.target(from: TranscriptHold.End(height: 2000, below: 0, offset: 1190), to: atEnd))
        XCTAssertNil(end.row("read", at: 872), "at the end the end is kept instead")
    }

    func testARunningTurnReadsInTheOrderItCameWithItsNewestWordsOverTheLine() throws {
        func fold(_ items: [TranscriptItem]) -> TurnFold { TurnFold(id: "turn", items: items, started: nil, duration: nil, live: true) }
        let before = fold([message(1, "Pointing staging first."), tool("read"), tool("edit")])
        XCTAssertEqual(RunningRow.of(before, expanded: false).filter(\.shown).map(\.id), ["m-1"], "closed, only the newest words show")
        XCTAssertEqual(RunningRow.of(before, expanded: true).map(\.id), ["m-1", "t-read", "t-edit"])

        let after = fold([message(1, "Pointing staging first."), tool("read"), tool("edit"), message(4, "One test failed."), tool("fix")])
        let open = RunningRow.of(after, expanded: true)
        XCTAssertEqual(open.map(\.id), ["m-1", "t-read", "t-edit", "m-4", "t-fix"], "words that arrive go after what came before them, not over it")
        XCTAssertTrue(open.allSatisfy(\.shown))
        XCTAssertEqual(open.filter(\.keeps).map(\.id), ["m-4"])
        XCTAssertEqual(RunningRow.of(after, expanded: false).filter(\.shown).map(\.id), ["m-4"], "closed, the newest words, which the earlier ones gave way to")
        XCTAssertEqual(open.map(\.gap), [false, true, true, true, true], "the first row leaves its room to the row before the turn")
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never: \(what)")
    }
}
