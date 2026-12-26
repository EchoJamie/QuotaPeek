import Foundation
import Combine

public struct ProviderState {
    public var snapshot: Snapshot?
    public var issue: UsageError?
    public var isRefreshing = false
    public var configured = false
    public var lastAttempt: Date?
    public var retryAt: Date?
    public init() {}
    public func isStale(at now: Date) -> Bool {
        guard let snapshot else { return false }
        return issue != nil || now.timeIntervalSince(snapshot.fetchedAt) >= 600
    }
    public func isRateLimited(at now: Date) -> Bool {
        guard let retryAt else { return false }
        let remaining = retryAt.timeIntervalSince(now)
        return remaining > 0 && remaining <= ProviderClient.maximumRetryInterval
    }
}

@MainActor public final class RefreshCoordinator: ObservableObject {
    public typealias Fetch = (Provider, Connection) async throws -> Snapshot
    @Published public private(set) var states = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, ProviderState()) })
    public var onSnapshot: ((Snapshot) -> Void)?
    public var onRefreshCompleted: ((Provider, ProviderState) -> Void)?
    private var connections: [Provider: Connection] = [:]
    private var generations: [Provider: UUID] = [:]
    private var tasks: [Provider: Task<Void, Never>] = [:]
    private let fetch: Fetch
    private let now: () -> Date
    public init(now: @escaping () -> Date = Date.init, fetch: @escaping Fetch = { try await ProviderClient().fetch($0, connection: $1) }) {
        self.now = now; self.fetch = fetch
    }
    deinit { for task in tasks.values { task.cancel() } }
    public func connectionIdentity(for provider: Provider) -> String? {
        connections[provider]?.identity
    }
    public func configure(_ provider: Provider, connection: Connection?) {
        guard connections[provider] != connection
            || generations[provider] == nil
            || (connection == nil && (states[provider]?.configured == true || states[provider]?.issue != nil || states[provider]?.snapshot != nil)) else { return }
        let previousConnection = connections[provider]
        let previousState = states[provider]
        let sameIdentity = previousConnection != nil && connection != nil && previousConnection?.identity == connection?.identity
        tasks.removeValue(forKey: provider)?.cancel()
        generations[provider] = UUID()
        connections[provider] = connection
        var state = ProviderState()
        state.configured = connection != nil
        if sameIdentity, let previousState {
            state.snapshot = previousState.snapshot
            state.issue = previousState.issue
            state.retryAt = previousState.retryAt
            if !(previousState.isRefreshing && previousState.snapshot == nil && previousState.retryAt == nil) {
                state.lastAttempt = previousState.lastAttempt
            }
        }
        states[provider] = state
    }
    public func setConfigurationIssue(_ provider: Provider, issue: UsageError) {
        configure(provider, connection: nil)
        states[provider]?.issue = issue
    }
    public func refreshAll(force: Bool = false, olderThan: TimeInterval = 300) {
        for provider in Provider.allCases { refresh(provider, force: force, olderThan: olderThan) }
    }
    public func refresh(_ provider: Provider, force: Bool = false, olderThan: TimeInterval = 300) {
        guard let connection = connections[provider], tasks[provider] == nil else { return }
        var state = states[provider] ?? ProviderState()
        let current = now()
        if let retryAt = state.retryAt {
            let remaining = retryAt.timeIntervalSince(current)
            if remaining > 0 && remaining <= ProviderClient.maximumRetryInterval { return }
            state.retryAt = nil
        }
        if !force {
            if state.issue == .authentication && provider.authentication == .apiKey { return }
            if let attempt = state.lastAttempt {
                let elapsed = current.timeIntervalSince(attempt)
                if elapsed >= 0 && elapsed < 60 { return }
            }
            if state.issue == nil, let snapshot = state.snapshot {
                let age = current.timeIntervalSince(snapshot.fetchedAt)
                if age >= 0 && age < olderThan, !snapshot.metrics.contains(where: { $0.hasExpired(at: current) }) { return }
            }
        }
        let generation = generations[provider]
        state.isRefreshing = true
        state.lastAttempt = current
        states[provider] = state
        let fetch = self.fetch
        tasks[provider] = Task { [weak self] in
            var completed = state
            do {
                completed.snapshot = try await fetch(provider, connection)
                completed.issue = nil
                completed.retryAt = nil
            } catch {
                let issue = error as? UsageError ?? .network
                if issue == .accountChanged { completed.snapshot = nil }
                completed.issue = issue
                if case .rateLimited(let date) = issue {
                    let ceiling = current.addingTimeInterval(ProviderClient.maximumRetryInterval)
                    completed.retryAt = min(date, ceiling)
                } else {
                    completed.retryAt = nil
                }
            }
            guard let self, self.generations[provider] == generation, !Task.isCancelled else { return }
            completed.isRefreshing = false
            self.tasks[provider] = nil
            // 一次发布查询结果，避免新额度与旧错误、刷新状态同时出现在界面。
            self.states[provider] = completed
            if completed.issue == nil, let snapshot = completed.snapshot { self.onSnapshot?(snapshot) }
            self.onRefreshCompleted?(provider, completed)
        }
    }
    public func cancelAll() {
        for provider in Provider.allCases {
            tasks.removeValue(forKey: provider)?.cancel()
            generations[provider] = UUID()
            states[provider]?.isRefreshing = false
        }
    }
    public func terminateActiveCLIProcesses() {
        cancelAll()
        CLIEnvironment.terminateAllActiveProcessGroups()
    }
    public func showDemo(_ snapshots: [Snapshot]) {
        cancelAll(); connections.removeAll()
        states = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, ProviderState()) })
        for snapshot in snapshots {
            var state = ProviderState(); state.snapshot = snapshot; state.configured = true
            states[snapshot.provider] = state
        }
    }
}
