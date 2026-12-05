import Foundation
import SideAProtocol

public enum AntigravityUsageParser {
    public enum Failure: LocalizedError, Equatable {
        case unsuccessful(status: String)
        case malformedPayload

        public var errorDescription: String? {
            switch self {
            case .unsuccessful(let status): "Antigravity usage returned status \(status)."
            case .malformedPayload: "Antigravity returned malformed usage data."
            }
        }
    }

    private struct Payload: Decodable {
        let status: String
        let command: Command?

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            status = try fields.decode(String.self, forKey: .status)
            command = status == "SUCCESS" ? try fields.decode(Command.self, forKey: .command) : nil
        }

        private enum CodingKeys: String, CodingKey { case status, command }
    }

    private struct Command: Decodable {
        struct Details: Decodable { let groups: [Group] }

        let name: String
        let data: Details
    }

    private struct Group: Decodable {
        let name: String
        let buckets: [Bucket]
    }

    private struct Bucket: Decodable {
        let id: String
        let window: String
        let remainingFraction: Double
        let resetTime: ResetTime?

        enum CodingKeys: String, CodingKey {
            case id, window
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }

    private struct ResetTime: Decodable {
        let epoch: Double

        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let seconds = try? value.decode(Double.self), seconds.isFinite {
                epoch = seconds
                return
            }
            let text = try value.decode(String.self)
            let pattern = /([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])/
            guard let fields = text.wholeMatch(of: pattern) else { throw Failure.malformedPayload }
            let formatter = ISO8601DateFormatter()
            let localTime = String(fields.1) + "Z"
            // The formatter accepts some impossible dates by rolling into the next month.
            guard let localDate = formatter.date(from: localTime), formatter.string(from: localDate) == localTime,
                  let date = formatter.date(from: String(fields.1 + fields.3)) else {
                throw Failure.malformedPayload
            }
            let fraction = fields.2.flatMap { Double("0" + $0) } ?? 0
            epoch = date.timeIntervalSince1970 + fraction
        }
    }

    public static func parse(_ data: Data) throws -> AccountUsage {
        let payload: Payload
        do { payload = try JSONDecoder().decode(Payload.self, from: data) }
        catch { throw Failure.malformedPayload }
        guard payload.status == "SUCCESS" else { throw Failure.unsuccessful(status: payload.status) }
        guard let command = payload.command, command.name == "usage" else { throw Failure.malformedPayload }

        var buckets: [UsageWindow] = []
        var summaries: [String: UsageWindow] = [:]
        for group in command.data.groups {
            let name = groupLabel(group.name)
            for bucket in group.buckets {
                let percent = min(max((1 - bucket.remainingFraction) * 100, 0), 100)
                let reset = bucket.resetTime?.epoch
                let resetsAt = reset.flatMap { $0 > 0 ? $0 : nil }
                let windowLabel = bucket.window == "weekly" ? "Weekly" : bucket.window
                buckets.append(.init(id: bucket.id, label: "\(name) \(windowLabel)", percent: percent, resetsAt: resetsAt))
                if let summary = summaryWindow(bucket.window, percent: percent, resetsAt: resetsAt),
                   summaries[summary.id].map({ $0.percent < percent }) ?? true {
                    summaries[summary.id] = summary
                }
            }
        }
        return AccountUsage(windows: ["five_hour", "seven_day"].compactMap { summaries[$0] } + buckets)
    }

    private static func groupLabel(_ name: String) -> String {
        switch name {
        case "Gemini Models": "Gemini"
        case "Claude and GPT models": "Claude/GPT"
        default: name
        }
    }

    private static func summaryWindow(_ window: String, percent: Double, resetsAt: Double?) -> UsageWindow? {
        switch window {
        case "5h": UsageWindow(id: "five_hour", label: "5-hour", percent: percent, resetsAt: resetsAt)
        case "weekly": UsageWindow(id: "seven_day", label: "Weekly", percent: percent, resetsAt: resetsAt)
        default: nil
        }
    }
}
