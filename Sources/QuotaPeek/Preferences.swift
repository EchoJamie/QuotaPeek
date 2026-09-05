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
    func connection(for provider: Provider, key: String = "") -> Connection? {
        switch provider {
        case .codex: return codexEnabled ? Connection(cliPath: codexPath) : nil
        case .minimax: return key.isEmpty ? nil : Connection(key: key, region: miniMaxRegion, note: miniMaxNote)
        case .deepseek: return key.isEmpty ? nil : Connection(key: key, note: deepSeekNote)
        }
    }
    mutating func updateAPIConnection(_ provider: Provider, region: MiniMaxRegion, note: String) throws {
        switch provider {
        case .codex: throw UsageError.notConfigured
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
