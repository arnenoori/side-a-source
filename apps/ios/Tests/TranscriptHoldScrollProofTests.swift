import SwiftUI
import XCTest
@testable import SideARemote

@MainActor
final class TranscriptHoldScrollProofTests: XCTestCase {
    private func end(height: CGFloat, offset: CGFloat, inset: CGFloat, viewport: CGFloat) -> TranscriptHold.End {
        let geometry = ScrollGeometry(contentOffset: CGPoint(x: 0, y: offset - inset), contentSize: CGSize(width: 320, height: height),
                                      contentInsets: EdgeInsets(top: inset, leading: 0, bottom: 0, trailing: 0),
                                      containerSize: CGSize(width: 320, height: viewport))
        let below = height - viewport - offset
        XCTAssertEqual(TranscriptHold.atEnd(geometry), below <= 40)
        XCTAssertEqual(TranscriptHold.endInView(geometry), below <= 120)
        let result = TranscriptHold.End(geometry)
        XCTAssertEqual(result, .init(height: height, below: below, offset: offset))
        XCTAssertEqual(result.endY, max(0, height - viewport))
        return result
    }

    func testOneThousandVirtualScrollSequences() {
        for seed in 0..<1_000 {
            var random = SplitMix64(state: UInt64(seed))
            let hold = TranscriptHold()
            let inset = CGFloat(random.index(80))
            let viewport = CGFloat(250 + random.index(550))
            let start = end(height: viewport + 800, offset: CGFloat(random.index(861)), inset: inset, viewport: viewport)
            let pinned = start.below <= 40
            XCTAssertNil(hold.target(from: start, to: start))
            hold.latest = start
            var unfolded: Set<String> = []
            let anchored = seed.isMultiple(of: 2) && start.below > 0.5
            hold.toggle("alex", in: &unfolded, above: seed.isMultiple(of: 2), endInView: start.below <= 120)
            XCTAssertEqual(unfolded, ["alex"])
            XCTAssertEqual(hold.keepsLine, anchored)
            var previous = start
            for step in 0..<12 {
                if step == 6 {
                    hold.readerScrolled()
                    XCTAssertFalse(hold.keepsLine)
                    XCTAssertFalse(hold.quiet)
                }
                // The new layout can be measured repeatedly before the old scroll offset is applied.
                let next = end(height: viewport + CGFloat(step * 1_200 + random.index(1_199) - 200),
                               offset: start.offset, inset: inset, viewport: viewport)
                let target = hold.target(from: previous, to: next)
                let expected: CGFloat? = if next.height == previous.height {
                    nil
                } else if anchored && step < 6 {
                    max(0, next.height - (start.height - start.offset))
                } else if pinned && next.height > previous.height {
                    next.endY
                } else if !pinned && previous.below < -0.5 {
                    previous.offset
                } else {
                    nil
                }
                XCTAssertEqual(target, expected, "seed \(seed), step \(step)")
                XCTAssertGreaterThanOrEqual(target ?? 0, 0)
                hold.latest = next
                previous = next
            }
            hold.readerScrolled()
        }
    }

    func testReadingRowCompensatesOnlyForItsOwnMovement() {
        for pinned in [false, true] {
            for growth in [-250.0, -30, 0, 40, 200] {
                let hold = TranscriptHold()
                let offset: CGFloat = 100
                let end = TranscriptHold.End(height: 1_000, below: pinned ? 40 : 41, offset: offset)
                XCTAssertNil(hold.row("alex", at: 80))
                XCTAssertNil(hold.row("you", at: 200))
                XCTAssertNil(hold.target(from: end, to: end))
                hold.latest = end
                XCTAssertNil(hold.row("you", at: 250))
                XCTAssertEqual(hold.row("alex", at: 80 + growth), pinned || growth == 0 ? nil : max(0, offset + growth))
                XCTAssertNil(hold.row("alex", at: nil))
                XCTAssertNil(hold.row("alex", at: 80))
            }
        }
    }

    func testJoinedRowsMembership() {
        for atEnd in [false, true] {
            for leading in 0...3 {
                for trailing in 0...3 {
                    let known = ["alex", "you"]
                    let head = (0..<leading).map { "head-\($0)" }
                    let tail = (0..<trailing).map { "tail-\($0)" }
                    let all = head + known + tail
                    let rows = JoinedRows(atEnd: atEnd)
                    XCTAssertEqual(rows.joining(known), [])
                    rows.saw(known)
                    XCTAssertEqual(rows.joining(all), Set(atEnd ? tail : head + tail))
                    XCTAssertEqual(rows.joining(Array(known.reversed())), [])
                    XCTAssertEqual(rows.joining(["alex"]), [])
                    rows.saw(all)
                    let next = all + ["next"]
                    XCTAssertTrue(rows.joining(next).contains("next"))
                    XCTAssertTrue(rows.joining(next).isSubset(of: Set(tail + (atEnd ? [] : head) + ["next"])))
                }
            }
        }
    }

    func testShortLazyEstimateDuringOverscrollKeepsTargetNonnegative() {
        let hold = TranscriptHold()
        let reading = TranscriptHold.End(height: 800, below: 200, offset: 80)
        XCTAssertNil(hold.target(from: reading, to: reading))
        let overscrolled = TranscriptHold.End(height: 500, below: -20, offset: -12)
        let grown = TranscriptHold.End(height: 720, below: 200, offset: -12)
        let target = hold.target(from: overscrolled, to: grown)
        XCTAssertEqual(target, 0)
        XCTAssertGreaterThanOrEqual(target ?? 0, 0)
    }
}
