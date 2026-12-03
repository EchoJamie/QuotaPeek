import Foundation
import QuotaPeekCore

struct Preferences: Codable {
    var codexEnabled = true
    var codexPath = ""
    var miniMaxRegion = MiniMaxRegion.china
    var miniMaxNote = ""
    var deepSeekNote = ""
    var pinnedProvider = Provider.codex
    var pinnedMetric = "codex/primary"
    var notificationsEnabled = false
    var quotaThreshold = 20.0
    var cnyThreshold = 10.0
    var usdThreshold = 2.0
    var cardOrder: [Provider]? = nil
    // 可选字段：旧版本配置没有这些键，解码缺省、编码跳过，保持 JSON 原样兼容。
    var antigravityEnabled: Bool? = nil
    var antigravityPath: String? = nil
    func connection(for provider: Provider, key: String = "") -> Connection? {
        switch provider {
        case .codex: return codexEnabled ? Connection(cliPath: codexPath) : nil
        case .minimax: return key.isEmpty ? nil : Connection(key: key, region: miniMaxRegion, note: miniMaxNote)
        case .deepseek: return key.isEmpty ? nil : Connection(key: key, note: deepSeekNote)
        case .antigravity: return (antigravityEnabled ?? false) ? Connection(cliPath: antigravityPath ?? "") : nil
        }
    }
    mutating func updateAPIConnection(_ provider: Provider, region: MiniMaxRegion, note: String) throws {
        switch provider {
        case .codex, .antigravity: throw UsageError.notConfigured
        case .minimax: miniMaxRegion = region; miniMaxNote = note
        case .deepseek: deepSeekNote = note
        }
    }
    static func load() -> Preferences {
        guard let data = UserDefaults.standard.data(forKey: "preferences"),
              let value = try? JSONDecoder().decode(Preferences.self, from: data) else { return Preferences() }
        return value
    }
    func save() { if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "preferences") } }
}

extension Preferences {
    /// 完整卡片顺序：丢弃未知与重复条目，缺失的平台按默认顺序补齐。
    func sanitizedCardOrder() -> [Provider] {
        var order = [Provider]()
        if let cardOrder {
            for provider in cardOrder where Provider.allCases.contains(provider) && !order.contains(provider) {
                order.append(provider)
            }
        }
        for provider in Provider.allCases where !order.contains(provider) { order.append(provider) }
        return order
    }
    /// 面板实际显示的卡片：按用户顺序过滤出已配置的服务商。
    func orderedCards(configured: Set<Provider>) -> [Provider] {
        sanitizedCardOrder().filter { configured.contains($0) }
    }
    /// 把拖拽后的可见顺序写回完整顺序，未配置的平台保持原有槽位；数量不符时忽略本次修改。
    mutating func setCardOrder(visible: [Provider], configured: Set<Provider>) {
        guard visible.count == configured.count else { return }
        var order = sanitizedCardOrder()
        var remaining = visible[...]
        for index in order.indices where configured.contains(order[index]) {
            order[index] = remaining.removeFirst()
        }
        cardOrder = order
    }
}
