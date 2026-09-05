import XCTest
@testable import QuotaPeekCore

final class LiveCodexTests: XCTestCase {
    func testReadCurrentAccountWithoutModelInvocation() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TOKEN_PLAN_LIVE_CODEX"] == "1", "真实账号检查仅在显式开启时运行")
        let snapshot = try await CodexClient.fetch(connection: Connection())
        XCTAssertEqual(snapshot.provider, .codex)
        XCTAssertFalse(snapshot.accountID.isEmpty)
        XCTAssertFalse(snapshot.metrics.isEmpty)
        XCTAssertTrue(snapshot.metrics.contains { $0.remainingPercent != nil })
        print("Codex 真实额度读取成功：\(snapshot.metrics.count) 个窗口；未输出账号或额度原始数据")
    }
}
