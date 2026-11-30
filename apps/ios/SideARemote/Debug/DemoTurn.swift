#if DEBUG
import Foundation
import SideAProtocol

/// `--demo-turn`: the LAN session's turn takes a few steps, one of them failing, writes its answer and finishes, so the live
/// line can be watched and recorded without a Mac.
enum DemoTurn {
    static func start(_ model: AppModel, session: SessionKey = DemoData.ID.lan) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard var list = model.transcripts.messages[session] else { return }
            func now() -> Double { Date.now.timeIntervalSince1970 }
            func settle(_ status: TranscriptTool.Status = .ok) {
                guard let index = list.lastIndex(where: { $0.role == .tools }), let tool = list[index].tools.last else { return }
                let done = TranscriptTool(id: tool.id, name: tool.name, summary: tool.summary, action: tool.action, status: status,
                                          startedAt: tool.startedAt, endedAt: now(), output: tool.output)
                list[index] = TranscriptMessage(seq: list[index].seq, uuid: list[index].uuid, role: .tools, at: list[index].at,
                                                tools: list[index].tools.dropLast() + [done])
            }
            func run(_ name: String, _ summary: String, _ action: IslandAction) {
                let seq = (list.last?.seq ?? -1) + 1
                list.append(TranscriptMessage(seq: seq, uuid: "demo-turn-\(seq)", role: .tools, at: now(), tools: [
                    TranscriptTool(id: "demo-turn-\(seq)", name: name, summary: summary, action: action, status: .running, startedAt: now()),
                ]))
            }
            func say(_ text: String) {
                let seq = (list.last?.seq ?? -1) + 1
                list.append(TranscriptMessage(seq: seq, uuid: "demo-turn-\(seq)", role: .assistant, at: now(), model: "gpt-6-sol", text: text))
            }
            @MainActor func show() { model.transcripts.set(list, hasEarlier: false, for: session) }
            @MainActor func plan(done: Int) {
                guard var current = model.sessions.session(session), let plan = current.plan else { return }
                current.plan = TurnPlan(explanation: plan.explanation, steps: plan.steps.enumerated().map { index, step in
                    TranscriptTodo(text: step.text, status: index < done ? .completed : index == done ? .inProgress : .pending, activeForm: step.activeForm)
                })
                model.sessions.replace(model.sessions.sessions.map { $0.id == session ? current : $0 }, finished: [:])
            }
            let path = "/Users/alex/Coding/side-a/Sources/SideA/Remote/LANListener.swift"

            settle(); run("Read", "LANListener.swift", .read(path: path)); show()
            try? await Task.sleep(for: .seconds(1.6))
            settle(); run("Edit", "LANListener.swift", .edit(path: path, removed: "", added: "")); show()
            try? await Task.sleep(for: .seconds(1.6))
            settle(); plan(done: 2); run("Bash", "swift test --filter LANListenerTests", .command("swift test --filter LANListenerTests")); show()
            try? await Task.sleep(for: .seconds(2))
            settle(.failed); show()
            try? await Task.sleep(for: .seconds(3))
            say("One test failed: port 8443 was taken. The listener now asks for port 0 and advertises what it got.")
            run("Edit", "LANListener.swift", .edit(path: path, removed: "", added: "")); show()
            try? await Task.sleep(for: .seconds(1.6))
            settle(); plan(done: 3); run("Bash", "swift test --filter LANListenerTests", .command("swift test --filter LANListenerTests")); show()
            try? await Task.sleep(for: .seconds(2))
            settle(); plan(done: 4); show()
            try? await Task.sleep(for: .seconds(0.8))
            say("LAN mode works: the Mac advertises over Bonjour, listens on a free port and pins its self-signed certificate. "
                + "The listener tests pass, including the one that took port 8443 first.")
            show()
            guard var finished = model.sessions.session(session) else { return }
            finished.status = .finished
            finished.statusAt = now()
            finished.step = "Wrote the LAN listener"
            finished.plan = nil
            model.sessions.replace(model.sessions.sessions.map { $0.id == session ? finished : $0 }, finished: [:])
        }
    }
}
#endif
