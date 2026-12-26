import XCTest
@testable import QuotaPeekCore

final class StatusBarValueTests: XCTestCase {
    func testCompactPercentKeepsZeroAndSmallValuesDistinct() {
        XCTAssertEqual(Metric(id: "a", title: "", remainingPercent: 42.9).compactValue, "42%")
        XCTAssertEqual(Metric(id: "a", title: "", remainingPercent: 0).compactValue, "0%")
        XCTAssertEqual(Metric(id: "a", title: "", remainingPercent: 0.4).compactValue, "<1%")
        XCTAssertEqual(Metric(id: "a", title: "").compactValue, "—")
        XCTAssertEqual(Metric(id: "a", title: "", isUnlimited: true).compactValue, "∞")
    }

    func testCompactBalanceIsAnAmountNotAPercentage() {
        let balance = Balance(currency: "CNY", total: 128.5, granted: 8.5, toppedUp: 120, isAvailable: true)
        XCTAssertEqual(Metric(id: "CNY", title: "", balance: balance).compactValue, balance.formatted())
        let unavailable = Balance(currency: "CNY", total: 128.5, granted: 8.5, toppedUp: 120, isAvailable: false)
        XCTAssertEqual(Metric(id: "CNY", title: "", balance: unavailable).compactValue, "—")
    }

    func testPercentFormattingAvoidsBinaryFloatingPointUnderflow() {
        let exactSamples: [(Double, String)] = [
            (0.29 * 100, "29"),
            (0.57 * 100, "57"),
            (0.58 * 100, "58"),
            (29.0 / 100.0 * 100.0, "29"),
            (0.01 * 100, "1"),
            (42.9, "42"),
            (99.9, "99"),
            (0, "0"),
            (100, "100")
        ]
        for (value, expected) in exactSamples {
            let metric = Metric(id: "p", title: "", remainingPercent: value)
            XCTAssertEqual(metric.compactValue, "\(expected)%", "compactValue mismatch for \(value)")
            XCTAssertEqual(metric.displayValue, L10n.text("剩余 %1$@%", expected), "displayValue mismatch for \(value)")
        }
        let tiny = Metric(id: "tiny", title: "", remainingPercent: 0.4)
        XCTAssertEqual(tiny.compactValue, "<1%")
        XCTAssertEqual(tiny.displayValue, L10n.text("剩余 <1%"))
    }
}
