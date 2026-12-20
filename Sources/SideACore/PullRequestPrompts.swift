import Foundation
import SideAProtocol

/// Pure structured prompt builders for one-tap PR check fixing and PR review comment dispatch.
public enum PullRequestPrompts {
    public static let maxCommentChars = 800

    /// Builds a concise, actionable prompt listing all failing checks for an agent to diagnose and fix.
    /// Returns `nil` when there are no failing checks.
    public static func fixChecksPrompt(pull: PullRequest, checks: [PullRequestCheck]) -> String? {
        let failing = checks.filter { $0.state == .failing }
        guard !failing.isEmpty else { return nil }

        let label = pull.number.map { "PR #\($0)" } ?? "this pull request"
        let title = pull.title.map { " (\($0))" } ?? ""
        var lines = [
            "Fix the failing CI checks on \(label)\(title):",
            ""
        ]
        for check in failing.prefix(12) {
            var line = "- \(check.name)"
            if let conclusion = check.conclusion, !conclusion.isEmpty {
                line += " [\(conclusion.lowercased())]"
            }
            if let url = check.detailsURL, !url.isEmpty {
                line += " — \(url)"
            }
            lines.append(line)
        }
        if failing.count > 12 {
            lines.append("- … and \(failing.count - 12) more failing checks")
        }
        lines.append("")
        lines.append("Inspect the failure logs with `gh`, reproduce and fix the root cause locally, run the relevant tests, and report what changed.")
        return lines.joined(separator: "\n")
    }

    /// Builds a focused prompt for addressing a specific PR review comment.
    public static func reviewCommentPrompt(pull: PullRequest, comment: PullRequestReviewComment) -> String {
        let label = pull.number.map { "PR #\($0)" } ?? "this pull request"
        let location: String
        if let path = comment.path, !path.isEmpty {
            location = comment.line.map { "`\(path):L\($0)`" } ?? "`\(path)`"
        } else {
            location = "the conversation"
        }
        let cleanBody = String(Redact.secrets(comment.body).trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxCommentChars))
        return """
        Address this review comment from @\(comment.author) on \(label) at \(location):

        > \(cleanBody.replacingOccurrences(of: "\n", with: "\n> "))

        Verify whether the change is warranted, apply the fix if so, run tests, and explain the update.
        """
    }
}
