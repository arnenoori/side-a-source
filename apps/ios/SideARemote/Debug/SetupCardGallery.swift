#if DEBUG
import SwiftUI

/// `--setup-card-gallery`: the Sessions list's notification cards, on and off, on the list's own background. The demo
/// never asks iOS, so it never shows the one for notifications that were refused.
struct SetupCardGallery: View {
    init?(arguments: [String]) {
        guard arguments.contains("--setup-card-gallery") else { return nil }
    }

    var body: some View {
        NavigationStack {
            List {
                NotificationsOffSection {}
                    .rowTypeSize()
                NotificationsCard {}
                    .modifier(SetupCard())
                    .rowTypeSize()
            }
            .modifier(SessionListStyle())
            .navigationTitle("Sessions")
        }
    }
}
#endif
