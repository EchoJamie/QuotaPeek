import XCTest
import Combine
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
    func testSuccessfulRetryPublishesRecoveredStateTogether() async throws {
        let fake = PendingFetch()
        var now = Date()
        let coordinator = RefreshCoordinator(now: { now }, fetch: fake.fetch)
        coordinator.configure(.minimax, connection: Connection(key: "a"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        let original = snapshot("a", now: now)
        fake.finish(0, result: .success(original))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }

        for (index, issue) in [UsageError.network, .timedOut,
                               .unavailable(LocalizedText("Codex 无法读取额度，请确认已登录订阅账号")),
                               .rateLimited(now.addingTimeInterval(120))].enumerated() {
            let request = 1 + index * 2
            coordinator.refresh(.minimax, force: true)
            try await waitFor { fake.requests.count == request + 1 }
            fake.finish(request, result: .failure(issue))
            try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
            XCTAssertEqual(coordinator.states[.minimax]?.issue, issue)
            XCTAssertTrue(coordinator.states[.minimax]?.isStale(at: now) == true)

            now = now.addingTimeInterval(180)
            let recovered = snapshot("a", now: now)
            coordinator.refresh(.minimax)
            try await waitFor { fake.requests.count == request + 2 }
            var published: [ProviderState] = []
            let observation = coordinator.$states.sink { states in
                if let state = states[.minimax], state.snapshot == recovered { published.append(state) }
            }
            var callbackCompleted = false
            coordinator.onSnapshot = { value in
                XCTAssertEqual(value, recovered)
                XCTAssertFalse(coordinator.states[.minimax]?.isRefreshing == true)
                XCTAssertNil(coordinator.states[.minimax]?.issue)
                XCTAssertNil(coordinator.states[.minimax]?.retryAt)
                callbackCompleted = true
            }
            fake.finish(request + 1, result: .success(recovered))
            try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
            XCTAssertTrue(callbackCompleted)
            XCTAssertFalse(published.isEmpty)
            for state in published {
                XCTAssertNil(state.issue, "新数据不能携带上次查询的错误")
                XCTAssertNil(state.retryAt)
                XCTAssertFalse(state.isRefreshing)
                XCTAssertFalse(state.isStale(at: now))
            }
            XCTAssertEqual(coordinator.states[.minimax]?.snapshot?.fetchedAt, now)
            observation.cancel()
            coordinator.onSnapshot = nil
        }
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
