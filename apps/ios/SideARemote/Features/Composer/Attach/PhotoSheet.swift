import Observation
import Photos
import PhotosUI
import SideAProtocol
import SideARemoteShared
import SwiftUI

/// The library as the photo sheet needs it, apart from the sheet so the tray's side can be tried without a library.
struct PhotoLoader {
    /// A small picture of a picked photo, when this app may read the library. Without that the tile waits for the bytes.
    var thumbnail: (String) async -> UIImage?
    /// The photo's bytes as the picker hands them over, for the tray to downscale and encode once.
    var data: (PhotosPickerItem) async -> Data?

    static var live: PhotoLoader { PhotoLoader(thumbnail: { await LibraryThumbnail.image(for: $0, side: 240) }, data: { item in
        do {
            return try await item.loadTransferable(type: Data.self)
        } catch {
            RemoteLog.error(.app, "A picked photo couldn't be loaded: \(error)")
            return nil
        }
    }) }
}

/// What the photo sheet picked, as tiles in the tray: a tile the moment a photo is tapped, its picture and bytes after it.
@MainActor @Observable
final class PhotoPicks {
    nonisolated deinit {}

    private(set) var selection: [PhotosPickerItem] = []
    private(set) var limit = 1
    @ObservationIgnored var loader = PhotoLoader.live
    @ObservationIgnored private var tray: (attachments: ComposerAttachments, session: SessionKey)?
    @ObservationIgnored private var tiles: [PhotosPickerItem: UUID] = [:]
    @ObservationIgnored private var loads: [UUID: Task<Void, Never>] = [:]

    /// The sheet shows only what it picked this time, and the tray it fills is the one it opened over.
    func begin(into attachments: ComposerAttachments?, session: SessionKey?, room: Int) {
        selection = []
        tiles = [:]
        tray = attachments.flatMap { attachments in session.map { (attachments, $0) } }
        limit = max(room, 1)
    }

    func end() {
        selection = []
        tiles = [:]
        tray = nil
    }

    /// The picker reports its whole selection on every tap: what left it leaves the tray, what joined it gets a tile now.
    func picked(_ items: [PhotosPickerItem]) {
        guard let tray else { return }
        let kept = Set(items)
        var changed = false
        for (item, id) in tiles where !kept.contains(item) {
            tiles[item] = nil
            loads.removeValue(forKey: id)?.cancel()
            tray.attachments.remove(id, from: tray.session)
            changed = true
        }
        var taken: [PhotosPickerItem] = []
        for item in items {
            if tiles[item] != nil {
                taken.append(item)
                continue
            }
            let loader = loader
            guard let id = tray.attachments.reserve(preview: UIImage(), in: tray.session, refetch: { await loader.data(item) }) else {
                AttachFeedback.warning()
                break
            }
            tiles[item] = id
            taken.append(item)
            load(item, into: id)
            changed = true
        }
        selection = taken
        if changed { AttachFeedback.selection() }
    }

    private func load(_ item: PhotosPickerItem, into id: UUID) {
        guard let tray else { return }
        let loader = loader
        if let asset = item.itemIdentifier {
            Task {
                guard let picture = await loader.thumbnail(asset) else { return }
                tray.attachments.show(picture, for: id, in: tray.session)
            }
        }
        loads[id] = Task {
            let data = await loader.data(item)
            guard !Task.isCancelled else { return }
            loads[id] = nil
            tray.attachments.supply(id, data, in: tray.session)
        }
    }
}

/// The system's photo picker in a real sheet. It runs out of the app's process, needs no access to the library, and knows the
/// library better than a grid of our own could. Each tap adds its photo at once, so the picker's own Done only puts it away.
struct PhotoSheet: View {
    let picks: PhotoPicks
    var leaving: () -> Void = {}
    var stayed: () -> Void = {}

    var body: some View {
        PhotosPicker(selection: Binding { picks.selection } set: { picks.picked($0) }, maxSelectionCount: picks.limit,
                     selectionBehavior: .continuousAndOrdered, matching: .images, preferredItemEncoding: .current, photoLibrary: .shared()) {
            EmptyView()
        }
        .photosPickerStyle(.inline)
        .photosPickerAccessoryVisibility(.hidden, edges: .bottom)
        .ignoresSafeArea(edges: .bottom)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .background { Leaving(leaving: leaving, stayed: stayed) }
    }
}

/// When the sheet starts to go, which SwiftUI says only once it has gone, and when a swipe down let it stay after all.
private struct Leaving: UIViewControllerRepresentable {
    let leaving: () -> Void
    let stayed: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) { (controller.leaving, controller.stayed) = (leaving, stayed) }

    final class Controller: UIViewController {
        var leaving: () -> Void = {}
        var stayed: () -> Void = {}
        nonisolated deinit {}

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            leaving()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            stayed()
        }
    }
}

/// The system's picker runs in a process of its own, which can take most of a second to start the first time a launch asks
/// for it. A picker put in the window, out of sight, as the + is pressed or its menu opens starts that process and connects to
/// it while the menu is read, so the sheet's own picker finds it running.
enum PickerWarmup {
    private static var picker: PHPickerViewController?

    static func warm(in window: UIWindow?) {
        if picker == nil {
            var configuration = PHPickerConfiguration(photoLibrary: .shared())
            configuration.filter = .images
            picker = PHPickerViewController(configuration: configuration)
        }
        guard let picker, let window, picker.view.window == nil else { return }
        picker.view.frame = CGRect(x: -window.bounds.width * 2, y: 0, width: window.bounds.width, height: window.bounds.height / 2)
        picker.view.alpha = 0.01
        picker.view.isUserInteractionEnabled = false
        picker.view.accessibilityElementsHidden = true
        window.insertSubview(picker.view, at: 0)
    }

    static func cool() {
        picker?.view.removeFromSuperview()
        picker = nil
    }
}

enum LibraryThumbnail {
    /// Off the main thread: finding the asset is a fetch, and the picture comes from the library's own small copies.
    @concurrent nonisolated static func image(for id: String, side: CGFloat) async -> UIImage? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFill,
                                                  options: options) { image, _ in continuation.resume(returning: image) }
        }
    }
}
