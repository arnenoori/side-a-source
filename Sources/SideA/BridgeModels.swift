import Foundation

struct SessionsListing: Decodable, Sendable {
    let sessions: [SessionInfo]
    let projects: [String]?
    let pinned: [SessionInfo]?
}

struct LiveSessionsEnvelope: Decodable, Sendable {
    let sessions: [LiveSession]
}

struct WorktreeRemoved: Decodable {
    let removed: Bool
    let error: String?
}

enum SessionMailKind: String, Codable, Sendable, Equatable {
    case note, stop
}

struct SessionMailRecord: Decodable {
    let kind: SessionMailKind?
    let text: String?
    let since: Double?
}
