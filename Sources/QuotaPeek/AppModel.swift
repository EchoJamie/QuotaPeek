import SwiftUI
import AppKit
import Combine
import Darwin
import UserNotifications
import ServiceManagement
import QuotaPeekCore

extension ProviderState {
    func retryTimeLabel(at now: Date) -> String? {
        guard let retryAt else { return nil }
        let timeStyle: Date.FormatStyle.TimeStyle = retryAt.timeIntervalSince(now) < 120 ? .standard : .shortened
        return retryAt.formatted(Date.FormatStyle(date: .omitted, time: timeStyle, locale: L10n.locale))
    }

    func issueMessage(at now: Date) -> String? {
        guard let issue else { return nil }
        if isRateLimited(at: now), let time = retryTimeLabel(at: now) {
            return L10n.text("请求过于频繁，%1$@ 后可重试", time)
        }
        return issue.errorDescription ?? L10n.text("读取失败")
    }
}

@MainActor final class AppModel: ObservableObject {
    let coordinator = RefreshCoordinator()
    @Published var preferences: Preferences
    @Published private(set) var language: AppLanguage
    @Published var notice: String?
    @Published var notificationStatus = ""
    @Published var savedKeys = Set<Provider>()
    @Published var keychainUpdateBlocked = Set<Provider>()
    @Published var loginEnabled = false
    @Published var currentDate = Date()
    @Published var settingsPage: SettingsPage = .general
    let isDemo: Bool
    private let persistsState: Bool
    static var supportsUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }
    static func decimalThreshold(_ value: Double) -> Decimal {
        guard value.isFinite else { return 0 }
        return Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")) ?? Decimal(value)
    }
    private struct InFlightAlertKey: Hashable {
        let generation: UUID?
        let key: String
    }
    private var ledger: AlertLedger
    private(set) var ledgerGenerations: [Provider: UUID] = [:]
    static func shouldResetLedger(previousIdentity: String?, nextIdentity: String?) -> Bool {
        guard let nextIdentity else { return true }
        return previousIdentity != nextIdentity
    }
    static func savedNotice(for provider: Provider, state: ProviderState?, defaultSaved: String, at now: Date = Date()) -> String {
        if let state, !state.isRefreshing, state.isRateLimited(at: now), let time = state.retryTimeLabel(at: now) {
            return L10n.text("%1$@ 配置已保存；请求过于频繁，%2$@ 后可重试", String(provider.title), time)
        }
        return defaultSaved
    }
    func savedNotice(for provider: Provider, defaultSaved: String, at now: Date = Date()) -> String {
        Self.savedNotice(for: provider, state: coordinator.states[provider], defaultSaved: defaultSaved, at: now)
    }
    private struct PendingRateLimitNotice {
        let provider: Provider
        let defaultSaved: String
        let originalNotice: String
        let retryAt: Date
    }
    static func resolvedNotice(
        currentNotice: String?,
        provider: Provider,
        defaultSaved: String,
        originalNotice: String,
        retryAt: Date,
        state: ProviderState?,
        at now: Date = Date()
    ) -> String? {
        guard let currentNotice else { return nil }
        guard currentNotice == originalNotice else { return currentNotice }
        guard let state,
              state.retryAt == retryAt,
              !state.isRefreshing,
              state.isRateLimited(at: now) else {
            return defaultSaved
        }
        return savedNotice(for: provider, state: state, defaultSaved: defaultSaved, at: now)
    }
    func displayedNotice(at now: Date = Date()) -> String? {
        guard let pending = pendingRateLimitNotice else { return notice }
        return Self.resolvedNotice(
            currentNotice: notice,
            provider: pending.provider,
            defaultSaved: pending.defaultSaved,
            originalNotice: pending.originalNotice,
            retryAt: pending.retryAt,
            state: coordinator.states[pending.provider],
            at: now
        )
    }
    func updateSavedNotice(for provider: Provider, defaultSaved: String, at now: Date = Date()) {
        if coordinator.states[provider]?.isRefreshing == true {
            pendingLoadingNoticeProvider = provider
            pendingRateLimitNotice = nil
            notice = L10n.text("%1$@ 配置已保存，正在读取额度", String(provider.title))
        } else {
            pendingLoadingNoticeProvider = nil
            let message = savedNotice(for: provider, defaultSaved: defaultSaved, at: now)
            notice = message
            if message != defaultSaved, let retryAt = coordinator.states[provider]?.retryAt {
                pendingRateLimitNotice = PendingRateLimitNotice(
                    provider: provider,
                    defaultSaved: defaultSaved,
                    originalNotice: message,
                    retryAt: retryAt
                )
            } else {
                pendingRateLimitNotice = nil
            }
        }
    }
    private var inFlightAlertKeys = Set<InFlightAlertKey>()
    private var pendingLoadingNoticeProvider: Provider?
    private var pendingRateLimitNotice: PendingRateLimitNotice?
    private var observation: AnyCancellable?
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var wakeRefreshTask: Task<Void, Never>?
    private let settingsWindow = ManagedWindow()
    private let previewWindow = ManagedWindow()
    private var lastPeriodicRefresh = Date.distantPast
    private var lastTickDate = Date()
    private var wakeGraceUntil: Date?

    init(startupActions: Bool = true, loadPersistedState: Bool = true) {
        isDemo = CommandLine.arguments.contains("--demo")
        persistsState = !isDemo && loadPersistedState
        language = persistsState ? AppLanguage.load() : .system
        preferences = persistsState ? Preferences.load() : Preferences()
        ledger = persistsState ? (UserDefaults.standard.data(forKey: "alertLedger").flatMap { try? JSONDecoder().decode(AlertLedger.self, from: $0) } ?? AlertLedger()) : AlertLedger()
        L10n.setLanguage(language)
        observation = coordinator.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        coordinator.onSnapshot = { [weak self] snapshot in self?.checkAlerts(snapshot) }
        coordinator.onRefreshCompleted = { [weak self] provider, _ in
            guard let self, self.pendingLoadingNoticeProvider == provider else { return }
            self.pendingLoadingNoticeProvider = nil
            if self.notice == L10n.text("%1$@ 配置已保存，正在读取额度", String(provider.title)) {
                self.notice = nil
            }
        }
        loginEnabled = persistsState ? (SMAppService.mainApp.status == .enabled) : false
        if isDemo { coordinator.showDemo(Self.demoSnapshots()) }
        else if loadPersistedState {
            for provider in Provider.allCases {
                switch provider.authentication {
                case .localCLI: coordinator.configure(provider, connection: preferences.connection(for: provider))
                case .apiKey: loadKey(provider)
                }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleWakeRefresh() }
        }
        guard startupActions else { return }
        if !isDemo { lastPeriodicRefresh = Date() }
        Task { [weak self] in
            guard let self else { return }
            if self.isDemo, CommandLine.arguments.contains("--memory-check") {
                await MemoryCheck.run(model: self)
                return
            }
            if !self.isDemo {
                await self.updateNotificationStatus()
                self.coordinator.refreshAll(force: true)
            }
            if self.isDemo, let index = CommandLine.arguments.firstIndex(of: "--export-preview"),
               CommandLine.arguments.indices.contains(index + 1) {
                await self.exportPreview(to: CommandLine.arguments[index + 1])
                return
            }
            if CommandLine.arguments.contains("--preview") { self.showPreview() }
        }
    }
    func shutdown() {
        timer?.invalidate(); timer = nil
        wakeRefreshTask?.cancel(); wakeRefreshTask = nil
        coordinator.terminateActiveCLIProcesses()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        settingsWindow.close(); previewWindow.close()
    }
    deinit {
        timer?.invalidate()
        wakeRefreshTask?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }
    func pin(_ provider: Provider, metric: Metric) {
        if preferences.pinnedProvider == provider && preferences.pinnedMetric == metric.id {
            preferences.pinnedMetric = ""
        } else {
            preferences.pinnedProvider = provider; preferences.pinnedMetric = metric.id
        }
        persistPreferences()
    }
    var configuredProviders: Set<Provider> {
        Set(Provider.allCases.filter { coordinator.states[$0]?.configured == true })
    }
    var visibleProviders: Set<Provider> {
        Set(Provider.allCases.filter {
            guard let state = coordinator.states[$0] else { return false }
            return state.configured || state.issue != nil
        })
    }
    func visibleCards() -> [Provider] {
        preferences.orderedCards(configured: visibleProviders)
    }
    func setCardOrder(_ visible: [Provider]) {
        preferences.setCardOrder(visible: visible, configured: visibleProviders)
        persistPreferences()
    }
    func moveCard(_ provider: Provider, offset: Int) {
        var cards = visibleCards()
        guard let index = cards.firstIndex(of: provider), cards.indices.contains(index + offset) else { return }
        cards.swapAt(index, index + offset)
        setCardOrder(cards)
    }
    func menuValue(at date: Date) -> String {
        guard !preferences.pinnedMetric.isEmpty else { return "" }
        let provider = preferences.pinnedProvider
        guard let state = coordinator.states[provider], state.configured else { return "—" }
        guard let snapshot = state.snapshot else { return state.isRefreshing ? "…" : "—" }
        guard let metric = snapshot.metrics.first(where: { $0.id == preferences.pinnedMetric }),
              !state.isStale(at: date), !metric.hasExpired(at: date) else { return "—" }
        return metric.compactValue
    }
    func menuTitle(at date: Date) -> String {
        guard !preferences.pinnedMetric.isEmpty else { return "QuotaPeek" }
        let provider = preferences.pinnedProvider
        guard let state = coordinator.states[provider] else { return L10n.text("QuotaPeek") }
        if !state.configured {
            return provider.title + (state.issue != nil ? L10n.text(" 待更新") : L10n.text(" 需配置"))
        }
        guard let snapshot = state.snapshot else { return provider.title + (state.isRefreshing ? L10n.text(" 读取中") : L10n.text(" 待更新")) }
        guard let metric = snapshot.metrics.first(where: { $0.id == preferences.pinnedMetric }) else { return provider.title + L10n.text(" 待更新") }
        if state.isStale(at: date) || metric.hasExpired(at: date) { return provider.title + L10n.text(" 待更新") }
        if metric.balance?.isAvailable == false { return provider.title + L10n.text(" 余额不可用") }
        return provider.title + " " + metric.displayValue
    }
    func refresh() {
        guard !isDemo else { return }
        retryUnavailableKeys(interactive: true)
        coordinator.refreshAll(force: true)
    }
    func refreshIfNeeded() {
        guard !isDemo else { return }
        retryUnavailableKeys(interactive: false)
        coordinator.refreshAll(olderThan: 60)
    }
    func retryConfiguration(_ provider: Provider) {
        guard !isDemo, provider.authentication == .apiKey else { return }
        loadKey(provider, interactive: true)
        if coordinator.states[provider]?.configured == true {
            coordinator.refresh(provider, force: true)
        }
    }
    private func retryUnavailableKeys(interactive: Bool = false) {
        for provider in Provider.allCases where provider.authentication == .apiKey {
            if let state = coordinator.states[provider], !state.configured, state.issue != nil {
                loadKey(provider, interactive: interactive)
            }
        }
    }
    private func clearPinIfNeeded(for provider: Provider) {
        guard preferences.pinnedProvider == provider, !preferences.pinnedMetric.isEmpty else { return }
        preferences.pinnedMetric = ""
    }
    private func scheduleWakeRefresh() {
        guard !isDemo else { return }
        let now = Date()
        currentDate = now
        lastTickDate = now
        wakeGraceUntil = now.addingTimeInterval(10)
        wakeRefreshTask?.cancel()
        wakeRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.wakeGraceUntil = nil
            let refreshTime = Date()
            self.lastPeriodicRefresh = refreshTime
            self.lastTickDate = refreshTime
            self.refreshIfNeeded()
        }
    }
    private func tick() {
        let now = Date()
        currentDate = now
        guard !isDemo else { return }
        if now.timeIntervalSince(lastTickDate) > 90 {
            lastTickDate = now
            scheduleWakeRefresh()
            return
        }
        lastTickDate = now
        if let wakeGraceUntil, now < wakeGraceUntil { return }
        let periodicElapsed = now.timeIntervalSince(lastPeriodicRefresh)
        if periodicElapsed < 0 || periodicElapsed >= 300 {
            lastPeriodicRefresh = now
            retryUnavailableKeys()
            coordinator.refreshAll(olderThan: 240)
        } else {
            for provider in Provider.allCases {
                if let state = coordinator.states[provider], state.issue != .authentication,
                   state.snapshot?.metrics.contains(where: { $0.hasExpired(at: now) }) == true {
                    coordinator.refresh(provider, olderThan: 60)
                }
            }
        }
    }
    func setLanguage(_ language: AppLanguage) {
        guard self.language != language else { return }
        L10n.setLanguage(language)
        self.language = language
        if persistsState { language.save() }
        pendingLoadingNoticeProvider = nil
        pendingRateLimitNotice = nil
        notice = nil
        settingsWindow.window?.title = L10n.text("QuotaPeek 设置")
        previewWindow.window?.title = L10n.text("QuotaPeek · 预览")
        AppDelegate.installMainMenu()
        if !isDemo { Task { await updateNotificationStatus() } }
    }
    func persistPreferences() { if persistsState { preferences.save() } }
    @discardableResult func saveCodex(path: String, enabled: Bool) -> Bool {
        guard !isDemo else { notice = L10n.text("演示模式不会修改连接"); return false }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedPath: String
        if enabled {
            if !trimmed.isEmpty {
                guard let resolved = CodexClient.locate(customPath: trimmed) else {
                    notice = L10n.text("该路径不是可执行的 Codex CLI"); return false
                }
                savedPath = resolved
            } else {
                guard CodexClient.locate() != nil else {
                    notice = L10n.text("未找到 Codex，请在设置中指定 CLI 路径"); return false
                }
                savedPath = ""
            }
        } else {
            savedPath = trimmed
        }
        let previousIdentity = coordinator.connectionIdentity(for: .codex)
        let nextConnection = enabled ? Connection(cliPath: savedPath) : nil
        preferences.codexPath = savedPath; preferences.codexEnabled = enabled
        if !enabled { clearPinIfNeeded(for: .codex) }
        persistPreferences()
        if Self.shouldResetLedger(previousIdentity: previousIdentity, nextIdentity: nextConnection?.identity) {
            clearLedger(for: .codex)
        }
        coordinator.configure(.codex, connection: nextConnection)
        coordinator.refresh(.codex, force: true)
        updateSavedNotice(for: .codex, defaultSaved: L10n.text("Codex 配置已保存"))
        return true
    }
    @discardableResult func saveAntigravity(path: String, enabled: Bool) -> Bool {
        guard !isDemo else { notice = L10n.text("演示模式不会修改连接"); return false }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedPath: String
        if enabled {
            if !trimmed.isEmpty {
                guard let resolved = AntigravityClient.locate(customPath: trimmed) else {
                    notice = L10n.text("该路径不是可执行的 Antigravity CLI"); return false
                }
                savedPath = resolved
            } else {
                guard AntigravityClient.locate() != nil else {
                    notice = L10n.text("未找到 Antigravity CLI（agy），请先安装并登录"); return false
                }
                savedPath = ""
            }
        } else {
            savedPath = trimmed
        }
        let previousIdentity = coordinator.connectionIdentity(for: .antigravity)
        let nextConnection = enabled ? Connection(cliPath: savedPath) : nil
        preferences.antigravityEnabled = enabled; preferences.antigravityPath = savedPath
        if !enabled { clearPinIfNeeded(for: .antigravity) }
        persistPreferences()
        if Self.shouldResetLedger(previousIdentity: previousIdentity, nextIdentity: nextConnection?.identity) {
            clearLedger(for: .antigravity)
        }
        coordinator.configure(.antigravity, connection: nextConnection)
        coordinator.refresh(.antigravity, force: true)
        updateSavedNotice(for: .antigravity, defaultSaved: L10n.text("Antigravity 配置已保存"))
        return true
    }
    @discardableResult func saveKey(_ provider: Provider, entered: String, region: MiniMaxRegion = .china, note: String) -> Bool {
        guard !isDemo else { notice = L10n.text("演示模式不会保存 Key"); return false }
        guard provider.authentication == .apiKey else { return false }
        do {
            let previousIdentity = coordinator.connectionIdentity(for: provider)
            let value = entered.trimmingCharacters(in: .whitespacesAndNewlines)
            let key: String
            if value.isEmpty {
                let existing = try Keychain.read(provider, interactive: true) ?? ""
                if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    savedKeys.remove(provider)
                    keychainUpdateBlocked.remove(provider)
                    clearPinIfNeeded(for: provider); persistPreferences()
                    coordinator.configure(provider, connection: nil)
                    clearLedger(for: provider)
                    key = ""
                } else {
                    key = existing
                }
            } else {
                key = value
            }
            try provider.validateAPIKey(key)
            var updatedPreferences = preferences
            try updatedPreferences.updateAPIConnection(provider, region: region, note: note)
            if !value.isEmpty {
                try Keychain.save(key, for: provider)
            }
            preferences = updatedPreferences
            let nextConnection = preferences.connection(for: provider, key: key)
            savedKeys.insert(provider); keychainUpdateBlocked.remove(provider); persistPreferences()
            if Self.shouldResetLedger(previousIdentity: previousIdentity, nextIdentity: nextConnection?.identity) {
                clearLedger(for: provider)
            }
            coordinator.configure(provider, connection: nextConnection)
            coordinator.refresh(provider, force: true)
            updateSavedNotice(for: provider, defaultSaved: L10n.text("%1$@ 配置已保存", String(provider.title)))
            return true
        } catch Keychain.SaveError.existingItemUpdateDenied(let usageError) {
            keychainUpdateBlocked.insert(provider)
            pendingLoadingNoticeProvider = nil
            notice = usageError.errorDescription ?? L10n.text("无法覆盖钥匙串中已有的 Key，请检查钥匙串权限或先移除原有 Key 后再保存")
            return false
        } catch {
            pendingLoadingNoticeProvider = nil
            notice = (error as? UsageError)?.errorDescription ?? L10n.text("保存失败，请检查钥匙串")
            return false
        }
    }
    @discardableResult func removeKey(_ provider: Provider) -> Bool {
        guard !isDemo, provider.authentication == .apiKey else { return false }
        do {
            try Keychain.remove(provider); savedKeys.remove(provider); keychainUpdateBlocked.remove(provider)
            clearPinIfNeeded(for: provider); persistPreferences()
            coordinator.configure(provider, connection: nil); clearLedger(for: provider)
            pendingLoadingNoticeProvider = nil
            notice = L10n.text("%1$@ 的 Key 和显示数据已移除", String(provider.title))
            return true
        } catch {
            notice = (error as? UsageError)?.errorDescription ?? L10n.text("移除失败")
            return false
        }
    }
    func applyLoadedKey(_ rawKey: String?, for provider: Provider) {
        keychainUpdateBlocked.remove(provider)
        let key = rawKey.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if let key {
            savedKeys.insert(provider)
            coordinator.configure(provider, connection: preferences.connection(for: provider, key: key))
        } else {
            savedKeys.remove(provider)
            if preferences.pinnedProvider == provider && !preferences.pinnedMetric.isEmpty {
                clearPinIfNeeded(for: provider)
                persistPreferences()
            }
            coordinator.configure(provider, connection: nil)
        }
    }
    private func loadKey(_ provider: Provider, interactive: Bool = false) {
        do {
            applyLoadedKey(try Keychain.read(provider, interactive: interactive), for: provider)
        } catch { coordinator.setConfigurationIssue(provider, issue: error as? UsageError ?? .authentication) }
    }
    func setNotifications(_ enabled: Bool) {
        preferences.notificationsEnabled = enabled; persistPreferences()
        guard enabled, !isDemo else { return }
        guard Self.supportsUserNotifications else {
            notificationStatus = L10n.text("通知不可用，可继续在菜单栏查看额度")
            return
        }
        Task {
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                await updateNotificationStatus()
                if allowed {
                    for provider in Provider.allCases {
                        if let state = coordinator.states[provider], !state.isStale(at: Date()), let snapshot = state.snapshot { checkAlerts(snapshot) }
                    }
                }
            } catch { notificationStatus = L10n.text("通知不可用，可继续在菜单栏查看额度") }
        }
    }
    func updateNotificationStatus() async {
        guard Self.supportsUserNotifications else {
            notificationStatus = L10n.text("通知不可用，可继续在菜单栏查看额度")
            return
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: notificationStatus = L10n.text("系统通知已允许")
        case .denied: notificationStatus = L10n.text("系统通知已关闭，可在系统设置中允许")
        default: notificationStatus = L10n.text("开启后申请系统通知权限")
        }
    }
    func refreshSystemStatuses() {
        guard !isDemo else { return }
        loginEnabled = SMAppService.mainApp.status == .enabled
        if loginEnabled && notice == L10n.text("请在系统设置的登录项中允许 QuotaPeek") {
            notice = nil
        }
        Task { await updateNotificationStatus() }
    }
    private func clearLedger(for provider: Provider) {
        ledger.clear(provider)
        ledgerGenerations[provider] = UUID()
        persistLedger()
    }
    private func checkAlerts(_ snapshot: Snapshot) {
        guard preferences.notificationsEnabled, !isDemo, Self.supportsUserNotifications else { return }
        let provider = snapshot.provider
        let generation = ledgerGenerations[provider]
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional,
                  preferences.notificationsEnabled,
                  ledgerGenerations[provider] == generation,
                  coordinator.states[provider]?.snapshot == snapshot else { return }
            let now = Date()
            let quotaThreshold = preferences.quotaThreshold
            let balanceThresholds = [
                "CNY": Self.decimalThreshold(preferences.cnyThreshold),
                "USD": Self.decimalThreshold(preferences.usdThreshold)
            ]
            let candidates = ledger.prepareAlerts(snapshot, quotaThreshold: quotaThreshold, balanceThresholds: balanceThresholds, now: now)
            persistLedger()
            let pending = candidates.filter {
                inFlightAlertKeys.insert(InFlightAlertKey(generation: generation, key: $0.key)).inserted
            }
            guard !pending.isEmpty else { return }
            do {
                defer {
                    for candidate in pending {
                        inFlightAlertKeys.remove(InFlightAlertKey(generation: generation, key: candidate.key))
                    }
                }
                for candidate in pending {
                    guard preferences.notificationsEnabled,
                          ledgerGenerations[provider] == generation,
                          coordinator.states[provider]?.snapshot == snapshot else { break }
                    let content = UNMutableNotificationContent()
                    content.title = provider.title + L10n.text(" 额度提醒")
                    content.body = candidate.metric.title + " · " + candidate.metric.displayValue
                    content.sound = .default
                    do {
                        try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                        guard ledgerGenerations[provider] == generation else { break }
                        ledger.recordDelivered(candidate, in: snapshot, quotaThreshold: quotaThreshold, balanceThresholds: balanceThresholds, now: now)
                        persistLedger()
                    } catch {
                        continue
                    }
                }
            }
            if ledgerGenerations[provider] == generation,
               preferences.notificationsEnabled,
               let latest = coordinator.states[provider]?.snapshot,
               latest != snapshot {
                checkAlerts(latest)
            }
        }
    }
    private func persistLedger() {
        guard persistsState, let data = try? JSONEncoder().encode(ledger) else { return }
        UserDefaults.standard.set(data, forKey: "alertLedger")
    }
    func setLogin(_ enabled: Bool) {
        guard !isDemo else { return }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            let status = SMAppService.mainApp.status
            loginEnabled = persistsState ? (status == .enabled) : false
            notice = status == .requiresApproval ? L10n.text("请在系统设置的登录项中允许 QuotaPeek") : nil
        } catch { notice = L10n.text("无法修改开机启动，请将应用放入应用程序目录后重试") }
    }
    func openSettings(page: SettingsPage? = nil) {
        if let page {
            settingsPage = page
            pendingLoadingNoticeProvider = nil
            notice = nil
        } else if settingsWindow.window == nil {
            settingsPage = .general
            pendingLoadingNoticeProvider = nil
            notice = nil
        }
        refreshSystemStatuses()
        settingsWindow.show(title: L10n.text("QuotaPeek 设置"), size: NSSize(width: 720, height: 520)) {
            SettingsPanel(model: self)
        }
    }
    private func showPreview() {
        previewWindow.show(title: L10n.text("QuotaPeek · 预览")) { MenuPanel(model: self) }
    }
    private func exportPreview(to path: String) async {
        var succeeded = false
        var stage = "init"
        do {
            stage = "icons"
            guard ProviderIcon.hasAllResources else { throw UsageError.invalidData }
            stage = "folder"
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
              let pages = [("menu", AnyView(MenuPanel(model: self))), ("settings", AnyView(SettingsPanel(model: self)))]
                + SettingsPage.allCases.filter { $0 != .general }.map { ("settings-" + $0.rawValue, AnyView(SettingsPanel(model: self, initialPage: $0))) }
                + [("menu-empty", AnyView(MenuPanel(model: Self.emptyPreviewModel())))]
              for (kind, content) in pages {
                stage = "render \(name)/\(kind)"
                let originalNotifications = preferences.notificationsEnabled
                if kind == "settings-alerts" { preferences.notificationsEnabled = true }
                defer { preferences.notificationsEnabled = originalNotifications }
                let host = NSHostingView(rootView: content.environment(\.colorScheme, scheme))
                host.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 100_000_000)
                if kind == "menu" || kind == "menu-empty" {
                    stage = "layout \(name)/\(kind)"
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(nanoseconds: 100_000_000)
                    func scrollViews(in view: NSView) -> [NSScrollView] {
                        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
                    }
                    let scrolls = scrollViews(in: host)
                    for scroll in scrolls {
                        let content = scroll.documentView?.frame.height ?? 0
                        let viewport = scroll.contentView.bounds.height
                        print("Menu layout: content=\(content), viewport=\(viewport)")
                        if kind == "menu-empty" {
                            guard content <= viewport + 1 else { throw UsageError.invalidData }
                        } else {
                            guard viewport > 0 && (content <= viewport + 1 || viewport >= 500) else { throw UsageError.invalidData }
                        }
                    }
                    guard !scrolls.isEmpty else { throw UsageError.invalidData }
                    print("Menu fits: passed")
                }
                stage = "bitmap \(name)/\(kind)"
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                    throw UsageError.unavailable(LocalizedText("预览导出失败"))
                }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { throw UsageError.invalidData }
                try png.write(to: folder.appendingPathComponent("\(kind)-preview-\(name).png"))
                if kind == "settings", name == "light", CommandLine.arguments.contains("--verify-language-switch") {
                    stage = "language-switch"
                    let previous = language
                    let snapshots = coordinator.states.mapValues(\.snapshot)
                    let savedPreferences = UserDefaults.standard.data(forKey: "preferences")
                    let savedLanguage = UserDefaults.standard.string(forKey: "appLanguage")
                    defer { setLanguage(previous) }
                    for choice in [AppLanguage.english, .simplifiedChinese, .traditionalChinese, .system] {
                        setLanguage(choice)
                        try await Task.sleep(nanoseconds: 150_000_000)
                        host.layoutSubtreeIfNeeded()
                        guard language == choice, coordinator.states.mapValues(\.snapshot) == snapshots,
                              UserDefaults.standard.data(forKey: "preferences") == savedPreferences,
                              UserDefaults.standard.string(forKey: "appLanguage") == savedLanguage,
                              let switched = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw UsageError.invalidData }
                        host.cacheDisplay(in: host.bounds, to: switched)
                        guard let png = switched.representation(using: .png, properties: [:]) else { throw UsageError.invalidData }
                        try png.write(to: folder.appendingPathComponent("settings-switched-\(choice.rawValue).png"))
                    }
                    print("Language switching: passed")
                }
                window.contentView = nil
              }
            }
            print(L10n.text("已导出应用自身视图的演示预览（并非桌面截图）"))
            print("Preview localization: " + L10n.text("设置"))
            stage = "status-bar-unpin"
            let buttons = Self.statusButtons(inWindows: NSApp.windows)
            guard let button = buttons.first else { throw UsageError.invalidData }
            let originalPreferences = preferences
            defer { preferences = originalPreferences }
            guard let selected = coordinator.states[preferences.pinnedProvider]?.snapshot?.metrics.first(where: { $0.id == preferences.pinnedMetric }) else { throw UsageError.invalidData }
            let numberWidth = button.bounds.width
            pin(preferences.pinnedProvider, metric: selected)
            try await Task.sleep(nanoseconds: 200_000_000)
            button.layoutSubtreeIfNeeded()
            guard preferences.pinnedMetric.isEmpty, menuValue(at: currentDate).isEmpty,
                  menuTitle(at: currentDate) == "QuotaPeek", button.bounds.width < numberWidth,
                  let unpinned = button.bitmapImageRepForCachingDisplay(in: button.bounds) else { throw UsageError.invalidData }
            button.cacheDisplay(in: button.bounds, to: unpinned)
            guard let unpinnedPNG = unpinned.representation(using: .png, properties: [:]) else { throw UsageError.invalidData }
            try unpinnedPNG.write(to: folder.appendingPathComponent("status-bar-unpinned.png"))
            let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences))
            guard restored.pinnedMetric.isEmpty else { throw UsageError.invalidData }
            print("Status bar unpin: passed")
            for (provider, expected) in [(Provider.codex, "42%"), (.minimax, "75%"), (.deepseek, "¥128.50"), (.antigravity, "100%")] {
                stage = "status-bar-\(provider.rawValue)"
                guard let metric = coordinator.states[provider]?.snapshot?.metrics.first else { throw UsageError.invalidData }
                pin(provider, metric: metric)
                try await Task.sleep(nanoseconds: 200_000_000)
                button.layoutSubtreeIfNeeded()
                let expectedValue = provider == .deepseek ? metric.balance!.formatted() : expected
                guard menuValue(at: currentDate) == expectedValue, button.bounds.width > 40,
                      let bitmap = button.bitmapImageRepForCachingDisplay(in: button.bounds) else { throw UsageError.invalidData }
                button.cacheDisplay(in: button.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { throw UsageError.invalidData }
                try png.write(to: folder.appendingPathComponent("status-bar-\(provider.rawValue).png"))
            }
            print("Status bar values: passed")
            succeeded = true
        } catch { print("\(L10n.text("预览导出失败")) [\(stage)]: \(error)") }
        shutdown()
        if succeeded { NSApp.terminate(nil) } else { Darwin.exit(1) }
    }
    /// 空状态预览用的模型：全部未配置，渲染引导卡。
    static func emptyPreviewModel() -> AppModel {
        let model = AppModel(startupActions: false, loadPersistedState: false)
        for provider in Provider.allCases {
            // 先配置占位连接再清除，绕过 configure 对「已未配置」的幂等保护，确保状态重置。
            model.coordinator.configure(provider, connection: Connection())
            model.coordinator.configure(provider, connection: nil)
        }
        return model
    }
    static func statusButtons(inWindows windows: [NSWindow]) -> [NSStatusBarButton] {
        func scan(_ view: NSView) -> [NSStatusBarButton] {
            (view as? NSStatusBarButton).map { [$0] } ?? view.subviews.flatMap { scan($0) }
        }
        return windows.compactMap(\.contentView).flatMap { scan($0) }
    }

    static func demoSnapshots() -> [Snapshot] {
        let now = Date()
        return [
            Snapshot(provider: .codex, accountID: "demo", localizedAccountLabel: LocalizedText("个人订阅 · Plus"), metrics: [
                Metric(id: "codex/primary", localizedTitle: LocalizedText("5小时额度"), remainingPercent: 42, resetsAt: now.addingTimeInterval(7200)),
                Metric(id: "codex/secondary", localizedTitle: LocalizedText("本周额度"), remainingPercent: 68, resetsAt: now.addingTimeInterval(270000))]),
            Snapshot(provider: .minimax, accountID: "demo", localizedAccountLabel: LocalizedText("国内站 · Token Plan"), metrics: [
                Metric(id: "general/interval", localizedTitle: LocalizedText("5小时额度"), remainingPercent: 75, resetsAt: now.addingTimeInterval(3600)),
                Metric(id: "general/weekly", localizedTitle: LocalizedText("本周额度"), remainingPercent: 83, resetsAt: now.addingTimeInterval(360000))]),
            Snapshot(provider: .deepseek, accountID: "demo", localizedAccountLabel: LocalizedText("API 账户余额"), metrics: [
                Metric(id: "CNY", localizedTitle: LocalizedText("人民币余额"), balance: Balance(currency: "CNY", total: Decimal(string: "128.50")!,
                    granted: Decimal(string: "8.50")!, toppedUp: 120, isAvailable: true))]),
            Snapshot(provider: .antigravity, accountID: "demo", localizedAccountLabel: LocalizedText("Google AI 订阅"), metrics: [
                Metric(id: "antigravity/gemini-5h", localizedTitle: LocalizedText("5小时额度"), remainingPercent: 100, resetsAt: now.addingTimeInterval(7200)),
                Metric(id: "antigravity/gemini-weekly", localizedTitle: LocalizedText("本周额度"), remainingPercent: 62, resetsAt: now.addingTimeInterval(345600)),
                Metric(id: "antigravity/3p-weekly", localizedTitle: LocalizedText("本周额度").decorated(prefix: "Claude / GPT · "), remainingPercent: 88, resetsAt: now.addingTimeInterval(417600))])
        ]
    }
}
