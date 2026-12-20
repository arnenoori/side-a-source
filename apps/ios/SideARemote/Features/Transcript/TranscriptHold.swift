import Observation
import SwiftUI

@MainActor @Observable
final class TranscriptHold {
    nonisolated deinit {}

    private(set) var quiet = false
    // Measure from the original anchor to compensate for scroll updates applied a frame late.
    @ObservationIgnored private var anchor: End?
    var keepsLine: Bool { anchor != nil }
    // Only scrolling changes this flag; lazy-stack height estimates can briefly put the end in view.
    @ObservationIgnored private var pinned = true
    // Lazy stacks revise estimated row heights; retain a visible row to compensate for changes above it.
    @ObservationIgnored private var reading: (id: String, top: CGFloat)?
    @ObservationIgnored private var tops: [String: CGFloat] = [:]

    nonisolated static let page = "transcript.page"
    @ObservationIgnored var latest: End?
    @ObservationIgnored private var release: Task<Void, Never>?
    @ObservationIgnored var settles = Duration.milliseconds(600)

    nonisolated static func atEnd(_ geometry: ScrollGeometry) -> Bool { distanceToEnd(geometry) <= 40 }

    nonisolated static func endInView(_ geometry: ScrollGeometry) -> Bool { distanceToEnd(geometry) <= 120 }

    fileprivate nonisolated static func distanceToEnd(_ geometry: ScrollGeometry) -> CGFloat {
        geometry.contentSize.height - (geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height)
    }

    nonisolated struct End: Equatable, Sendable {
        var height: CGFloat
        var below: CGFloat
        var offset: CGFloat
        // Use an absolute y target; the bottom edge anchor can still refer to the pre-update height.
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

    func target(from old: End, to new: End) -> CGFloat? {
        guard new.height != old.height else {
            pinned = new.below <= 40
            let over = tops.filter { $0.value <= new.offset }
            reading = (over.max { $0.value < $1.value } ?? tops.min { $0.value < $1.value }).map { ($0.key, $0.value) }
            return nil
        }
        if let anchor { return max(0, anchor.offset + new.height - anchor.height) }
        // A temporarily short lazy-stack estimate must not pin the reader to the end.
        if !pinned, old.below < -0.5 { return max(0, old.offset) }
        return new.height > old.height && pinned ? new.endY : nil
    }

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

// Lazy-stack rows can appear after the insertion animation; remember arrivals across updates.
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
