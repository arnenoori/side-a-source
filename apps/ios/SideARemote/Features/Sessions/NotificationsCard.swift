import SwiftUI
import UIKit
import UserNotifications

struct NotificationsCard: View {
    let done: () -> Void

    var body: some View {
        NotificationsSetup(title: "Get Requests on Your Lock Screen", primary: "Turn On Notifications", dimmed: false, done: done) {
            Task { await turnOn() }
        }
    }

    static func undetermined() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined
    }

    static func denied() async -> Bool {
        offersSettings(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
    }

    /// Only iOS Settings can turn these back on.
    static func offersSettings(_ status: UNAuthorizationStatus) -> Bool { status == .denied }

    private func turnOn() async {
        await Self.requestAccess()
        done()
    }

    /// Time Sensitive comes from the entitlement, not an option here. The badge counts what needs you (`AppBadge`).
    static let options: UNAuthorizationOptions = [.alert, .sound, .badge]

    /// Asks iOS, which shows its prompt once; where "Not Now" on the card left it, Settings and Test Connection ask again.
    static func requestAccess() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: options)
        UIApplication.shared.registerForRemoteNotifications()
    }
}

/// The setup card again, where iOS Settings is the only way back: the sample greyed, Open Settings the way ahead.
struct NotificationsOffSection: View {
    let done: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        NotificationsSetup(title: "Notifications Are Off", primary: "Open Settings", dimmed: true, done: done) {
            if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
        }
        .modifier(SetupCard())
    }
}

struct OpenNotificationSettings: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button("Open Settings", systemImage: "gear") {
            if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
        }
    }
}

/// One card for turning notifications on and for finding them off: what one looks like, the way ahead, and Not Now.
private struct NotificationsSetup: View {
    let title: String
    let primary: String
    let dimmed: Bool
    let done: () -> Void
    let action: () -> Void

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: Space.m) {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                SampleNotification()
                    .saturation(dimmed ? 0 : 1)
                    .opacity(dimmed ? 0.45 : 1)
                VStack(spacing: Space.xs) {
                    Button(action: action) {
                        Text(primary).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.glassProminent)
                    Button("Not Now", action: done)
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                }
                .controlSize(.large)
            }
            .padding(.vertical, Space.xs)
        }
    }
}

/// A request as it arrives, with its answers where the app puts them: Deny quiet, Allow in amber.
private struct SampleNotification: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .top, spacing: Space.s) {
                AppIconArt(side: 32)
                VStack(alignment: .leading, spacing: 1) {
                    HStack {
                        Text("Fix the flaky sync test").font(.subheadline.weight(.semibold))
                        Spacer(minLength: Space.xs)
                        Text("now").font(.footnote).foregroundStyle(.secondary)
                    }
                    Text("Allow Bash · swift test").font(.subheadline)
                }
            }
            HStack(spacing: Space.xs) {
                Text("Deny").frame(maxWidth: .infinity, minHeight: 32)
                    .background(.fill.tertiary, in: .rect(cornerRadius: 10, style: .continuous))
                Text("Allow").foregroundStyle(.black).frame(maxWidth: .infinity, minHeight: 32)
                    .background(Color.amberFill, in: .rect(cornerRadius: 10, style: .continuous))
            }
            .font(.subheadline.weight(.medium))
        }
        .padding(Space.s)
        .background(.fill.quaternary, in: .rect(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sample notification: Fix the flaky sync test, Allow Bash, swift test, with Deny and Allow buttons")
    }
}
