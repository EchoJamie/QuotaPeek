import XCTest
@testable import QuotaPeekCore

private final class ResponseFixture: URLProtocol {
    private let lock = NSLock()
    private var stopped = false
    static var onStop: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let mode = request.value(forHTTPHeaderField: "Authorization") ?? ""
        var headers = ["Content-Type": "application/json"]
        if mode.contains("declared") { headers["Content-Length"] = "100000000" }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if mode.contains("cancel") { return }
        if mode.contains("declared") {
            client?.urlProtocol(self, didLoad: Data([32]))
            return
        }
        if mode.contains("stream") {
            DispatchQueue.global().async { [weak self] in
                for _ in 0..<1000 {
                    guard let self else { return }
                    self.lock.lock(); let stopped = self.stopped; self.lock.unlock()
                    if stopped { return }
                    self.client?.urlProtocol(self, didLoad: Data(repeating: 32, count: 8192))
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
        } else {
            client?.urlProtocol(self, didLoad: Data(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"8","granted_balance":"0","topped_up_balance":"8"}]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {
        lock.lock(); stopped = true; lock.unlock()
        Self.onStop?()
    }
}

final class HTTPResourceTests: XCTestCase {
    func testSessionDelegateReleasesAfterSuccessFailureAndCancellation() async throws {
        for mode in ["fixture", "declared", "cancel"] {
            for _ in 0..<10 {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [ResponseFixture.self]
                var request = URLRequest(url: URL(string: "https://example.invalid/fixture")!)
                request.setValue("Bearer " + mode, forHTTPHeaderField: "Authorization")
                var loader: BoundedResponse? = BoundedResponse()
                weak var released = loader
                let task = Task { [loader = loader!] in try await loader.load(request, configuration: configuration) }
                if mode == "cancel" {
                    try await Task.sleep(nanoseconds: 10_000_000)
                    task.cancel()
                }
                _ = try? await task.value
                loader = nil
                for _ in 0..<100 {
                    if released == nil { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                XCTAssertNil(released, "URLSession/delegate 在 \(mode) 后必须释放")
            }
        }
    }
    private func client() -> ProviderClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResponseFixture.self]
        return ProviderClient(configuration: configuration)
    }
    override func tearDown() { ResponseFixture.onStop = nil }

    func testNormalResponseStillParses() async throws {
        let snapshot = try await client().fetch(.deepseek, connection: Connection(key: "fixture"))
        XCTAssertEqual(snapshot.metrics.first?.balance?.total, 8)
    }
    func testOversizedDeclaredResponseCancelsBeforeFullBody() async {
        let stopped = expectation(description: "过大响应终止")
        ResponseFixture.onStop = { stopped.fulfill() }
        do {
            _ = try await client().fetch(.deepseek, connection: Connection(key: "declared"))
            XCTFail("必须拒绝超大响应")
        } catch { XCTAssertEqual(error as? UsageError, .invalidData) }
        await fulfillment(of: [stopped], timeout: 2)
    }
    func testOversizedStreamingResponseCancelsProducer() async {
        let stopped = expectation(description: "超限数据流终止")
        ResponseFixture.onStop = { stopped.fulfill() }
        do {
            _ = try await client().fetch(.deepseek, connection: Connection(key: "stream"))
            XCTFail("必须在流结束前拒绝超大响应")
        } catch { XCTAssertEqual(error as? UsageError, .invalidData) }
        await fulfillment(of: [stopped], timeout: 2)
    }
    func testCancellationStopsPendingResponse() async throws {
        let stopped = expectation(description: "取消终止网络任务")
        ResponseFixture.onStop = { stopped.fulfill() }
        let client = client()
        let task = Task { try await client.fetch(.deepseek, connection: Connection(key: "cancel")) }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("取消不能成功返回") }
        catch { XCTAssertTrue(error is CancellationError) }
        await fulfillment(of: [stopped], timeout: 2)
    }
}
