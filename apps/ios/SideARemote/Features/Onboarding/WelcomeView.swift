import SideARemoteKit
import SwiftUI

struct WelcomeView: View {
    /// The download page, the one `site/public/product.json` names as the product's.
    static let download = URL(string: "https://getsidea.com/")!

    @Environment(AppRoot.self) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scanning = false
    @State private var linked: PairingTarget?
    @State private var shown = false
    @State private var choicesShown = false

    var body: some View {
        VStack(spacing: Space.l) {
            Spacer()
            AppIconArt(side: 120)
                .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
                .scaleEffect(shown || reduceMotion ? 1 : 0.82)
                .opacity(shown ? 1 : 0)
            Text("Side A Remote")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
                .opacity(shown ? 1 : 0)
                .offset(y: shown || reduceMotion ? 0 : 8)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Space.xl)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: Space.xs) {
                Button {
                    Self.tapped()
                    scanning = true
                } label: {
                    Text("Pair with Your Mac").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .opacity(shown ? 1 : 0)
                WelcomeChoices(download: Self.download) {
                    Self.tapped()
                    root.openDemo()
                } onShare: {
                    Self.tapped()
                }
                .opacity(choicesShown ? 1 : 0)
                .offset(y: choicesShown || reduceMotion ? 0 : 6)
            }
            .padding(.horizontal, Space.l)
            .padding(.bottom, Space.m)
        }
        .background(Color(.systemBackground))
        .onAppear {
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.3)) {
                    shown = true
                    choicesShown = true
                }
            } else {
                let arrive = Animation.spring(response: 0.7, dampingFraction: 0.72)
                withAnimation(arrive.delay(0.1)) { shown = true }
                // Just after the main button, so the eye lands on it first.
                withAnimation(arrive.delay(0.18)) { choicesShown = true }
            }
        }
        .fullScreenCover(isPresented: $scanning) { ScannerScreen() }
        .onOpenURL { url in
            switch root.action(for: url) {
            case .openDemo: root.openDemo(review: true)
            case .pair(let invitation): linked = PairingTarget(invitation: invitation)
            default: break
            }
        }
        .fullScreenCover(item: $linked) { target in
            PairingScreen(invitation: target.invitation)
        }
        #if DEBUG
        .task {
            guard PairingDemo.launched != nil else { return }
            PairingDemo.prepareAccent()
            if let delay = PairingDemo.delay {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            if PairingDemo.linked, let invitation = PairingDemo.invitation {
                linked = PairingTarget(invitation: invitation)
            } else {
                scanning = true
            }
        }
        #endif
    }

    /// Played at once rather than from a trigger: Look Around replaces this screen in the same update, which would take
    /// a `sensoryFeedback` with it.
    private static func tapped() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}

/// The ways on without a Mac to pair: the demo, or the download page sent to the computer that will run Side A.
private struct WelcomeChoices: View {
    let download: URL
    let onLookAround: () -> Void
    let onShare: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.xl) { choices }
            VStack(spacing: 0) { choices }
        }
        .font(.body.weight(.medium))
        .buttonStyle(.borderless)
    }

    @ViewBuilder private var choices: some View {
        // The height on the label, where it takes taps too.
        Button(action: onLookAround) { Text("Look Around").frame(minHeight: 44).contentShape(.rect) }
            .accessibilityHint("Opens a demo with sample sessions")
        // A link, not text, so AirDrop opens it in the Mac's browser.
        ShareLink(item: download, preview: SharePreview("Side A for Mac", image: Image("IconArtDefault"))) {
            Text("Get Side A for Mac").frame(minHeight: 44).contentShape(.rect)
        }
        .simultaneousGesture(TapGesture().onEnded(onShare))
        .accessibilityHint("Shares the download page, to open on your Mac")
    }
}

struct PairingTarget: Identifiable {
    let id = UUID()
    let invitation: PairingClient.Invitation
}
