import Foundation
import SideACore

enum PublishedPriceCache {
    private static let priceKeys: Set<String> = [
        "input_cost_per_token", "output_cost_per_token", "cache_creation_input_token_cost", "cache_read_input_token_cost",
    ]

    static func read(_ url: URL) -> (prices: [String: APIPrice], modifiedAt: Date?)? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let prices = APIPrice.parsePublished(data)
        guard !prices.isEmpty else { return nil }
        return (prices, liveFileInfo(url)?.modifiedAt)
    }

    static func update(from data: Data, at url: URL) -> [String: APIPrice]? {
        guard let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var filtered: [String: [String: Any]] = [:]
        for (id, model) in all where id.hasPrefix("claude-") && !id.contains("/") {
            guard let row = model as? [String: Any], row["input_cost_per_token"] is Double,
                  row["output_cost_per_token"] is Double else { continue }
            filtered[id] = row.filter { priceKeys.contains($0.key) }
        }
        guard let compact = try? JSONSerialization.data(withJSONObject: filtered) else { return nil }
        let prices = APIPrice.parsePublished(compact)
        guard prices.count >= 5 else { return nil }
        do { try compact.write(to: url, options: .atomic) } catch {
            RemoteLog.shared("couldn't save API prices: \(error.localizedDescription)")
        }
        return prices
    }
}
