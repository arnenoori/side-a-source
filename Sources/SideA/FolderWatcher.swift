import CoreServices
import Foundation

@MainActor
final class FolderWatcher {
    private static let queue = DispatchQueue(label: "com.arnenoori.sidea.folder-watcher", qos: .utility)
    private nonisolated(unsafe) var stream: FSEventStreamRef?
    private let handler: ([String]) -> Void

    private final class Delivery: Sendable {
        let send: @MainActor @Sendable ([String]) -> Void
        init(_ send: @escaping @MainActor @Sendable ([String]) -> Void) { self.send = send }
    }

    init(folders: [URL], latency: TimeInterval = 0.25, handler: @escaping ([String]) -> Void) {
        self.handler = handler
        let paths = folders.map(\.path).filter { FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return }
        let delivery = Delivery { [weak self] in self?.handler($0) }
        guard let stream = Self.makeStream(paths: paths, latency: latency, delivery: delivery) else { return }
        FSEventStreamSetDispatchQueue(stream, Self.queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    /// CoreServices can deliver and release the context on the stream's queue.
    private nonisolated static func makeStream(paths: [String], latency: TimeInterval, delivery: Delivery) -> FSEventStreamRef? {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(delivery).toOpaque(),
                                           retain: { $0.map { UnsafeRawPointer(Unmanaged<Delivery>.fromOpaque($0).retain().toOpaque()) } },
                                           release: { if let info = $0 { Unmanaged<Delivery>.fromOpaque(info).release() } },
                                           copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            let changed = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            let delivery = Unmanaged<Delivery>.fromOpaque(info).takeUnretainedValue()
            Task { @MainActor in delivery.send(changed) }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        return withExtendedLifetime(delivery) {
            FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        }
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
