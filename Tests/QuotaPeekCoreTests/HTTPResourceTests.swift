import XCTest
@testable import QuotaPeekCore

private final class ResponseFixture: URLProtocol {
    private let streamQueueKey = DispatchSpecificKey<UInt8>()
    private let streamQueue = DispatchQueue(label: "com.jamie.quotapeek.http-fixture-stream")
    private var streamTimer: DispatchSourceTimer?
    private var stopped = false
    static var onStop: (() -> Void)?
    override init(request: URLRequest, cachedResponse: CachedURLResponse?, client: (any URLProtocolClient)?) {
        super.init(request: request, cachedResponse: cachedResponse, client: client)
        streamQueue.setSpecific(key: streamQueueKey, value: 1)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let mode = request.value(forHTTPHeaderField: "Authorization") ?? ""
        var headers = ["Content-Type": "application/json"]
        if mode.contains("redirect-same-origin") {
            if request.url?.path == "/user/balance" {
                headers["Location"] = "https://api.deepseek.com/v2/balance"
                let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: headers)!
                var next = URLRequest(url: URL(string: headers["Location"]!)!)
                next.setValue(mode, forHTTPHeaderField: "Authorization")
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"12","granted_balance":"0","topped_up_balance":"12"}]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if mode.contains("status-302-noloc") {
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if mode.contains("redirect-cross-host") {
            headers["Location"] = "https://other.example.invalid/user/balance"
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: headers["Location"]!)!), redirectResponse: response)
            return
        }
        if mode.contains("redirect-downgrade") {
            headers["Location"] = "http://api.deepseek.com/user/balance"
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: headers["Location"]!)!), redirectResponse: response)
            return
        }
        if mode.contains("redirect-cross-port") {
            headers["Location"] = "https://api.deepseek.com:8443/user/balance"
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: headers["Location"]!)!), redirectResponse: response)
            return
        }
        if mode.contains("status-401") || mode.contains("status-403") {
            let code = mode.contains("status-401") ? 401 : 403
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if mode.contains("status-404") || mode.contains("status-500") {
            let code = mode.contains("status-404") ? 404 : 500
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if mode.contains("status-429") {
            headers["Retry-After"] = "999999"
            let response = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if mode.contains("declared") { headers["Content-Length"] = "100000000" }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if mode.contains("cancel") { return }
        if mode.contains("declared") {
            client?.urlProtocol(self, didLoad: Data([32]))
            return
        }
        if mode.contains("stream") {
            streamQueue.async { [weak self] in
                guard let self, !self.stopped else { return }
                let timer = DispatchSource.makeTimerSource(queue: self.streamQueue)
                var remaining = 1000
                timer.schedule(deadline: .now(), repeating: .milliseconds(2))
                timer.setEventHandler { [weak self] in
                    guard let self, !self.stopped, remaining > 0 else {
                        self?.streamTimer?.cancel()
                        self?.streamTimer = nil
                        return
                    }
                    remaining -= 1
                    self.client?.urlProtocol(self, didLoad: Data(repeating: 32, count: 8192))
                }
                self.streamTimer = timer
                timer.resume()
            }
        } else {
            client?.urlProtocol(self, didLoad: Data(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"8","granted_balance":"0","topped_up_balance":"8"}]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {
        let stop = {
            self.stopped = true
            self.streamTimer?.cancel()
            self.streamTimer = nil
        }
        if DispatchQueue.getSpecific(key: streamQueueKey) != nil {
            stop()
        } else {
            streamQueue.sync(execute: stop)
        }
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

    func testStatusCodesAndRetryAfterBounds() async {
        for key in ["status-401", "status-403"] {
            do {
                _ = try await client().fetch(.deepseek, connection: Connection(key: key))
                XCTFail("\(key) 应当抛 authentication")
            } catch { XCTAssertEqual(error as? UsageError, .authentication) }
        }
        for key in ["status-404", "status-500"] {
            do {
                _ = try await client().fetch(.deepseek, connection: Connection(key: key))
                XCTFail("\(key) 应当抛 unavailable")
            } catch let error as UsageError {
                guard case .unavailable = error else { return XCTFail("\(key) 错误类型不对：\(error)") }
            } catch { XCTFail("\(error)") }
        }
        do {
            _ = try await client().fetch(.deepseek, connection: Connection(key: "status-429"))
            XCTFail("429 应当抛 rateLimited")
        } catch let error as UsageError {
            guard case .rateLimited(let date) = error else { return XCTFail("\(error)") }
            XCTAssertLessThanOrEqual(date.timeIntervalSinceNow, ProviderClient.maximumRetryInterval + 5)
        } catch { XCTFail("\(error)") }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(ProviderClient.retryDate(" 45 ", now: now), now.addingTimeInterval(45))
        XCTAssertEqual(ProviderClient.retryDate("999999999", now: now), now.addingTimeInterval(ProviderClient.maximumRetryInterval))
        XCTAssertEqual(ProviderClient.retryDate("1e308", now: now), now.addingTimeInterval(ProviderClient.maximumRetryInterval))
        XCTAssertEqual(ProviderClient.retryDate("Thu, 01 Jan 1970 00:00:00 GMT", now: now), now.addingTimeInterval(1))
        XCTAssertEqual(ProviderClient.retryDate("Thu, 01 Jan 2099 00:00:00 GMT", now: now), now.addingTimeInterval(ProviderClient.maximumRetryInterval))
    }

    func testRedirectGuardsBlockCrossHostDowngradeAndCrossPort() async throws {
        for key in ["redirect-cross-host", "redirect-downgrade", "redirect-cross-port", "status-302-noloc"] {
            do {
                _ = try await client().fetch(.deepseek, connection: Connection(key: key))
                XCTFail("\(key) 应当拒绝跳转")
            } catch let error as UsageError {
                guard case .unavailable = error else { return XCTFail("\(key) 错误类型不对：\(error)") }
            } catch { XCTFail("\(error)") }
        }
        // 同源 HTTPS 重定向放行
        let redirected = try await client().fetch(.deepseek, connection: Connection(key: "redirect-same-origin"))
        XCTAssertEqual(redirected.metrics.first?.balance?.total, 12)
        // 空 Key 报 notConfigured
        do {
            _ = try await client().fetch(.deepseek, connection: Connection(key: ""))
            XCTFail("空 Key 应当报 notConfigured")
        } catch let error as UsageError {
            XCTAssertEqual(error, .notConfigured)
        }
    }
}
