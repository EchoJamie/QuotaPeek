import Foundation
import CoreFoundation

public enum UsageParser {
    private static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UsageError.invalidData }
        return value
    }
    private static func number(_ value: Any?) -> Double? {
        let result: Double?
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { result = n.doubleValue }
        else if let s = value as? String { result = Double(s) }
        else { result = nil }
        return result.flatMap { $0.isFinite ? $0 : nil }
    }
    private static func epoch(_ value: Any?) -> Date? {
        guard let n = number(value), n > 0 else { return nil }
        let seconds = n > 1_000_000_000_000 ? n / 1000 : n
        guard seconds > 0, seconds < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
    private static let maxFutureInterval: TimeInterval = 10 * 365 * 24 * 3600

    private static func windowTitle(_ minutes: Double?, fallback: LocalizedText) -> LocalizedText {
        guard let minutes, minutes.isFinite, minutes > 0, minutes < 10_000_000 else { return fallback }
        let rounded = Int(minutes.rounded())
        guard rounded > 0, rounded < 10_000_000 else { return fallback }
        if rounded == 10080 { return LocalizedText("本周额度") }
        if rounded == 1440 { return LocalizedText("每日额度") }
        if rounded % 60 == 0 { return LocalizedText("%1$@小时额度", String(rounded / 60)) }
        return LocalizedText("%1$@分钟额度", String(rounded))
    }

    public static func codex(_ data: Data, accountID: String, label: String, now: Date = Date()) throws -> Snapshot {
        let root = try object(data)
        let buckets: [(String, [String: Any])]
        if let rawKeyed = root["rateLimitsByLimitId"] as? [String: Any] {
            let keyed = rawKeyed.compactMapValues { $0 as? [String: Any] }
            if !keyed.isEmpty {
                buckets = keyed.sorted { a, b in
                    if a.key == "codex" { return b.key != "codex" }
                    if b.key == "codex" { return false }
                    return a.key < b.key
                }
            } else if let legacy = root["rateLimits"] as? [String: Any] {
                let rawID = (legacy["limitId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                buckets = [(rawID.isEmpty ? "codex" : rawID, legacy)]
            } else { throw UsageError.invalidData }
        } else if let legacy = root["rateLimits"] as? [String: Any] {
            let rawID = (legacy["limitId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            buckets = [(rawID.isEmpty ? "codex" : rawID, legacy)]
        } else { throw UsageError.invalidData }
        var metrics: [Metric] = []
        for (bucketID, bucket) in buckets {
            let extra = bucketID != "codex"
            let rawLimitName = (bucket["limitName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let prefix = extra ? (rawLimitName.isEmpty ? bucketID : rawLimitName) + " · " : ""
            for key in ["primary", "secondary"] {
                guard let window = bucket[key] as? [String: Any] else { continue }
                let used = number(window["usedPercent"])
                let remaining = used.flatMap { $0 >= 0 ? max(0, min(100, 100 - $0)) : nil }
                metrics.append(Metric(id: "\(bucketID)/\(key)",
                    localizedTitle: windowTitle(number(window["windowDurationMins"]), fallback: key == "primary" ? LocalizedText("当前窗口") : LocalizedText("另一额度窗口")).decorated(prefix: prefix),
                    remainingPercent: remaining, resetsAt: epoch(window["resetsAt"]), isExtra: extra))
            }
        }
        guard !metrics.isEmpty else { throw UsageError.unavailable(LocalizedText("当前账号未提供订阅额度窗口")) }
        return Snapshot(provider: .codex, accountID: accountID, accountLabel: label, metrics: metrics, fetchedAt: now)
    }

    public static func miniMax(_ data: Data, connection: Connection, now: Date = Date()) throws -> Snapshot {
        let root = try object(data)
        let payload = root["data"] as? [String: Any] ?? root
        for envelope in [root, payload] {
            if let status = envelope["base_resp"] as? [String: Any], let code = number(status["status_code"]), code != 0 {
                if code == 1004 || code == 401 || code == 403 { throw UsageError.authentication }
                throw UsageError.unavailable(LocalizedText("MiniMax 暂时无法提供套餐额度"))
            }
        }
        guard let models = payload["model_remains"] as? [[String: Any]], !models.isEmpty else { throw UsageError.invalidData }
        var parsed: [(isGeneral: Bool, isText: Bool, model: String, id: String, baseTitle: LocalizedText, remainingPercent: Double?, resetsAt: Date?, isExtra: Bool, isUnlimited: Bool)] = []
        var seen = Set<String>()
        for row in models {
            guard let model = row["model_name"] as? String, !model.isEmpty else { continue }
            let lower = model.lowercased()
            let isGeneral = lower == "general"
            let isText = isGeneral || lower.contains("minimax-m") || lower.hasPrefix("m2.")
            for weekly in [false, true] {
                let prefix = weekly ? "current_weekly_" : "current_interval_"
                let status = number(row[prefix + "status"])
                let percent = number(row[prefix + "remaining_percent"])
                let total = number(row[prefix + "total_count"])
                let remaining = number(row[prefix + "usage_count"])
                let unlimited = status == 3 && weekly && isText && (percent ?? -1) >= 100
                if status == 3 && !unlimited { continue }
                if let status, status != 1 && status != 3 { continue }
                if weekly && !isText { continue }
                let ratio: Double?
                if let percent, percent >= 0 { ratio = min(100, percent) }
                else if let total, total > 0, let remaining, remaining >= 0 { ratio = min(100, remaining / total * 100) }
                else { ratio = nil }
                if !unlimited && ratio == nil { continue }
                let start = epoch(row[weekly ? "weekly_start_time" : "start_time"])
                let end = epoch(row[weekly ? "weekly_end_time" : "end_time"])
                let duration = number(row[weekly ? "weekly_remains_time" : "remains_time"])
                let reset = end ?? duration.flatMap {
                    $0 > 0 && $0 <= maxFutureInterval * 1000 ? now.addingTimeInterval($0 / 1000) : nil
                }
                let minutes = start.flatMap { s in end.map { $0.timeIntervalSince(s) / 60 } }
                let id = "\(lower)/\(weekly ? "weekly" : "interval")"
                guard seen.insert(id).inserted else { continue }
                let title = weekly ? LocalizedText("本周额度") : windowTitle(minutes, fallback: LocalizedText("当前窗口"))
                parsed.append((
                    isGeneral: isGeneral,
                    isText: isText,
                    model: model,
                    id: id,
                    baseTitle: title,
                    remainingPercent: unlimited ? nil : ratio,
                    resetsAt: unlimited ? nil : reset,
                    isExtra: !isText,
                    isUnlimited: unlimited
                ))
            }
        }
        let hasGeneralMetrics = parsed.contains { $0.isGeneral }
        let fallbackTextModels = Set(parsed.filter { !$0.isGeneral && $0.isText }.map { $0.model.lowercased() })
        let prefixFallbackText = !hasGeneralMetrics && fallbackTextModels.count > 1
        let metrics = parsed.compactMap { entry -> Metric? in
            if hasGeneralMetrics && entry.isText && !entry.isGeneral { return nil }
            let title = (!entry.isText || (prefixFallbackText && !entry.isGeneral))
                ? entry.baseTitle.decorated(prefix: entry.model + " · ")
                : entry.baseTitle
            return Metric(id: entry.id, localizedTitle: title, remainingPercent: entry.remainingPercent,
                          resetsAt: entry.resetsAt, isExtra: entry.isExtra, isUnlimited: entry.isUnlimited)
        }
        guard !metrics.isEmpty else { throw UsageError.unavailable(LocalizedText("当前 Key 未提供可用的套餐额度")) }
        return Snapshot(provider: .minimax, accountID: connection.identity,
            accountLabel: connection.note,
            localizedAccountLabel: connection.note.isEmpty ? LocalizedText(connection.region == .china ? "国内站" : "国际站").decorated(suffix: " · Token Plan") : nil,
            metrics: metrics, fetchedAt: now)
    }

    public static func deepSeek(_ data: Data, connection: Connection, now: Date = Date()) throws -> Snapshot {
        let root = try object(data)
        guard let available = root["is_available"] as? NSNumber, CFGetTypeID(available) == CFBooleanGetTypeID(),
              let entries = root["balance_infos"] as? [[String: Any]], !entries.isEmpty else { throw UsageError.invalidData }
        var metrics: [Metric] = []
        var seen = Set<String>()
        for row in entries {
            guard let currency = row["currency"] as? String, ["CNY", "USD"].contains(currency), seen.insert(currency).inserted else {
                throw UsageError.invalidData
            }
            func money(_ key: String) throws -> Decimal {
                guard let text = row[key] as? String,
                      text.range(of: #"\A-?[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil,
                      let amount = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), !amount.isNaN else {
                    throw UsageError.invalidData
                }
                return amount
            }
            let balance = try Balance(currency: currency, total: money("total_balance"), granted: money("granted_balance"),
                toppedUp: money("topped_up_balance"), isAvailable: available.boolValue)
            metrics.append(Metric(id: currency, localizedTitle: LocalizedText(currency == "CNY" ? "人民币余额" : "美元余额"), balance: balance))
        }
        return Snapshot(provider: .deepseek, accountID: connection.identity,
            accountLabel: connection.note, localizedAccountLabel: connection.note.isEmpty ? LocalizedText("API 账户余额") : nil,
            metrics: metrics, fetchedAt: now)
    }

    /// 解析官方 agy CLI `agy -p /usage --output-format json` 的输出。
    /// 未使用的配额桶可能携带 epoch-0 滚动占位重置时间，按"无重置"处理；
    /// Claude/GPT 分组只在有过用量记录（非占位）时展示。
    public static func antigravity(_ data: Data, now: Date = Date()) throws -> Snapshot {
        try antigravity(root: object(data), now: now)
    }

    static func antigravity(root: [String: Any], now: Date = Date()) throws -> Snapshot {
        if let level = root["level"], !(level is NSNull) { throw UsageError.invalidData }
        if let severity = root["severity"], !(severity is NSNull) { throw UsageError.invalidData }
        if let status = root["status"] as? String, status.equalsASCIICaseInsensitive("ERROR") { throw UsageError.invalidData }
        if let error = root["error"], !(error is NSNull) { throw UsageError.invalidData }
        if let errors = root["errors"] as? [String],
           errors.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { throw UsageError.invalidData }
        let command = root["command"] as? [String: Any]
        if let command, command["name"] as? String != "usage" { throw UsageError.invalidData }
        let payload = (command?["data"] as? [String: Any]) ?? (root["data"] as? [String: Any]) ?? root
        guard let groups = (payload["groups"] ?? root["groups"]) as? [[String: Any]] else { throw UsageError.invalidData }
        var metrics: [Metric] = []
        var seen = Set<String>()
        for group in groups {
            let name = group["name"] as? String ?? ""
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            let isGemini = name.containsASCIICaseInsensitive("Gemini")
                || buckets.contains { ($0["id"] as? String)?.hasPrefix("gemini") == true }
            for bucket in buckets {
                guard let window = bucket["window"] as? String, window == "5h" || window == "weekly",
                      let fraction = number(bucket["remaining_fraction"]), fraction >= 0 else { continue }
                let reset = antigravityReset(bucket["reset_time"])
                // 第三方模型没有用量记录时不显示空额度，也不占用 seen 槽位
                if !isGemini, fraction >= 0.999, reset == nil { continue }
                let slot = window == "5h" ? "5h" : "weekly"
                let metricID = "antigravity/" + (isGemini ? "gemini" : "3p") + "-\(slot)"
                guard seen.insert(metricID).inserted else { continue }
                let remaining = max(0, min(1, fraction)) * 100
                metrics.append(Metric(id: metricID,
                    localizedTitle: LocalizedText(window == "5h" ? "5小时额度" : "本周额度").decorated(prefix: isGemini ? "" : "Claude / GPT · "),
                    remainingPercent: remaining, resetsAt: reset))
            }
        }
        guard !metrics.isEmpty else { throw UsageError.unavailable(LocalizedText("Antigravity 未提供可用额度窗口")) }
        return Snapshot(provider: .antigravity, accountID: "agy", metrics: metrics, fetchedAt: now)
    }
    private static func antigravityReset(_ value: Any?) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        guard let date = fractional.date(from: text) ?? standard.date(from: text),
              date.timeIntervalSince1970 >= 1_000_000_000 else { return nil }
        return date
    }
}
