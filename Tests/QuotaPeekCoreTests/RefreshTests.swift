import XCTest
@testable import QuotaPeekCore

@MainActor private final class PendingFetch {
    var requests: [(Connection, CheckedContinuation<Snapshot, Error>)] = []
    func fetch(_ provider: Provider, connection: Connection) async throws -> Snapshot {
        try await withCheckedThrowingContinuation { requests.append((connection, $0)) }
    }
    func finish(_ index: Int, result: Result<Snapshot, Error>) { requests[index].1.resume(with: result) }
}

@MainActor final class RefreshTests: XCTestCase {
    func testReleasingCoordinatorCancelsOutstandingFetch() async throws {
        let began = expectation(description: "请求开始")
        let cancelled = expectation(description: "请求释放")
        var coordinator: RefreshCoordinator? = RefreshCoordinator(fetch: { _, _ in
            began.fulfill()
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
                throw UsageError.network
            } catch {
                cancelled.fulfill()
                throw error
            }
        })
        weak var reference = coordinator
        coordinator?.configure(.minimax, connection: Connection(key: "fixture"))
        coordinator?.refresh(.minimax, force: true)
        await fulfillment(of: [began], timeout: 2)
        coordinator = nil
        XCTAssertNil(reference)
        await fulfillment(of: [cancelled], timeout: 2)
    }

    private func waitFor(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("异步状态未在期限内完成")
    }
    private func snapshot(_ id: String, now: Date = Date()) -> Snapshot {
        Snapshot(provider: .minimax, accountID: id, accountLabel: id,
            metrics: [Metric(id: "general/interval", title: "窗口", remainingPercent: 50)], fetchedAt: now)
    }
    func testDuplicateRefreshesAreSingleFlight() async throws {
        let fake = PendingFetch()
        let coordinator = RefreshCoordinator(fetch: fake.fetch)
        coordinator.configure(.minimax, connection: Connection(key: "a"))
        for _ in 0..<5 { coordinator.refresh(.minimax, force: true) }
        try await waitFor { fake.requests.count == 1 }
        XCTAssertEqual(fake.requests.count, 1)
        fake.finish(0, result: .success(snapshot("a")))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        XCTAssertEqual(coordinator.states[.minimax]?.snapshot?.accountID, "a")
    }
    func testChangedConfigurationRejectsOldResponse() async throws {
        let fake = PendingFetch()
        let coordinator = RefreshCoordinator(fetch: fake.fetch)
        coordinator.configure(.minimax, connection: Connection(key: "old"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        coordinator.configure(.minimax, connection: Connection(key: "new"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 2 }
        fake.finish(1, result: .success(snapshot("new")))
        try await waitFor { coordinator.states[.minimax]?.snapshot?.accountID == "new" }
        fake.finish(0, result: .success(snapshot("old")))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(coordinator.states[.minimax]?.snapshot?.accountID, "new")
        coordinator.configure(.minimax, connection: nil)
        XCTAssertNil(coordinator.states[.minimax]?.snapshot)
    }
    func testFailurePreservesButMarksOldSnapshot() async throws {
        let fake = PendingFetch()
        let coordinator = RefreshCoordinator(fetch: fake.fetch)
        coordinator.configure(.minimax, connection: Connection(key: "a"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        fake.finish(0, result: .success(snapshot("a")))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 2 }
        fake.finish(1, result: .failure(UsageError.network))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        XCTAssertEqual(coordinator.states[.minimax]?.snapshot?.accountID, "a")
        XCTAssertTrue(coordinator.states[.minimax]?.isStale(at: Date()) == true)
    }
    func testRateLimitBlocksEvenManualRetryUntilDeadline() async throws {
        let fake = PendingFetch()
        var now = Date()
        let coordinator = RefreshCoordinator(now: { now }, fetch: fake.fetch)
        coordinator.configure(.minimax, connection: Connection(key: "a"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        fake.finish(0, result: .failure(UsageError.rateLimited(now.addingTimeInterval(120))))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        coordinator.refresh(.minimax, force: true)
        XCTAssertFalse(coordinator.states[.minimax]?.isRefreshing == true)
        now = now.addingTimeInterval(121)
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 2 }
        fake.finish(1, result: .success(snapshot("a", now: now)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
    }
}
