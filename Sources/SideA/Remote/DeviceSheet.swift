import SideACore
import SwiftUI

/// The paired phone or tablet a sheet is open for, by id: renamed or connected meanwhile, the sheet follows.
struct DeviceDetails: Identifiable {
    let id: String
    var renaming = false
}

/// One paired phone or tablet: what this Mac calls it, when it was paired and last seen, and Unpair.
struct DeviceSheet: View {
    let remote: RemoteController
    let details: DeviceDetails
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var unpairing = false
    @State private var unsaved = false
    /// The sheet takes focus unless it was opened to rename, so the first key typed doesn't start a name.
    @FocusState private var focus: Focus?
    private enum Focus: Hashable { case sheet, name }

    var body: some View {
        if let device = remote.devices.phones.first(where: { $0.id == details.id }) {
            content(device)
        } else {
            Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
        }
    }

    private func content(_ device: RemoteDevice) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: device.kind.symbol).font(.system(size: 30)).foregroundStyle(.secondary).frame(width: 36, height: 36).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.shownName).font(.title3.weight(.semibold)).lineLimit(2)
                    if let model = device.modelIfNotItsName { Text(model).foregroundStyle(.secondary) }
                }
                Spacer()
            }
            .padding([.horizontal, .top], 20)
            .accessibilityElement(children: .combine)
            Form {
                Section {
                    TextField("Name", text: $draft, prompt: Text(device.defaultName))
                        .focused($focus, equals: .name)
                        .onSubmit { save(device) }
                        .onChange(of: focus) { old, _ in if old == .name { save(device) } }
                        .onChange(of: draft) { if draft.count > DeviceName.limit { draft = String(draft.prefix(DeviceName.limit)) } }
                    if device.givenName != nil {
                        HStack {
                            Spacer()
                            Button("Use “\(device.defaultName)”") { draft = ""; save(device) }.buttonStyle(.link)
                        }
                    }
                    if unsaved, let error = remote.error { Text(error).foregroundStyle(.red) }
                    LabeledContent("Paired", value: Date(timeIntervalSince1970: device.created).formatted(date: .long, time: .omitted))
                    LabeledContent("Last seen", value: remote.connected[device.id, default: 0] > 0 ? "Connected now" : device.lastSeenAgo ?? "Not connected yet")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Unpair…", role: .destructive) { unpairing = true }.foregroundStyle(.red)
                Spacer()
                Button("Done") { if save(device) { dismiss() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 420)
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: .sheet)
        .defaultFocus($focus, details.renaming ? .name : .sheet)
        .onAppear { draft = device.givenName ?? "" }
        // Leaving the field saves, so what was typed goes first.
        .onExitCommand { draft = device.givenName ?? ""; dismiss() }
        .confirmsUnpairing(device, isPresented: $unpairing, from: remote)
    }

    /// What was typed stays when it couldn't be saved.
    @discardableResult
    private func save(_ device: RemoteDevice) -> Bool {
        unsaved = !remote.rename(device.id, to: draft)
        if !unsaved { draft = remote.devices.devices.first { $0.id == device.id }?.givenName ?? "" }
        return !unsaved
    }
}

extension View {
    func confirmsUnpairing(_ device: RemoteDevice?, isPresented: Binding<Bool>, from remote: RemoteController) -> some View {
        confirmationDialog("Unpair \(device?.shownName ?? "iPhone")?", isPresented: isPresented, presenting: device) { device in
            Button("Unpair", role: .destructive) { remote.revoke(device.id) }
        } message: { _ in
            Text("It disconnects now. To use it again, pair it again.")
        }
    }
}
