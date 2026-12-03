import SwiftUI
import AppKit
import Combine
import UserNotifications
import ServiceManagement
import QuotaPeekCore

@MainActor final class AppModel: ObservableObject {
    let coordinator = RefreshCoordinator()
    @Published var preferences: Preferences
    @Published private(set) var language: AppLanguage
    @Published var notice: String?
    @Published var notificationStatus = ""
    @Published var savedKeys = Set<Provider>()
    @Published var loginEnabled = false
    @Published var currentDate = Date()
    let isDemo: Bool
    private var ledger: AlertLedger
    private var observation: AnyCancellable?
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private let settingsWindow = ManagedWindow()
    private let previewWindow = ManagedWindow()
    private var lastPeriodicRefresh = Date.distantPast

    init(startupActions: Bool = true) {
        isDemo = CommandLine.arguments.contains("--demo")
        language = isDemo ? .system : AppLanguage.load()
        preferences = isDemo ? Preferences() : Preferences.load()
        ledger = isDemo ? AlertLedger() : (UserDefaults.standard.data(forKey: "alertLedger").flatMap { try? JSONDecoder().decode(AlertLedger.self, from: $0) } ?? AlertLedger())
        L10n.setLanguage(language)
        observation = coordinator.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        coordinator.onSnapshot = { [weak self] snapshot in self?.checkAlerts(snapshot) }
        loginEnabled = SMAppService.mainApp.status == .enabled
        if isDemo { coordinator.showDemo(Self.demoSnapshots()) }
        else {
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
            Task { @MainActor in self?.refreshIfNeeded() }
        }
        guard startupActions else { return }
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
            if self.isDemo, CommandLine.arguments.contains("--verify-reorder") {
                await self.verifyReorderInteraction()
                return
            }
            if CommandLine.arguments.contains("--preview") { self.showPreview() }
        }
    }
    func shutdown() {
        timer?.invalidate(); timer = nil
        coordinator.cancelAll()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        settingsWindow.close(); previewWindow.close()
    }
    deinit {
        timer?.invalidate()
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
    func visibleCards() -> [Provider] {
        preferences.orderedCards(configured: configuredProviders)
    }
    func setCardOrder(_ visible: [Provider]) {
        preferences.setCardOrder(visible: visible, configured: configuredProviders)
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
        if !state.configured { return provider.title + L10n.text(" 需配置") }
        guard let snapshot = state.snapshot else { return provider.title + (state.isRefreshing ? L10n.text(" 读取中") : L10n.text(" 待更新")) }
        guard let metric = snapshot.metrics.first(where: { $0.id == preferences.pinnedMetric }) else { return provider.title + L10n.text(" 待更新") }
        if state.isStale(at: date) || metric.hasExpired(at: date) { return provider.title + L10n.text(" 待更新") }
        if metric.balance?.isAvailable == false { return provider.title + L10n.text(" 余额不可用") }
        return provider.title + " " + metric.displayValue
    }
    func refresh() { if !isDemo { coordinator.refreshAll(force: true) } }
    func refreshIfNeeded() { if !isDemo { coordinator.refreshAll(olderThan: 60) } }
    private func tick() {
        currentDate = Date()
        guard !isDemo else { return }
        let now = Date()
        if now.timeIntervalSince(lastPeriodicRefresh) >= 300 {
            lastPeriodicRefresh = now; coordinator.refreshAll()
        } else {
            for provider in Provider.allCases {
                if coordinator.states[provider]?.snapshot?.metrics.contains(where: { $0.hasExpired(at: now) }) == true {
                    coordinator.refresh(provider, olderThan: 60)
                }
            }
        }
    }
    func setLanguage(_ language: AppLanguage) {
        guard self.language != language else { return }
        L10n.setLanguage(language)
        self.language = language
        if !isDemo { language.save() }
        notice = nil
        settingsWindow.window?.title = L10n.text("QuotaPeek 设置")
        previewWindow.window?.title = L10n.text("QuotaPeek · 预览")
        if !isDemo { Task { await updateNotificationStatus() } }
    }
    func persistPreferences() { if !isDemo { preferences.save() } }
    func saveCodex(path: String, enabled: Bool) {
        guard !isDemo else { notice = L10n.text("演示模式不会修改连接"); return }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if enabled && !trimmed.isEmpty && CodexClient.locate(customPath: trimmed) == nil {
            notice = L10n.text("该路径不是可执行的 Codex CLI"); return
        }
        preferences.codexPath = trimmed; preferences.codexEnabled = enabled
        persistPreferences(); ledger.clear(.codex); persistLedger()
        coordinator.configure(.codex, connection: enabled ? Connection(cliPath: trimmed) : nil)
        coordinator.refresh(.codex, force: true)
        notice = L10n.text("Codex 配置已保存")
    }
    func saveAntigravity(path: String, enabled: Bool) {
        guard !isDemo else { notice = L10n.text("演示模式不会修改连接"); return }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if enabled && AntigravityClient.locate(customPath: trimmed) == nil {
            notice = L10n.text("未找到 Antigravity CLI（agy），请先安装并登录"); return
        }
        preferences.antigravityEnabled = enabled; preferences.antigravityPath = trimmed
        persistPreferences(); ledger.clear(.antigravity); persistLedger()
        coordinator.configure(.antigravity, connection: enabled ? Connection(cliPath: trimmed) : nil)
        coordinator.refresh(.antigravity, force: true)
        notice = L10n.text("Antigravity 配置已保存")
    }
    @discardableResult func saveKey(_ provider: Provider, entered: String, region: MiniMaxRegion = .china, note: String) -> Bool {        guard !isDemo else { notice = L10n.text("演示模式不会保存 Key"); return false }
        do {
            let value = entered.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = try value.isEmpty ? (Keychain.read(provider, interactive: true) ?? "") : value
            try provider.validateAPIKey(key)
            var updatedPreferences = preferences
            try updatedPreferences.updateAPIConnection(provider, region: region, note: note)
            try Keychain.save(key, for: provider)
            preferences = updatedPreferences
            savedKeys.insert(provider); persistPreferences()
            ledger.clear(provider); persistLedger()
            coordinator.configure(provider, connection: preferences.connection(for: provider, key: key))
            coordinator.refresh(provider, force: true)
            notice = L10n.text("%1$@ 配置已保存，正在读取额度", String(provider.title))
            return true
        } catch { notice = (error as? UsageError)?.errorDescription ?? L10n.text("保存失败，请检查钥匙串"); return false }
    }
    func removeKey(_ provider: Provider) {
        guard !isDemo, provider.authentication == .apiKey else { return }
        do {
            try Keychain.remove(provider); savedKeys.remove(provider)
            coordinator.configure(provider, connection: nil); ledger.clear(provider); persistLedger()
            notice = L10n.text("%1$@ 的 Key 和显示数据已移除", String(provider.title))
        } catch { notice = (error as? UsageError)?.errorDescription ?? L10n.text("移除失败") }
    }
    private func loadKey(_ provider: Provider) {
        do {
            let key = try Keychain.read(provider)
            if key != nil { savedKeys.insert(provider) }
            coordinator.configure(provider, connection: key.flatMap { preferences.connection(for: provider, key: $0) })
        } catch { coordinator.setConfigurationIssue(provider, issue: error as? UsageError ?? .authentication) }
    }
    func setNotifications(_ enabled: Bool) {
        preferences.notificationsEnabled = enabled; persistPreferences()
        guard enabled, !isDemo else { return }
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
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: notificationStatus = L10n.text("系统通知已允许")
        case .denied: notificationStatus = L10n.text("系统通知已关闭，可在系统设置中允许")
        default: notificationStatus = L10n.text("开启后申请系统通知权限")
        }
    }
    private func checkAlerts(_ snapshot: Snapshot) {
        guard preferences.notificationsEnabled, !isDemo else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional,
                  preferences.notificationsEnabled, coordinator.states[snapshot.provider]?.snapshot == snapshot else { return }
            let alerts = ledger.evaluate(snapshot, quotaThreshold: preferences.quotaThreshold,
                balanceThresholds: ["CNY": Decimal(preferences.cnyThreshold), "USD": Decimal(preferences.usdThreshold)])
            persistLedger()
            for metric in alerts {
                let content = UNMutableNotificationContent()
                content.title = snapshot.provider.title + L10n.text(" 额度提醒")
                content.body = metric.title + " · " + metric.displayValue
                content.sound = .default
                try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            }
        }
    }
    private func persistLedger() {
        guard !isDemo, let data = try? JSONEncoder().encode(ledger) else { return }
        UserDefaults.standard.set(data, forKey: "alertLedger")
    }
    func setLogin(_ enabled: Bool) {
        guard !isDemo else { return }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            if SMAppService.mainApp.status == .requiresApproval { notice = L10n.text("请在系统设置的登录项中允许 QuotaPeek") }
        } catch { notice = L10n.text("无法修改开机启动，请将应用放入应用程序目录后重试") }
    }
    func openSettings() {
        notice = nil
        settingsWindow.show(title: L10n.text("QuotaPeek 设置"), size: NSSize(width: 720, height: 520)) {
            SettingsPanel(model: self)
        }
    }
    private func showPreview() {
        previewWindow.show(title: L10n.text("QuotaPeek · 预览")) { MenuPanel(model: self) }
    }
    private func exportPreview(to path: String) async {
        do {
            guard ProviderIcon.hasAllResources else { throw UsageError.invalidData }
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
              let pages = [("menu", AnyView(MenuPanel(model: self))), ("settings", AnyView(SettingsPanel(model: self)))]
                + SettingsPage.allCases.filter { $0 != .general }.map { ("settings-" + $0.rawValue, AnyView(SettingsPanel(model: self, initialPage: $0))) }
                + [("menu-empty", AnyView(MenuPanel(model: Self.emptyPreviewModel())))]
              for (kind, content) in pages {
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
                        guard content <= viewport + 1 else { throw UsageError.invalidData }
                    }
                    guard !scrolls.isEmpty else { throw UsageError.invalidData }
                    print("Menu fits: passed")
                }
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                    throw UsageError.unavailable(LocalizedText("预览导出失败"))
                }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { throw UsageError.invalidData }
                try png.write(to: folder.appendingPathComponent("\(kind)-preview-\(name).png"))
                if kind == "settings", name == "light", CommandLine.arguments.contains("--verify-language-switch") {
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
            for (provider, expected) in [(Provider.codex, "42%"), (.minimax, "75%"), (.deepseek, "¥128.50")] {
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
        } catch { print(L10n.text("预览导出失败")) }
        shutdown(); NSApp.terminate(nil)
    }
    /// 空状态预览用的模型：全部未配置，渲染引导卡。
    static func emptyPreviewModel() -> AppModel {
        let model = AppModel(startupActions: false)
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

    /// 真实菜单面板的排序自验：点击状态栏打开面板，注入「长按 + 拖拽 + 松开」事件序列，断言卡片顺序改变。
    /// 事件经 NSApp.postEvent 异步入队（sendEvent 会在鼠标跟踪循环内阻塞主线程），注入在后台线程执行。
    private func verifyReorderInteraction() async {
        let before = visibleCards()
        var button: NSStatusBarButton?
        for _ in 0..<20 {
            button = Self.statusButtons(inWindows: NSApp.windows).first
            if button != nil { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        do {
            guard let button, let buttonWindow = button.window else { throw UsageError.invalidData }
            fputs("selftest: button found\n", stderr)
            fputs("selftest: action=\(String(describing: button.action)) target=\(String(describing: button.target))\n", stderr)
            if let action = button.action {
                _ = NSApp.sendAction(action, to: button.target, from: button)
            } else {
                button.performClick(nil)
            }
            try await Task.sleep(nanoseconds: 900_000_000)
            let snapshot = NSApp.windows.map { "w\(Int($0.frame.width))xh\(Int($0.frame.height))v\($0.isVisible)k\($0.isKeyWindow)" }
            fputs("selftest: click injected, windows=[\(snapshot.joined(separator: ", "))]\n", stderr)
            guard let panel = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 200 && !($0.contentView is NSStatusBarButton) }) else {
                throw UsageError.invalidData
            }
            fputs("selftest: panel opened height=\(panel.frame.height)\n", stderr)
            let panelNumber = panel.windowNumber
            let width = panel.frame.width
            let height = panel.frame.height
            let startY = height - 128   // 第一张卡中部
            let endY = height - 315     // 拖过第二张卡
            func injectEvent(_ type: NSEvent.EventType, windowNumber: Int, location: NSPoint) {
                guard let event = NSEvent.mouseEvent(with: type, location: location,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
                NSApp.postEvent(event, atStart: false)
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    usleep(150_000)
                    injectEvent(.leftMouseDown, windowNumber: panelNumber, location: NSPoint(x: width / 2, y: startY))
                    usleep(120_000)   // 按下稍作停顿后开始拖动（无长按门槛）
                    let steps = 12
                    for step in 1...steps {
                        injectEvent(.leftMouseDragged, windowNumber: panelNumber,
                                    location: NSPoint(x: width / 2, y: startY + (endY - startY) * CGFloat(step) / CGFloat(steps)))
                        usleep(30_000)
                    }
                    injectEvent(.leftMouseUp, windowNumber: panelNumber, location: NSPoint(x: width / 2, y: endY))
                    continuation.resume()
                }
            }
            try await Task.sleep(nanoseconds: 600_000_000)
            fputs("selftest: drag injected\n", stderr)
            let after = visibleCards()
            guard before != after, Set(before) == Set(after), after.first != before.first else {
                print("Reorder drag: FAILED \(before) -> \(after)")
                shutdown(); NSApp.terminate(nil); return
            }
            print("Reorder drag: passed \(before) -> \(after)")
        } catch {
            print("Reorder drag: FAILED \(error)")
        }
        shutdown()
        NSApp.terminate(nil)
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
