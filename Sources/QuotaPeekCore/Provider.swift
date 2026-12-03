import Foundation

public enum Provider: String, CaseIterable, Codable, Identifiable {
    case codex, minimax, deepseek, antigravity
    public var id: String { rawValue }
    public var title: String { definition.title }
    public var website: URL { website(connection: Connection()) }
    public func website(connection: Connection) -> URL { definition.website(connection) }
    public var authentication: ProviderAuthentication {
        switch definition.source {
        case .localCLI: return .localCLI
        case .http: return .apiKey
        }
    }

    public func validateAPIKey(_ key: String) throws {
        guard authentication == .apiKey else { throw UsageError.notConfigured }
        guard !key.isEmpty else { throw UsageError.unavailable(LocalizedText("请填写 %1$@ 的 Key", title)) }
        guard !key.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw UsageError.unavailable(LocalizedText("Key 中不能包含空白字符"))
        }
        try definition.validateKey(key)
    }

    var definition: ProviderDefinition {
        switch self {
        case .codex: return .codex
        case .minimax: return .miniMax
        case .deepseek: return .deepSeek
        case .antigravity: return .antigravity
        }
    }
}

public enum ProviderAuthentication { case localCLI, apiKey }

enum ProviderSource {
    case localCLI(fetch: (Connection) async throws -> Snapshot)
    case http(endpoint: (Connection) -> URL, parse: (Data, Connection) throws -> Snapshot)
}

struct ProviderDefinition {
    let title: String
    let website: (Connection) -> URL
    let source: ProviderSource
    var validateKey: (String) throws -> Void = { _ in }

    static let codex = ProviderDefinition(
        title: "Codex",
        website: { _ in URL(string: "https://chatgpt.com/codex/settings/usage")! },
        source: .localCLI(fetch: { try await CodexClient.fetch(connection: $0) })
    )
    static let miniMax = ProviderDefinition(
        title: "MiniMax",
        website: { $0.region.website },
        source: .http(endpoint: { $0.region.endpoint }, parse: { try UsageParser.miniMax($0, connection: $1) }),
        validateKey: { key in
            if key.hasPrefix("sk-api-") {
                throw UsageError.unavailable(LocalizedText("请使用 Token Plan 订阅 Key，而非普通 API Key"))
            }
        }
    )
    static let deepSeek = ProviderDefinition(
        title: "DeepSeek",
        website: { _ in URL(string: "https://platform.deepseek.com/usage")! },
        source: .http(endpoint: { _ in URL(string: "https://api.deepseek.com/user/balance")! },
                      parse: { try UsageParser.deepSeek($0, connection: $1) })
    )
    static let antigravity = ProviderDefinition(
        title: "Antigravity",
        website: { _ in URL(string: "https://antigravity.google/")! },
        source: .localCLI(fetch: { try await AntigravityClient.fetch(connection: $0) })
    )
}
