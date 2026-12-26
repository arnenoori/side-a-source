import SideAProtocol
import SideARemoteShared
import SwiftUI
import WidgetKit

/// "Needs you" in the app's colours, here as in the app and the Live Activity: amber, never the accent the user picks.
enum NeedsYou {
    static let mark = StatusColor.waiting.color
    /// Words in amber that still read on a white or a black widget.
    static let text = StatusColor.waitingText.color
}

/// A session waiting on you, as the app's list draws it: an amber disc with what it waits for inside. Tinted or clear,
/// the disc takes the Home Screen's tint and the glyph is cut out of it.
struct NeedsYouGlyph: View {
    let ask: WidgetSnapshot.Session.Ask?
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        let symbol = Image(systemName: (ask ?? .attention).symbol + ".circle.fill")
        Group {
            if renderingMode == .fullColor {
                symbol
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color(.systemBackground), NeedsYou.mark)
            } else {
                symbol.symbolRenderingMode(.monochrome)
            }
        }
        .widgetAccentable()
        .accessibilityHidden(true)
    }
}

/// No snapshot yet. A paired computer goes by the name the person gave it; with none paired, the words are the welcome screen's.
struct PairFirst: View {
    var compact = false
    /// A medium or large widget: the mark and the words in its middle, as its Nothing running is, rather than in two
    /// corners of a blank widget. A small one keeps them in its corners.
    var centred = false

    var body: some View {
        let title = Self.title(PairedMac.all())
        if compact {
            Text(title).font(.headline).widgetAccentable()
        } else if centred {
            VStack(spacing: 4) {
                Image(systemName: "laptopcomputer.and.iphone").font(.title3).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: "laptopcomputer.and.iphone").font(.title3).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    static func title(_ macs: [PairedMac]) -> String {
        guard let first = macs.first else { return "Pair with Your Mac" }
        guard macs.count > 1 else { return first.displayName }
        return "\(macs.count) \(macs.map(\.endpoint.kind).shared.titlePlural)"
    }
}
