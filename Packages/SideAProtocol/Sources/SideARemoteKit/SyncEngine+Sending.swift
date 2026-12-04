import Foundation
import SideAProtocol

extension SyncEngine {
    func send(_ message: ClientMessage) async {
        do { try await socket?.send(.text(Self.text(message))) } catch {
            KitLog.log(.sync, "send failed: \(error)")
        }
    }

    static func text(_ message: ClientMessage) -> String {
        String(decoding: (try? RemoteClient.encoder.encode(message)) ?? Data(), as: UTF8.self)
    }

}
