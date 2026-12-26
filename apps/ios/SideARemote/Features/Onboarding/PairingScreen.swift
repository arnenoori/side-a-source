import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// Pairing from a link, tapped or pasted into the scanner: the confirmation on its own over a quiet background, then the
/// same lens the scanner uses. A link can come from anywhere, an agent's output included, so nothing starts until the
/// user says which Mac and confirms.
struct PairingScreen: View {
    @Environment(AppRoot.self) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @State private var model = LensModel()
    @State private var confirmed = false
    private let invitation: PairingClient.Invitation
    private let current: PairedMac?
    private let otherTailnet: PairedMac?
    private let identityWarning: String?
    /// Told once a computer is paired, by whoever has more than this screen to close.
    private let paired: () -> Void

    init(invitation: PairingClient.Invitation, paired: @escaping () -> Void = {}) {
        self.invitation = invitation
        self.paired = paired
        current = PairedMac.matching(invitation)
        otherTailnet = PairedMac.otherTailnet(invitation)
        identityWarning = PairedMac.identityWarning(invitation)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemGroupedBackground).ignoresSafeArea()
                if confirmed {
                    LensScreen(model: model, camera: false, back: close, finish: finish)
                        .transition(.opacity)
                } else {
                    let name = PairingRun.name(invitation)
                    ConfirmPairing(invitation: invitation, name: name, replacing: current?.displayName, identityWarning: identityWarning,
                                   otherTailnet: otherTailnet.map { "\(name) is on a different tailnet from \($0.displayName). \(OtherTailnet.message)" }) {
                        withAnimation(Motion.smooth(reduceMotion)) { confirmed = true }
                        model.begin(.make(invitation), replacing: current)
                    } cancel: {
                        dismiss()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .toolbar {
                if confirmed {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark", action: close)
                    }
                }
            }
        }
    }

    private func close() {
        model.close(commit)
        dismiss()
    }

    private func finish(_: PairedMac) {
        model.handOver(commit)
        dismiss()
    }

    private func commit(_ mac: PairedMac) {
        paired()
        #if DEBUG
        if model.run?.scripted == true { return }
        #endif
        withAnimation(Motion.smooth(reduceMotion)) { root.paired(mac) }
    }
}

private struct ConfirmPairing: View {
    let invitation: PairingClient.Invitation
    let name: String
    let replacing: String?
    let identityWarning: String?
    let otherTailnet: String?
    let pair: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(spacing: Space.xxs) {
                Text("Pair with \(RequestText.visible(name))?")
                    .font(.headline)
                Text(invitation.address)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                if let replacing {
                    Text("This replaces \(replacing).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, Space.xxs)
                }
                if let identityWarning {
                    Label(identityWarning, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.red)
                        .padding(.top, Space.xxs)
                }
                if let otherTailnet {
                    Text(otherTailnet)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, Space.xxs)
                }
            }
            .multilineTextAlignment(.center)
            VStack(spacing: Space.xs) {
                Button(action: pair) {
                    Text(otherTailnet == nil && identityWarning == nil ? "Pair" : "Pair Anyway").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.glassProminent)
                .tint(identityWarning == nil ? nil : .red)
                Button(action: cancel) {
                    Text("Cancel").frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.glass)
            }
            .controlSize(.large)
        }
        .padding(Space.l)
        .frame(maxWidth: 420)
        .glassEffect(.regular, in: .rect(cornerRadius: 32, style: .continuous))
        .padding(Space.m)
    }
}
