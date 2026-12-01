import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI
import UIKit

/// The OpenAI key, typed or pasted, checked by the Mac with OpenAI before it keeps it. It is sent signed after a Face ID
/// of its own; the field (`CallKeyEntry`) keeps it only while setup is on screen. In the system's appearance: it is a
/// form, not the call.
struct CallKeyStep: View {
    let store: CallSetupStore
    let entry: CallKeyEntry
    let mac: String
    /// The Mac can be reached now; a key sent while it can't waits for it.
    let reachable: Bool
    var taken: () -> Void
    var close: () -> Void
    @State private var canPaste = UIPasteboard.general.hasStrings
    @FocusState private var focused: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    static let keysPage = URL(string: "https://platform.openai.com/api-keys")
    static let billingPage = URL(string: "https://platform.openai.com/settings/organization/billing/overview")

    var body: some View {
        ScrollView {
            VStack(spacing: Space.l) {
                // At the largest text sizes the orb gives its room to the field, and what the key costs follows the field,
                // so the field and Continue are on the first screen.
                if !wide {
                    CallOrb(look: CallOrbLook(.listening), levels: .silent)
                        .frame(width: 96, height: 96)
                        .accessibilityHidden(true)
                        .padding(.top, Space.l)
                }
                VStack(spacing: Space.xs) {
                    Text("Add Your OpenAI Key")
                        .font(.title.bold())
                        .accessibilityAddTraits(.isHeader)
                    if !wide { billed }
                }
                .multilineTextAlignment(.center)
                VStack(alignment: .leading, spacing: Space.s) {
                    field
                    // At the largest text sizes the field needs its whole width for the words in it.
                    if wide, entry.text.isEmpty, canPaste { paste }
                    status
                    if wide { billed }
                }
                links
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, Space.l)
            .padding(.bottom, Space.l)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
        // What scrolls under the button fades out above it rather than meeting a hard edge, and never shows through it.
        .safeAreaBar(edge: .bottom) { button.background(alignment: .top) { fade } }
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .background(Color(.systemBackground).ignoresSafeArea())
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark", action: close).tint(.primary)
            }
        }
        .sensoryFeedback(.success, trigger: entry.accepted)
        .sensoryFeedback(.error, trigger: entry.problem) { _, new in new != nil }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in canPaste = UIPasteboard.general.hasStrings }
        .onChange(of: scenePhase) { if $1 == .active { canPaste = UIPasteboard.general.hasStrings } }
        .animation(Motion.snappy(reduceMotion), value: entry.problem)
        .animation(Motion.snappy(reduceMotion), value: entry.phase)
    }

    private var wide: Bool { typeSize.isAccessibilitySize }

    private var fade: some View {
        let ground = Color(.systemBackground)
        return LinearGradient(stops: [.init(color: ground.opacity(0), location: 0), .init(color: ground, location: 0.3)], startPoint: .top, endPoint: .bottom)
            .padding(.top, -Space.l)
            .ignoresSafeArea(edges: .bottom)
    }

    private var billed: some View {
        Text("Calls are billed to your OpenAI account. The key stays on \(mac).")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private var field: some View {
        @Bindable var entry = entry
        return HStack(spacing: Space.xs) {
            SecureField("API Key", text: $entry.text)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.continue)
                .onSubmit(send)
                .privacySensitive()
                .font(entry.text.isEmpty ? .body : .body.monospaced())
                .disabled(entry.phase == .checking)
            if entry.text.isEmpty {
                if !wide, canPaste { paste }
            } else if entry.phase != .checking {
                Button("Clear", systemImage: "xmark.circle.fill") {
                    entry.text = ""
                    focused = true
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(.tertiary)
                // A glyph beside the words: it needn't grow past the field around them.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, Space.m)
        .padding(.trailing, Space.xs)
        .frame(minHeight: 56)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(entry.problem == nil ? Color.clear : Color.red.opacity(0.7), lineWidth: 1)
        }
    }

    /// The system's Paste: the app reads the pasteboard only when it is tapped, never writes to it, and shows it only when
    /// there is text to paste.
    private var paste: some View {
        PasteButton(payloadType: String.self) { pasted in
            guard let first = pasted.first else { return }
            entry.paste(first)
        }
        .labelStyle(.titleOnly)
        .buttonBorderShape(.capsule)
        .disabled(entry.phase == .checking)
    }

    /// Only what holds the key up, with its fix: the Mac out of reach, or what the Mac or OpenAI said.
    @ViewBuilder private var status: some View {
        if entry.phase == .waiting {
            HStack(spacing: Space.xs) {
                // The accent's darker shades vanish into a dark page: the spinner takes the words' grey.
                ProgressView().controlSize(.small).tint(.secondary)
                Text("Waiting for \(mac)…")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        } else if let problem = entry.problem {
            Label(Self.message(problem, mac: mac), systemImage: "exclamationmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One way out: Billing for an account with no credit (its key is fine), otherwise where keys are made.
    @ViewBuilder private var links: some View {
        if entry.problem == .refused(.credit) {
            if let page = Self.billingPage {
                Link(destination: page) { OutwardLabel(title: "Open Billing") }
                    .accessibilityHint("Opens OpenAI's billing page")
            }
        } else if let page = Self.keysPage {
            Link(destination: page) { OutwardLabel(title: "Create a Key") }
                .accessibilityHint("Opens OpenAI's API keys page")
        }
    }

    private var button: some View {
        Button(action: send) {
            HStack(spacing: Space.xs) {
                if entry.phase == .checking { ProgressView() }
                Text(entry.phase == .checking ? "Checking with OpenAI…" : "Continue")
            }
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        // Still prominent while the Mac checks: it is working, not unavailable.
        .disabled(entry.phase == .editing && entry.text.isEmpty)
        .allowsHitTesting(entry.phase == .editing)
        .frame(maxWidth: 520)
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.s)
    }

    private func send() {
        focused = false
        Task { if await entry.send(to: store, reachable: reachable) { taken() } }
    }

    static func message(_ problem: CallKeyEntry.Problem, mac: String) -> String {
        switch problem {
        case .notAKey: "That isn't an OpenAI key. Copy it again from OpenAI."
        case .refused(.wrong): "OpenAI didn't recognize this key. Copy it again, or create a new one."
        case .refused(.credit): "This OpenAI account has no credit. Add some in Billing, then try again."
        case .refused(.permission): "This key isn't allowed to use audio. Create one with All permissions."
        case .noAnswer: "\(mac) didn't answer in time, so its key is unchanged. Try again."
        case .other(let message): message
        }
    }
}

/// A link that leaves the app: its title, then the arrow.
private struct OutwardLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "arrow.up.right").imageScale(.small)
        }
        .font(.body.weight(.medium))
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
}
