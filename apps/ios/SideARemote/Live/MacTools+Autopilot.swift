import Foundation
import SideAProtocol
import SideARemoteShared

extension MacTools {
    private func updateAutopilot(_ optimistic: AutopilotState?, _ send: () async throws -> AutopilotState) async throws {
        let before = autopilot
        autopilot = optimistic
        guard !isDemo else { return }
        changingAutopilot = true
        defer { changingAutopilot = false }
        do { autopilot = await adopted(try await send()) } catch {
            autopilot = before
            throw error
        }
    }

    func setAutopilot(_ enabled: Bool) async throws {
        let change = AutopilotChange(enabled: enabled)
        try await updateAutopilot((autopilot ?? AutopilotState(enabled: enabled)).changing(enabled: enabled)) {
            try await withFaceID(.autopilot, subject: ConfirmMessage.subject(autopilot: change),
                                 reason: enabled ? "Turn on Autopilot" : "Turn off Autopilot") { try await $0.setAutopilot(change, confirm: $1) }
        }
    }

    func setAnswersRecommended(_ enabled: Bool) async throws {
        let change = AutopilotChange(enabled: enabled)
        try await updateAutopilot((autopilot ?? AutopilotState(enabled: true)).changing(answersRecommended: enabled)) {
            try await withFaceID(.autopilot, subject: ConfirmMessage.subject(autopilotAnswers: change),
                                 reason: enabled ? "Answer with recommended after 1 minute" : "Stop answering with recommended") { try await $0.setAutopilotAnswers(change, confirm: $1) }
        }
    }

    func setContinuesStopped(_ enabled: Bool) async throws {
        let change = AutopilotChange(enabled: enabled)
        try await updateAutopilot((autopilot ?? AutopilotState(enabled: true)).continuing(enabled)) {
            try await withFaceID(.autopilot, subject: ConfirmMessage.subject(autopilotContinues: change),
                                 reason: enabled ? "Continue sessions once a limit lifts" : "Stop continuing sessions") { try await $0.setAutopilotContinues(change, confirm: $1) }
        }
    }

    func loadOutlook() async {
        guard isLive, can(.rotation), let latest = try? await client().outlook() else { return }
        if outlook != latest { outlook = latest }
    }

    func setSwapAt(_ percent: Int) async throws {
        try await updateAutopilot(autopilot?.changing(swapAt: percent)) {
            try await withFaceID(.rotation, subject: ConfirmMessage.subject(swapAt: percent), reason: "Move at \(Remaining.text(Remaining.left(usedThreshold: percent)))") { try await $0.setSwapAt(percent, confirm: $1) }
        }
    }

    func setFollowFable(_ enabled: Bool) async throws {
        try await updateAutopilot(autopilot?.changing(followFable: enabled)) {
            try await withFaceID(.rotation, subject: ConfirmMessage.subject(followFable: enabled),
                                 reason: enabled ? "Follow Fable" : "Stop following Fable") { try await $0.setFollowFable(enabled, confirm: $1) }
        }
    }
}
