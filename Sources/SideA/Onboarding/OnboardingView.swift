import AppKit
import SwiftUI

struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    let onDone: () -> Void
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 460
    static let height: CGFloat = 520

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                switch model.step {
                case .welcome:
                    welcomeStep
                        .transition(stepTransition)
                case .dock:
                    dockStep
                        .transition(stepTransition)
                case .loginItem:
                    loginStep
                        .transition(stepTransition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(stepAnimation, value: model.step)

            Rectangle().fill(Ink.line).frame(height: 1)
            footer
        }
        .frame(width: Self.width, height: Self.height)
        .onAppear {
            if !appeared {
                appeared = true
            }
        }
        .onExitCommand {
            if model.step.previous != nil { model.goBack() }
        }
    }

    private var stepAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.32)
    }

    private var stepTransition: AnyTransition {
        if reduceMotion { return .opacity }
        let enterOffset: CGFloat = model.direction >= 0 ? 28 : -28
        let exitOffset: CGFloat = model.direction >= 0 ? -24 : 24
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: enterOffset)),
            removal: .opacity.combined(with: .offset(x: exitOffset))
        )
    }

    // MARK: - Steps

    private var welcomeStep: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 8)
            OnboardingWelcomeArt(appeared: appeared)

            VStack(spacing: 6) {
                Text("Welcome to Side A")
                    .font(.system(size: 24, weight: .bold))
                Text("Keep Claude Code and Codex moving.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared || reduceMotion ? 0 : 8)
            .animation(reduceMotion ? .easeOut(duration: 0.16) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.36).delay(0.08), value: appeared)

            VStack(alignment: .leading, spacing: 12) {
                featureRow(icon: "arrow.triangle.2.circlepath", tint: Ink.amber,
                           title: "Autopilot & limits", detail: "Trade accounts before a rate limit stops a session.", delay: 0.14)
                featureRow(icon: "macbook.and.iphone", tint: Color.accentColor,
                           title: "Notch & iPhone companion", detail: "Approve requests and guide live turns from anywhere.", delay: 0.20)
                featureRow(icon: "terminal", tint: .secondary,
                           title: "Hosted sessions", detail: "Search, resume, and switch terminals without losing state.", delay: 0.26)
            }
            .padding(.horizontal, 36)
            .padding(.top, 4)

            Spacer(minLength: 10)
        }
        .padding(.top, 14)
    }

    private var dockStep: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 8)
            OnboardingDockPreview(showInDock: model.showInDock)

            VStack(spacing: 6) {
                Text("Keep Side A in the Dock?")
                    .font(.system(size: 22, weight: .bold))
                Text("You can change this anytime in Settings › General.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)

            VStack(spacing: 10) {
                OnboardingChoiceCard(
                    title: "Show in the Dock",
                    detail: "In the Dock, in ⌘Tab and in the menu bar while it runs.",
                    icon: "dock.rectangle",
                    selected: model.showInDock
                ) {
                    model.showInDock = true
                }

                OnboardingChoiceCard(
                    title: "Menu bar only",
                    detail: "Only in the menu bar, at the top of the screen.",
                    icon: "menubar.rectangle",
                    selected: !model.showInDock
                ) {
                    model.showInDock = false
                }
            }
            .padding(.horizontal, 28)

            Spacer(minLength: 10)
        }
        .padding(.top, 14)
    }

    private var loginStep: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 8)
            OnboardingLoginPreview(openAtLogin: model.openAtLogin, requiresApproval: model.needsLoginApproval)

            VStack(spacing: 6) {
                Text("Open Side A at login?")
                    .font(.system(size: 22, weight: .bold))
                Text("Start Side A automatically so limits and sessions stay ready.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)

            VStack(spacing: 10) {
                OnboardingChoiceCard(
                    title: "Open at login",
                    detail: "Adds Side A to macOS Login Items.",
                    icon: "sunrise.fill",
                    selected: model.openAtLogin
                ) {
                    model.openAtLogin = true
                    model.needsLoginApproval = false
                }

                OnboardingChoiceCard(
                    title: "Not now",
                    detail: "I'll open Side A manually when I want it.",
                    icon: "hand.raised",
                    selected: !model.openAtLogin
                ) {
                    model.openAtLogin = false
                    model.needsLoginApproval = false
                }
            }
            .padding(.horizontal, 28)

            if model.needsLoginApproval {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Ink.amber)
                    Text("Allow Side A in Login Items to finish.")
                        .font(.callout)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Open Login Items") { model.openLoginItemsSettings() }
                        .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Ink.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.amber.opacity(0.4), lineWidth: 1))
                .padding(.horizontal, 28)
            } else if let error = model.errorMessage {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            Spacer(minLength: 10)
        }
        .padding(.top, 14)
    }

    // MARK: - Footer & Helpers

    private var footer: some View {
        HStack {
            if model.step.previous != nil {
                Button("Back") { model.goBack() }
                    .keyboardShortcut("[", modifiers: .command)
            } else if model.firstRun {
                Button("Skip Setup") { model.skip(); onDone() }
            }

            Spacer()

            Button(primaryTitle) {
                if model.step == .loginItem {
                    if model.finish() { onDone() }
                } else {
                    model.advance()
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .overlay(alignment: .center) {
            HStack(spacing: 6) {
                ForEach(OnboardingModel.Step.allCases, id: \.self) { item in
                    let active = item == model.step
                    Capsule()
                        .fill(active ? Color.accentColor : Color.secondary.opacity(0.28))
                        .frame(width: active ? 18 : 6, height: 6)
                }
            }
            .animation(reduceMotion ? nil : Ink.glide, value: model.step)
            .accessibilityElement()
            .accessibilityLabel("Step \(model.step.number + 1) of \(OnboardingModel.Step.allCases.count)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.bar)
    }

    private var primaryTitle: String {
        switch model.step {
        case .welcome: "Get Started"
        case .dock: "Continue"
        case .loginItem: model.needsLoginApproval ? "Done" : "Finish"
        }
    }

    private func featureRow(icon: String, tint: Color, title: String, detail: String, delay: Double) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared || reduceMotion ? 0 : 8)
        .animation(reduceMotion ? .easeOut(duration: 0.16) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.34).delay(delay), value: appeared)
    }
}

private struct OnboardingChoiceCard: View {
    let title: String
    let detail: String
    let icon: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.semibold)).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.35))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Ink.selected : (hovering ? Ink.hover : Ink.field))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.6) : Ink.line, lineWidth: selected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : Ink.glide, value: selected)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
