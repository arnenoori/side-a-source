import LocalAuthentication
import SideAProtocol
import SideARemoteShared
import SwiftUI

enum FaceIDAllow {
    enum Outcome: Equatable {
        case granted(confirm: String?)
        case cancelled
        case failed
    }

    /// `answer`: an allow, or a deny whose words need Face ID (`RemoteRequest.wordsTakeFaceID`).
    @MainActor
    static func ask(for request: RemoteRequest, _ answer: RemoteAnswer = .allow(confirmDestructive: true), on model: AppModel) async -> Outcome {
        // Face ID can't sign anything this Mac accepts; the answer's line says to pair again.
        if model.tools.needsKeys { return .granted(confirm: nil) }
        let reason = reason(for: request, answer)
        if let mac = model.link?.mac, DeviceKeys.has(.confirm, for: mac.endpoint.macID),
           let subject = try? ConfirmMessage.subject(requestID: request.id, answer: answer) {
            guard let confirm = await mac.sign(.confirm, purpose: .allow, subject: subject, reason: reason) else { return .failed }
            return .granted(confirm: confirm)
        }
        do {
            guard try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { return .cancelled }
            return .granted(confirm: nil)
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            return .cancelled
        } catch {
            return .failed
        }
    }

    static func reason(for request: RemoteRequest, _ answer: RemoteAnswer) -> String {
        answer.words == nil ? "Allow \(RequestText.visible(request.detail))" : "Send this reply"
    }

    /// Allow behind Face ID, as every card answers it. False when Face ID failed, for the card's error haptic.
    @MainActor
    static func allow(_ request: RemoteRequest, on model: AppModel) async -> Bool {
        switch await ask(for: request, on: model) {
        case .granted(let confirm):
            DecisionHaptics.answered(.allow(confirmDestructive: true))
            model.requests.answer(request.id, .allow(confirmDestructive: true), confirm: confirm)
            return true
        case .cancelled: return true
        case .failed: return false
        }
    }
}
