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
        XCTAssertTrue(ledger.evaluate(sample(reset: now.addingTimeInterval(3601)), quotaThreshold: 20, balanceThresholds: [:], now: now.addingTimeInterval(30)).isEmpty)
        XCTAssertEqual(ledger.evaluate(sample(reset: now.addingTimeInterval(7200)), quotaThreshold: 20, balanceThresholds: [:], now: now.addingTimeInterval(3602)).count, 1)
    }
}
