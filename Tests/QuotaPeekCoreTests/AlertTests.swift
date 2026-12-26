import XCTest
@testable import QuotaPeekCore

final class AlertTests: XCTestCase {
    func testHistoricalAccountsMetricsAndThresholdsDoNotAccumulate() throws {
        var ledger = AlertLedger()
        let other = Snapshot(provider: .deepseek, accountID: "other", accountLabel: "test", metrics: [
            Metric(id: "CNY", title: "余额", balance: Balance(currency: "CNY", total: 1, granted: 0, toppedUp: 1, isAvailable: true))])
        XCTAssertEqual(ledger.evaluate(other, quotaThreshold: 20, balanceThresholds: ["CNY": 10]).count, 1)
        for index in 0..<1000 {
            let sample = Snapshot(provider: .codex, accountID: "account-\(index)", accountLabel: "test", metrics: [
                Metric(id: "metric-\(index)", title: "额度", remainingPercent: 1)])
            _ = ledger.evaluate(sample, quotaThreshold: Double(index + 2), balanceThresholds: [:])
        }
        let data = try JSONEncoder().encode(ledger)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((object["marks"] as? [String: Any])?.count, 2)
        ledger = try JSONDecoder().decode(AlertLedger.self, from: data)
        XCTAssertTrue(ledger.evaluate(other, quotaThreshold: 20, balanceThresholds: ["CNY": 10]).isEmpty)
    }
    func testNotificationsDeduplicateAcrossRestartAndRearmAfterRecovery() throws {
        let now = Date()
        func sample(_ value: Double, account: String = "a", reset: Date? = nil) -> Snapshot {
            Snapshot(provider: .codex, accountID: account, accountLabel: "test", metrics: [
                Metric(id: "codex/primary", title: "窗口", remainingPercent: value, resetsAt: reset ?? now.addingTimeInterval(3600))])
        }
        var ledger = AlertLedger()
        XCTAssertEqual(ledger.evaluate(sample(10), quotaThreshold: 20, balanceThresholds: [:], now: now).count, 1)
        ledger = try JSONDecoder().decode(AlertLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertTrue(ledger.evaluate(sample(5), quotaThreshold: 20, balanceThresholds: [:], now: now).isEmpty)
        XCTAssertTrue(ledger.evaluate(sample(50), quotaThreshold: 20, balanceThresholds: [:], now: now).isEmpty)
        XCTAssertEqual(ledger.evaluate(sample(15), quotaThreshold: 20, balanceThresholds: [:], now: now).count, 1)
        XCTAssertEqual(ledger.evaluate(sample(10, account: "b"), quotaThreshold: 20, balanceThresholds: [:], now: now).count, 1)
        XCTAssertTrue(ledger.evaluate(sample(0, reset: now), quotaThreshold: 20, balanceThresholds: [:], now: now).isEmpty)
    }
    func testBalanceThresholdsNeverMixCurrencies() {
        var ledger = AlertLedger()
        let sample = Snapshot(provider: .deepseek, accountID: "a", accountLabel: "test", metrics: [
            Metric(id: "CNY", title: "人民币", balance: Balance(currency: "CNY", total: 8, granted: 0, toppedUp: 8, isAvailable: true)),
            Metric(id: "USD", title: "美元", balance: Balance(currency: "USD", total: 8, granted: 0, toppedUp: 8, isAvailable: true))])
        let alerts = ledger.evaluate(sample, quotaThreshold: 20, balanceThresholds: ["CNY": 10, "USD": 2])
        XCTAssertEqual(alerts.map(\.id), ["CNY"])
    }
    func testEstimatedResetDriftDoesNotRepeatLowQuotaAlerts() {
        var ledger = AlertLedger()
        let now = Date()
        func sample(reset: Date) -> Snapshot {
            Snapshot(provider: .minimax, accountID: "a", accountLabel: "test", metrics: [
                Metric(id: "general/interval", title: "窗口", remainingPercent: 10, resetsAt: reset)])
        }
        XCTAssertEqual(ledger.evaluate(sample(reset: now.addingTimeInterval(3600)), quotaThreshold: 20, balanceThresholds: [:], now: now).count, 1)
        XCTAssertTrue(ledger.evaluate(sample(reset: now.addingTimeInterval(3602)), quotaThreshold: 20, balanceThresholds: [:], now: now.addingTimeInterval(30)).isEmpty)
        // 即使本机时钟慢于服务端 2 秒（3598 < 3600），进入新周期（7200）也必须正常提醒
        XCTAssertEqual(ledger.evaluate(sample(reset: now.addingTimeInterval(7200)), quotaThreshold: 20, balanceThresholds: [:], now: now.addingTimeInterval(3598)).count, 1)
    }

    func testExtremeResetDateDoesNotCrashLedger() {
        var ledger = AlertLedger()
        let sample = Snapshot(provider: .minimax, accountID: "a", accountLabel: "test", metrics: [
            Metric(id: "general/interval", title: "窗口", remainingPercent: 10, resetsAt: Date(timeIntervalSince1970: 1e20))])
        XCTAssertEqual(ledger.evaluate(sample, quotaThreshold: 20, balanceThresholds: [:], now: Date(timeIntervalSince1970: 1_900_000_000)).count, 1)
    }

    func testTransientMissingResetPreservesCycleAnchor() {
        var ledger = AlertLedger()
        let now = Date()
        func sample(reset: Date?) -> Snapshot {
            Snapshot(provider: .minimax, accountID: "a", accountLabel: "test", metrics: [
                Metric(id: "general/interval", title: "窗口", remainingPercent: 10, resetsAt: reset)])
        }
        XCTAssertEqual(ledger.evaluate(sample(reset: now.addingTimeInterval(3600)), quotaThreshold: 20, balanceThresholds: [:], now: now).count, 1)
        // 瞬时缺少 resetsAt 不应抹掉 3600 锚点
        XCTAssertTrue(ledger.evaluate(sample(reset: nil), quotaThreshold: 20, balanceThresholds: [:], now: now.addingTimeInterval(60)).isEmpty)
        // 下个新周期（7200）必须正常触发提醒
        XCTAssertEqual(ledger.evaluate(sample(reset: now.addingTimeInterval(7200)), quotaThreshold: 20, balanceThresholds: [:], now: now.addingTimeInterval(3601)).count, 1)
    }

    func testPrepareAlertsPartialDeliveryInterleavedProvidersAndClearIsolation() {
        var ledger = AlertLedger()
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let codex = Snapshot(provider: .codex, accountID: "a", accountLabel: "test", metrics: [
            Metric(id: "codex/primary", title: "5小时", remainingPercent: 10, resetsAt: now.addingTimeInterval(3600)),
            Metric(id: "codex/secondary", title: "本周", remainingPercent: 15, resetsAt: now.addingTimeInterval(7200))
        ])
        let deepSeek = Snapshot(provider: .deepseek, accountID: "d", accountLabel: "test", metrics: [
            Metric(id: "CNY", title: "人民币", balance: Balance(currency: "CNY", total: 5, granted: 0, toppedUp: 5, isAvailable: true))
        ])
        let codexCandidates = ledger.prepareAlerts(codex, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(codexCandidates.map(\.metric.id), ["codex/primary", "codex/secondary"])

        // 仅投递第一条后，穿插 DeepSeek 评估与投递，不得互相覆盖
        ledger.recordDelivered(codexCandidates[0].metric, in: codex, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        let deepSeekCandidates = ledger.prepareAlerts(deepSeek, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(deepSeekCandidates.map(\.metric.id), ["CNY"])
        ledger.recordDelivered(deepSeekCandidates[0].metric, in: deepSeek, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)

        // 再次 prepare Codex：已投递的 primary 去重，未投递的 secondary 仍待重试
        let codexRetry = ledger.prepareAlerts(codex, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(codexRetry.map(\.metric.id), ["codex/secondary"])
        ledger.recordDelivered(codexRetry[0].metric, in: codex, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertTrue(ledger.prepareAlerts(codex, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).isEmpty)
        XCTAssertTrue(ledger.prepareAlerts(deepSeek, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).isEmpty)

        // 清理单个服务商不影响其他服务商记录
        ledger.clear(.codex)
        XCTAssertEqual(ledger.prepareAlerts(codex, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).count, 2)
        XCTAssertTrue(ledger.prepareAlerts(deepSeek, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).isEmpty)
    }

    func testNaNPercentDoesNotResetBelowMark() {
        var ledger = AlertLedger()
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        func sample(_ percent: Double) -> Snapshot {
            Snapshot(provider: .codex, accountID: "a", accountLabel: "test", metrics: [
                Metric(id: "codex/primary", title: "5小时", remainingPercent: percent, resetsAt: now.addingTimeInterval(3600))
            ])
        }
        XCTAssertEqual(ledger.evaluate(sample(10), quotaThreshold: 20, balanceThresholds: [:], now: now).count, 1)
        XCTAssertTrue(ledger.evaluate(sample(.nan), quotaThreshold: 20, balanceThresholds: [:], now: now.addingTimeInterval(10)).isEmpty)
        XCTAssertTrue(ledger.evaluate(sample(8), quotaThreshold: 20, balanceThresholds: [:], now: now.addingTimeInterval(20)).isEmpty)
    }

    func testStaleDeliveryDoesNotOverwriteNewerRecoveryOrClear() throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        func balanceSnapshot(_ total: Decimal) -> Snapshot {
            Snapshot(provider: .deepseek, accountID: "d", accountLabel: "test", metrics: [
                Metric(id: "CNY", title: "人民币", balance: Balance(currency: "CNY", total: total, granted: 0, toppedUp: total, isAvailable: true))
            ], fetchedAt: now)
        }

        // 1. 旧快照低于阈值挂起后，新快照恢复高于阈值，延迟 recordDelivered 不得覆盖恢复标记
        var ledger = AlertLedger()
        let low1 = balanceSnapshot(5)
        let recovered = balanceSnapshot(50)
        let low2 = balanceSnapshot(5)
        let candidates1 = ledger.prepareAlerts(low1, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(candidates1.count, 1)
        XCTAssertTrue(ledger.prepareAlerts(recovered, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).isEmpty)
        ledger.recordDelivered(candidates1[0], in: low1, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(ledger.prepareAlerts(low2, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).count, 1)

        // 2. 新快照仍低于阈值时，旧快照延迟 recordDelivered 仍应写入去重标记，防止重复提醒
        var stillLowLedger = AlertLedger()
        let stillLow1 = balanceSnapshot(5)
        let stillLow2 = balanceSnapshot(4)
        let stillLowCandidates = stillLowLedger.prepareAlerts(stillLow1, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(stillLowCandidates.count, 1)
        XCTAssertEqual(stillLowLedger.prepareAlerts(stillLow2, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).count, 1)
        stillLowLedger.recordDelivered(stillLowCandidates[0], in: stillLow1, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertTrue(stillLowLedger.prepareAlerts(stillLow2, quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).isEmpty)

        // 3. 阈值变化或 clear 后，旧候选延迟 recordDelivered 必须被忽略
        var thresholdLedger = AlertLedger()
        let oldCandidates = thresholdLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(oldCandidates.count, 1)
        _ = thresholdLedger.prepareAlerts(balanceSnapshot(15), quotaThreshold: 20, balanceThresholds: ["CNY": 20], now: now)
        thresholdLedger.recordDelivered(oldCandidates[0], in: balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        let encoded = try JSONEncoder().encode(thresholdLedger)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["marks"])
        XCTAssertEqual((object["marks"] as? [String: Any])?.count, 0)

        var clearLedger = AlertLedger()
        let beforeClear = clearLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(beforeClear.count, 1)
        clearLedger.clear(.deepseek)
        clearLedger.recordDelivered(beforeClear[0], in: balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(clearLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).count, 1)

        // 4. 阈值切走再切回（10 -> 20 -> 10）：旧候选延迟 recordDelivered 必须被拒绝
        var toggleLedger = AlertLedger()
        let first10 = toggleLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(first10.count, 1)
        _ = toggleLedger.prepareAlerts(balanceSnapshot(15), quotaThreshold: 20, balanceThresholds: ["CNY": 20], now: now)
        XCTAssertEqual(toggleLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).count, 1)
        toggleLedger.recordDelivered(first10[0], in: balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(toggleLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).count, 1)
        let toggleEncoded = try JSONEncoder().encode(toggleLedger)
        let toggleObject = try XCTUnwrap(JSONSerialization.jsonObject(with: toggleEncoded) as? [String: Any])
        XCTAssertEqual(Set(toggleObject.keys), ["marks"])

        // 5. 恢复 -> prune -> 重现：旧低余额候选延迟 recordDelivered 必须被拒绝
        var recoverPruneLedger = AlertLedger()
        let lowBeforeRecover = recoverPruneLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(lowBeforeRecover.count, 1)
        XCTAssertTrue(recoverPruneLedger.prepareAlerts(balanceSnapshot(50), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).isEmpty)
        _ = recoverPruneLedger.prepareAlerts(balanceSnapshot(50), quotaThreshold: 20, balanceThresholds: ["CNY": 20], now: now)
        XCTAssertEqual(recoverPruneLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).count, 1)
        recoverPruneLedger.recordDelivered(lowBeforeRecover[0], in: balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now)
        XCTAssertEqual(recoverPruneLedger.prepareAlerts(balanceSnapshot(5), quotaThreshold: 20, balanceThresholds: ["CNY": 10], now: now).count, 1)

        // 6. 仅兄弟指标被 prune 时，持续活跃的指标旧候选仍可正常落账
        var siblingLedger = AlertLedger()
        let twoMetrics = Snapshot(provider: .codex, accountID: "a", accountLabel: "test", metrics: [
            Metric(id: "codex/primary", title: "5小时", remainingPercent: 10, resetsAt: now.addingTimeInterval(3600)),
            Metric(id: "codex/secondary", title: "本周", remainingPercent: 10, resetsAt: now.addingTimeInterval(7200))
        ], fetchedAt: now)
        let oneMetric = Snapshot(provider: .codex, accountID: "a", accountLabel: "test", metrics: [
            Metric(id: "codex/primary", title: "5小时", remainingPercent: 10, resetsAt: now.addingTimeInterval(3600))
        ], fetchedAt: now)
        let initialCandidates = siblingLedger.prepareAlerts(twoMetrics, quotaThreshold: 20, balanceThresholds: [:], now: now)
        let primaryCandidate = try XCTUnwrap(initialCandidates.first { $0.metric.id == "codex/primary" })
        _ = siblingLedger.prepareAlerts(oneMetric, quotaThreshold: 20, balanceThresholds: [:], now: now)
        siblingLedger.recordDelivered(primaryCandidate, in: twoMetrics, quotaThreshold: 20, balanceThresholds: [:], now: now)
        XCTAssertTrue(siblingLedger.prepareAlerts(oneMetric, quotaThreshold: 20, balanceThresholds: [:], now: now).isEmpty)
    }
}
