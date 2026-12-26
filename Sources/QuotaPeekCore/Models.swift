import Foundation
import CryptoKit

public enum MiniMaxRegion: String, CaseIterable, Codable {
    case china, global
    public var title: String { self == .china ? L10n.text("国内站") : L10n.text("国际站") }
    public var endpoint: URL {
        URL(string: self == .china
            ? "https://www.minimaxi.com/v1/token_plan/remains"
            : "https://www.minimax.io/v1/token_plan/remains")!
    }
    public var website: URL {
        URL(string: self == .china ? "https://platform.minimaxi.com/subscribe/coding-plan"
            : "https://platform.minimax.io/subscribe/coding-plan")!
    }
}

public struct Connection: Equatable {
    public var key: String
    public var cliPath: String
    public var region: MiniMaxRegion
    public var note: String
    public init(key: String = "", cliPath: String = "", region: MiniMaxRegion = .china, note: String = "") {
        self.key = key; self.cliPath = cliPath; self.region = region; self.note = note
    }
    public var identity: String { Self.fingerprint([key, cliPath, region.rawValue].joined(separator: "\n")) }
    public static func fingerprint(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct Balance: Equatable, Codable {
    public let currency: String
    public let total: Decimal
    public let granted: Decimal
    public let toppedUp: Decimal
    public let isAvailable: Bool
    public init(currency: String, total: Decimal, granted: Decimal, toppedUp: Decimal, isAvailable: Bool) {
        self.currency = currency; self.total = total; self.granted = granted
        self.toppedUp = toppedUp; self.isAvailable = isAvailable
    }
    public func formatted(_ value: Decimal? = nil) -> String {
        let formatter = NumberFormatter()
        formatter.locale = L10n.locale
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        formatter.currencySymbol = currency == "CNY" ? "¥" : (currency == "USD" ? "US$" : currency + " ")
        formatter.minimumFractionDigits = 2; formatter.maximumFractionDigits = 2
        return formatter.string(from: NSDecimalNumber(decimal: value ?? total)) ?? "—"
    }
}

public struct Metric: Identifiable, Equatable, Codable {
    public let id: String
    private let fallbackTitle: String
    private let localizedTitle: LocalizedText?
    public var title: String { localizedTitle?.value ?? fallbackTitle }
    public let remainingPercent: Double?
    public let resetsAt: Date?
    public let balance: Balance?
    public let isExtra: Bool
    public let isUnlimited: Bool
    public init(id: String, title: String = "", localizedTitle: LocalizedText? = nil, remainingPercent: Double? = nil, resetsAt: Date? = nil,
                balance: Balance? = nil, isExtra: Bool = false, isUnlimited: Bool = false) {
        self.id = id; self.fallbackTitle = title; self.localizedTitle = localizedTitle; self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt; self.balance = balance; self.isExtra = isExtra; self.isUnlimited = isUnlimited
    }
    public var compactValue: String {
        if let balance { return balance.isAvailable ? balance.formatted() : "—" }
        if isUnlimited { return "∞" }
        guard let remainingPercent, remainingPercent.isFinite else { return "—" }
        let clamped = max(0, min(100, remainingPercent))
        let floored = min(100, Int((clamped + 1e-9).rounded(.down)))
        return clamped > 0 && floored == 0 ? "<1%" : "\(floored)%"
    }
    public var displayValue: String {
        if let balance { return balance.formatted() }
        if isUnlimited { return L10n.text("不限额") }
        guard let remainingPercent, remainingPercent.isFinite else { return L10n.text("暂不可用") }
        let clamped = max(0, min(100, remainingPercent))
        let floored = min(100, Int((clamped + 1e-9).rounded(.down)))
        if clamped > 0 && floored == 0 { return L10n.text("剩余 <1%") }
        return L10n.text("剩余 %1$@%", String(floored))
    }
    public func hasExpired(at date: Date) -> Bool { !isUnlimited && resetsAt.map { $0 <= date } == true }
    public func resetLabel(at date: Date) -> String? {
        guard let resetsAt, !isUnlimited else { return nil }
        let seconds = resetsAt.timeIntervalSince(date)
        guard seconds.isFinite else { return nil }
        guard seconds > 0 else { return L10n.text("等待更新") }
        guard seconds < 100 * 365 * 24 * 3600 else { return nil }
        let minutes = Int(ceil(seconds / 60))
        if minutes < 60 { return L10n.text("%1$@分钟后重置", String(minutes)) }
        if minutes < 1440 {
            let rest = minutes % 60
            return rest == 0 ? L10n.text("%1$@小时后重置", String(minutes / 60)) : L10n.text("%1$@小时%2$@分后重置", String(minutes / 60), String(rest))
        }
        let hours = (minutes % 1440) / 60
        return hours == 0 ? L10n.text("%1$@天后重置", String(minutes / 1440)) : L10n.text("%1$@天%2$@小时后重置", String(minutes / 1440), String(hours))
    }
}

public struct Snapshot: Equatable {
    public let provider: Provider
    public let accountID: String
    private let fallbackAccountLabel: String
    private let localizedAccountLabel: LocalizedText?
    public var accountLabel: String { localizedAccountLabel?.value ?? fallbackAccountLabel }
    public let metrics: [Metric]
    public let fetchedAt: Date
    public init(provider: Provider, accountID: String, accountLabel: String = "", localizedAccountLabel: LocalizedText? = nil, metrics: [Metric], fetchedAt: Date = Date()) {
        self.provider = provider; self.accountID = accountID; self.fallbackAccountLabel = accountLabel
        self.localizedAccountLabel = localizedAccountLabel
        self.metrics = metrics; self.fetchedAt = fetchedAt
    }
}

public enum UsageError: Error, Equatable, LocalizedError {
    case authentication, notConfigured, invalidData, network, timedOut, accountChanged
    case unavailable(LocalizedText)
    case rateLimited(Date)
    public var errorDescription: String? {
        switch self {
        case .authentication: return L10n.text("登录或 Key 已失效，请重新配置")
        case .notConfigured: return L10n.text("尚未配置")
        case .invalidData: return L10n.text("无法识别额度数据，请稍后重试")
        case .network: return L10n.text("网络连接失败")
        case .timedOut: return L10n.text("读取超时，请稍后重试")
        case .accountChanged: return L10n.text("Codex 账号已切换，请重新刷新")
        case .unavailable(let message): return message.value
        case .rateLimited: return L10n.text("请求过于频繁，稍后自动重试")
        }
    }
}
