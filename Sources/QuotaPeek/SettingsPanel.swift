import SwiftUI
import AppKit
import QuotaPeekCore

enum SettingsPage: Hashable, CaseIterable, Identifiable {
    case general, provider(Provider), alerts
    static var allCases: [SettingsPage] { [.general] + Provider.allCases.map(Self.provider) + [.alerts] }
    var rawValue: String {
        switch self {
        case .general: return "general"
        case .provider(let provider): return provider.rawValue
        case .alerts: return "alerts"
        }
    }
    var id: String { rawValue }
    var provider: Provider? {
        if case .provider(let provider) = self { return provider }
        return nil
    }
    var title: String {
        provider?.title ?? L10n.text(self == .general ? "通用" : "提醒")
    }
}

struct SettingsPanel: View {
    @ObservedObject var model: AppModel
    private let fixedInitialPage: Bool
    @State private var selectedPage: SettingsPage
    @State private var codexPath: String
    @State private var codexEnabled: Bool
    @State private var miniMaxKey = ""
    @State private var deepSeekKey = ""
    @State private var region: MiniMaxRegion
    @State private var miniMaxNote: String
    @State private var deepSeekNote: String
    @State private var antigravityPath: String
    @State private var antigravityEnabled: Bool
    @State private var detectedCodexPath: String? = nil
    @State private var codexProbeCompleted = false
    @State private var codexProbeNonce = 0
    @State private var detectedAntigravityPath: String? = nil
    @State private var antigravityProbeCompleted = false
    @State private var antigravityProbeNonce = 0
    struct ParsedThreshold: Equatable {
        let value: Double
        let wasClamped: Bool
    }
    private enum ThresholdField: Hashable { case cny, usd }
    private static var invalidThresholdNotice: String { L10n.text("请输入 0 至 1,000,000 之间的有效数字") }
    private static var clampedThresholdNotice: String { L10n.text("提醒阈值已自动调整至有效范围（0–1,000,000）") }
    @FocusState private var focusedThreshold: ThresholdField?
    @State private var preserveClampedNotice = false
    @State private var rateLimitWakeDate: Date?
    @State private var cnyThresholdText = ""
    @State private var usdThresholdText = ""

    static func formatThreshold(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let clamped = max(0, min(1_000_000, value))
        if clamped == 0 { return "0" }
        if clamped.rounded() == clamped {
            return String(Int(clamped))
        }
        guard let decimal = Decimal(string: String(clamped), locale: Locale(identifier: "en_US_POSIX")) else {
            return "0"
        }
        let formatted = NSDecimalNumber(decimal: decimal).description(withLocale: Locale(identifier: "en_US_POSIX"))
        return formatted.range(of: Self.thresholdPattern, options: .regularExpression) != nil ? formatted : "0"
    }

    private static let thresholdPattern = #"\A[+-]?(?:(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]*)?|\.[0-9]+)\z"#

    static func parseThreshold(_ text: String) -> ParsedThreshold? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.range(of: Self.thresholdPattern, options: .regularExpression) != nil else { return nil }
        let normalized = trimmed.replacingOccurrences(of: ",", with: "")
        guard let value = Double(normalized), value.isFinite else { return nil }
        let clamped = max(0, min(1_000_000, value))
        return ParsedThreshold(value: clamped, wasClamped: clamped != value)
    }
    init(model: AppModel, initialPage: SettingsPage? = nil) {
        self.model = model
        fixedInitialPage = initialPage != nil
        _selectedPage = State(initialValue: initialPage ?? model.settingsPage)
        _codexPath = State(initialValue: model.preferences.codexPath)
        _codexEnabled = State(initialValue: model.preferences.codexEnabled)
        _region = State(initialValue: model.preferences.miniMaxRegion)
        _miniMaxNote = State(initialValue: model.preferences.miniMaxNote)
        _deepSeekNote = State(initialValue: model.preferences.deepSeekNote)
        _antigravityPath = State(initialValue: model.preferences.antigravityPath ?? "")
        _antigravityEnabled = State(initialValue: model.preferences.antigravityEnabled ?? false)
        _cnyThresholdText = State(initialValue: Self.formatThreshold(model.preferences.cnyThreshold))
        _usdThresholdText = State(initialValue: Self.formatThreshold(model.preferences.usdThreshold))
    }
    var body: some View {
        let now: Date = { _ = model.currentDate; _ = rateLimitWakeDate; return Date() }()
        let nextExpiry = selectedPage.provider.flatMap {
            MenuPanel.nextRateLimitExpiry(in: model.coordinator.states, visible: [$0], after: now)
        }
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("QuotaPeek").font(.headline).padding(.horizontal, 10).padding(.bottom, 16)
                navigationButton(.general)
                Text(L10n.text("服务商"))
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.top, 16).padding(.bottom, 2)
                ForEach(Provider.allCases) { provider in
                    navigationButton(.provider(provider)).padding(.leading, 8)
                }
                navigationButton(.alerts).padding(.top, 16)
                Spacer()
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                    .font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 10)
            }
            .padding(14).frame(width: 180)
            .frame(maxHeight: .infinity)
            .background(Color.primary.opacity(0.035))
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text(selectedPage.title).font(.system(size: 20, weight: .semibold))
                    Spacer()
                }.padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 4)
                Form {
                    switch selectedPage {
                    case .general: generalPage
                    case .provider(let provider):
                        switch provider {
                        case .codex: codexPage
                        case .minimax: miniMaxPage
                        case .deepseek: deepSeekPage
                        case .antigravity: antigravityPage
                        }
                    case .alerts: alertsPage
                    }
                }
                .id(selectedPage)
                .formStyle(.grouped)
                .textFieldStyle(.roundedBorder)
                .scrollIndicators(.hidden)
                Divider()
                HStack {
                    Text(model.displayedNotice(at: now) ?? "")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    Spacer()
                }.padding(.horizontal, 20).frame(minHeight: 48)
            }
        }
        .environment(\.locale, L10n.locale)
        .frame(width: 720, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: selectedPage) { _, _ in
            preserveClampedNotice = false
            model.notice = nil
            syncThresholdTexts()
        }
        .onChange(of: model.settingsPage) { _, page in
            if !fixedInitialPage { selectedPage = page }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshSystemStatuses()
        }
        .onChange(of: model.preferences.quotaThreshold) { _, _ in model.persistPreferences() }
        .onChange(of: model.preferences.notificationsEnabled) { _, enabled in
            if !enabled {
                preserveClampedNotice = false
                syncThresholdTexts()
                clearThresholdNoticeIfNeeded()
            }
        }
        .onChange(of: focusedThreshold) { previous, _ in
            if let previous { normalizeThreshold(previous) }
        }
        .onChange(of: cnyThresholdText) { _, value in
            handleThresholdChange(.cny, value: value)
        }
        .onChange(of: usdThresholdText) { _, value in
            handleThresholdChange(.usd, value: value)
        }
        .onAppear {
            if !fixedInitialPage { selectedPage = model.settingsPage }
            model.refreshSystemStatuses()
        }
        .onDisappear {
            rateLimitWakeDate = nil
        }
        .task(id: nextExpiry) {
            guard let expiry = nextExpiry else { return }
            let delay = expiry.timeIntervalSinceNow + 0.05
            if delay > 0 {
                let nanoseconds = UInt64(min(delay, 3605) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled else { return }
            rateLimitWakeDate = Date()
        }
    }

    private func navigationButton(_ page: SettingsPage) -> some View {
        Button {
            selectedPage = page
            if !fixedInitialPage { model.settingsPage = page }
        } label: {
            HStack(spacing: 9) {
                if let provider = page.provider { ProviderIcon(provider: provider, size: 18) }
                else { Image(systemName: page == .general ? "slider.horizontal.3" : "bell").frame(width: 18) }
                Text(page.title).font(.system(size: 13, weight: selectedPage == page ? .semibold : .regular))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .background(selectedPage == page ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedPage == page ? [.isSelected] : [])
    }

    private var generalPage: some View {
        Section {
            Picker(L10n.text("界面语言"), selection: Binding(get: { model.language }, set: { model.setLanguage($0) })) {
                ForEach(AppLanguage.allCases) { language in
                    Text(language.title).tag(language)
                }
            }
            Text(L10n.text("语言切换立即生效，无需重启。"))
                .font(.caption2).foregroundStyle(.secondary)
            Toggle(L10n.text("开机启动"), isOn: Binding(get: { model.loginEnabled }, set: { model.setLogin($0) }))
            Text(L10n.text("每 5 分钟刷新；打开面板或唤醒时按需更新。点击额度旁的图钉可更换菜单栏指标。"))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var codexPage: some View {
        Section {
            Toggle(L10n.text("读取 Codex 订阅额度"), isOn: $codexEnabled)
            HStack {
                TextField(L10n.text("CLI 路径（留空自动查找）"), text: $codexPath).textFieldStyle(.roundedBorder)
                Button(L10n.text("选择…")) { chooseCLI($codexPath, message: L10n.text("选择 Codex 可执行文件")) }
            }
            Text(codexProbeCompleted
                 ? (detectedCodexPath.map { L10n.text("已找到：") + $0 } ?? L10n.text("未找到 Codex CLI"))
                 : " ")
                .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            issueBanner(for: .codex)
            HStack {
                Text(L10n.text("复用 Codex 当前登录，不保存 OAuth 凭据。"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("保存并刷新")) {
                    if model.saveCodex(path: codexPath, enabled: codexEnabled) {
                        codexPath = model.preferences.codexPath
                    }
                    codexProbeNonce += 1
                }
            }
        }
        .task(id: "\(codexPath)\u{0}\(codexProbeNonce)") {
            let query = codexPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if codexProbeCompleted {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
            }
            let resolved = await Task.detached(priority: .userInitiated) {
                CodexClient.locate(customPath: query)
            }.value
            guard !Task.isCancelled else { return }
            detectedCodexPath = resolved
            codexProbeCompleted = true
        }
    }

    private var miniMaxPage: some View {
        Section {
            Picker(L10n.text("订阅站点"), selection: $region) {
                ForEach(MiniMaxRegion.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            SecureField(model.savedKeys.contains(.minimax) ? L10n.text("已保存 Key · 留空保留") : L10n.text("Token Plan 订阅 Key"), text: $miniMaxKey)
            TextField(L10n.text("账号备注（可选）"), text: $miniMaxNote)
            issueBanner(for: .minimax)
            connectionActions(.minimax, key: $miniMaxKey) {
                if model.saveKey(.minimax, entered: miniMaxKey, region: region, note: miniMaxNote) { miniMaxKey = "" }
            }
            Text(L10n.text("使用订阅 Key，区别于普通按量付费 API Key。"))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var deepSeekPage: some View {
        Section {
            SecureField(model.savedKeys.contains(.deepseek) ? L10n.text("已保存 Key · 留空保留") : L10n.text("DeepSeek 官方 API Key"), text: $deepSeekKey)
            TextField(L10n.text("账号备注（可选）"), text: $deepSeekNote)
            issueBanner(for: .deepseek)
            connectionActions(.deepseek, key: $deepSeekKey) {
                if model.saveKey(.deepseek, entered: deepSeekKey, note: deepSeekNote) { deepSeekKey = "" }
            }
            Text(L10n.text("显示账户余额。Key 仅存储于本机钥匙串。"))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var alertsPage: some View {
        Section {
            Toggle(L10n.text("低额度提醒"), isOn: Binding(get: { model.preferences.notificationsEnabled }, set: { model.setNotifications($0) }))
            if model.preferences.notificationsEnabled {
                HStack {
                    Text(L10n.text("套餐剩余 ≤"))
                    Picker(L10n.text("套餐阈值"), selection: $model.preferences.quotaThreshold) {
                        ForEach([5.0, 10.0, 20.0, 30.0], id: \.self) { Text("\(Int($0))%").tag($0) }
                    }.labelsHidden().frame(width: 90)
                    Spacer()
                }
                HStack {
                    Text(L10n.text("DeepSeek 余额 ≤"))
                    Text("¥")
                    TextField(L10n.text("人民币余额"), text: $cnyThresholdText)
                        .labelsHidden()
                        .frame(width: 92)
                        .focused($focusedThreshold, equals: .cny)
                        .onSubmit { normalizeThreshold(.cny) }
                    Text(L10n.text("或 US$"))
                    TextField(L10n.text("美元余额"), text: $usdThresholdText)
                        .labelsHidden()
                        .frame(width: 92)
                        .focused($focusedThreshold, equals: .usd)
                        .onSubmit { normalizeThreshold(.usd) }
                }
            }
            if !model.notificationStatus.isEmpty {
                Text(model.notificationStatus).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
    private var antigravityPage: some View {
        Section {
            Toggle(L10n.text("读取 Antigravity 额度"), isOn: $antigravityEnabled)
            HStack {
                TextField(L10n.text("CLI 路径（留空自动查找）"), text: $antigravityPath).textFieldStyle(.roundedBorder)
                Button(L10n.text("选择…")) { chooseCLI($antigravityPath, message: L10n.text("选择 Antigravity 可执行文件")) }
            }
            Text(antigravityProbeCompleted
                 ? (detectedAntigravityPath.map { L10n.text("已找到：") + $0 }
                    ?? L10n.text("未找到 Antigravity CLI（agy），请先安装并登录"))
                 : " ")
                .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            issueBanner(for: .antigravity)
            HStack {
                Text(L10n.text("复用 Antigravity 当前登录，需安装官方 agy CLI。"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("保存并刷新")) {
                    if model.saveAntigravity(path: antigravityPath, enabled: antigravityEnabled) {
                        antigravityPath = model.preferences.antigravityPath ?? ""
                    }
                    antigravityProbeNonce += 1
                }
            }
        }
        .task(id: "\(antigravityPath)\u{0}\(antigravityProbeNonce)") {
            let query = antigravityPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if antigravityProbeCompleted {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
            }
            let resolved = await Task.detached(priority: .userInitiated) {
                AntigravityClient.locate(customPath: query)
            }.value
            guard !Task.isCancelled else { return }
            detectedAntigravityPath = resolved
            antigravityProbeCompleted = true
        }
    }

    @ViewBuilder
    private func issueBanner(for provider: Provider) -> some View {
        let now: Date = { _ = model.currentDate; _ = rateLimitWakeDate; return Date() }()
        if let message = model.coordinator.states[provider]?.issueMessage(at: now) {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func connectionActions(_ provider: Provider, key: Binding<String>, save: @escaping () -> Void) -> some View {
        HStack {
            Button(L10n.text("打开控制台")) {
                NSWorkspace.shared.open(provider.website(connection: Connection(region: region)))
            }.buttonStyle(.link)
            Spacer()
            if model.savedKeys.contains(provider)
                || model.keychainUpdateBlocked.contains(provider)
                || model.coordinator.states[provider]?.issue != nil {
                Button(L10n.text("移除"), role: .destructive) {
                    if model.removeKey(provider) { key.wrappedValue = "" }
                }
            }
            Button(L10n.text("保存并刷新"), action: save)
        }
    }
    private func syncThresholdTexts() {
        cnyThresholdText = Self.formatThreshold(model.preferences.cnyThreshold)
        usdThresholdText = Self.formatThreshold(model.preferences.usdThreshold)
    }

    private func clearThresholdNoticeIfNeeded() {
        if model.notice == Self.invalidThresholdNotice || model.notice == Self.clampedThresholdNotice {
            model.notice = nil
        }
    }

    private func handleThresholdChange(_ field: ThresholdField, value: String) {
        guard selectedPage == .alerts, model.preferences.notificationsEnabled else { return }
        if let parsed = Self.parseThreshold(value) {
            switch field {
            case .cny:
                if model.preferences.cnyThreshold != parsed.value {
                    model.preferences.cnyThreshold = parsed.value
                    model.persistPreferences()
                }
            case .usd:
                if model.preferences.usdThreshold != parsed.value {
                    model.preferences.usdThreshold = parsed.value
                    model.persistPreferences()
                }
            }
        }
        updateThresholdNotice()
    }

    private func updateThresholdNotice() {
        let cny = Self.parseThreshold(cnyThresholdText)
        let usd = Self.parseThreshold(usdThresholdText)
        guard let cny, let usd else {
            preserveClampedNotice = false
            model.notice = Self.invalidThresholdNotice
            return
        }
        if cny.wasClamped || usd.wasClamped {
            preserveClampedNotice = false
            model.notice = Self.clampedThresholdNotice
            return
        }
        if preserveClampedNotice {
            preserveClampedNotice = false
            return
        }
        clearThresholdNoticeIfNeeded()
    }

    private func normalizeThreshold(_ field: ThresholdField) {
        let currentText: String
        let savedValue: Double
        switch field {
        case .cny:
            currentText = cnyThresholdText
            savedValue = model.preferences.cnyThreshold
        case .usd:
            currentText = usdThresholdText
            savedValue = model.preferences.usdThreshold
        }
        let formatted = Self.formatThreshold(savedValue)
        guard currentText != formatted else { return }
        preserveClampedNotice = (Self.parseThreshold(currentText)?.wasClamped == true)
        switch field {
        case .cny: cnyThresholdText = formatted
        case .usd: usdThresholdText = formatted
        }
    }

    private func chooseCLI(_ target: Binding<String>, message: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.message = message
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK, let path = panel.url?.path { target.wrappedValue = path }
        }
        if let host = NSApp.keyWindow {
            panel.beginSheetModal(for: host, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }
}
