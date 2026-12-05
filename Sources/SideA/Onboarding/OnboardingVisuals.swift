import AppKit
import SideAProtocol
import SwiftUI

/// Animated hero artwork for the Welcome step: Side A's icon settling in with Claude and Codex marks.
struct OnboardingWelcomeArt: View {
    let appeared: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private var settle: Animation {
        reduceMotion ? .easeOut(duration: 0.18) : .spring(duration: 0.52, bounce: 0.18)
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [Ink.amber.opacity(scheme == .dark ? 0.24 : 0.18), Color.accentColor.opacity(0.06), .clear],
                        center: .center,
                        startRadius: 8,
                        endRadius: 84
                    )
                )
                .frame(width: 168, height: 168)
                .scaleEffect(appeared || reduceMotion ? 1 : 0.9)
                .opacity(appeared ? 1 : 0)
                .animation(settle, value: appeared)

            agentPill(.claude)
                .offset(x: appeared || reduceMotion ? -88 : -72, y: appeared || reduceMotion ? -22 : -12)
                .scaleEffect(appeared || reduceMotion ? 1 : 0.9)
                .opacity(appeared ? 1 : 0)
                .animation(reduceMotion ? settle : settle.delay(0.1), value: appeared)

            agentPill(.codex)
                .offset(x: appeared || reduceMotion ? 88 : 72, y: appeared || reduceMotion ? 22 : 12)
                .scaleEffect(appeared || reduceMotion ? 1 : 0.9)
                .opacity(appeared ? 1 : 0)
                .animation(reduceMotion ? settle : settle.delay(0.16), value: appeared)

            OnboardingAppIcon(size: 84)
                .scaleEffect(appeared || reduceMotion ? 1 : 0.92)
                .offset(y: appeared || reduceMotion ? 0 : 8)
                .opacity(appeared ? 1 : 0)
                .animation(settle, value: appeared)
        }
        .frame(height: 144)
        .accessibilityHidden(true)
    }

    private func agentPill(_ agent: AgentProvider) -> some View {
        HStack(spacing: 5) {
            AgentMark(agent, swaps: false).font(.system(size: 13, weight: .semibold))
            Text(agent.title).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Ink.line, lineWidth: 1))
        .shadow(color: .black.opacity(scheme == .dark ? 0.28 : 0.08), radius: 8, y: 3)
    }
}

/// Interactive miniature macOS desktop preview showing Side A in the Dock vs Menu Bar only.
struct OnboardingDockPreview: View {
    let attachToDock: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private var motion: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.42, bounce: 0.2)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Miniature macOS menu bar
            HStack(spacing: 6) {
                Circle().fill(Color.primary.opacity(0.22)).frame(width: 5, height: 5)
                RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.16)).frame(width: 24, height: 4)
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(attachToDock ? AnyShapeStyle(.secondary) : AnyShapeStyle(Ink.amber))
                    Text("32%")
                        .font(.system(size: 9, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(attachToDock ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(attachToDock ? Color.clear : Ink.amber.opacity(scheme == .dark ? 0.22 : 0.16))
                )
                .overlay(
                    Capsule().strokeBorder(attachToDock ? Color.clear : Ink.amber.opacity(0.5), lineWidth: 1)
                )
                .scaleEffect(!attachToDock && !reduceMotion ? 1.05 : 1)
                RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.16)).frame(width: 18, height: 4)
            }
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background(.ultraThinMaterial)

            Rectangle().fill(Ink.line).frame(height: 1)

            // Desktop canvas + animated Dock
            ZStack(alignment: .bottom) {
                LinearGradient(
                    colors: scheme == .dark
                        ? [Color(white: 0.14), Color(white: 0.10)]
                        : [Color.accentColor.opacity(0.08), Ink.amber.opacity(0.08)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // Miniature frosted Dock
                HStack(spacing: 8) {
                    dockPlaceholder(Color.blue.opacity(0.65), symbol: "face.smiling")
                    dockPlaceholder(Color.gray.opacity(0.55), symbol: "terminal.fill")
                    dockPlaceholder(Color.purple.opacity(0.6), symbol: "safari.fill")

                    if attachToDock {
                        VStack(spacing: 3) {
                            OnboardingAppIcon(size: 28)
                                .shadow(color: .black.opacity(0.2), radius: 3, y: 2)
                            Circle().fill(Color.primary.opacity(0.75)).frame(width: 3.5, height: 3.5)
                        }
                        .offset(y: -2)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .scale(scale: 0.85).combined(with: .offset(y: 10)).combined(with: .opacity),
                                    removal: .scale(scale: 0.88).combined(with: .offset(y: 8)).combined(with: .opacity)
                                )
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Ink.line, lineWidth: 1))
                .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.12), radius: 10, y: 4)
                .padding(.bottom, 12)
            }
        }
        .frame(width: 268, height: 128)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Ink.line, lineWidth: 1))
        .animation(motion, value: attachToDock)
        .accessibilityHidden(true)
    }

    private func dockPlaceholder(_ tint: Color, symbol: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint.gradient)
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
        }
        .frame(width: 26, height: 26)
        .padding(.bottom, 4)
    }
}

/// Interactive preview for the Open at Login step showing Side A starting automatically when your Mac starts.
struct OnboardingLoginPreview: View {
    let openAtLogin: Bool
    let requiresApproval: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private var motion: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.42, bounce: 0.18)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [Color(white: 0.14), Color(white: 0.10)]
                            : [Color.accentColor.opacity(0.07), Color.primary.opacity(0.03)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            HStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.regularMaterial)
                        .frame(width: 56, height: 56)
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Ink.line, lineWidth: 1))
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { index in
                        Circle()
                            .fill(openAtLogin ? (requiresApproval ? Ink.amber : Color.accentColor) : Color.secondary.opacity(0.25))
                            .frame(width: 5, height: 5)
                            .scaleEffect(openAtLogin && !reduceMotion ? 1 : 0.85)
                            .opacity(openAtLogin ? 0.55 + Double(index) * 0.2 : 0.4)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(openAtLogin ? (requiresApproval ? Ink.amber : Color.accentColor) : Color.secondary.opacity(0.35))
                }

                ZStack(alignment: .bottomTrailing) {
                    OnboardingAppIcon(size: 56)
                        .opacity(openAtLogin ? 1 : 0.42)
                        .saturation(openAtLogin ? 1 : 0.15)
                        .scaleEffect(openAtLogin || reduceMotion ? 1 : 0.93)

                    Image(systemName: badgeSymbol)
                        .font(.system(size: 16, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, badgeColor)
                        .offset(x: 4, y: 4)
                        .scaleEffect(openAtLogin || reduceMotion ? 1 : 0.9)
                        .opacity(openAtLogin ? 1 : 0)
                }
            }
        }
        .frame(width: 268, height: 128)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Ink.line, lineWidth: 1))
        .animation(motion, value: openAtLogin)
        .animation(motion, value: requiresApproval)
        .accessibilityHidden(true)
    }

    private var badgeSymbol: String { requiresApproval ? "exclamationmark.circle.fill" : "checkmark.circle.fill" }
    private var badgeColor: Color { requiresApproval ? Ink.amber : .green }
}

/// Renders Side A's own app icon crisply at any preview size, falling back to a styled gauge if unavailable in tests.
struct OnboardingAppIcon: View {
    let size: CGFloat

    var body: some View {
        if let image = AppIconChoice.saved().image ?? NSApp?.applicationIconImage ?? AppIconChoice.saved().preview {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous).fill(Ink.amber.gradient)
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
        }
    }
}
