#if DEBUG
import SideAProtocol
import SwiftUI
import UserNotifications

/// `--notification-card question|questions|question-open|plan|request|request-computer|request-destructive [--notification-card-taps 0,1]`:
/// the Content Extension's card on a demo push, drawn the way the system expands a notification, for screenshots where
/// the Simulator can't be long-pressed. `DemoPushes/<name>.apns` is the payload; the taps pick those options in turn.
struct NotificationCardSample: View {
    private let card: NotificationCardModel
    private let actions: [UNNotificationAction]

    init?(arguments: [String]) {
        guard let index = arguments.firstIndex(of: "--notification-card"), index + 1 < arguments.count,
              let url = Bundle.main.url(forResource: arguments[index + 1], withExtension: "apns"),
              let push = (try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
              let aps = push["aps"] as? [String: Any], let category = aps["category"] as? String else { return nil }
        card = NotificationCardModel(category: category, payload: PushPayload(userInfo: push), computer: push["computer"] as? String)
        actions = NotificationCategories.actions(PushCategory(rawValue: category))
        if let taps = arguments.firstIndex(of: "--notification-card-taps"), taps + 1 < arguments.count {
            for index in arguments[taps + 1].split(separator: ",").compactMap({ Int($0) }) {
                if let options = card.question?.options, options.indices.contains(index) { card.tap(options[index]) }
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        AppIconArt(side: 20)
                        Text("SIDE A").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Text("now").font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding([.horizontal, .top], 16)
                    NotificationCard(card: card)
                }
                .background(.regularMaterial, in: .rect(cornerRadius: 24, style: .continuous))
                VStack(spacing: 0) {
                    ForEach(actions, id: \.title) { action in
                        Text(action.title)
                            .foregroundStyle(action.options.contains(.destructive) ? .red : .primary)
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .padding(.horizontal, 16)
                        if action != actions.last { Divider() }
                    }
                }
                .background(.regularMaterial, in: .rect(cornerRadius: 16, style: .continuous))
            }
            .padding(.horizontal, 12)
            .padding(.top, 60)
        }
        .background(Color(.systemGray3).ignoresSafeArea())
    }
}
#endif
