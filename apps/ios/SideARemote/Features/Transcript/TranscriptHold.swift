import Observation
import SwiftUI

/// Where the page stands as it changes under the reader. At its end it keeps its end. A running turn's steps open above its
/// line, which comes last: away from the end the page moves by what they add or take, frame by frame as they unfold, so the
/// line stays under the finger. Asked for once with the change, a scroll ran its own curve beside the rows', and the page
/// dipped and came back. Otherwise, read away from the end, what the reader is on stays where it is. The follow button doesn't
/// come up for a line's steps: they moved the end, the reader didn't leave it.
@MainActor @Observable
final class TranscriptHold {
    nonisolated deinit {}

    /// A line was tapped with the end in view: the follow button waits for the reader to scroll.
    private(set) var quiet = false
    /// Where the page was when a running turn's steps began to open or close away from its end. Measured from there, a
    /// move the scroll view let pass, as it can one made in the update that toggled them, is made up the frame after.
    @ObservationIgnored private var anchor: End?
    var keepsLine: Bool { anchor != nil }
    /// The reader is at the page's end, or a few points short of it, as their last scroll left it. Only a scroll says so: a
    /// row the lazy stack measured short for a frame brought the end within reach of a page being read, and the step that
    /// grew it next took the page there.
    @ObservationIgnored private var pinned = true
    /// A row the reader has on screen and where it stood in the page as they last scrolled. The lazy stack guesses at the
    /// height of rows it hasn't built, and guessed again as steps arrived: the rows over the reader's came out shorter and
    /// what they read moved up by as much.
    @ObservationIgnored private var reading: (id: String, top: CGFloat)?
    /// Where each built row stands in the page.
    @ObservationIgnored private var tops: [String: CGFloat] = [:]

    /// The page's own space, which scrolling leaves alone, so a row moving in it is the page changing over it.
    nonisolated static let page = "transcript.page"
    /// Where the page last was, kept by the view as it scrolls and grows.
    @ObservationIgnored var latest: End?
    @ObservationIgnored private var release: Task<Void, Never>?
    /// Long enough for the steps to open or close.
    @ObservationIgnored var settles = Duration.milliseconds(600)

    nonisolated static func atEnd(_ geometry: ScrollGeometry) -> Bool { distanceToEnd(geometry) <= 40 }

    /// The follow button waits until the end is out of view: closer, it would sit on the last rows, the stall card's buttons
    /// among them, and coming up it takes room enough to keep itself up.
    nonisolated static func endInView(_ geometry: ScrollGeometry) -> Bool { distanceToEnd(geometry) <= 120 }

    fileprivate nonisolated static func distanceToEnd(_ geometry: ScrollGeometry) -> CGFloat {
        geometry.contentSize.height - (geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height)
    }

    /// How tall the page is, where it is, and how far its end is below what shows.
    nonisolated struct End: Equatable, Sendable {
        var height: CGFloat
        var below: CGFloat
        var offset: CGFloat
        /// The page at its end, as `ScrollPosition.scrollTo(y:)` takes it: the bottom edge, asked for in the update that grew
        /// the page, was where the page already was.
        var endY: CGFloat

        init(height: CGFloat, below: CGFloat, offset: CGFloat) {
            self.height = height
            self.below = below
            self.offset = offset
            endY = max(0, offset + below)
        }

        init(_ geometry: ScrollGeometry) {
            self.init(height: geometry.contentSize.height, below: TranscriptHold.distanceToEnd(geometry),
                      offset: geometry.contentOffset.y + geometry.contentInsets.top)
        }
    }

    /// Where the page goes as it changes height, made at once: nil leaves it. Steps opening away from the end move it by what
    /// they add. Rows that grew under a page a few points short of its end take it to the end; exactly at its end the scroll
    /// view's own bottom anchor does that, and a step arriving can leave the page a few points off it. Told of every change,
    /// a scroll included.
    func target(from old: End, to new: End) -> CGFloat? {
        guard new.height != old.height else {
            pinned = new.below <= 40
            let over = tops.filter { $0.value <= new.offset }
            reading = (over.max { $0.value < $1.value } ?? tops.min { $0.value < $1.value }).map { ($0.key, $0.value) }
            return nil
        }
        if let anchor { return max(0, anchor.offset + new.height - anchor.height) }
        // Measured for a frame shorter than the page the reader stood in, as a row came in under them, the page's end came
        // up past them, and as it grew back the scroll view kept them at it: a screen from what they read.
        if !pinned, old.below < -0.5 { return old.offset }
        return new.height > old.height && pinned ? new.endY : nil
    }

    /// A built row has moved in the page, or gone (nil). Where the page goes so the reader's row stays where it was on
    /// screen: nil leaves it. At the end the end is kept instead, and a line's steps opening keep the line.
    func row(_ id: String, at top: CGFloat?) -> CGFloat? {
        tops[id] = top
        guard let was = reading, was.id == id else { return nil }
        guard let top else {
            reading = nil
            return nil
        }
        reading = (id, top)
        guard !pinned, anchor == nil, let latest, top != was.top else { return nil }
        return max(0, latest.offset + top - was.top)
    }

    func readerScrolled() {
        quiet = false
        anchor = nil
        release?.cancel()
    }

    /// Steps that open `above` their line keep the line where it is. A page shorter than the screen can't move, and one
    /// exactly at its end is kept there by the scroll view.
    func toggle(_ id: String, in unfolded: inout Set<String>, above: Bool, endInView: Bool) {
        if !unfolded.insert(id).inserted { unfolded.remove(id) }
        quiet = quiet || endInView
        release?.cancel()
        anchor = above ? latest.flatMap { $0.below > 0.5 ? $0 : nil } : nil
        guard anchor != nil else { return }
        let settles = settles
        release = Task { [weak self] in
            try? await Task.sleep(for: settles)
            guard !Task.isCancelled else { return }
            self?.anchor = nil
        }
    }
}

/// The rows a list has had. Rows that join it come in by their height as they are built: the lazy stack builds them after the
/// change that brought them, whose animation has gone by then, and sometimes after the page has been asked again, so they stay
/// new for a moment. Rows it builds as the reader scrolls and a row that takes the place of one gone are no news, nor, with
/// `atEnd`, earlier rows loaded over the rest.
@MainActor final class JoinedRows {
    nonisolated deinit {}

    private let atEnd: Bool
    private var known: Set<String>?
    private var count = 0
    private var joined: [String: ContinuousClock.Instant] = [:]

    init(atEnd: Bool) { self.atEnd = atEnd }

    func joining(_ ids: [String]) -> Set<String> {
        guard let known else { return [] }
        let now = ContinuousClock.now
        let recent = Set(joined.filter { now - $0.value < .milliseconds(500) }.keys)
        guard ids.count > count else { return recent }
        guard atEnd else { return Set(ids.filter { !known.contains($0) }).union(recent) }
        guard let last = ids.lastIndex(where: known.contains) else { return recent }
        return Set(ids[(last + 1)...]).union(recent)
    }

    func saw(_ ids: [String]) {
        let now = ContinuousClock.now
        for id in joining(ids) where joined[id] == nil { joined[id] = now }
        known = (known ?? []).union(ids)
        count = ids.count
    }
}
