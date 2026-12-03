import XCTest
@testable import QuotaPeekCore

private final class ProviderFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body: String
        switch (request.url?.host, request.url?.path) {
        case ("www.minimaxi.com", "/v1/token_plan/remains"), ("www.minimax.io", "/v1/token_plan/remains"):
            body = #"{"model_remains":[{"model_name":"general","current_interval_remaining_percent":75}]}"#
        case ("api.deepseek.com", "/user/balance"):
            body = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"8","granted_balance":"0","topped_up_balance":"8"}]}"#
        default:
            client?.urlProtocol(self, didFailWithError: UsageError.invalidData)
            return
        }
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" else {
            client?.urlProtocol(self, didFailWithError: UsageError.authentication)
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                           headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ProviderTests: XCTestCase {
    func testProviderIdentitiesAndAuthenticationRemainCompatible() throws {
        XCTAssertEqual(Provider.allCases.map(\.rawValue), ["codex", "minimax", "deepseek", "antigravity"])
        XCTAssertEqual(Provider.allCases.map(\.title), ["Codex", "MiniMax", "DeepSeek", "Antigravity"])
        XCTAssertEqual(Provider.allCases.filter { $0.authentication == .apiKey }, [.minimax, .deepseek])
        guard case .localCLI = Provider.codex.definition.source else { return XCTFail("Codex 必须保留本机接入") }
        guard case .localCLI = Provider.antigravity.definition.source else { return XCTFail("Antigravity 必须保留本机接入") }
        for provider in Provider.allCases {
            XCTAssertEqual(try JSONDecoder().decode(Provider.self, from: JSONEncoder().encode(provider)), provider)
        }
    }
    func testProviderDispatchUsesMatchingEndpointAndParser() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderFixture.self]
        let client = ProviderClient(configuration: configuration)
        for region in MiniMaxRegion.allCases {
            let miniMax = try await client.fetch(.minimax, connection: Connection(key: "fixture", region: region))
            XCTAssertEqual(miniMax.provider, .minimax)
            XCTAssertEqual(miniMax.metrics.first?.remainingPercent, 75)
            let deepSeek = try await client.fetch(.deepseek, connection: Connection(key: "fixture", region: region))
            XCTAssertEqual(deepSeek.provider, .deepseek)
            XCTAssertEqual(deepSeek.metrics.first?.balance?.total, 8)
        }
    }
    func testWebsitesAndValidationAreProviderSpecific() throws {
        XCTAssertEqual(Provider.minimax.website(connection: Connection(region: .global)).host, "platform.minimax.io")
        XCTAssertEqual(Provider.minimax.website.host, "platform.minimaxi.com")
        XCTAssertEqual(Provider.deepseek.website(connection: Connection(region: .global)), Provider.deepseek.website)
        XCTAssertThrowsError(try Provider.codex.validateAPIKey("fixture"))
        XCTAssertThrowsError(try Provider.minimax.validateAPIKey("sk-api-fixture"))
        XCTAssertNoThrow(try Provider.deepseek.validateAPIKey("sk-api-fixture"))
        for provider in Provider.allCases where provider.authentication == .apiKey {
            XCTAssertThrowsError(try provider.validateAPIKey(""))
            XCTAssertThrowsError(try provider.validateAPIKey("key with spaces"))
            XCTAssertNoThrow(try provider.validateAPIKey("fixture"))
        }
    }
}
