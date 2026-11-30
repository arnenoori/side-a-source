import SafariServices
import SideAProtocol
import SwiftUI

/// Once above every computer's sections: each computer watches the same status pages.
struct IncidentBanner: View {
    let macs: [AppModel]
    @State private var opened: Incident?

    var body: some View {
        let open = IncidentList.open(macs.filter { $0.tools.can(.incidents) }.map(\.incidents))
        if !open.isEmpty {
            Section {
                ForEach(open) { incident in
                    Button {
                        opened = incident
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(incident.provider.title) incident: \(incident.title)")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(incident.status.rawValue.capitalized).font(.footnote).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(.orange)
                        }
                    }
                    .disabled(URL(string: incident.url) == nil)
                }
            }
            .sheet(item: $opened) { incident in
                if let url = URL(string: incident.url) { SafariView(url: url).ignoresSafeArea() }
            }
        }
    }
}

enum IncidentList {
    private static let progress: [Incident.Status] = [.investigating, .identified, .monitoring, .resolved]

    /// Each incident once, in the order the computers list them, at the furthest status any of them has read: a computer
    /// that read the status page earlier still reports where it stood then.
    static func open(_ reports: [[Incident]]) -> [Incident] {
        var order: [String] = []
        var latest: [String: Incident] = [:]
        for incident in reports.joined() {
            if let seen = latest[incident.id] {
                if rank(incident.status) > rank(seen.status) { latest[incident.id] = incident }
            } else {
                order.append(incident.id)
                latest[incident.id] = incident
            }
        }
        return order.compactMap { latest[$0] }.filter { $0.status != .resolved }
    }

    private static func rank(_ status: Incident.Status) -> Int { progress.firstIndex(of: status) ?? -1 }
}

private struct SafariView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
