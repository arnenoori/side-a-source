#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import SideAProtocol

/// Shared, Linux-safe transfer limits, identifier validation, ordered chunk writer, and SHA-256 verification
/// used identically by the Mac app (`Moves`) and headless Linux/WSL daemon (`DaemonMoves`).
public enum MoveTransfer: Sendable {
    public static let chunk = 512 << 10
    public static let maxPart = 4 << 30
    public static let partNames: Set<String> = [
        "manifest.json",
        "conversation.json",
        "workspace.bundle",
        "conversation.tar",
        "extras.tar",
    ]

    public enum PartError: Error, Equatable, Sendable {
        case invalidPart
        case outOfOrder
        case tooLarge
        case storageFailed
    }

    /// Move IDs arrive from another computer and name folders on disk: accept only `mv-` + lowercase hex.
    public static func wellFormed(move id: String) -> Bool {
        id.hasPrefix("mv-")
            && (9...40).contains(id.count)
            && id.dropFirst(3).allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
    }

    public static func wellFormed(conversation id: String) -> Bool {
        (1...64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// What a session may run with on arrival. Modes that ask before acting arrive as they were; anything that
    /// lets the agent act unasked arrives asking, because the sender does not decide that for this computer.
    public static func arrival(_ mode: PermissionMode?, agent: AgentProvider) -> String {
        guard agent == .claude, let mode, [.default, .plan, .acceptEdits].contains(mode) else { return "default" }
        return mode.rawValue
    }

    public static func size(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    }

    public static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Whether the files in `folder` match `stage.parts` by allowlisted name, exact byte size, and SHA-256.
    public static func intact(_ stage: MoveStage, in folder: URL) -> Bool {
        stage.parts.allSatisfy { part in
            let url = folder.appendingPathComponent(part.name)
            return partNames.contains(part.name) && (try? size(url)) == part.size && (try? sha256(url)) == part.sha256
        }
    }

    /// Writes one ordered piece of an incoming move/checkpoint part. A retry of the last piece is idempotent.
    public static func writePart(
        _ data: Data,
        piece index: Int,
        of name: String,
        into folder: URL,
        received: inout [String: Int]
    ) throws {
        guard partNames.contains(name), data.count <= chunk, index >= 0 else { throw PartError.invalidPart }
        let next = received[name] ?? 0
        if index == next - 1 { return }
        guard index == next else { throw PartError.outOfOrder }
        guard index * chunk + data.count <= maxPart else { throw PartError.tooLarge }
        let url = folder.appendingPathComponent(name)
        if index == 0 {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                    throw PartError.storageFailed
                }
            } catch let error as PartError {
                throw error
            } catch {
                throw PartError.storageFailed
            }
        } else {
            do {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                throw PartError.storageFailed
            }
        }
        received[name] = next + 1
    }
}
