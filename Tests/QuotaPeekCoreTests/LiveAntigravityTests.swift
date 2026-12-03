import XCTest
@testable import QuotaPeekCore

final class LiveAntigravityTests: XCTestCase {
    func testReadCurrentQuotaWithoutModelInvocation() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKEN_PLAN_LIVE_ANTIGRAVITY"] == "1", "真实账号检查仅在显式开启时运行")
        guard AntigravityClient.locate() != nil else { return XCTFail("未找到 Antigravity CLI（agy）") }
        let snapshot = try await AntigravityClient.fetch(connection: Connection())
        XCTAssertEqual(snapshot.provider, .antigravity)
        XCTAssertFalse(snapshot.metrics.isEmpty)
        XCTAssertTrue(snapshot.metrics.contains { $0.remainingPercent != nil })
        XCTAssertTrue(snapshot.metrics.allSatisfy { metric in
            metric.resetsAt.map { $0.timeIntervalSince1970 > 1_000_000_000 } ?? true
        })
        print("Antigravity 真实额度读取成功：\(snapshot.metrics.count) 个窗口；未输出账号或额度原始数据")
    }
}
