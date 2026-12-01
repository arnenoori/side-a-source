#if DEBUG
import SideAProtocol
import UIKit

/// The demo's Start, for looking at what it does. The demo refuses a real start ("The demo doesn't change anything"), so
/// a start there fails the way a refused one does; with `--demo-start` it succeeds with a made-up session, and with
/// `--demo-arrives` the computer then lists that session, working on its prompt under the chosen model, and the page
/// turns into its transcript.
enum NewSessionDebug {
    /// Long enough to see the page that shows while a start is on its way.
    static func pace(_ tools: MacTools) async throws {
        guard tools.isDemo else { return }
        try await Task.sleep(for: .milliseconds(1400))
    }

    static func arrive(_ hosted: HostedSession, request: StartHosted, chip: NewSessionStart.Chip, in model: AppModel) {
        guard model.isDemo, ProcessInfo.processInfo.arguments.contains("--demo-arrives") else { return }
        let modelID = request.model ?? model.tools.models(for: request.agent).first { $0.isDefault == true }?.id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            let now = Date.now
            let row = RemoteSession(id: "demo-\(hosted.name)", conversationID: "demo-\(hosted.name)", agent: hosted.agent,
                                    title: NewSessionStart.title(prompt: request.prompt ?? "", folder: hosted.cwd), cwd: hosted.cwd,
                                    project: hosted.project, model: modelID, effort: chip.effort?.rawValue, status: .working,
                                    statusAt: now.timeIntervalSince1970, step: "Reading Package.swift", hosted: hosted.name,
                                    abilities: [.transcript, .note, .interrupt, .followUp],
                                    settings: SessionSettings(model: modelID, effort: chip.effort))
            model.sessions.replace(model.sessions.sessions + [row], finished: [:], now: now)
        }
    }

    /// `--long-names`: a folder whose name runs past the title's room.
    static let longFolder = RemoteProject(path: "/Users/you/Coding/billing-dashboard-v2-experimental-migration",
                                          name: "billing-dashboard-v2-experimental-migration",
                                          gitRoot: "/Users/you/Coding/billing-dashboard-v2-experimental-migration", branch: "main")

    static func picture(_ n: Int) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200)).image { context in
            UIColor(hue: CGFloat(n) / 10, saturation: 0.7, brightness: 0.9, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            ("\(n + 1)" as NSString).draw(at: CGPoint(x: 70, y: 50), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 90), .foregroundColor: UIColor.white])
        }
    }
}
#endif
