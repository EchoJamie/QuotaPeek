import XCTest
@testable import QuotaPeekCore

final class LocalizationTests: XCTestCase {
    private func bundle(_ language: String) throws -> Bundle {
        try XCTUnwrap(L10n.bundle(for: language))
    }

    func testEnglishAndChineseFormatting() throws {
        let english = try bundle("en")
        let chinese = try bundle("zh-Hans")
        XCTAssertEqual(L10n.localized("剩余 %1$@%", arguments: ["42"], bundle: english), "42% left")
        XCTAssertEqual(L10n.localized("剩余 %1$@%", arguments: ["42"], bundle: chinese), "剩余 42%")
        XCTAssertEqual(L10n.localized("剩余 <1%", bundle: english), "<1% left")
        XCTAssertEqual(L10n.localized("将%1$@的%2$@显示在菜单栏", arguments: ["Codex", "Weekly quota"], bundle: english),
                       "Show Weekly quota for Codex in the menu bar")
        XCTAssertEqual(L10n.localized("%1$@小时%2$@分后重置", arguments: ["2", "30"], bundle: english), "Resets in 2h 30m")
        XCTAssertEqual(L10n.localized("QuotaPeek", bundle: english), "QuotaPeek")
        XCTAssertEqual(L10n.localized("QuotaPeek", bundle: chinese), "QuotaPeek")
    }

    func testEveryTranslationHasMatchingPlaceholders() throws {
        func table(_ language: String) throws -> [String: String] {
            let url = try XCTUnwrap(try bundle(language).url(forResource: "Localizable", withExtension: "strings"))
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        }
        let english = try table("en"), chinese = try table("zh-Hans"), traditional = try table("zh-Hant")
        XCTAssertEqual(Set(english.keys), Set(traditional.keys))
        XCTAssertEqual(Set(english.keys), Set(chinese.keys))
        let regex = try NSRegularExpression(pattern: "%[0-9]+\\$@")
        func placeholders(_ value: String) -> [String] {
            regex.matches(in: value, range: NSRange(value.startIndex..., in: value))
                .map { String(value[Range($0.range, in: value)!]) }.sorted()
        }
        for (key, value) in english {
            let zhHans = chinese[key]!
            let zhHant = traditional[key]!
            XCTAssertFalse(value.isEmpty, key)
            XCTAssertFalse(zhHans.isEmpty, key)
            XCTAssertFalse(zhHant.isEmpty, key)
            let expected = placeholders(value)
            XCTAssertEqual(expected, placeholders(zhHans), key)
            XCTAssertEqual(expected, placeholders(zhHant), key)
            if !expected.isEmpty {
                for localized in [value, zhHans, zhHant] {
                    let stripped = regex.stringByReplacingMatches(
                        in: localized.replacingOccurrences(of: "%%", with: ""),
                        range: NSRange(location: 0, length: localized.replacingOccurrences(of: "%%", with: "").utf16.count),
                        withTemplate: ""
                    )
                    XCTAssertFalse(stripped.contains("%"), "Unescaped % in \(key): \(localized)")
                }
            }
        }
    }

    func testSystemLanguageMatchingAndFallback() {
        let actualLocalizations = L10n.resourceBundle.localizations
        XCTAssertFalse(actualLocalizations.isEmpty)
        let supported = ["en", "zh-Hans", "zh-Hant"]
        XCTAssertEqual(Bundle.preferredLocalizations(from: supported, forPreferences: ["en-GB"]).first, "en")
        XCTAssertEqual(Bundle.preferredLocalizations(from: supported, forPreferences: ["zh-CN"]).first, "zh-Hans")
        XCTAssertEqual(Bundle.preferredLocalizations(from: supported, forPreferences: ["zh-TW"]).first, "zh-Hant")
        XCTAssertEqual(Bundle.preferredLocalizations(from: supported, forPreferences: ["fr-FR"]).first, "en")
        XCTAssertNotNil(L10n.bundle(for: "en"))
        XCTAssertNotNil(L10n.bundle(for: "zh-Hans"))
        XCTAssertNotNil(L10n.bundle(for: "zh-Hant"))
        XCTAssertNil(L10n.bundle(for: "fr-FR"))
        XCTAssertNotNil(L10n.resourceBundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: "zh-hans.lproj")
                        ?? L10n.resourceBundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: "zh-Hans.lproj"))
    }
    func testSwitchingLanguageUpdatesExistingSnapshotsAndErrors() throws {
        let previous = L10n.language
        defer { L10n.setLanguage(previous) }
        L10n.setLanguage(.simplifiedChinese)
        let data = Data(#"{"rateLimits":{"primary":{"usedPercent":58,"windowDurationMins":300}}}"#.utf8)
        let snapshot = try UsageParser.codex(data, accountID: "account", label: "用户自己的备注")
        let failure = UsageError.unavailable(LocalizedText("服务暂时不可用（HTTP %1$@）", "503"))
        XCTAssertEqual(snapshot.metrics[0].title, "5小时额度")
        L10n.setLanguage(.english)
        XCTAssertEqual(snapshot.metrics[0].title, "5-hour quota")
        XCTAssertEqual(snapshot.metrics[0].displayValue, "42% left")
        XCTAssertEqual(snapshot.accountLabel, "用户自己的备注")
        XCTAssertEqual(failure.errorDescription, "Service unavailable (HTTP 503)")
        L10n.setLanguage(.traditionalChinese)
        XCTAssertEqual(snapshot.metrics[0].title, "5小時額度")
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 42)
    }

    func testReturningToSystemRestoresNativeLanguage() {
        let previous = L10n.language
        defer { L10n.setLanguage(previous) }
        L10n.setLanguage(.system)
        let systemTitle = L10n.text("额度概览")
        L10n.setLanguage(.english)
        XCTAssertEqual(L10n.text("额度概览"), "Usage overview")
        L10n.setLanguage(.simplifiedChinese)
        XCTAssertEqual(L10n.text("额度概览"), "额度概览")
        L10n.setLanguage(.system)
        XCTAssertEqual(L10n.text("额度概览"), systemTitle)
    }

    func testLanguagePersistenceDoesNotReplaceExistingPreferences() throws {
        let suite = "QuotaPeek.LanguageTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let existing = Data(#"{"codexPath":"/custom/codex","notificationsEnabled":true}"#.utf8)
        defaults.set(existing, forKey: "preferences")
        XCTAssertEqual(AppLanguage.load(from: defaults), .system)
        AppLanguage.traditionalChinese.save(to: defaults)
        XCTAssertEqual(AppLanguage.load(from: defaults), .traditionalChinese)
        XCTAssertEqual(defaults.data(forKey: "preferences"), existing)
        defaults.set("unsupported", forKey: "appLanguage")
        XCTAssertEqual(AppLanguage.load(from: defaults), .system)
    }

}
