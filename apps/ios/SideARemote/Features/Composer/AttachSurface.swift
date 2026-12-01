import Observation
import Photos
import PhotosUI
import SideAProtocol
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class AttachSurface {
    nonisolated deinit {}

    let strip = RecentStrip()
    let target = AttachTarget()
    let picks = PhotoPicks()
    var showsPicker = false {
        didSet {
            if showsPicker, !oldValue { picks.begin(into: target.attachments, session: target.session, room: target.room) }
            guard !showsPicker, oldValue else { return }
            window?.rootViewController?.view.tintAdjustmentMode = .automatic
            PickerWarmup.cool()
        }
    }
    var showsFiles = false
    var showsCamera = false
    /// Made as the camera screen comes up and dropped as it goes, so no capture session exists while it isn't showing.
    private(set) var camera: CameraModel?
    @ObservationIgnored var makeCamera: () -> CameraModel = { CameraModel() }
    @ObservationIgnored let field = FieldHandle()
    @ObservationIgnored weak var window: UIWindow?
    /// The keyboard was up when the + was pressed, so putting the photos away gives it back; down, it stays down.
    @ObservationIgnored private var typing = false

    func room(_ key: SessionKey?, tools: MacTools) -> Int {
        key.flatMap { tools.can(.uploads) ? tools.attachments.room($0) : nil } ?? 0
    }

    func add(_ images: [Data], room: Int) { for data in images.prefix(room) { target.add(data) } }

    /// Before the menu, which can take the keyboard down.
    func pressed() { typing = field.isTyping }

    /// The menu dims what is under it and the sheet will too: kept dimmed between them, the buttons up top don't flash back to
    /// their colour for the moment neither is up. Only once the menu has gone: dimmed while it is up, it went slowly and the
    /// sheet came half a second late.
    func keepDimmed() { window?.rootViewController?.view.tintAdjustmentMode = .dimmed }

    func openPhotos(key: SessionKey?, tools: MacTools) {
        guard room(key, tools: tools) > 0 else { return AttachFeedback.warning() }
        typing = typing || field.isTyping
        PickerWarmup.warm(in: window)
        showsPicker = true
    }

    /// As the sheet starts down, so the keyboard comes up with it rather than after it.
    func photosLeaving() { if typing { field.focus() } }

    /// A swipe down that let go before the sheet went: the keyboard it brought up goes back down.
    func photosStayed() { if field.isTyping { field.view?.resignFirstResponder() } }

    func photosClosed() {
        picks.end()
        if typing, !field.isTyping { field.focus() }
        typing = false
    }

    func openCamera(key: SessionKey?, tools: MacTools) {
        guard room(key, tools: tools) > 0 else { return AttachFeedback.warning() }
        switch CameraModel.currentAccess {
        case .denied:
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        case .unavailable: AttachFeedback.warning()
        case .authorized, .notDetermined: showsCamera = true
        }
    }

    func cameraAppeared() async {
        guard camera == nil else { return }
        let camera = makeCamera()
        self.camera = camera
        camera.start()
        guard camera.access.asksOnTap else { return }
        await camera.ask()
        guard self.camera === camera, !camera.access.showsPreview else { return }
        AttachFeedback.warning()
        showsCamera = false
    }

    func cameraGone() {
        camera?.stop()
        camera = nil
    }

    func shutter() {
        guard let camera, camera.shooting, !camera.capturing else { return }
        guard target.room > 0 else { return AttachFeedback.warning() }
        let angle = CameraAccess.previewAngle(for: window?.windowScene?.interfaceOrientation ?? .portrait)
        Task {
            guard let data = await camera.capture(angle: angle) else { return AttachFeedback.warning() }
            AttachFeedback.medium()
            target.reserve(preview: ComposerAttachments.thumbnail(of: data), refetch: { data })?.supply(data)
            showsCamera = false
        }
    }

    /// The + menu's Paste. Reading raises the system's Allow Paste question for another app's picture; false when that
    /// was refused or the picture is gone.
    func pasteImage(key: SessionKey?, tools: MacTools) -> Bool {
        guard let key else { return false }
        return pasteClipboard(into: tools.attachments, key: key)
    }

    /// A photo from the recent strip: its tile shows the strip's picture at once, and its bytes come from the library.
    func attach(_ asset: PHAsset, thumbnail: UIImage?) {
        guard let slot = target.reserve(preview: thumbnail ?? UIImage(), refetch: { await RecentPhotos.data(for: asset) }) else {
            return AttachFeedback.warning()
        }
        Task { slot.supply(await RecentPhotos.data(for: asset)) }
    }

    private func pasteClipboard(into attachments: ComposerAttachments, key: SessionKey) -> Bool {
        guard let data = UIPasteboard.general.image?.jpegData(compressionQuality: 0.95) else { return false }
        add([data], room: attachments.room(key))
        return true
    }
}

@MainActor
final class FieldHandle {
    nonisolated deinit {}
    weak var view: UITextView?
    func focus() { _ = view?.becomeFirstResponder() }
    var isTyping: Bool { view?.isFirstResponder == true }
}

extension View {
    func attachments(_ surface: AttachSurface, key: SessionKey?, tools: MacTools) -> some View {
        modifier(AttachPresenters(surface: surface, key: key, tools: tools))
    }
}

private struct AttachPresenters: ViewModifier {
    @Bindable var surface: AttachSurface
    let key: SessionKey?
    let tools: MacTools
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .modifier(AttachPickers(surface: surface, key: key, tools: tools))
            .background { WindowReader { surface.window = $0 } }
            .onChange(of: key, initial: true) { _, key in
                let target = surface.target
                target.session = key
                target.attachments = tools.attachments
                target.canUpload = tools.can(.uploads)
            }
            .onChange(of: ObjectIdentifier(tools.attachments)) { surface.target.attachments = tools.attachments }
            .onChange(of: tools.can(.uploads)) { _, can in surface.target.canUpload = can }
            .onDisappear { surface.strip.close() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    surface.strip.close()
                    PickerWarmup.cool()
                }
            }
            .onChange(of: key) { surface.strip.close() }
    }
}

private struct AttachPickers: ViewModifier {
    @Bindable var surface: AttachSurface
    let key: SessionKey?
    let tools: MacTools

    private var room: Int { surface.room(key, tools: tools) }

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.image], delegate: PhotoDrop(room: room) { [surface, key, tools] data in
                surface.add([data], room: surface.room(key, tools: tools))
            })
            .sheet(isPresented: $surface.showsPicker, onDismiss: surface.photosClosed) {
                PhotoSheet(picks: surface.picks, leaving: surface.photosLeaving, stayed: surface.photosStayed)
            }
            .fullScreenCover(isPresented: $surface.showsCamera) {
                CameraScreen(surface: surface)
            }
            .fileImporter(isPresented: $surface.showsFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                surface.add(urls.prefix(room).compactMap { url in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try? Data(contentsOf: url)
                }, room: room)
            }
    }
}

@MainActor
final class AttachTarget {
    nonisolated deinit {}

    var session: SessionKey?
    var attachments: ComposerAttachments?
    var canUpload = false

    var room: Int {
        guard canUpload, let session, let attachments else { return 0 }
        return attachments.room(session)
    }

    func add(_ data: Data) {
        guard room > 0, let session, let attachments else { return }
        attachments.add(data, to: session)
    }

    /// A tile held for a photo whose bytes are on their way; they go to the tray it was held in, whatever is showing then.
    struct Slot {
        let id: UUID
        let session: SessionKey
        let attachments: ComposerAttachments

        func supply(_ data: Data?) { attachments.supply(id, data, in: session) }
    }

    func reserve(preview: UIImage, refetch: @escaping @MainActor () async -> Data?) -> Slot? {
        guard room > 0, let session, let attachments,
              let id = attachments.reserve(preview: preview, in: session, refetch: refetch) else { return nil }
        return Slot(id: id, session: session, attachments: attachments)
    }
}

struct PhotoDrop: DropDelegate {
    let room: Int
    let add: @MainActor (Data) -> Void

    static func taken(_ count: Int, room: Int) -> Int { max(min(count, room), 0) }

    func validateDrop(info: DropInfo) -> Bool { room > 0 && info.hasItemsConforming(to: [.image]) }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: room > 0 ? .copy : .forbidden) }

    func performDrop(info: DropInfo) -> Bool {
        let providers = info.itemProviders(for: [.image])
        let taken = Self.taken(providers.count, room: room)
        guard taken > 0 else { return false }
        if taken < providers.count { AttachFeedback.warning() }
        let add = add
        for provider in providers.prefix(taken) {
            _ = provider.loadTransferable(type: DroppedImage.self) { result in
                guard case .success(let image) = result else { return }
                Task { @MainActor in add(image.data) }
            }
        }
        return true
    }
}

struct WindowReader: UIViewRepresentable {
    let onChange: (UIWindow?) -> Void

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.onChange = onChange
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) { view.onChange = onChange }

    final class Anchor: UIView {
        var onChange: ((UIWindow?) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); onChange?(window) }
    }
}
