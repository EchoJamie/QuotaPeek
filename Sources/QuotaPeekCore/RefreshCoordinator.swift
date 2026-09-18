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
}

@MainActor public final class RefreshCoordinator: ObservableObject {
    public typealias Fetch = (Provider, Connection) async throws -> Snapshot
    @Published public private(set) var states = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, ProviderState()) })
    public var onSnapshot: ((Snapshot) -> Void)?
    private var connections: [Provider: Connection] = [:]
    private var generations: [Provider: UUID] = [:]
    private var tasks: [Provider: Task<Void, Never>] = [:]
    private let fetch: Fetch
    private let now: () -> Date
    public init(now: @escaping () -> Date = Date.init, fetch: @escaping Fetch = { try await ProviderClient().fetch($0, connection: $1) }) {
        self.now = now; self.fetch = fetch
    }
    deinit { for task in tasks.values { task.cancel() } }
    public func configure(_ provider: Provider, connection: Connection?) {
        guard connections[provider] != connection || generations[provider] == nil else { return }
        tasks.removeValue(forKey: provider)?.cancel()
        generations[provider] = UUID()
        connections[provider] = connection
        var state = ProviderState(); state.configured = connection != nil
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
        if let retryAt = state.retryAt, retryAt > current { return }
        if !force {
            if state.issue == .authentication { return }
            if let attempt = state.lastAttempt, current.timeIntervalSince(attempt) < 60 { return }
            if state.issue == nil, let snapshot = state.snapshot, current.timeIntervalSince(snapshot.fetchedAt) < olderThan,
               !snapshot.metrics.contains(where: { $0.hasExpired(at: current) }) { return }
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
                if case .rateLimited(let date) = issue { completed.retryAt = date }
            }
            guard let self, self.generations[provider] == generation, !Task.isCancelled else { return }
            completed.isRefreshing = false
            self.tasks[provider] = nil
            // 一次发布查询结果，避免新额度与旧错误、刷新状态同时出现在界面。
            self.states[provider] = completed
            if completed.issue == nil, let snapshot = completed.snapshot { self.onSnapshot?(snapshot) }
        }
    }
    public func cancelAll() {
        for provider in Provider.allCases {
            tasks.removeValue(forKey: provider)?.cancel()
            generations[provider] = UUID()
            states[provider]?.isRefreshing = false
        }
    }
    public func showDemo(_ snapshots: [Snapshot]) {
        cancelAll(); connections.removeAll()
        for snapshot in snapshots {
            var state = ProviderState(); state.snapshot = snapshot; state.configured = true
            states[snapshot.provider] = state
        }
    }
}
