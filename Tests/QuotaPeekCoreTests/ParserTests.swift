import XCTest
@testable import QuotaPeekCore

final class ParserTests: XCTestCase {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    func testCodexPrefersSeparateBucketsAndPreservesUnknownWindow() throws {
        let data = json(#"{"rateLimits":{"primary":{"usedPercent":99}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1900000000},"secondary":{"usedPercent":null}},"spark":{"limitName":"Spark","primary":{"usedPercent":40}}}}"#)
        let snapshot = try UsageParser.codex(data, accountID: "a", label: "test")
        XCTAssertEqual(snapshot.metrics.count, 3)
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 75)
        XCTAssertEqual(snapshot.metrics[0].title, L10n.text("%1$@小时额度", "5"))
        XCTAssertEqual(snapshot.metrics[0].resetsAt, Date(timeIntervalSince1970: 1900000000))
        XCTAssertNil(snapshot.metrics[1].remainingPercent)
        XCTAssertEqual(snapshot.metrics[1].displayValue, L10n.text("暂不可用"))
        XCTAssertTrue(snapshot.metrics[2].isExtra)
    }

    func testCodexSupportsLegacyAndRealZero() throws {
        let data = json(#"{"rateLimits":{"primary":{"usedPercent":100},"secondary":null}}"#)
        let snapshot = try UsageParser.codex(data, accountID: "a", label: "test")
        XCTAssertEqual(snapshot.metrics.count, 1)
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 0)
        XCTAssertEqual(snapshot.metrics[0].displayValue, L10n.text("剩余 %1$@%", "0"))
        XCTAssertThrowsError(try UsageParser.codex(json("{}"), accountID: "a", label: "test"))
    }

    func testMiniMaxPercentOnlyResponseAndSharedBucket() throws {
        let data = json(#"{"model_remains":[{"model_name":"MiniMax-M2.7","current_interval_total_count":1000,"current_interval_usage_count":500},{"model_name":"general","current_interval_total_count":0,"current_interval_usage_count":0,"current_interval_remaining_percent":96,"current_interval_status":1,"end_time":1900000000000,"current_weekly_total_count":0,"current_weekly_usage_count":0,"current_weekly_remaining_percent":70,"current_weekly_status":1,"weekly_boost_permille":1500},{"model_name":"video","current_interval_status":3,"current_interval_remaining_percent":100}],"base_resp":{"status_code":0}}"#)
        let snapshot = try UsageParser.miniMax(data, connection: Connection(key: "fixture"))
        XCTAssertEqual(snapshot.metrics.count, 2)
        XCTAssertEqual(snapshot.metrics[0].id, "general/interval")
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 96)
        XCTAssertEqual(snapshot.metrics[1].remainingPercent, 70)
        XCTAssertEqual(snapshot.metrics[0].resetsAt, Date(timeIntervalSince1970: 1900000000))
    }

    func testMiniMaxLegacyCountsMeanRemainingAndUnknownIsNotZero() throws {
        let data = json(#"{"data":{"model_remains":[{"model_name":"MiniMax-M2.7","current_interval_total_count":1500,"current_interval_usage_count":1200}]}}"#)
        let snapshot = try UsageParser.miniMax(data, connection: Connection(key: "fixture"))
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 80)
        XCTAssertThrowsError(try UsageParser.miniMax(json(#"{"model_remains":[{"model_name":"general"}]}"#), connection: Connection()))
    }

    func testMiniMaxUnavailableLaneAndExplicitWeeklyUnlimited() throws {
        let snapshot = try UsageParser.miniMax(json(#"{"model_remains":[{"model_name":"general","current_interval_remaining_percent":50,"current_interval_status":1,"current_weekly_remaining_percent":100,"current_weekly_status":3},{"model_name":"video","current_interval_remaining_percent":100,"current_interval_status":3}]}"#), connection: Connection())
        XCTAssertEqual(snapshot.metrics.count, 2)
        XCTAssertTrue(snapshot.metrics[1].isUnlimited)
        XCTAssertNil(snapshot.metrics[1].remainingPercent)
        XCTAssertNil(snapshot.metrics[1].resetsAt)
    }

    func testMiniMaxBusinessAuthErrorIsNotZeroQuota() {
        XCTAssertThrowsError(try UsageParser.miniMax(json(#"{"base_resp":{"status_code":1004}}"#), connection: Connection())) {
            XCTAssertEqual($0 as? UsageError, .authentication)
        }
    }

    func testDeepSeekKeepsCurrenciesAndUnavailablePositiveBalance() throws {
        let snapshot = try UsageParser.deepSeek(json(#"{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"128.50","granted_balance":"8.50","topped_up_balance":"120.00"},{"currency":"USD","total_balance":"2.15","granted_balance":"0.10","topped_up_balance":"2.05"}]}"#), connection: Connection(key: "fixture"))
        XCTAssertEqual(snapshot.metrics.count, 2)
        XCTAssertEqual(snapshot.metrics[0].balance?.total, Decimal(string: "128.50"))
        XCTAssertFalse(try XCTUnwrap(snapshot.metrics[0].balance).isAvailable)
        XCTAssertEqual(snapshot.metrics[1].balance?.currency, "USD")
        XCTAssertNil(snapshot.metrics[0].remainingPercent)
    }

    func testDeepSeekRejectsInvalidMoneyAndDuplicateCurrency() {
        for amount in ["NaN", "1.2.3", "", "1e99", "128.50\n", "\n128.50"] {
            let text = "{\"is_available\":true,\"balance_infos\":[{\"currency\":\"CNY\",\"total_balance\":\"\(amount)\",\"granted_balance\":\"0\",\"topped_up_balance\":\"1\"}]}"
            XCTAssertThrowsError(try UsageParser.deepSeek(json(text), connection: Connection()))
        }
        let row = #"{"currency":"CNY","total_balance":"1","granted_balance":"0","topped_up_balance":"1"}"#
        XCTAssertThrowsError(try UsageParser.deepSeek(json("{\"is_available\":true,\"balance_infos\":[\(row),\(row)]}"), connection: Connection()))
    }

    func testExpiredMetricNeverInventsRecovery() {
        let now = Date(timeIntervalSince1970: 1900000000)
        let metric = Metric(id: "a", title: "窗口", remainingPercent: 0, resetsAt: now)
        XCTAssertTrue(metric.hasExpired(at: now))
        XCTAssertEqual(metric.resetLabel(at: now), L10n.text("等待更新"))
        XCTAssertEqual(metric.displayValue, L10n.text("剩余 %1$@%", "0"))
        XCTAssertEqual(Metric(id: "b", title: "窗口", remainingPercent: 0.4).displayValue, L10n.text("剩余 <1%"))
    }

    func testRetryAfterSupportsSecondsAndHTTPDate() {
        let now = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(ProviderClient.retryDate("45", now: now), now.addingTimeInterval(45))
        XCTAssertEqual(ProviderClient.retryDate("Thu, 01 Jan 1970 00:01:00 GMT", now: now), now.addingTimeInterval(60))
        XCTAssertEqual(ProviderClient.retryDate("invalid", now: now), now.addingTimeInterval(300))
    }

    func testMiniMaxRemainsTimeBoundsFallbackAndRounding() throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        // 超大 remains_time 与 0 不得产生溢出或立即过期时间
        let extreme = json(#"{"model_remains":[{"model_name":"general","current_interval_status":1,"current_interval_remaining_percent":50,"remains_time":1e30},{"model_name":"MiniMax-M2.7","current_interval_status":1,"current_interval_remaining_percent":-1,"total_count":0}]}"#)
        let extremeSnapshot = try UsageParser.miniMax(extreme, connection: Connection(), now: now)
        XCTAssertEqual(extremeSnapshot.metrics.count, 1)
        XCTAssertNil(extremeSnapshot.metrics[0].resetsAt)

        let zeroRemains = json(#"{"model_remains":[{"model_name":"general","current_interval_status":1,"current_interval_remaining_percent":50,"remains_time":0}]}"#)
        let zeroSnapshot = try UsageParser.miniMax(zeroRemains, connection: Connection(), now: now)
        XCTAssertNil(zeroSnapshot.metrics[0].resetsAt)

        // general 行无效时回退具体文本模型
        let fallback = json(#"{"model_remains":[{"model_name":"general","current_interval_status":2,"current_interval_remaining_percent":50},{"model_name":"MiniMax-M2.7","current_interval_status":1,"current_interval_total_count":100,"current_interval_usage_count":60}]}"#)
        let fallbackSnapshot = try UsageParser.miniMax(fallback, connection: Connection(), now: now)
        XCTAssertEqual(fallbackSnapshot.metrics.map(\.id), ["minimax-m2.7/interval"])
        XCTAssertEqual(fallbackSnapshot.metrics[0].remainingPercent, 60)

        // 窗口差 1ms 不显示 299 分钟，<1 分钟不显示 0 分钟
        let msWindow = json(#"{"model_remains":[{"model_name":"general","current_interval_status":1,"current_interval_remaining_percent":80,"start_time":1900000000000,"end_time":1900017999999},{"model_name":"video","current_interval_status":1,"current_interval_remaining_percent":80,"start_time":1900000000000,"end_time":1900000024000}]}"#)
        let msSnapshot = try UsageParser.miniMax(msWindow, connection: Connection(), now: now)
        XCTAssertEqual(msSnapshot.metrics[0].title, L10n.text("%1$@小时额度", "5"))
        XCTAssertEqual(msSnapshot.metrics[1].title, "video · " + L10n.text("当前窗口"))
    }

    func testCodexToleratesNullBucketAndExtremeResetLabelDoesNotCrash() throws {
        let data = json(#"{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":25,"windowDurationMins":300}},"broken":null}}"#)
        let snapshot = try UsageParser.codex(data, accountID: "a", label: "test")
        XCTAssertEqual(snapshot.metrics.count, 1)
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 75)

        let hugeDate = Date(timeIntervalSince1970: 1e20)
        let metric = Metric(id: "huge", title: "窗口", remainingPercent: 50, resetsAt: hugeDate)
        XCTAssertNil(metric.resetLabel(at: Date(timeIntervalSince1970: 1_900_000_000)))
    }

    func testBalanceFormattingFollowsAppLanguage() {
        let previous = L10n.language
        defer { L10n.setLanguage(previous) }
        let balance = Balance(currency: "CNY", total: Decimal(string: "128.50")!, granted: 0, toppedUp: Decimal(string: "128.50")!, isAvailable: true)
        L10n.setLanguage(.english)
        XCTAssertEqual(balance.formatted(), "¥128.50")
        XCTAssertEqual(L10n.locale.identifier, "en")
    }

    func testEpochGapCodexEmptyStringsMiniMaxFallbackPrefixesAndNaNMetric() throws {
        // 秒级异常值位于 (253B, 1T] 区间必须被拒绝
        let gapData = json(#"{"rateLimits":{"primary":{"usedPercent":10,"resetsAt":500000000000}}}"#)
        let gapSnapshot = try UsageParser.codex(gapData, accountID: "a", label: "test")
        XCTAssertNil(gapSnapshot.metrics[0].resetsAt)

        // legacy limitId 与 extra limitName 为空串时回退
        let emptyNames = json(#"{"rateLimits":{"limitId":" ","primary":{"usedPercent":10}}}"#)
        let emptySnapshot = try UsageParser.codex(emptyNames, accountID: "a", label: "test")
        XCTAssertEqual(emptySnapshot.metrics[0].id, "codex/primary")
        XCTAssertFalse(emptySnapshot.metrics[0].isExtra)

        let extraEmpty = json(#"{"rateLimitsByLimitId":{"spark":{"limitName":" ","primary":{"usedPercent":20}}}}"#)
        let extraSnapshot = try UsageParser.codex(extraEmpty, accountID: "a", label: "test")
        XCTAssertEqual(extraSnapshot.metrics[0].title, "spark · " + L10n.text("当前窗口"))

        // MiniMax 无 general 行且有多个具体文本模型时加前缀区分
        let multiText = json(#"{"model_remains":[{"model_name":"MiniMax-M2.5","current_interval_status":1,"current_interval_remaining_percent":60},{"model_name":"MiniMax-M2.7","current_interval_status":1,"current_interval_remaining_percent":80}]}"#)
        let multiSnapshot = try UsageParser.miniMax(multiText, connection: Connection())
        XCTAssertTrue(multiSnapshot.metrics[0].title.hasPrefix("MiniMax-M2.5 · "))
        XCTAssertTrue(multiSnapshot.metrics[1].title.hasPrefix("MiniMax-M2.7 · "))

        // NaN 百分比不得渲染为 100%
        let nanMetric = Metric(id: "nan", title: "窗口", remainingPercent: .nan)
        XCTAssertEqual(nanMetric.compactValue, "—")
        XCTAssertEqual(nanMetric.displayValue, L10n.text("暂不可用"))
    }
}
