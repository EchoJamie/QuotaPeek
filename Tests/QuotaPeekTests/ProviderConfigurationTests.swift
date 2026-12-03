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
    func testSanitizedCardOrderDropsUnknownAndDuplicates() {
        var preferences = Preferences()
        preferences.cardOrder = [.minimax, .minimax]
        XCTAssertEqual(preferences.orderedCards(configured: Set(Provider.allCases)), [.minimax, .codex, .deepseek, .antigravity])
    }
    func testSetCardOrderKeepsUnconfiguredSlots() {
        var preferences = Preferences()
        let configured: Set<Provider> = [.codex, .deepseek]
        preferences.setCardOrder(visible: [.deepseek, .codex], configured: configured)
        XCTAssertEqual(preferences.cardOrder, [.deepseek, .minimax, .codex, .antigravity])
        XCTAssertEqual(preferences.orderedCards(configured: configured), [.deepseek, .codex])
        // 数量不符时忽略本次修改
        preferences.setCardOrder(visible: [.codex], configured: configured)
        XCTAssertEqual(preferences.cardOrder, [.deepseek, .minimax, .codex, .antigravity])
        // 之后重新配置的平台回到未移动过的默认槽位
        XCTAssertEqual(preferences.orderedCards(configured: Set(Provider.allCases)), [.deepseek, .minimax, .codex, .antigravity])
    }
}
