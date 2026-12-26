import Foundation

public struct AlertLedger: Codable {
    public struct AlertCandidate: Equatable {
        public let key: String
        public let metric: Metric
        public let revision: UInt64
        public init(key: String, metric: Metric, revision: UInt64 = 0) {
            self.key = key
            self.metric = metric
            self.revision = revision
        }
    }
    private enum CodingKeys: String, CodingKey { case marks }
    private struct Mark: Codable { let cycle: String; let below: Bool }
    private struct MetricEvaluation {
        let key: String
        let below: Bool
        let persistedCycle: String
        let shouldAlert: Bool
    }
    private static let maxSafeEpoch: TimeInterval = 253_402_300_800
    private var marks: [String: Mark] = [:]
    private var revision: UInt64 = 0
    private var recoveredRevision: [String: UInt64] = [:]
    private var activeSinceRevision: [String: UInt64] = [:]
    private var activeKeysByProvider: [Provider: Set<String>] = [:]
    private var clearedRevision: [Provider: UInt64] = [:]
    public init() {}
    public mutating func prepareAlerts(_ snapshot: Snapshot, quotaThreshold: Double, balanceThresholds: [String: Decimal], now: Date = Date()) -> [AlertCandidate] {
        revision &+= 1
        let currentRevision = revision
        pruneInactiveKeys(for: snapshot, quotaThreshold: quotaThreshold, balanceThresholds: balanceThresholds, revision: currentRevision)
        var candidates: [AlertCandidate] = []
        var seenAlertKeys = Set<String>()
        for metric in snapshot.metrics where !metric.isUnlimited && !metric.hasExpired(at: now) {
            guard let eval = evaluation(for: metric, in: snapshot, quotaThreshold: quotaThreshold, balanceThresholds: balanceThresholds, now: now) else { continue }
            if !eval.below {
                marks[eval.key] = Mark(cycle: eval.persistedCycle, below: false)
                recoveredRevision[eval.key] = currentRevision
            } else if eval.shouldAlert {
                if seenAlertKeys.insert(eval.key).inserted {
                    candidates.append(AlertCandidate(key: eval.key, metric: metric, revision: currentRevision))
                }
            } else {
                marks[eval.key] = Mark(cycle: eval.persistedCycle, below: true)
            }
        }
        return candidates
    }
    public mutating func recordDelivered(_ candidate: AlertCandidate, in snapshot: Snapshot, quotaThreshold: Double, balanceThresholds: [String: Decimal], now: Date = Date()) {
        if let cleared = clearedRevision[snapshot.provider], cleared > candidate.revision { return }
        if let active = activeKeysByProvider[snapshot.provider], !active.contains(candidate.key) { return }
        if let activeSince = activeSinceRevision[candidate.key], activeSince > candidate.revision { return }
        if let recovered = recoveredRevision[candidate.key], recovered > candidate.revision { return }
        recordDelivered(candidate.metric, in: snapshot, quotaThreshold: quotaThreshold, balanceThresholds: balanceThresholds, now: now)
    }
    public mutating func recordDelivered(_ metric: Metric, in snapshot: Snapshot, quotaThreshold: Double, balanceThresholds: [String: Decimal], now: Date = Date()) {
        guard !metric.isUnlimited && !metric.hasExpired(at: now),
              let eval = evaluation(for: metric, in: snapshot, quotaThreshold: quotaThreshold, balanceThresholds: balanceThresholds, now: now),
              eval.below else { return }
        marks[eval.key] = Mark(cycle: eval.persistedCycle, below: true)
    }
    public mutating func evaluate(_ snapshot: Snapshot, quotaThreshold: Double, balanceThresholds: [String: Decimal], now: Date = Date()) -> [Metric] {
        let candidates = prepareAlerts(snapshot, quotaThreshold: quotaThreshold, balanceThresholds: balanceThresholds, now: now)
        for candidate in candidates {
            recordDelivered(candidate, in: snapshot, quotaThreshold: quotaThreshold, balanceThresholds: balanceThresholds, now: now)
        }
        return candidates.map(\.metric)
    }
    public mutating func clear(_ provider: Provider) {
        revision &+= 1
        clearedRevision[provider] = revision
        activeKeysByProvider.removeValue(forKey: provider)
        let prefix = provider.rawValue + "/"
        marks = marks.filter { !$0.key.hasPrefix(prefix) }
        recoveredRevision = recoveredRevision.filter { !$0.key.hasPrefix(prefix) }
        activeSinceRevision = activeSinceRevision.filter { !$0.key.hasPrefix(prefix) }
    }
    private mutating func pruneInactiveKeys(for snapshot: Snapshot, quotaThreshold: Double, balanceThresholds: [String: Decimal], revision: UInt64) {
        let activeKeys = Set(snapshot.metrics.map { metric in
            let threshold = metric.balance.flatMap { balanceThresholds[$0.currency] }
                .map { NSDecimalNumber(decimal: $0).stringValue } ?? String(quotaThreshold)
            return [snapshot.provider.rawValue, snapshot.accountID, metric.id, threshold].joined(separator: "/")
        })
        let previousActive = activeKeysByProvider[snapshot.provider] ?? []
        let prefix = snapshot.provider.rawValue + "/"
        marks = marks.filter { !$0.key.hasPrefix(prefix) || activeKeys.contains($0.key) }
        recoveredRevision = recoveredRevision.filter { !$0.key.hasPrefix(prefix) || activeKeys.contains($0.key) }
        activeSinceRevision = activeSinceRevision.filter { !$0.key.hasPrefix(prefix) || activeKeys.contains($0.key) }
        for key in activeKeys where !previousActive.contains(key) {
            activeSinceRevision[key] = revision
        }
        activeKeysByProvider[snapshot.provider] = activeKeys
    }
    private func evaluation(for metric: Metric, in snapshot: Snapshot, quotaThreshold: Double, balanceThresholds: [String: Decimal], now: Date) -> MetricEvaluation? {
        let below: Bool
        let thresholdKey: String
        if let balance = metric.balance, let threshold = balanceThresholds[balance.currency] {
            below = balance.total <= threshold
            thresholdKey = NSDecimalNumber(decimal: threshold).stringValue
        } else if let percent = metric.remainingPercent, percent.isFinite {
            below = percent <= quotaThreshold; thresholdKey = String(quotaThreshold)
        } else { return nil }
        let key = [snapshot.provider.rawValue, snapshot.accountID, metric.id, thresholdKey].joined(separator: "/")
        let cycleEnd = metric.resetsAt.flatMap { date -> TimeInterval? in
            let seconds = date.timeIntervalSince1970
            guard seconds.isFinite, seconds >= 0, seconds < Self.maxSafeEpoch else { return nil }
            return seconds.rounded(.down)
        }
        let cycle = cycleEnd.map { String(Int($0)) } ?? "balance"
        let previous = marks[key]
        let previousEnd = previous.flatMap { TimeInterval($0.cycle) }
        let beganNewCycle: Bool
        if let previousEnd, let currentEnd = cycleEnd {
            beganNewCycle = (previousEnd <= now.timeIntervalSince1970 && currentEnd > now.timeIntervalSince1970)
                || (currentEnd - previousEnd > 600)
        } else {
            beganNewCycle = false
        }
        let shouldAlert = below && (previous == nil || beganNewCycle || previous?.below == false)
        let persistedCycle: String
        if let previous, !beganNewCycle, previous.below, below, previous.cycle != "balance" {
            persistedCycle = previous.cycle
        } else {
            persistedCycle = cycle
        }
        return MetricEvaluation(key: key, below: below, persistedCycle: persistedCycle, shouldAlert: shouldAlert)
    }
}
