import AVKit
import SwiftUI

/// Where the call's sound goes, from the system's own route picker in the Speaker button's place: this iPhone, its
/// speaker, a headset, a car. WebKit plays the call through an audio session of its own process, so nothing the app set
/// on its own session (an output override, a preferred microphone) reached that sound, and the app sets nothing.
/// Nothing documented lets this process see the route WebKit's audio takes either, so the button names no route: it is
/// "Audio", with no state of its own.
struct CallRouteButton: View {
    let side: CGFloat
    @Environment(\.isEnabled) private var enabled

    static let symbol = "speaker.wave.2.fill"
    static let label = "Audio"

    var body: some View {
        CallControlFace(symbol: Self.symbol, style: .accent, side: side)
            .accessibilityHidden(true)
            .overlay { CallRoutePicker().frame(width: side, height: side) }
            .opacity(enabled ? 1 : 0.4)
    }

    /// The picker's own glyph hidden, so the face under it shows; a tap anywhere on it opens the system's sheet, and
    /// VoiceOver finds one button.
    static func configure(_ picker: AVRoutePickerView) {
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        picker.prioritizesVideoDevices = false
        picker.isAccessibilityElement = true
        picker.accessibilityLabel = label
        picker.accessibilityTraits = .button
    }
}

private struct CallRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        CallRouteButton.configure(picker)
        return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {
        picker.isUserInteractionEnabled = context.environment.isEnabled
        picker.accessibilityTraits = context.environment.isEnabled ? .button : [.button, .notEnabled]
    }
}
