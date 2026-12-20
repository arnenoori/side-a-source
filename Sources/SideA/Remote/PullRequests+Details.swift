import Foundation
import SideACore
import SideAProtocol

private actor PullRequestDetailsCache {
    static let shared = PullRequestDetailsCache()
    static let ttl: TimeInterval = 45

    private struct Entry {
        let value: PullRequestDetails
        let fetchedAt: Date
    }

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<PullRequestDetails?, Never>] = [:]

    func fetch(_ url: String, loader: @escaping @Sendable () async -> PullRequestDetails?) async -> PullRequestDetails? {
        let now = Date()
        if let hit = entries[url], now.timeIntervalSince(hit.fetchedAt) < Self.ttl {
            return hit.value
        }
        if let running = inFlight[url] {
            return await running.value
        }
        let task = Task { await loader() }
        inFlight[url] = task
        let value = await task.value
        inFlight[url] = nil
        if let value {
            entries[url] = Entry(value: value, fetchedAt: Date())
        }
        return value
    }
}

extension PullRequests {
    /// On-demand detail fetch for a session's PR: individual check runs, recent review comments, and a pre-built
    /// "Fix Failing Checks" prompt when anything is red. Cached 45 s per URL and deduplicated while in flight.
    func details(_ url: String) async -> PullRequestDetails? {
        guard Self.accepted(url), let gh = gh() else { return nil }
        let runner = run
        return await PullRequestDetailsCache.shared.fetch(url) {
            let fields = "number,title,state,isDraft,statusCheckRollup,comments,reviews"
            let result = await runner(gh, ["pr", "view", url, "--json", fields])
            guard result.status == 0 else { return nil }
            return Self.parseDetails(result.output, url: url)
        }
    }

    nonisolated static func parseDetails(_ data: Data, url: String) -> PullRequestDetails? {
        struct CheckItem: Decodable {
            let name: String?
            let context: String?
            let status: String?
            let conclusion: String?
            let state: String?
            let detailsUrl: String?
            let targetUrl: String?
        }
        struct Author: Decodable { let login: String? }
        struct CommentItem: Decodable {
            let id: String?
            let author: Author?
            let body: String?
            let url: String?
            let createdAt: String?
        }
        struct ReviewItem: Decodable {
            let id: String?
            let author: Author?
            let body: String?
            let state: String?
            let submittedAt: String?
        }
        struct View: Decodable {
            let number: Int?
            let title: String?
            let state: String?
            let isDraft: Bool?
            let statusCheckRollup: [CheckItem]?
            let comments: [CommentItem]?
            let reviews: [ReviewItem]?
        }

        guard let view = try? JSONDecoder().decode(View.self, from: data) else { return nil }
        let prState: PullRequest.State? = switch view.state?.uppercased() {
        case "OPEN": view.isDraft == true ? .draft : .open
        case "MERGED": .merged
        case "CLOSED": .closed
        default: nil
        }

        let failedSet: Set = ["FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "ERROR", "STARTUP_FAILURE"]
        let checks: [PullRequestCheck] = (view.statusCheckRollup ?? []).compactMap { item in
            let name = (item.name?.isEmpty == false ? item.name : item.context)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { return nil }
            let outcome = ((item.conclusion?.isEmpty == false ? item.conclusion : nil) ?? item.state ?? "").uppercased()
            let checkState: PullRequest.Checks
            if failedSet.contains(outcome) {
                checkState = .failing
            } else if let status = item.status, status.uppercased() != "COMPLETED" {
                checkState = .pending
            } else if ["PENDING", "EXPECTED", ""].contains(outcome) {
                checkState = .pending
            } else {
                checkState = .passing
            }
            return PullRequestCheck(
                name: name,
                state: checkState,
                conclusion: item.conclusion ?? item.state,
                detailsURL: item.detailsUrl ?? item.targetUrl
            )
        }

        let summaryChecks = summary((view.statusCheckRollup ?? []).map { ($0.status, $0.conclusion, $0.state) })
        let pull = PullRequest(url: url, number: view.number, title: view.title, state: prState, checks: summaryChecks)

        let iso = ISO8601DateFormatter()
        var comments: [PullRequestReviewComment] = []
        for (idx, item) in (view.comments ?? []).suffix(15).enumerated() {
            let body = Redact.secrets(item.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            comments.append(PullRequestReviewComment(
                id: item.id ?? "c-\(idx)",
                author: item.author?.login ?? "reviewer",
                body: String(body.prefix(PullRequestPrompts.maxCommentChars)),
                url: item.url,
                at: item.createdAt.flatMap { iso.date(from: $0)?.timeIntervalSince1970 }
            ))
        }
        for (idx, review) in (view.reviews ?? []).suffix(15).enumerated() {
            let body = Redact.secrets(review.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            comments.append(PullRequestReviewComment(
                id: review.id ?? "r-\(idx)",
                author: review.author?.login ?? "reviewer",
                body: String(body.prefix(PullRequestPrompts.maxCommentChars)),
                at: review.submittedAt.flatMap { iso.date(from: $0)?.timeIntervalSince1970 }
            ))
        }

        let fixPrompt = PullRequestPrompts.fixChecksPrompt(pull: pull, checks: checks)
        return PullRequestDetails(pull: pull, checks: checks, comments: comments, fixChecksPrompt: fixPrompt)
    }
}
