import Foundation

final class BoundedResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let limit = 2_000_000
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var data = Data()
    private var finished = false

    func load(_ request: URLRequest, configuration: URLSessionConfiguration) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                let task = session.dataTask(with: request)
                self.task = task
                task.resume()
                lock.unlock()
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        let session = session
        self.continuation = nil
        self.session = nil
        task = nil
        response = nil
        data = Data()
        lock.unlock()
        // URLSession 强持有 delegate，所有结束路径都必须解除这条引用。
        session?.invalidateAndCancel()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(.failure(UsageError.network)); return
        }
        let declaredLength = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? -1
        guard response.expectedContentLength <= limit, declaredLength <= limit else {
            finish(.failure(UsageError.invalidData)); completionHandler(.cancel); return
        }
        lock.lock()
        let active = !finished
        if active { self.response = response }
        lock.unlock()
        completionHandler(active ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let exceeded = chunk.count > limit - data.count
        if !exceeded { data.append(chunk) }
        lock.unlock()
        if exceeded { finish(.failure(UsageError.invalidData)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result: Result<(Data, HTTPURLResponse), Error>
        if let error { result = .failure(error) }
        else if let response { result = .success((data, response)) }
        else { result = .failure(UsageError.network) }
        lock.unlock()
        finish(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        func effectivePort(for url: URL?) -> Int? {
            guard let url else { return nil }
            if let port = url.port { return port }
            switch url.scheme?.lowercased() {
            case "https": return 443
            case "http": return 80
            default: return nil
            }
        }
        guard request.url?.scheme?.lowercased() == "https",
              request.url?.host?.lowercased() == task.originalRequest?.url?.host?.lowercased(),
              effectivePort(for: request.url) == effectivePort(for: task.originalRequest?.url) else {
            finish(.failure(UsageError.unavailable(LocalizedText("接口地址发生跳转，请检查站点或更新应用"))))
            completionHandler(nil); return
        }
        completionHandler(request)
    }
}

public struct ProviderClient {
    private let configuration: URLSessionConfiguration
    public init() { configuration = .ephemeral }
    init(configuration: URLSessionConfiguration) { self.configuration = configuration }
    public func fetch(_ provider: Provider, connection: Connection) async throws -> Snapshot {
        switch provider.definition.source {
        case .localCLI(let fetch):
            return try await fetch(connection)
        case .http(let endpoint, let parse):
            let data = try await fetchHTTP(endpoint(connection), connection: connection)
            return try parse(data, connection)
        }
    }
    private func fetchHTTP(_ url: URL, connection: Connection) async throws -> Data {
        guard !connection.key.isEmpty else { throw UsageError.notConfigured }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + connection.key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        let config = configuration.copy() as! URLSessionConfiguration
        config.timeoutIntervalForResource = 25
        config.httpCookieStorage = nil
        config.urlCache = nil
        do {
            let (data, response) = try await BoundedResponse().load(request, configuration: config)
            try Task.checkCancellation()
            switch response.statusCode {
            case 200: break
            case 401, 403: throw UsageError.authentication
            case 429: throw UsageError.rateLimited(Self.retryDate(response.value(forHTTPHeaderField: "Retry-After")))
            case 300..<400: throw UsageError.unavailable(LocalizedText("接口地址发生跳转，请检查站点或更新应用"))
            case 404: throw UsageError.unavailable(LocalizedText("未找到额度接口，请检查服务商配置或更新应用"))
            default: throw UsageError.unavailable(LocalizedText("服务暂时不可用（HTTP %1$@）", String(response.statusCode)))
            }
            return data
        } catch is CancellationError { throw CancellationError() }
        catch let error as UsageError { throw error }
        catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw error.code == .timedOut ? UsageError.timedOut : UsageError.network
        } catch { throw UsageError.network }
    }
    public static let maximumRetryInterval: TimeInterval = 3600

    public static func retryDate(_ value: String?, now: Date = Date()) -> Date {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty, let seconds = Double(trimmed), seconds.isFinite, seconds >= 0 {
            return now.addingTimeInterval(min(maximumRetryInterval, max(1, seconds)))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        if !trimmed.isEmpty, let date = formatter.date(from: trimmed) {
            if date > now {
                return now.addingTimeInterval(min(maximumRetryInterval, max(1, date.timeIntervalSince(now))))
            }
            return now.addingTimeInterval(1)
        }
        return now.addingTimeInterval(300)
    }
}
