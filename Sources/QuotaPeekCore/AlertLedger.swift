import Foundation

public struct AlertLedger: Codable {
    private struct Mark: Codable { let cycle: String; let below: Bool }
    private var marks: [String: Mark] = [:]
    public init() {}
    public mutating func evaluate(_ snapshot: Snapshot, quotaThreshold: Double, balanceThresholds: [String: Decimal], now: Date = Date()) -> [Metric] {
        var alerts: [Metric] = []
        let activeKeys = Set(snapshot.metrics.map { metric in
            let threshold = metric.balance.flatMap { balanceThresholds[$0.currency] }
                .map { NSDecimalNumber(decimal: $0).stringValue } ?? String(quotaThreshold)
            return [snapshot.provider.rawValue, snapshot.accountID, metric.id, threshold].joined(separator: "/")
        })
        let prefix = snapshot.provider.rawValue + "/"
        marks = marks.filter { !$0.key.hasPrefix(prefix) || activeKeys.contains($0.key) }
        for metric in snapshot.metrics where !metric.isUnlimited && !metric.hasExpired(at: now) {
            let below: Bool
            let thresholdKey: String
            if let balance = metric.balance, let threshold = balanceThresholds[balance.currency] {
                below = balance.total <= threshold
                thresholdKey = NSDecimalNumber(decimal: threshold).stringValue
            } else if let percent = metric.remainingPercent {
                below = percent <= quotaThreshold; thresholdKey = String(quotaThreshold)
            } else { continue }
            let key = [snapshot.provider.rawValue, snapshot.accountID, metric.id, thresholdKey].joined(separator: "/")
            let cycle = metric.resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? "balance"
            let previous = marks[key]
            let previousEnd = previous.flatMap { TimeInterval($0.cycle) }
            let beganNewCycle = previousEnd.map { $0 <= now.timeIntervalSince1970 && (metric.resetsAt.map { $0 > now } ?? false) } ?? false
            if below && (previous == nil || beganNewCycle || previous?.below == false) { alerts.append(metric) }
            marks[key] = Mark(cycle: cycle, below: below)
        }
        return alerts
    }
    public mutating func clear(_ provider: Provider) { marks = marks.filter { !$0.key.hasPrefix(provider.rawValue + "/") } }
}
