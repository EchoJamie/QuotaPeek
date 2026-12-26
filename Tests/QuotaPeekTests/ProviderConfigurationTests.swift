import XCTest
import QuotaPeekCore
@testable import QuotaPeek

final class ProviderConfigurationTests: XCTestCase {
    func testExistingPreferencesDecodeWithoutMigration() throws {
        let old = Data(#"{"codexEnabled":false,"codexPath":"/fixture/codex","miniMaxRegion":"global","miniMaxNote":"MiniMax note","deepSeekNote":"DeepSeek note","pinnedProvider":"deepseek","pinnedMetric":"CNY","notificationsEnabled":true,"quotaThreshold":10,"cnyThreshold":8,"usdThreshold":1}"#.utf8)
        let preferences = try JSONDecoder().decode(Preferences.self, from: old)
        XCTAssertNil(preferences.connection(for: .codex))
        XCTAssertEqual(preferences.connection(for: .minimax, key: "a"), Connection(key: "a", region: .global, note: "MiniMax note"))
        XCTAssertEqual(preferences.connection(for: .deepseek, key: "b"), Connection(key: "b", note: "DeepSeek note"))
        XCTAssertEqual(preferences.pinnedProvider, .deepseek)
        XCTAssertEqual(preferences.pinnedMetric, "CNY")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: old) as? NSDictionary)
    }
    func testProviderConfigurationUpdatesDoNotAffectOtherProviders() throws {
        var preferences = Preferences()
        try preferences.updateAPIConnection(.minimax, region: .global, note: "MiniMax")
        try preferences.updateAPIConnection(.deepseek, region: .china, note: "DeepSeek")
        XCTAssertEqual(preferences.miniMaxRegion, .global)
        XCTAssertEqual(preferences.miniMaxNote, "MiniMax")
        XCTAssertEqual(preferences.deepSeekNote, "DeepSeek")
        XCTAssertNil(preferences.connection(for: .deepseek))
        XCTAssertThrowsError(try preferences.updateAPIConnection(.codex, region: .china, note: "invalid"))
        XCTAssertTrue(preferences.codexEnabled)
        XCTAssertEqual(preferences.deepSeekNote, "DeepSeek")
    }
    func testEveryProviderHasOneSettingsEntry() {
        XCTAssertEqual(SettingsPage.allCases.compactMap(\.provider), Provider.allCases)
        XCTAssertEqual(Set(SettingsPage.allCases.map(\.id)).count, SettingsPage.allCases.count)
    }
    func testAntigravityConnectionIsOptionalAndBackwardCompatible() throws {
        var preferences = Preferences()
        // 默认关闭：旧配置没有 antigravity 键，也不产生连接
        XCTAssertNil(preferences.antigravityEnabled)
        XCTAssertNil(preferences.connection(for: .antigravity))
        preferences.antigravityEnabled = true
        preferences.antigravityPath = "/opt/homebrew/bin/agy"
        XCTAssertEqual(preferences.connection(for: .antigravity), Connection(cliPath: "/opt/homebrew/bin/agy"))
        preferences.antigravityEnabled = false
        XCTAssertNil(preferences.connection(for: .antigravity))
        let data = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(Preferences.self, from: data)
        XCTAssertEqual(decoded.antigravityEnabled, false)
        XCTAssertEqual(decoded.antigravityPath, "/opt/homebrew/bin/agy")
        XCTAssertThrowsError(try preferences.updateAPIConnection(.antigravity, region: .china, note: ""))
    }
    func testAntigravityFieldsDoNotAlterLegacyPreferencesJSON() throws {
        let old = Data(#"{"codexEnabled":false,"codexPath":"/fixture/codex","miniMaxRegion":"global","miniMaxNote":"MiniMax note","deepSeekNote":"DeepSeek note","pinnedProvider":"deepseek","pinnedMetric":"CNY","notificationsEnabled":true,"quotaThreshold":10,"cnyThreshold":8,"usdThreshold":1}"#.utf8)
        let preferences = try JSONDecoder().decode(Preferences.self, from: old)
        XCTAssertNil(preferences.antigravityEnabled)
        XCTAssertNil(preferences.cardOrder)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: old) as? NSDictionary)
    }
    func testCardOrderPersistsRoundTrip() throws {
        var preferences = Preferences()
        preferences.cardOrder = [.deepseek, .codex, .minimax]
        let data = try JSONEncoder().encode(preferences)
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: data).cardOrder, [.deepseek, .codex, .minimax])
    }
    func testOrderedCardsFiltersConfiguredInUserOrder() {
        var preferences = Preferences()
        XCTAssertEqual(preferences.orderedCards(configured: [.codex, .deepseek]), [.codex, .deepseek])
        preferences.cardOrder = [.deepseek, .codex, .minimax]
        XCTAssertEqual(preferences.orderedCards(configured: [.codex, .deepseek]), [.deepseek, .codex])
        XCTAssertEqual(preferences.orderedCards(configured: [.minimax]), [.minimax])
        XCTAssertEqual(preferences.orderedCards(configured: []), [])
    }
    func testSanitizedCardOrderDropsUnknownAndDuplicates() throws {
        var preferences = Preferences()
        preferences.cardOrder = [.minimax, .minimax]
        XCTAssertEqual(preferences.orderedCards(configured: Set(Provider.allCases)), [.minimax, .codex, .deepseek, .antigravity])

        // JSON 中出现未知/未来服务商时必须保留其余配置且不清空偏好
        let future = Data(#"{"codexPath":"/custom/codex","miniMaxRegion":"global","pinnedProvider":"future-provider","pinnedMetric":"future/metric","cardOrder":["future-provider","deepseek","minimax"]}"#.utf8)
        let decoded = try JSONDecoder().decode(Preferences.self, from: future)
        XCTAssertEqual(decoded.codexPath, "/custom/codex")
        XCTAssertEqual(decoded.miniMaxRegion, .global)
        XCTAssertEqual(decoded.pinnedProvider, .codex)
        XCTAssertEqual(decoded.pinnedMetric, "")
        XCTAssertEqual(decoded.cardOrder, [.deepseek, .minimax])
    }
    func testSetCardOrderKeepsUnconfiguredSlots() {
        var preferences = Preferences()
        let configured: Set<Provider> = [.codex, .deepseek]
        preferences.setCardOrder(visible: [.deepseek, .codex], configured: configured)
        XCTAssertEqual(preferences.cardOrder, [.deepseek, .minimax, .codex, .antigravity])
        XCTAssertEqual(preferences.orderedCards(configured: configured), [.deepseek, .codex])
        // 数量不符或集合不符时忽略本次修改
        preferences.setCardOrder(visible: [.codex], configured: configured)
        XCTAssertEqual(preferences.cardOrder, [.deepseek, .minimax, .codex, .antigravity])
        preferences.setCardOrder(visible: [.codex, .codex], configured: configured)
        XCTAssertEqual(preferences.cardOrder, [.deepseek, .minimax, .codex, .antigravity])
        // 之后重新配置的平台回到未移动过的默认槽位
        XCTAssertEqual(preferences.orderedCards(configured: Set(Provider.allCases)), [.deepseek, .minimax, .codex, .antigravity])
    }
    func testReorderOffsetUsesDraggedHeightForUnequalCards() {
        // DeepSeek(100) 向下拖到第 2 位：Codex 与 Antigravity 均统一上移 -(100 + 10)
        XCTAssertEqual(MenuPanel.reorderOffset(index: 1, from: 0, gap: 2, draggedHeight: 100, spacing: 10), -110)
        XCTAssertEqual(MenuPanel.reorderOffset(index: 2, from: 0, gap: 2, draggedHeight: 100, spacing: 10), -110)
        // Antigravity(210) 向上拖到第 0 位：DeepSeek 与 Codex 均统一下移 +(210 + 10)
        XCTAssertEqual(MenuPanel.reorderOffset(index: 0, from: 2, gap: 0, draggedHeight: 210, spacing: 10), 220)
        XCTAssertEqual(MenuPanel.reorderOffset(index: 1, from: 2, gap: 0, draggedHeight: 210, spacing: 10), 220)
        // 未受影响卡片偏移为 0
        XCTAssertEqual(MenuPanel.reorderOffset(index: 3, from: 0, gap: 2, draggedHeight: 100, spacing: 10), 0)
    }
    @MainActor func testDecimalThresholdAndAppModelContracts() {
        XCTAssertEqual(AppModel.decimalThreshold(10.1), Decimal(string: "10.1"))
        XCTAssertEqual(AppModel.decimalThreshold(2.3), Decimal(string: "2.3"))
        XCTAssertEqual(AppModel.decimalThreshold(.infinity), 0)

        let savedPreferences = UserDefaults.standard.data(forKey: "preferences")
        let savedLedger = UserDefaults.standard.data(forKey: "alertLedger")
        let savedLanguage = UserDefaults.standard.string(forKey: "appLanguage")
        let model = AppModel(startupActions: false, loadPersistedState: false)
        defer { model.shutdown() }

        // 无效自定义路径应使用专用文案
        model.saveAntigravity(path: "/nonexistent/agy", enabled: true)
        XCTAssertEqual(model.notice, L10n.text("该路径不是可执行的 Antigravity CLI"))

        // 钥匙串配置错误时卡片必须继续可见，状态栏标题应区分「待更新」与「需配置」，且 configure(nil) 可彻底清除
        model.coordinator.setConfigurationIssue(.minimax, issue: .unavailable(LocalizedText("无法读取钥匙串，请在设置中重新保存 Key")))
        model.preferences.pinnedProvider = .minimax
        model.preferences.pinnedMetric = "general/interval"
        XCTAssertEqual(model.menuTitle(at: Date()), Provider.minimax.title + L10n.text(" 待更新"))
        XCTAssertTrue(model.visibleCards().contains(.minimax))
        XCTAssertTrue(model.visibleProviders.contains(.minimax))
        model.coordinator.configure(.minimax, connection: nil)
        XCTAssertEqual(model.menuTitle(at: Date()), Provider.minimax.title + L10n.text(" 需配置"))
        XCTAssertFalse(model.visibleCards().contains(.minimax))
        XCTAssertNil(model.coordinator.states[.minimax]?.issue)

        // 设置页路由与 model.settingsPage 保持同步
        model.settingsPage = .provider(.deepseek)
        XCTAssertEqual(model.settingsPage, .provider(.deepseek))

        // 非 Codex 服务商缺少 pinnedMetric 时默认为空，不错误回退为 codex/primary
        let nonCodexPin = try? JSONDecoder().decode(Preferences.self, from: Data(#"{"pinnedProvider":"deepseek"}"#.utf8))
        XCTAssertEqual(nonCodexPin?.pinnedProvider, .deepseek)
        XCTAssertEqual(nonCodexPin?.pinnedMetric, "")

        // saveCodex / saveAntigravity 应将相对路径规范化为绝对路径（不修改进程级 CWD）
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("quotapeek-cfg-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fakeCodex = tempDir.appendingPathComponent("codex")
        let fakeAgy = tempDir.appendingPathComponent("agy")
        for file in [fakeCodex, fakeAgy] {
            try? "#!/bin/sh\nexit 1\n".write(to: file, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        let cwd = FileManager.default.currentDirectoryPath
        let relCodex = relativePath(from: cwd, to: fakeCodex.standardizedFileURL.path)
        let relAgy = relativePath(from: cwd, to: fakeAgy.standardizedFileURL.path)
        XCTAssertFalse(relCodex.hasPrefix("/"))
        XCTAssertFalse(relAgy.hasPrefix("/"))
        XCTAssertTrue(model.saveCodex(path: relCodex, enabled: true))
        XCTAssertEqual(model.preferences.codexPath, fakeCodex.standardizedFileURL.path)
        XCTAssertEqual(model.notice, L10n.text("%1$@ 配置已保存，正在读取额度", String(Provider.codex.title)))
        XCTAssertTrue(model.saveAntigravity(path: relAgy, enabled: true))
        XCTAssertEqual(model.preferences.antigravityPath, fakeAgy.standardizedFileURL.path)
        XCTAssertEqual(model.notice, L10n.text("%1$@ 配置已保存，正在读取额度", String(Provider.antigravity.title)))

        // saveKey 必须拒绝本地 CLI 服务商且不误清其固定指标、连接或账本代次
        model.preferences.pinnedProvider = .codex
        model.preferences.pinnedMetric = "codex/primary"
        let codexGenGuard = model.ledgerGenerations[.codex]
        let codexIdentityGuard = model.coordinator.connectionIdentity(for: .codex)
        XCTAssertFalse(model.saveKey(.codex, entered: "", note: ""))
        XCTAssertEqual(model.preferences.pinnedProvider, .codex)
        XCTAssertEqual(model.preferences.pinnedMetric, "codex/primary")
        XCTAssertEqual(model.coordinator.connectionIdentity(for: .codex), codexIdentityGuard)
        XCTAssertEqual(model.ledgerGenerations[.codex], codexGenGuard)
        let agyGenGuard = model.ledgerGenerations[.antigravity]
        let agyIdentityGuard = model.coordinator.connectionIdentity(for: .antigravity)
        XCTAssertFalse(model.saveKey(.antigravity, entered: "", note: ""))
        XCTAssertEqual(model.coordinator.connectionIdentity(for: .antigravity), agyIdentityGuard)
        XCTAssertEqual(model.ledgerGenerations[.antigravity], agyGenGuard)

        // saveCodex / saveAntigravity 保存相同配置时保留提醒账本代次，修改路径或禁用时重置
        let codexGenAfterSave = model.ledgerGenerations[.codex]
        XCTAssertTrue(model.saveCodex(path: fakeCodex.standardizedFileURL.path, enabled: true))
        XCTAssertEqual(model.ledgerGenerations[.codex], codexGenAfterSave)
        let fakeCodex2 = tempDir.appendingPathComponent("codex-2")
        try? "#!/bin/sh\nexit 1\n".write(to: fakeCodex2, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex2.path)
        XCTAssertTrue(model.saveCodex(path: fakeCodex2.path, enabled: true))
        XCTAssertNotEqual(model.ledgerGenerations[.codex], codexGenAfterSave)

        let agyGenAfterSave = model.ledgerGenerations[.antigravity]
        XCTAssertTrue(model.saveAntigravity(path: fakeAgy.standardizedFileURL.path, enabled: true))
        XCTAssertEqual(model.ledgerGenerations[.antigravity], agyGenAfterSave)
        let fakeAgy2 = tempDir.appendingPathComponent("agy-2")
        try? "#!/bin/sh\nexit 1\n".write(to: fakeAgy2, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAgy2.path)
        XCTAssertTrue(model.saveAntigravity(path: fakeAgy2.path, enabled: true))
        XCTAssertNotEqual(model.ledgerGenerations[.antigravity], agyGenAfterSave)
        let agyGenBeforeDisable = model.ledgerGenerations[.antigravity]
        XCTAssertTrue(model.saveAntigravity(path: fakeAgy2.path, enabled: false))
        XCTAssertNotEqual(model.ledgerGenerations[.antigravity], agyGenBeforeDisable)
        XCTAssertEqual(model.notice, L10n.text("Antigravity 配置已保存"))

        // API 服务商提醒账本代次判断：仅改备注或保存相同 Key+站点保留，更换 Key/站点/首次配置/移除则重置
        let mmChinaA = Connection(key: "sk-a", region: .china, note: "old")
        let mmChinaANote = Connection(key: "sk-a", region: .china, note: "new")
        let mmChinaB = Connection(key: "sk-b", region: .china, note: "old")
        let mmGlobalA = Connection(key: "sk-a", region: .global, note: "old")
        XCTAssertFalse(AppModel.shouldResetLedger(previousIdentity: mmChinaA.identity, nextIdentity: mmChinaANote.identity))
        XCTAssertFalse(AppModel.shouldResetLedger(previousIdentity: mmChinaA.identity, nextIdentity: mmChinaA.identity))
        XCTAssertTrue(AppModel.shouldResetLedger(previousIdentity: mmChinaA.identity, nextIdentity: mmChinaB.identity))
        XCTAssertTrue(AppModel.shouldResetLedger(previousIdentity: mmChinaA.identity, nextIdentity: mmGlobalA.identity))
        XCTAssertTrue(AppModel.shouldResetLedger(previousIdentity: nil, nextIdentity: mmChinaA.identity))
        XCTAssertTrue(AppModel.shouldResetLedger(previousIdentity: mmChinaA.identity, nextIdentity: nil))
        XCTAssertEqual(model.coordinator.connectionIdentity(for: .codex), Connection(cliPath: fakeCodex2.path).identity)
        XCTAssertNil(model.coordinator.connectionIdentity(for: .antigravity))

        // 禁用当前固定服务商时清除状态栏固定指标
        model.preferences.pinnedProvider = .codex
        model.preferences.pinnedMetric = "codex/primary"
        model.saveCodex(path: "", enabled: false)
        XCTAssertEqual(model.preferences.pinnedMetric, "")
        XCTAssertEqual(model.notice, L10n.text("Codex 配置已保存"))

        // removeKey 对本地 CLI 服务商应返回 false
        XCTAssertFalse(model.removeKey(.codex))

        // 深浅模式 tint 应区分适配以保证深色对比度
        XCTAssertNotEqual(Provider.codex.tint(for: .dark), Provider.codex.tint(for: .light))
        for provider in Provider.allCases {
            XCTAssertNotEqual(provider.tint(for: .dark), provider.tint(for: .light))
        }

        // loadPersistedState: false 不得读写宿主机 UserDefaults
        XCTAssertEqual(UserDefaults.standard.data(forKey: "preferences"), savedPreferences)
        XCTAssertEqual(UserDefaults.standard.data(forKey: "alertLedger"), savedLedger)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "appLanguage"), savedLanguage)

        // 首次启动（无持久化偏好）时仅在检测到 Codex CLI 时默认开启并固定 Codex
        let suite = "QuotaPeek.PrefsTests." + UUID().uuidString
        let emptyDefaults = UserDefaults(suiteName: suite)!
        defer { emptyDefaults.removePersistentDomain(forName: suite) }
        let withoutCodex = Preferences.load(from: emptyDefaults, hasCodexCLI: { false })
        XCTAssertFalse(withoutCodex.codexEnabled)
        XCTAssertEqual(withoutCodex.pinnedMetric, "")
        let withCodex = Preferences.load(from: emptyDefaults, hasCodexCLI: { true })
        XCTAssertTrue(withCodex.codexEnabled)
        XCTAssertEqual(withCodex.pinnedMetric, "codex/primary")

        // 提醒页余额阈值格式化与草稿解析边界
        XCTAssertEqual(SettingsPanel.formatThreshold(10), "10")
        XCTAssertEqual(SettingsPanel.formatThreshold(2.5), "2.5")
        XCTAssertEqual(SettingsPanel.formatThreshold(-0.0), "0")
        XCTAssertEqual(SettingsPanel.formatThreshold(0.00005), "0.00005")
        XCTAssertEqual(SettingsPanel.formatThreshold(1e-8), "0.00000001")
        XCTAssertEqual(SettingsPanel.formatThreshold(1234.5678), "1234.5678")
        XCTAssertEqual(SettingsPanel.formatThreshold(1_000_000), "1000000")
        XCTAssertEqual(SettingsPanel.formatThreshold(1e-200), "0")
        for sample in [0.00005, 1e-8, 0.1, 1234.5678, 1_000_000] {
            let formatted = SettingsPanel.formatThreshold(sample)
            XCTAssertEqual(SettingsPanel.parseThreshold(formatted), SettingsPanel.ParsedThreshold(value: sample, wasClamped: false), formatted)
        }
        XCTAssertEqual(SettingsPanel.parseThreshold(" 1,250.5 "), SettingsPanel.ParsedThreshold(value: 1250.5, wasClamped: false))
        XCTAssertEqual(SettingsPanel.parseThreshold("10."), SettingsPanel.ParsedThreshold(value: 10, wasClamped: false))
        XCTAssertEqual(SettingsPanel.parseThreshold(".5"), SettingsPanel.ParsedThreshold(value: 0.5, wasClamped: false))
        XCTAssertEqual(SettingsPanel.parseThreshold("-5"), SettingsPanel.ParsedThreshold(value: 0, wasClamped: true))
        XCTAssertEqual(SettingsPanel.parseThreshold("9999999"), SettingsPanel.ParsedThreshold(value: 1_000_000, wasClamped: true))
        for invalid in ["", "abc", "10,5", "1,2", "1,00", "1,,000", "1000,000", "0x10", "0x1p4", "1e5"] {
            XCTAssertNil(SettingsPanel.parseThreshold(invalid), invalid)
        }

        // 偏好 JSON 损坏时也应按 hasCodexCLI() 决定默认 Codex 开关与固定指标
        emptyDefaults.set(Data("corrupted".utf8), forKey: "preferences")
        let corruptedWithoutCodex = Preferences.load(from: emptyDefaults, hasCodexCLI: { false })
        XCTAssertFalse(corruptedWithoutCodex.codexEnabled)
        XCTAssertEqual(corruptedWithoutCodex.pinnedMetric, "")
        let corruptedWithCodex = Preferences.load(from: emptyDefaults, hasCodexCLI: { true })
        XCTAssertTrue(corruptedWithCodex.codexEnabled)
        XCTAssertEqual(corruptedWithCodex.pinnedMetric, "codex/primary")

        // applyLoadedKey 收到 nil 或纯空白时仅清除对应服务商的固定指标，不误伤其他服务商
        model.preferences.pinnedProvider = .minimax
        model.preferences.pinnedMetric = "general/interval"
        model.applyLoadedKey("sk-mm", for: .minimax)
        XCTAssertTrue(model.savedKeys.contains(.minimax))
        XCTAssertEqual(model.coordinator.connectionIdentity(for: .minimax), Connection(key: "sk-mm", region: model.preferences.miniMaxRegion, note: model.preferences.miniMaxNote).identity)
        model.applyLoadedKey("   ", for: .deepseek)
        XCTAssertEqual(model.preferences.pinnedProvider, .minimax)
        XCTAssertEqual(model.preferences.pinnedMetric, "general/interval")
        model.applyLoadedKey(nil, for: .minimax)
        XCTAssertFalse(model.savedKeys.contains(.minimax))
        XCTAssertEqual(model.preferences.pinnedMetric, "")
        model.preferences.pinnedProvider = .deepseek
        model.preferences.pinnedMetric = "CNY"
        model.applyLoadedKey("sk-ds", for: .deepseek)
        model.applyLoadedKey("   ", for: .deepseek)
        XCTAssertFalse(model.savedKeys.contains(.deepseek))
        XCTAssertEqual(model.preferences.pinnedMetric, "")

        // MenuPanel.nextRateLimitExpiry 忽略已过期与不可见服务商，返回最早的未来到期时间
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var codexState = ProviderState()
        codexState.retryAt = base.addingTimeInterval(-10)
        var miniMaxState = ProviderState()
        miniMaxState.retryAt = base.addingTimeInterval(12)
        var deepSeekState = ProviderState()
        deepSeekState.retryAt = base.addingTimeInterval(5)
        var antigravityState = ProviderState()
        antigravityState.retryAt = base.addingTimeInterval(2)
        let expiryStates: [Provider: ProviderState] = [
            .codex: codexState,
            .minimax: miniMaxState,
            .deepseek: deepSeekState,
            .antigravity: antigravityState
        ]
        XCTAssertEqual(
            MenuPanel.nextRateLimitExpiry(in: expiryStates, visible: [.codex, .minimax, .deepseek], after: base),
            base.addingTimeInterval(5)
        )
        XCTAssertNil(MenuPanel.nextRateLimitExpiry(in: expiryStates, visible: [.codex], after: base))
        var rolledBackState = ProviderState()
        rolledBackState.retryAt = base.addingTimeInterval(ProviderClient.maximumRetryInterval + 60)
        XCTAssertNil(MenuPanel.nextRateLimitExpiry(in: [.codex: rolledBackState], visible: [.codex], after: base))

        // MenuPanel.shouldCancelReorder 仅在卡片高度变化 >0.5pt 或卡片缺失时取消拖拽
        let slotA = CGRect(x: 0, y: 0, width: 352, height: 120)
        let slotB = CGRect(x: 0, y: 130, width: 352, height: 160)
        XCTAssertFalse(MenuPanel.shouldCancelReorder(
            originalOrder: [.codex, .deepseek],
            slotFrames: [slotA, slotB],
            currentFrames: [
                .codex: CGRect(x: 0, y: 40, width: 352, height: 120.4),
                .deepseek: CGRect(x: 0, y: 90, width: 352, height: 159.6)
            ]
        ))
        XCTAssertTrue(MenuPanel.shouldCancelReorder(
            originalOrder: [.codex, .deepseek],
            slotFrames: [slotA, slotB],
            currentFrames: [
                .codex: CGRect(x: 0, y: 0, width: 352, height: 136),
                .deepseek: slotB
            ]
        ))
        XCTAssertTrue(MenuPanel.shouldCancelReorder(
            originalOrder: [.codex, .deepseek],
            slotFrames: [slotA, slotB],
            currentFrames: [.codex: slotA]
        ))

        // ProviderState.issueMessage 与 AppModel.savedNotice 统一限流重试时间文案（<120s 精确到秒，>=120s 精确到分钟）
        let shortRetryAt = base.addingTimeInterval(45)
        let shortRetryLabel = shortRetryAt.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: L10n.locale))
        var shortRateLimitedState = ProviderState()
        shortRateLimitedState.issue = .rateLimited(shortRetryAt)
        shortRateLimitedState.retryAt = shortRetryAt
        XCTAssertEqual(shortRateLimitedState.issueMessage(at: base), L10n.text("请求过于频繁，%1$@ 后可重试", shortRetryLabel))
        let defaultSaved = L10n.text("%1$@ 配置已保存", String(Provider.minimax.title))
        XCTAssertEqual(
            AppModel.savedNotice(for: .minimax, state: shortRateLimitedState, defaultSaved: defaultSaved, at: base),
            L10n.text("%1$@ 配置已保存；请求过于频繁，%2$@ 后可重试", String(Provider.minimax.title), shortRetryLabel)
        )

        let retryAt = base.addingTimeInterval(120)
        let retryLabel = retryAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: L10n.locale))
        var rateLimitedState = ProviderState()
        rateLimitedState.issue = .rateLimited(retryAt)
        rateLimitedState.retryAt = retryAt
        XCTAssertEqual(rateLimitedState.issueMessage(at: base), L10n.text("请求过于频繁，%1$@ 后可重试", retryLabel))
        XCTAssertEqual(
            rateLimitedState.issueMessage(at: retryAt.addingTimeInterval(1)),
            UsageError.rateLimited(retryAt).errorDescription
        )
        var authState = ProviderState()
        authState.issue = .authentication
        XCTAssertEqual(authState.issueMessage(at: base), UsageError.authentication.errorDescription)
        XCTAssertNil(ProviderState().issueMessage(at: base))

        XCTAssertEqual(
            AppModel.savedNotice(for: .minimax, state: rateLimitedState, defaultSaved: defaultSaved, at: base),
            L10n.text("%1$@ 配置已保存；请求过于频繁，%2$@ 后可重试", String(Provider.minimax.title), retryLabel)
        )
        var refreshingRateLimited = rateLimitedState
        refreshingRateLimited.isRefreshing = true
        XCTAssertEqual(
            AppModel.savedNotice(for: .minimax, state: refreshingRateLimited, defaultSaved: defaultSaved, at: base),
            defaultSaved
        )
        XCTAssertEqual(
            AppModel.savedNotice(for: .minimax, state: rateLimitedState, defaultSaved: defaultSaved, at: retryAt.addingTimeInterval(1)),
            defaultSaved
        )
        XCTAssertEqual(
            AppModel.savedNotice(for: .minimax, state: authState, defaultSaved: defaultSaved, at: base),
            defaultSaved
        )
        XCTAssertEqual(
            AppModel.savedNotice(for: .minimax, state: nil, defaultSaved: defaultSaved, at: base),
            defaultSaved
        )

        let originalRateLimitNotice = AppModel.savedNotice(
            for: .minimax,
            state: shortRateLimitedState,
            defaultSaved: defaultSaved,
            at: base
        )
        XCTAssertEqual(
            AppModel.resolvedNotice(
                currentNotice: originalRateLimitNotice,
                provider: .minimax,
                defaultSaved: defaultSaved,
                originalNotice: originalRateLimitNotice,
                retryAt: shortRetryAt,
                state: shortRateLimitedState,
                at: base
            ),
            originalRateLimitNotice
        )
        XCTAssertEqual(
            AppModel.resolvedNotice(
                currentNotice: originalRateLimitNotice,
                provider: .minimax,
                defaultSaved: defaultSaved,
                originalNotice: originalRateLimitNotice,
                retryAt: shortRetryAt,
                state: shortRateLimitedState,
                at: shortRetryAt.addingTimeInterval(1)
            ),
            defaultSaved
        )
        var newerRateLimitedState = shortRateLimitedState
        newerRateLimitedState.retryAt = base.addingTimeInterval(90)
        XCTAssertEqual(
            AppModel.resolvedNotice(
                currentNotice: originalRateLimitNotice,
                provider: .minimax,
                defaultSaved: defaultSaved,
                originalNotice: originalRateLimitNotice,
                retryAt: shortRetryAt,
                state: newerRateLimitedState,
                at: base
            ),
            defaultSaved
        )
        var refreshingShortState = shortRateLimitedState
        refreshingShortState.isRefreshing = true
        XCTAssertEqual(
            AppModel.resolvedNotice(
                currentNotice: originalRateLimitNotice,
                provider: .minimax,
                defaultSaved: defaultSaved,
                originalNotice: originalRateLimitNotice,
                retryAt: shortRetryAt,
                state: refreshingShortState,
                at: base
            ),
            defaultSaved
        )
        XCTAssertEqual(
            AppModel.resolvedNotice(
                currentNotice: "其他提示",
                provider: .minimax,
                defaultSaved: defaultSaved,
                originalNotice: originalRateLimitNotice,
                retryAt: shortRetryAt,
                state: shortRateLimitedState,
                at: shortRetryAt.addingTimeInterval(1)
            ),
            "其他提示"
        )
        XCTAssertNil(
            AppModel.resolvedNotice(
                currentNotice: nil,
                provider: .minimax,
                defaultSaved: defaultSaved,
                originalNotice: originalRateLimitNotice,
                retryAt: shortRetryAt,
                state: shortRateLimitedState,
                at: shortRetryAt.addingTimeInterval(1)
            )
        )
    }

    private func relativePath(from basePath: String, to targetPath: String) -> String {
        let baseComponents = URL(fileURLWithPath: basePath).standardizedFileURL.pathComponents
        let targetComponents = URL(fileURLWithPath: targetPath).standardizedFileURL.pathComponents
        var common = 0
        while common < min(baseComponents.count, targetComponents.count),
              baseComponents[common] == targetComponents[common] {
            common += 1
        }
        let ups = Array(repeating: "..", count: max(0, baseComponents.count - common))
        let downs = Array(targetComponents[common...])
        let joined = (ups + downs).joined(separator: "/")
        return joined.isEmpty ? "." : "./" + joined
    }
}
