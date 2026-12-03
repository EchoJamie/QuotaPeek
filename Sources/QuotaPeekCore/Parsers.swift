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
        guard let n = number(value), n > 0, n < 253_402_300_800_000 else { return nil }
        return Date(timeIntervalSince1970: n > 1_000_000_000_000 ? n / 1000 : n)
    }
    private static func windowTitle(_ minutes: Double?, fallback: LocalizedText) -> LocalizedText {
        guard let minutes, minutes > 0, minutes < 10_000_000 else { return fallback }
        if minutes == 10080 { return LocalizedText("本周额度") }
        if minutes == 1440 { return LocalizedText("每日额度") }
        if minutes.truncatingRemainder(dividingBy: 60) == 0 { return LocalizedText("%1$@小时额度", String(Int(minutes / 60))) }
        return LocalizedText("%1$@分钟额度", String(Int(minutes)))
    }

    public static func codex(_ data: Data, accountID: String, label: String, now: Date = Date()) throws -> Snapshot {
        let root = try object(data)
        let buckets: [(String, [String: Any])]
        if let keyed = root["rateLimitsByLimitId"] as? [String: [String: Any]], !keyed.isEmpty {
            buckets = keyed.sorted { a, b in
                if a.key == "codex" { return b.key != "codex" }
                if b.key == "codex" { return false }
                return a.key < b.key
            }
        } else if let legacy = root["rateLimits"] as? [String: Any] {
            buckets = [(legacy["limitId"] as? String ?? "codex", legacy)]
        } else { throw UsageError.invalidData }
        var metrics: [Metric] = []
        for (bucketID, bucket) in buckets {
            let extra = bucketID != "codex"
            let prefix = extra ? (bucket["limitName"] as? String ?? bucketID) + " · " : ""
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
        let hasGeneral = models.contains { ($0["model_name"] as? String)?.lowercased() == "general" }
        var metrics: [Metric] = []
        var seen = Set<String>()
        for row in models {
            guard let model = row["model_name"] as? String, !model.isEmpty else { continue }
            let lower = model.lowercased()
            let isText = lower == "general" || lower.contains("minimax-m") || lower.hasPrefix("m2.")
            if hasGeneral && isText && lower != "general" { continue }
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
                guard percent != nil || (total ?? 0) > 0 || unlimited else { continue }
                let ratio: Double?
                if let percent, percent >= 0 { ratio = min(100, percent) }
                else if let total, total > 0, let remaining, remaining >= 0 { ratio = min(100, remaining / total * 100) }
                else { ratio = nil }
                let start = epoch(row[weekly ? "weekly_start_time" : "start_time"])
                let end = epoch(row[weekly ? "weekly_end_time" : "end_time"])
                let duration = number(row[weekly ? "weekly_remains_time" : "remains_time"])
                let reset = end ?? duration.flatMap { $0 >= 0 ? now.addingTimeInterval($0 / 1000) : nil }
                let minutes = start.flatMap { s in end.map { $0.timeIntervalSince(s) / 60 } }
                let id = "\(lower)/\(weekly ? "weekly" : "interval")"
                guard seen.insert(id).inserted else { continue }
                let title = weekly ? LocalizedText("本周额度") : windowTitle(minutes, fallback: LocalizedText("当前窗口"))
                metrics.append(Metric(id: id, localizedTitle: title.decorated(prefix: isText ? "" : model + " · "),
                    remainingPercent: unlimited ? nil : ratio, resetsAt: unlimited ? nil : reset,
                    isExtra: !isText, isUnlimited: unlimited))
            }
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
                      text.range(of: #"^-?[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil,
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
        let root = try object(data)
        let command = root["command"] as? [String: Any]
        let payload = (command?["data"] as? [String: Any]) ?? (root["data"] as? [String: Any]) ?? root
        guard command?["name"] as? String == "usage",
              let groups = (payload["groups"] ?? root["groups"]) as? [[String: Any]] else { throw UsageError.invalidData }
        var metrics: [Metric] = []
        var seen = Set<String>()
        for group in groups {
            let name = group["name"] as? String ?? ""
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            let isGemini = name.localizedCaseInsensitiveContains("Gemini")
                || buckets.contains { ($0["id"] as? String)?.hasPrefix("gemini") == true }
            for bucket in buckets {
                guard let window = bucket["window"] as? String, window == "5h" || window == "weekly",
                      let fraction = number(bucket["remaining_fraction"]) else { continue }
                let slot = window == "5h" ? "5h" : "weekly"
                let metricID = "antigravity/" + (isGemini ? "gemini" : "3p") + "-\(slot)"
                guard seen.insert(metricID).inserted else { continue }
                let reset = antigravityReset(bucket["reset_time"])
                // 第三方模型没有用量记录时不显示空额度
                if !isGemini, fraction >= 0.999, reset == nil { continue }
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
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: text), date.timeIntervalSince1970 >= 1_000_000_000 else { return nil }
        return date
    }
}
