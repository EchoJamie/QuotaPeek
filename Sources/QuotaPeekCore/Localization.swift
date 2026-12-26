import Foundation

public enum AppLanguage: String, CaseIterable, Identifiable {
    case system, simplifiedChinese = "zh-Hans", traditionalChinese = "zh-Hant", english = "en"
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .system: return L10n.text("跟随系统")
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁體中文"
        case .english: return "English"
        }
    }
    public static func load(from defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: "appLanguage").flatMap(Self.init(rawValue:)) ?? .system
    }
    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: "appLanguage")
    }
}

public struct LocalizedText: Equatable, Codable {
    let key: String
    let arguments: [String]
    var prefix = ""
    var suffix = ""
    public init(_ key: String, _ arguments: String...) {
        self.key = key; self.arguments = arguments
    }
    public func decorated(prefix: String = "", suffix: String = "") -> Self {
        var copy = self; copy.prefix = prefix; copy.suffix = suffix; return copy
    }
    public var value: String { prefix + L10n.resolve(key, arguments: arguments) + suffix }
}

public enum L10n {
    static let resourceBundle: Bundle = {
        if let url = Bundle.main.url(forResource: "QuotaPeek_QuotaPeekCore", withExtension: "bundle"),
           let bundle = Bundle(url: url) { return bundle }
        return Bundle.module
    }()
    private static let lock = NSLock()
    private static var selection = AppLanguage.system
    private static var selectedBundle: Bundle?

    public static func setLanguage(_ language: AppLanguage) {
        let bundle = language == .system ? nil : bundle(for: language.rawValue)
        lock.lock(); selection = language; selectedBundle = bundle; lock.unlock()
    }
    public static var language: AppLanguage {
        lock.lock(); defer { lock.unlock() }; return selection
    }
    public static var locale: Locale {
        let selected = language
        return selected == .system ? .current : Locale(identifier: selected.rawValue)
    }
    static func bundle(for language: String) -> Bundle? {
        resourceBundle.url(forResource: language, withExtension: "lproj").flatMap(Bundle.init(url:))
            ?? resourceBundle.url(forResource: language.lowercased(), withExtension: "lproj").flatMap(Bundle.init(url:))
    }
    public static func text(_ key: String, _ arguments: String...) -> String {
        resolve(key, arguments: arguments)
    }
    static func resolve(_ key: String, arguments: [String]) -> String {
        lock.lock(); let bundle = selectedBundle ?? resourceBundle; lock.unlock()
        return localized(key, arguments: arguments, bundle: bundle)
    }
    static func localized(_ key: String, arguments: [String] = [], bundle: Bundle) -> String {
        let value = bundle.localizedString(forKey: key, value: nil, table: nil)
        guard !arguments.isEmpty else { return value }
        return String(format: value, locale: L10n.locale, arguments: arguments)
    }
}
