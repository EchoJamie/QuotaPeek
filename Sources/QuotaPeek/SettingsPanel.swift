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
    @State private var selectedPage: SettingsPage
    @State private var didLoad = false
    @State private var codexPath = ""
    @State private var codexEnabled = true
    @State private var miniMaxKey = ""
    @State private var deepSeekKey = ""
    @State private var region = MiniMaxRegion.china
    @State private var miniMaxNote = ""
    @State private var deepSeekNote = ""
    @State private var antigravityPath = ""
    @State private var antigravityEnabled = false
    init(model: AppModel, initialPage: SettingsPage = .general) {
        self.model = model
        _selectedPage = State(initialValue: initialPage)
    }
    var body: some View {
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
                    Text(model.notice ?? "")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    Spacer()
                }.padding(.horizontal, 20).frame(minHeight: 48)
            }
        }
        .environment(\.locale, L10n.locale)
        .frame(width: 720, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: selectedPage) { _, _ in model.notice = nil }
        .onChange(of: model.preferences.quotaThreshold) { _, _ in model.persistPreferences() }
        .onChange(of: model.preferences.cnyThreshold) { _, value in
            model.preferences.cnyThreshold = max(0, min(1_000_000, value.isFinite ? value : 10)); model.persistPreferences()
        }
        .onChange(of: model.preferences.usdThreshold) { _, value in
            model.preferences.usdThreshold = max(0, min(1_000_000, value.isFinite ? value : 2)); model.persistPreferences()
        }
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            codexPath = model.preferences.codexPath; codexEnabled = model.preferences.codexEnabled
            region = model.preferences.miniMaxRegion
            miniMaxNote = model.preferences.miniMaxNote; deepSeekNote = model.preferences.deepSeekNote
            antigravityPath = model.preferences.antigravityPath ?? ""
            antigravityEnabled = model.preferences.antigravityEnabled ?? false
        }
    }

    private func navigationButton(_ page: SettingsPage) -> some View {
        Button { selectedPage = page } label: {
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
        .buttonStyle(.plain).focusable(false).focusEffectDisabled()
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
            Text(CodexClient.locate(customPath: codexPath).map { L10n.text("已找到：") + $0 } ?? L10n.text("未找到 Codex CLI"))
                .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Text(L10n.text("复用 Codex 当前登录，不保存 OAuth 凭据。"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("保存并刷新")) { model.saveCodex(path: codexPath, enabled: codexEnabled) }
            }
        }
    }

    private var miniMaxPage: some View {
        Section {
            Picker(L10n.text("订阅站点"), selection: $region) {
                ForEach(MiniMaxRegion.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            SecureField(model.savedKeys.contains(.minimax) ? L10n.text("已保存 Key · 留空保留") : L10n.text("Token Plan 订阅 Key"), text: $miniMaxKey)
            TextField(L10n.text("账号备注（可选）"), text: $miniMaxNote)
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
                    TextField(L10n.text("人民币余额"), value: $model.preferences.cnyThreshold, format: .number).labelsHidden().frame(width: 65)
                    Text(L10n.text("或 US$"))
                    TextField(L10n.text("美元余额"), value: $model.preferences.usdThreshold, format: .number).labelsHidden().frame(width: 65)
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
            Text(AntigravityClient.locate(customPath: antigravityPath).map { L10n.text("已找到：") + $0 }
                 ?? L10n.text("未找到 Antigravity CLI（agy），请先安装并登录"))
                .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Text(L10n.text("复用 Antigravity 当前登录，需安装官方 agy CLI。"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("保存并刷新")) { model.saveAntigravity(path: antigravityPath, enabled: antigravityEnabled) }
            }
        }
    }

    private func connectionActions(_ provider: Provider, key: Binding<String>, save: @escaping () -> Void) -> some View {
        HStack {
            Button(L10n.text("打开控制台")) {
                NSWorkspace.shared.open(provider.website(connection: Connection(region: region)))
            }.buttonStyle(.link)
            Spacer()
            if model.savedKeys.contains(provider) {
                Button(L10n.text("移除"), role: .destructive) {
                    model.removeKey(provider)
                    key.wrappedValue = ""
                }
            }
            Button(L10n.text("保存并刷新"), action: save)
        }
    }
    private func chooseCLI(_ target: Binding<String>, message: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = message
        if panel.runModal() == .OK, let path = panel.url?.path { target.wrappedValue = path }
    }
}
