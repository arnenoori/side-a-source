import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class PermissionBarModel {
    var shown = false
    var allowed = false
    @ObservationIgnored var dragging = false
    @ObservationIgnored var dropped: () -> Void = {}
}

struct PermissionBar: View {
    let model: PermissionBarModel
    let close: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 14) {
            AppDragSource(model: model)
                .frame(width: 64, height: 64)
                .opacity(model.allowed ? 0.5 : 1)
            Image(systemName: model.allowed ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(model.allowed ? Color.green : Color.accentColor)
                .contentTransition(.symbolEffect(.replace))
                .phaseAnimator([false, true, false, true, false], trigger: model.shown) { arrow, up in
                    arrow.offset(y: up && !reduceMotion && !model.allowed ? -5 : 0)
                } animation: { _ in .easeInOut(duration: 0.5) }
                .accessibilityHidden(true)
            Text(model.allowed ? "Side A is allowed" : "Drag Side A into the list above")
                .font(.system(size: 14, weight: .semibold))
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 24, height: 24).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Close")
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 14)
        .frame(width: PermissionWatch.barSize.width, height: PermissionWatch.barSize.height)
        .background(.regularMaterial, in: .rect(cornerRadius: 18, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Ink.line) }
        .animation(reduceMotion ? nil : Ink.ease, value: model.allowed)
    }
}

/// Side A's icon as the file System Settings takes. SwiftUI's own drag doesn't say whether the drop was taken.
private struct AppDragSource: NSViewRepresentable {
    let model: PermissionBarModel

    func makeNSView(context: Context) -> AppDragView { AppDragView(model: model) }
    func updateNSView(_ view: AppDragView, context: Context) {}
}

final class AppDragView: NSImageView, NSDraggingSource {
    private let model: PermissionBarModel

    init(model: PermissionBarModel) {
        self.model = model
        super.init(frame: .zero)
        image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        imageScaling = .scaleProportionallyUpOrDown
        // An image view takes drops of its own, and its picture's size would set the bar's.
        unregisterDraggedTypes()
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            setContentCompressionResistancePriority(.defaultLow, for: axis)
            setContentHuggingPriority(.defaultLow, for: axis)
        }
        setAccessibilityLabel("Side A, drag into the list")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("AppDragView is only made in code") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) {}

    override func mouseDragged(with event: NSEvent) {
        guard !model.dragging, !model.allowed else { return }
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        model.dragging = true
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        model.dragging = false
        if !operation.isEmpty { model.dropped() }
    }
}
