import AVFoundation
import CoreGraphics
import Photos
import UIKit
import UniformTypeIdentifiers

enum PasteDecision: Equatable {
    case text, image

    static func decide(hasText: Bool, hasImage: Bool, room: Int) -> PasteDecision {
        hasImage && !hasText && room > 0 ? .image : .text
    }

    static func decide(types: [String], room: Int) -> PasteDecision {
        let kinds = types.compactMap { UTType($0) }
        return decide(hasText: kinds.contains { $0.conforms(to: .text) || $0.conforms(to: .url) },
                      hasImage: kinds.contains { $0.conforms(to: .image) }, room: room)
    }
}

enum PhotoAccess: Equatable {
    case notDetermined, full, limited, denied

    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized: self = .full
        case .limited: self = .limited
        case .notDetermined: self = .notDetermined
        case .denied, .restricted: self = .denied
        @unknown default: self = .denied
        }
    }

    /// A limited library holds only what was shared with the app, so its recents aren't the photos just taken: the system's
    /// picker, which needs no access at all, shows them instead.
    var canListRecents: Bool { self == .full }
    var asksOnOpen: Bool { self == .notDetermined }
}

struct AttachRows: Equatable {
    var camera: Bool
    var photos: Bool
    var files: Bool
    var paste: Bool

    var attaches: Bool { photos }
    var count: Int { [camera, photos, files, paste].filter { $0 }.count }

    static func make(canUpload: Bool, room: Int, hasCamera: Bool, clipboardHasImage: Bool) -> AttachRows {
        let attach = canUpload && room > 0
        return AttachRows(camera: attach && hasCamera, photos: attach, files: attach, paste: attach && clipboardHasImage)
    }
}

enum CameraAccess: Equatable {
    case notDetermined, authorized, denied, unavailable

    init(_ status: AVAuthorizationStatus, hasCamera: Bool) {
        guard hasCamera else { self = .unavailable; return }
        switch status {
        case .authorized: self = .authorized
        case .notDetermined: self = .notDetermined
        case .denied, .restricted: self = .denied
        @unknown default: self = .denied
        }
    }

    var showsPreview: Bool { self == .authorized }
    var asksOnTap: Bool { self == .notDetermined }
    var opensCamera: Bool { self == .authorized || self == .denied }

    static func previewAngle(for orientation: UIInterfaceOrientation) -> CGFloat {
        switch orientation {
        case .portraitUpsideDown: 270
        case .landscapeLeft: 180
        case .landscapeRight: 0
        default: 90
        }
    }
}

@MainActor enum AttachFeedback {
    static func light() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func medium() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}
