import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// A computer's page, behind its card's ⓘ and its row in Settings: what can be done with it, how it's reached, its
/// notifications, and unpairing. Everything about one computer that isn't on its card lives here and only here.
struct MacDetailView: View {
    let model: AppModel
    @Environment(AppRoot.self) private var root
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var notificationsDirty = false
    @State private var confirmsUnpair = false
    @State private var pairingAgain = false

    private var link: LiveLink? { model.link }
    private var noun: String { model.mac.kind.titleNoun }

    var body: some View {
        Form {
            Section { MacHero() }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: Space.m, bottom: Space.xs, trailing: Space.m))
            MacLiveSection()
            MacActionsSection()
            Section {
                NavigationLink(value: SettingsPage.name(model.macID)) {
                    LabeledContent("Name & Label") {
                        HStack(spacing: Space.xs) {
                            if let label = model.mac.tagLabel {
                                MacTagBadge(label: label, color: model.mac.tagColor)
                            } else if let color = model.mac.tagColor {
                                MacColorDot(color: color)
                            }
                            Text(model.mac.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .layoutPriority(1)
                        }
                    }
                }
                if let link {
                    LabeledContent("Address", value: (link.address ?? link.mac.endpoint.baseURL).host() ?? "")
                    if let hello = link.hello {
                        LabeledContent("Side A", value: hello.versionLine)
                    }
                    LabeledContent("This \(ThisDevice.kind)", value: link.mac.deviceName)
                    LabeledContent("Security key") {
                        Text(String(link.mac.endpoint.serverKeyHash.prefix(8)) + "…").monospaced()
                    }
                }
                NavigationLink("Test Connection", value: SettingsPage.test(model.macID))
                if Self.offersPairAgain(model.mac.shown) {
                    Button("Pair Again", systemImage: "qrcode.viewfinder") { pairingAgain = true }
                }
            }
            MacNotificationSections(macID: model.macID, host: model.mac.kind) { notificationsDirty = true }
            if model.tools.setsUpCalls { CallsSettingsSection(model: model) }
            if link != nil || (model.isDemo && !root.reviewing) {
                Section {
                    Button("Unpair This \(noun)", role: .destructive) { confirmsUnpair = true }
                }
            }
        }
        .sessionActions()
        .environment(model)
        .navigationTitle(model.mac.name)
        .navigationBarTitleDisplayMode(.inline)
        .pairAgain($pairingAgain, mac: model.mac.name)
        .onDisappear { reportNotifications() }
        .onChange(of: scenePhase) { if $1 != .active { reportNotifications() } }
        .confirmationDialog("Unpair \(model.mac.name)?", isPresented: $confirmsUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) {
                let macID = model.macID, animation = Motion.smooth(reduceMotion)
                dismiss()
                withAnimation(animation) { root.forget(macID) }
            }
        } message: {
            Text("You'll need to pair again to use it.")
        }
    }

    private func reportNotifications() {
        guard notificationsDirty else { return }
        notificationsDirty = false
        link?.reportNotificationPrefs()
    }

    /// Pair Again beside the card's own fix, where the capsule offers it too: an address that changed looks like a
    /// computer out of reach. Where pairing again is the card's fix, the card has it.
    static func offersPairAgain(_ state: MacConnection.State) -> Bool {
        guard case .offline(let reason) = state else { return false }
        return reason.offersPairAgain && ConnectionNotice(state, mac: "")?.action != .pairAgain
    }
}

/// What a live computer's expanded card has, here too: a card is collapsed while another computer is the one shown.
private struct MacLiveSection: View {
    @Environment(AppModel.self) private var model
    @State private var keepAwakeError: String?

    var body: some View {
        if model.mac.shown == .live {
            let vitals = MacVitals(model.mac)
            let keepAwake = model.tools.can(.mac) && model.mac.keepAwake != nil
            if vitals != nil || keepAwake {
                Section {
                    if let vitals {
                        LabeledContent {
                            Text(vitals.memory).monospacedDigit()
                        } label: {
                            Label("Memory", systemImage: "memorychip")
                            if let pressure = vitals.pressureText { Text(pressure) }
                        }
                        if let power = vitals.power {
                            Label(power, systemImage: vitals.powerSymbol ?? "battery.100percent").monospacedDigit()
                        }
                    }
                    if keepAwake {
                        Toggle(isOn: Binding { model.mac.keepAwake ?? false } set: { on in
                            keepAwakeError = nil
                            KeepAwake.set(on, on: model) { keepAwakeError = $0 }
                        }) {
                            Label("Keep Awake While Agents Work", systemImage: "cup.and.saucer")
                            if let keepAwakeError { Text(keepAwakeError).foregroundStyle(.red) }
                        }
                    }
                }
            }
        }
    }
}

/// What can be done to the computer itself. Out of reach, the header over them says why and offers the fix instead;
/// while it's on its way back they stay, greyed.
private struct MacActionsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if !model.mac.shown.isOffline {
            Section {
                ScreenButton(title: "Screen")
                if model.tools.can(.cleanup) {
                    NavigationLink { CleanupView().environment(model) } label: { Label("Clean Up", systemImage: "archivebox") }
                }
                QuitIdleButton(isRow: true)
            }
            .needsMac()
        }
    }
}

/// The top of a computer's page: its glyph, how it's connected and what it's busy with, and the card's fix, so the page
/// says the same from Settings as from the card.
private struct MacHero: View {
    @Environment(AppModel.self) private var model
    @State private var now = Date.now

    var body: some View {
        let status = MacCardStatus(model, now: now)
        VStack(spacing: Space.xs) {
            MacTile(symbol: model.mac.symbol, tone: status.tone, selected: false, side: 68, tint: model.mac.tagColor?.color)
                .padding(.bottom, Space.xxs)
            if let label = model.mac.tagLabel {
                MacTagBadge(label: label, color: model.mac.tagColor)
            }
            if model.mac.isNicknamed {
                Text(model.mac.reportedName)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            MacStatusLines(status: status, alignment: .center)
            if model.mac.shown == .live { MacActivityLine(activity: MacActivity(model)) }
            if let fix = status.button {
                MacFixButton(fix: fix).padding(.top, Space.xs)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .modifier(ConnectionClock(state: model.mac.shown, tried: model.mac.lastTriedAt, now: $now))
    }
}

/// The pages a computer has, pushed from its card or from Settings.
struct MacPage: View {
    let page: SettingsPage
    @Environment(AppRoot.self) private var root

    var body: some View {
        switch page {
        case .mac(let id), .name(let id), .test(let id):
            if let mac = root.model(for: id) {
                switch page {
                case .name: MacNameView(mac: mac.mac, macID: id, persist: !mac.isDemo)
                case .test: if let link = mac.link { TestConnectionView(link: link) } else { TestConnectionView(demo: mac.mac.name) }
                default: MacDetailView(model: mac)
                }
            }
        case .privacy, .acknowledgements, .notifications, .macNotifications:
            EmptyView()
        }
    }
}
