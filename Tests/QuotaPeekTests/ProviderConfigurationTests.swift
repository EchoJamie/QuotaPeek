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
}
