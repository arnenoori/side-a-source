import SideARemoteShared
import SwiftUI
import WidgetKit

struct SnapshotEntry: TimelineEntry {
    let date: Date
    /// Nil: no paired Mac, so the widget asks to pair.
    let snapshot: WidgetSnapshot?

    var asOf: String? {
        guard let snapshot, date.timeIntervalSince(snapshot.updatedAt) >= 15 * 60 else { return nil }
        return "as of \(snapshot.updatedAt.formatted(date: .omitted, time: .shortened))"
    }
}

/// The app reloads the widgets when the snapshot changes; the timeline only adds the moments the
/// view changes by itself: going stale, and the limit resetting.
struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry { SnapshotEntry(date: .now, snapshot: .placeholder) }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        completion(SnapshotEntry(date: .now, snapshot: context.isPreview ? .placeholder : WidgetSnapshot.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let snapshot = WidgetSnapshot.load()
        let now = Date.now
        let later = [snapshot.map { $0.updatedAt.addingTimeInterval(15 * 60) }, snapshot?.tightest?.resetsAt]
            .compactMap { $0 }.filter { $0 > now }.sorted()
        let entries = ([now] + later).map { SnapshotEntry(date: $0, snapshot: snapshot) }
        completion(Timeline(entries: entries, policy: .never))
    }
}
