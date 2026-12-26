import SideACore
import SwiftUI

/// The account every Claude session in a folder's project runs on. Shown where a session's own account is: in the New
/// Session sheet and in a session's menu. Nothing outside a repository, or with no choice to make.
struct ProjectAccountMenu: View {
    let store: AccountStore
    let folder: String?

    var body: some View {
        let chosen = store.projectAccount(folder)
        let accounts = store.config.accounts.filter { $0.provider == .claude && ($0.ready || $0.id == chosen?.id) }
        if accounts.count > 1 || chosen != nil, let repository = ProjectAccounts.repository(of: folder) {
            let choice = Binding(get: { chosen?.id ?? "" }, set: { id in
                Task { await store.setProjectAccount(id.isEmpty ? nil : id, for: repository) }
            })
            Menu {
                Picker("Account", selection: choice) {
                    Text("Automatic").tag("")
                    ForEach(accounts) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.inline).labelsHidden()
            } label: { Label("Account for \(ProjectAccounts.name(of: repository))", systemImage: "person.crop.circle") }
        }
    }
}
