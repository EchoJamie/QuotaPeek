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
    func testAPIKeyAuthenticationIssueBlocksAutoRefreshUntilForced() async throws {
        let fake = PendingFetch()
        var now = Date()
        let coordinator = RefreshCoordinator(now: { now }, fetch: fake.fetch)
        coordinator.configure(.minimax, connection: Connection(key: "bad"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        fake.finish(0, result: .failure(UsageError.authentication))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        XCTAssertEqual(coordinator.states[.minimax]?.issue, .authentication)

        now = now.addingTimeInterval(180)
        coordinator.refresh(.minimax)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertFalse(coordinator.states[.minimax]?.isRefreshing == true)

        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 2 }
        fake.finish(1, result: .success(snapshot("bad", now: now)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        XCTAssertNil(coordinator.states[.minimax]?.issue)
    }
    func testLocalCLIAuthenticationIssueAutoRecoversOnNextRefresh() async throws {
        for provider in [Provider.antigravity, .codex] {
            let fake = PendingFetch()
            var now = Date()
            let coordinator = RefreshCoordinator(now: { now }, fetch: fake.fetch)
            coordinator.configure(provider, connection: Connection(cliPath: "/fixture/\(provider.rawValue)"))
            coordinator.refresh(provider, force: true)
            try await waitFor { fake.requests.count == 1 }
            fake.finish(0, result: .failure(UsageError.authentication))
            try await waitFor { coordinator.states[provider]?.isRefreshing == false }
            XCTAssertEqual(coordinator.states[provider]?.issue, .authentication)

            now = now.addingTimeInterval(30)
            coordinator.refresh(provider)
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(fake.requests.count, 1)

            now = now.addingTimeInterval(31)
            coordinator.refresh(provider)
            try await waitFor { fake.requests.count == 2 }
            let recovered = Snapshot(
                provider: provider,
                accountID: provider.rawValue,
                accountLabel: provider.rawValue,
                metrics: [Metric(id: "\(provider.rawValue)/5h", title: "窗口", remainingPercent: 80)],
                fetchedAt: now
            )
            fake.finish(1, result: .success(recovered))
            try await waitFor { coordinator.states[provider]?.isRefreshing == false }
            XCTAssertNil(coordinator.states[provider]?.issue)
            XCTAssertEqual(coordinator.states[provider]?.snapshot, recovered)
        }
    }
    func testRateLimitCeilingAndClockRollbackDoNotLockRefresh() async throws {
        let fake = PendingFetch()
        var now = Date(timeIntervalSince1970: 1_900_000_000)
        let coordinator = RefreshCoordinator(now: { now }, fetch: fake.fetch)
        coordinator.configure(.minimax, connection: Connection(key: "a"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        fake.finish(0, result: .failure(UsageError.rateLimited(.distantFuture)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        let retryAt = try XCTUnwrap(coordinator.states[.minimax]?.retryAt)
        XCTAssertLessThanOrEqual(retryAt.timeIntervalSince(now), ProviderClient.maximumRetryInterval)

        now = now.addingTimeInterval(ProviderClient.maximumRetryInterval + 1)
        coordinator.refresh(.minimax)
        try await waitFor { fake.requests.count == 2 }
        fake.finish(1, result: .success(snapshot("a", now: now)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }

        // 时钟回拨不应阻塞 60s 冷却后的刷新
        now = now.addingTimeInterval(-120)
        coordinator.refresh(.minimax)
        try await waitFor { fake.requests.count == 3 }
        fake.finish(2, result: .success(snapshot("a", now: now)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
    }
    func testConfigurationIssueClearedByConfigureNilAndNon429ClearsRetryAt() async throws {
        let fake = PendingFetch()
        var now = Date(timeIntervalSince1970: 1_900_000_000)
        let coordinator = RefreshCoordinator(now: { now }, fetch: fake.fetch)
        coordinator.setConfigurationIssue(.minimax, issue: .unavailable(LocalizedText("无法读取钥匙串，请在设置中重新保存 Key")))
        XCTAssertNotNil(coordinator.states[.minimax]?.issue)
        coordinator.configure(.minimax, connection: nil)
        XCTAssertNil(coordinator.states[.minimax]?.issue)
        XCTAssertFalse(coordinator.states[.minimax]?.configured == true)

        // 429 后时钟大幅回拨（剩余 > maximumRetryInterval）自动解封，非 429 失败清零 retryAt
        coordinator.configure(.minimax, connection: Connection(key: "a"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        fake.finish(0, result: .failure(UsageError.rateLimited(now.addingTimeInterval(60))))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        now = now.addingTimeInterval(-7200)
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 2 }
        fake.finish(1, result: .failure(UsageError.network))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        XCTAssertNil(coordinator.states[.minimax]?.retryAt)

        // olderThan: 240 在 20s 请求延迟下 5 分钟周期（300s）仍稳定触发刷新
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 3 }
        fake.finish(2, result: .success(snapshot("a", now: now.addingTimeInterval(20))))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        now = now.addingTimeInterval(300)
        coordinator.refresh(.minimax, olderThan: 240)
        try await waitFor { fake.requests.count == 4 }
        fake.finish(3, result: .success(snapshot("a", now: now)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
    }
    func testShowDemoClearsNonDemoProvidersAndAllowsConfigureNil() async throws {
        let fake = PendingFetch()
        let coordinator = RefreshCoordinator(fetch: fake.fetch)
        coordinator.configure(.minimax, connection: Connection(key: "a"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        fake.finish(0, result: .success(snapshot("real")))
        try await waitFor { coordinator.states[.minimax]?.snapshot?.accountID == "real" }

        let codexDemo = Snapshot(
            provider: .codex,
            accountID: "demo",
            accountLabel: "Demo",
            metrics: [Metric(id: "codex/primary", title: "5小时", remainingPercent: 50)]
        )
        coordinator.showDemo([codexDemo])
        XCTAssertEqual(coordinator.states[.minimax]?.configured, false)
        XCTAssertNil(coordinator.states[.minimax]?.snapshot)
        XCTAssertNil(coordinator.states[.minimax]?.issue)
        XCTAssertEqual(coordinator.states[.codex]?.configured, true)
        XCTAssertEqual(coordinator.states[.codex]?.snapshot, codexDemo)

        coordinator.configure(.codex, connection: nil)
        XCTAssertEqual(coordinator.states[.codex]?.configured, false)
        XCTAssertNil(coordinator.states[.codex]?.snapshot)
    }

    func testRateLimitedHelperAndOnRefreshCompletedCallback() async throws {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        var state = ProviderState()
        XCTAssertFalse(state.isRateLimited(at: now))
        state.retryAt = now.addingTimeInterval(60)
        XCTAssertTrue(state.isRateLimited(at: now))
        XCTAssertFalse(state.isRateLimited(at: now.addingTimeInterval(60)))
        state.retryAt = now.addingTimeInterval(ProviderClient.maximumRetryInterval + 1)
        XCTAssertFalse(state.isRateLimited(at: now))

        let fake = PendingFetch()
        let coordinator = RefreshCoordinator(now: { now }, fetch: fake.fetch)
        var completions: [(Provider, Bool)] = []
        coordinator.onRefreshCompleted = { provider, completed in
            completions.append((provider, completed.issue == nil))
        }
        coordinator.configure(.minimax, connection: Connection(key: "a"))
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        fake.finish(0, result: .success(snapshot("a", now: now)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }

        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 2 }
        fake.finish(1, result: .failure(UsageError.network))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }

        XCTAssertEqual(completions.count, 2)
        XCTAssertEqual(completions[0].0, .minimax)
        XCTAssertTrue(completions[0].1)
        XCTAssertEqual(completions[1].0, .minimax)
        XCTAssertFalse(completions[1].1)
    }

    func testNoteOnlyChangePreservesRateLimitCooldownAndSnapshot() async throws {
        let fake = PendingFetch()
        var now = Date(timeIntervalSince1970: 1_900_000_000)
        let coordinator = RefreshCoordinator(now: { now }, fetch: fake.fetch)
        let initial = snapshot("a", now: now)
        let chinaA = Connection(key: "k", region: .china, note: "A")
        let chinaB = Connection(key: "k", region: .china, note: "B")
        let globalB = Connection(key: "k", region: .global, note: "B")
        XCTAssertNil(coordinator.connectionIdentity(for: .minimax))
        coordinator.configure(.minimax, connection: chinaA)
        XCTAssertEqual(coordinator.connectionIdentity(for: .minimax), chinaA.identity)
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 1 }
        fake.finish(0, result: .success(initial))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }

        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 2 }
        let retryDeadline = now.addingTimeInterval(120)
        fake.finish(1, result: .failure(UsageError.rateLimited(retryDeadline)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }

        // 仅修改 note：保留快照与 429 retryAt，到期前强制刷新仍被阻止
        coordinator.configure(.minimax, connection: chinaB)
        XCTAssertEqual(coordinator.connectionIdentity(for: .minimax), chinaA.identity)
        XCTAssertEqual(coordinator.states[.minimax]?.snapshot, initial)
        XCTAssertEqual(coordinator.states[.minimax]?.retryAt, retryDeadline)
        coordinator.refresh(.minimax, force: true)
        XCTAssertEqual(fake.requests.count, 2)
        XCTAssertFalse(coordinator.states[.minimax]?.isRefreshing == true)

        // 到期后刷新使用新备注
        now = now.addingTimeInterval(121)
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 3 }
        XCTAssertEqual(fake.requests[2].0.note, "B")
        fake.finish(2, result: .failure(UsageError.rateLimited(now.addingTimeInterval(120))))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }

        // 修改 region（identity 变更）必须清空 retryAt 并允许立即刷新
        coordinator.configure(.minimax, connection: globalB)
        XCTAssertEqual(coordinator.connectionIdentity(for: .minimax), globalB.identity)
        XCTAssertNotEqual(coordinator.connectionIdentity(for: .minimax), chinaA.identity)
        XCTAssertNil(coordinator.states[.minimax]?.retryAt)
        XCTAssertNil(coordinator.states[.minimax]?.snapshot)
        coordinator.refresh(.minimax, force: true)
        try await waitFor { fake.requests.count == 4 }
        XCTAssertEqual(fake.requests[3].0.region, .global)
        fake.finish(3, result: .success(snapshot("g", now: now)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }
        coordinator.configure(.minimax, connection: nil)
        XCTAssertNil(coordinator.connectionIdentity(for: .minimax))

        // 首次刷新在途（无快照、无限流）仅改备注取消后，非强制刷新不得被 lastAttempt 阻塞 60s
        let initialNoteA = Connection(key: "k2", region: .china, note: "first")
        let initialNoteB = Connection(key: "k2", region: .china, note: "second")
        coordinator.configure(.minimax, connection: initialNoteA)
        coordinator.refresh(.minimax)
        try await waitFor { fake.requests.count == 5 }
        XCTAssertNil(coordinator.states[.minimax]?.snapshot)
        coordinator.configure(.minimax, connection: initialNoteB)
        XCTAssertNil(coordinator.states[.minimax]?.lastAttempt)
        coordinator.refresh(.minimax)
        try await waitFor { fake.requests.count == 6 }
        XCTAssertEqual(fake.requests[5].0.note, "second")
        fake.finish(5, result: .success(snapshot("k2", now: now)))
        try await waitFor { coordinator.states[.minimax]?.isRefreshing == false }

        // 已有快照时仅改备注仍保留 lastAttempt 节流，防止反复改备注绕过 60s 冷却
        coordinator.configure(.minimax, connection: Connection(key: "k2", region: .china, note: "third"))
        XCTAssertNotNil(coordinator.states[.minimax]?.lastAttempt)
        coordinator.refresh(.minimax)
        XCTAssertEqual(fake.requests.count, 6)
    }
}
