#if DEBUG
import Foundation
import SideAProtocol

/// Launch flags for answering from the list. `--demo-second-request` gives the Postgres session a request too, so Needs
/// you has two rows with buttons; `--demo-answer-fails` makes the demo Mac's answers not arrive, so a row says Not Sent,
/// and Retry delivers; `--demo-answer-slow` has the demo Mac take a second and a half to confirm each answer;
/// `--demo-outbox` keeps an answer on its way while the demo Mac isn't live, as the outbox does, and delivers it when the
/// Mac is back (`--mac-back-after` brings it back).
enum DemoAnswers {
    static let secondRequest = "7a3e9c10-pg-request"

    static func apply(to model: AppModel, arguments: [String]) {
        if arguments.contains("--demo-second-request") { addSecond(to: model) }
        if arguments.contains("--demo-answer-fails") { failAnswers(on: model) }
        if arguments.contains("--demo-answer-slow") { slowAnswers(on: model) }
        if arguments.contains("--demo-outbox") { queueAnswers(on: model) }
        if let index = arguments.firstIndex(of: "--mac-back-after"), arguments.indices.contains(index + 1),
           let seconds = Double(arguments[index + 1]) {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                model.mac.state = .live
            }
        }
    }

    private static func queueAnswers(on model: AppModel) {
        let transcripts = model.transcripts
        transcripts.onRetry = { _ in }
        model.requests.onAnswer = { request, _, _, _ in
            guard let session = request.sessionID else { return }
            Task { @MainActor in
                // Up to five minutes, as long as any demo is filmed.
                for _ in 0..<3000 where model.mac.state != .live { try? await Task.sleep(for: .milliseconds(100)) }
                if model.mac.state == .live { transcripts.deliver(request.id, in: session, .delivered) }
            }
        }
    }

    private static func slowAnswers(on model: AppModel) {
        let transcripts = model.transcripts
        // With a retry path the demo records answers as on their way, as a live Mac's are, until delivered.
        transcripts.onRetry = { _ in }
        model.requests.onAnswer = { request, _, _, _ in
            guard let session = request.sessionID else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1500))
                transcripts.deliver(request.id, in: session, .delivered)
            }
        }
    }

    private static func addSecond(to model: AppModel) {
        let id = DemoData.ID.postgres
        guard var session = model.sessions.session(id) else { return }
        session.status = .waiting
        session.waitingFor = "permission"
        session.openRequests = [secondRequest]
        model.sessions.replace(model.sessions.sessions.map { $0.id == id ? session : $0 }, finished: [:])
        let request = RemoteRequest(id: secondRequest, sessionID: id, agent: .claude, tool: "Bash", action: .command("pnpm db:migrate"),
                                    headline: "Allow Bash", risk: .normal, answers: [.allow, .deny], title: session.title,
                                    project: session.project, accountName: session.accountName, arrivedAt: Date.now.timeIntervalSince1970 - 60)
        var open = Dictionary(uniqueKeysWithValues: model.requests.open.map { ($0.id, $0) })
        open[request.id] = request
        model.requests.replace(open)
    }

    private static func failAnswers(on model: AppModel) {
        let transcripts = model.transcripts
        model.requests.onAnswer = { request, _, _, _ in
            guard let session = request.sessionID else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                transcripts.deliver(request.id, in: session, .unknown)
            }
        }
        transcripts.onRetry = { answered in
            guard let session = answered.request.sessionID else { return }
            transcripts.deliver(answered.id, in: session, .sending)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                transcripts.deliver(answered.id, in: session, .delivered)
            }
        }
    }
}
#endif
