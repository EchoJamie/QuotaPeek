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

    enum CodingKeys: String, CodingKey {
        case codexEnabled, codexPath, miniMaxRegion, miniMaxNote, deepSeekNote
        case pinnedProvider, pinnedMetric, notificationsEnabled, quotaThreshold
        case cnyThreshold, usdThreshold, cardOrder, antigravityEnabled, antigravityPath
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        codexEnabled = try container.decodeIfPresent(Bool.self, forKey: .codexEnabled) ?? true
        codexPath = try container.decodeIfPresent(String.self, forKey: .codexPath) ?? ""
        miniMaxRegion = (try container.decodeIfPresent(String.self, forKey: .miniMaxRegion))
            .flatMap(MiniMaxRegion.init(rawValue:)) ?? .china
        miniMaxNote = try container.decodeIfPresent(String.self, forKey: .miniMaxNote) ?? ""
        deepSeekNote = try container.decodeIfPresent(String.self, forKey: .deepSeekNote) ?? ""
        if let rawPinned = try container.decodeIfPresent(String.self, forKey: .pinnedProvider) {
            if let provider = Provider(rawValue: rawPinned) {
                pinnedProvider = provider
                pinnedMetric = try container.decodeIfPresent(String.self, forKey: .pinnedMetric) ?? (provider == .codex ? "codex/primary" : "")
            } else {
                pinnedProvider = .codex
                pinnedMetric = ""
            }
        } else {
            pinnedProvider = .codex
            pinnedMetric = try container.decodeIfPresent(String.self, forKey: .pinnedMetric) ?? "codex/primary"
        }
        notificationsEnabled = try container.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? false
        quotaThreshold = try container.decodeIfPresent(Double.self, forKey: .quotaThreshold) ?? 20.0
        cnyThreshold = try container.decodeIfPresent(Double.self, forKey: .cnyThreshold) ?? 10.0
        usdThreshold = try container.decodeIfPresent(Double.self, forKey: .usdThreshold) ?? 2.0
        cardOrder = (try container.decodeIfPresent([String].self, forKey: .cardOrder))?
            .compactMap(Provider.init(rawValue:))
        antigravityEnabled = try container.decodeIfPresent(Bool.self, forKey: .antigravityEnabled)
        antigravityPath = try container.decodeIfPresent(String.self, forKey: .antigravityPath)
    }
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
    private static func defaultPreferences(hasCodexCLI: () -> Bool) -> Preferences {
        var initial = Preferences()
        if !hasCodexCLI() {
            initial.codexEnabled = false
            initial.pinnedMetric = ""
        }
        return initial
    }
    static func load(from defaults: UserDefaults = .standard, hasCodexCLI: () -> Bool = { CodexClient.locate() != nil }) -> Preferences {
        guard let data = defaults.data(forKey: "preferences"),
              let decoded = try? JSONDecoder().decode(Preferences.self, from: data) else {
            return defaultPreferences(hasCodexCLI: hasCodexCLI)
        }
        return decoded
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
        guard visible.count == configured.count, Set(visible) == configured else { return }
        var order = sanitizedCardOrder()
        var remaining = visible[...]
        for index in order.indices where configured.contains(order[index]) {
            order[index] = remaining.removeFirst()
        }
        cardOrder = order
    }
}
