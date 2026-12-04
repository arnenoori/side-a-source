import Foundation

extension SyncEngine {
    func record(_ id: String, _ outcome: OutboxOutcome) {
        stored.outcomes[id] = outcome
        outcomeOrder.append(id)
        while outcomeOrder.count > 50 {
            let old = outcomeOrder.removeFirst()
            stored.outcomes[old] = nil
            settled[old] = nil
            stored.retries[old] = nil
        }
    }

}
