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
}
