import Foundation

extension SessionStore {
    /// How long a stop the session acted on keeps denying its tool calls: island_hook's `STOP_HOLD`.
    nonisolated static let stopHold: Double = 10

    /// What a new piece of mail starts from, given what is in the session's mail file now. A note never goes over a stop
    /// the session hasn't acted on, or is still acting on: the stop would never happen. A note the session hasn't taken
    /// yet is joined when the new one is written (`post`). Anything else is replaced, as before.
    nonisolated static func mail(_ kind: String, over file: URL) throws(MailError) -> [String: String] {
        struct Left: Decodable { let kind: String; let since: Double? }
        guard kind == "note", let data = FileManager.default.contents(atPath: file.path),
              let left = try? JSONDecoder().decode(Left.self, from: data), left.kind == "stop" else { return ["kind": kind] }
        if left.since.map({ Date().timeIntervalSince1970 - $0 < stopHold }) ?? true { throw .stopWaiting }
        return ["kind": kind]
    }

    /// Writes mail. A note over one the session hasn't taken claims that one first, by the rename the hooks take notes
    /// with (island_hook's `take`), so the two can't both have it: a hook that took it already leaves the new note to go
    /// alone, and one that looks after the claim finds the two as one. Reading it and writing over it instead let a hook
    /// take the first in between, and then get it again inside the joined note. A write that fails puts the claimed
    /// note back.
    nonisolated static func post(_ mail: [String: String], to file: URL) throws {
        struct Left: Decodable { let kind: String; let text: String? }
        var mail = mail
        let claim = file.appendingPathExtension("joining")
        let claimed = mail["kind"] == "note" && Darwin.rename(file.path, claim.path) == 0
        if claimed, let data = FileManager.default.contents(atPath: claim.path),
           let left = try? JSONDecoder().decode(Left.self, from: data), left.kind == "note" {
            mail["text"] = joined(left.text, mail["text"] ?? "")
        }
        do {
            try JSONEncoder().encode(mail).write(to: file, options: .atomic)
        } catch {
            if claimed { Darwin.rename(claim.path, file.path) }
            throw error
        }
        if claimed { Darwin.unlink(claim.path) }
    }

    nonisolated static func joined(_ earlier: String?, _ text: String) -> String {
        guard let earlier, !earlier.isEmpty else { return text }
        return earlier + "\n\n" + text
    }
}
