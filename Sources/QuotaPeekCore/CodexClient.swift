import Foundation
import Darwin

public enum CodexClient {
    public static func locate(customPath: String = "") -> String? {
        if !customPath.isEmpty {
            let path = NSString(string: customPath).expandingTildeInPath
            return FileManager.default.isExecutableFile(atPath: path) ? path : nil
        }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/codex" }
        let candidates = paths + ["/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func fetch(connection: Connection) async throws -> Snapshot {
        guard let path = locate(customPath: connection.cliPath) else {
            throw UsageError.unavailable(LocalizedText("未找到 Codex，请在设置中指定 CLI 路径"))
        }
        let task = Task.detached(priority: .utility) { () throws -> Snapshot in
            let rpc = try RPCProcess(executable: path)
            defer { rpc.close() }
            _ = try rpc.request("initialize", params: ["clientInfo": ["name": "quotapeek", "version": "0.1.2"]], timeout: 20)
            try rpc.notify("initialized")
            let before = try rpc.account()
            let limits = try rpc.request("account/rateLimits/read", timeout: 15)
            let after = try rpc.account()
            guard before.id == after.id else { throw UsageError.accountChanged }
            return try UsageParser.codex(JSONSerialization.data(withJSONObject: limits), accountID: before.id, label: before.label)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
}

private final class RPCProcess {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 0
    private var bytesRead = 0
    private var closed = false

    init(executable: String) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-s", "read-only", "-a", "never", "app-server", "--stdio"]
        process.standardInput = input; process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        do { try process.run() } catch { throw UsageError.unavailable(LocalizedText("无法启动 Codex，请检查 CLI 路径与运行权限")) }
        try? output.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let fd = output.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }
    deinit { close() }
    func close() {
        guard !closed else { return }; closed = true
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        let deadline = Date().addingTimeInterval(1)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        try? output.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
    }
    func notify(_ method: String) throws { try write(["method": method]) }
    private func write(_ message: [String: Any]) throws {
        try Task.checkCancellation()
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        do { try input.fileHandleForWriting.write(contentsOf: data) }
        catch { throw UsageError.unavailable(LocalizedText("Codex 通信已中断")) }
    }
    func request(_ method: String, params: [String: Any]? = nil, timeout: TimeInterval = 12) throws -> [String: Any] {
        nextID += 1
        var message: [String: Any] = ["id": nextID, "method": method]
        if let params { message["params"] = params }
        try write(message)
        let deadline = Date().addingTimeInterval(timeout)
        let fd = output.fileHandleForReading.fileDescriptor
        while Date() < deadline {
            try Task.checkCancellation()
            while let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      (object["id"] as? Int) == nextID else { continue }
                if object["error"] != nil {
                    throw UsageError.unavailable(LocalizedText("Codex 无法读取额度，请确认已登录订阅账号"))
                }
                guard let result = object["result"] as? [String: Any] else { throw UsageError.invalidData }
                return result
            }
            if !process.isRunning { throw UsageError.unavailable(LocalizedText("Codex 已退出，请检查登录状态")) }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 && errno != EINTR { throw UsageError.network }
            if ready > 0 {
                var chunk = [UInt8](repeating: 0, count: 8192)
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count > 0 {
                    bytesRead += count
                    guard bytesRead <= 4_000_000 else { throw UsageError.invalidData }
                    buffer.append(contentsOf: chunk.prefix(count))
                } else if count == 0 { throw UsageError.unavailable(LocalizedText("Codex 已退出，请检查登录状态")) }
                else if errno != EAGAIN && errno != EINTR { throw UsageError.network }
            }
        }
        throw UsageError.timedOut
    }
    func account() throws -> (id: String, label: String) {
        let response = try request("account/read", params: ["refreshToken": false])
        guard let account = response["account"] as? [String: Any] else { throw UsageError.authentication }
        guard account["type"] as? String == "chatgpt" else {
            throw UsageError.unavailable(LocalizedText("请在 Codex 中使用 ChatGPT 订阅账号登录"))
        }
        let email = account["email"] as? String ?? ""
        let plan = account["planType"] as? String ?? ""
        let identity = account["id"] as? String ?? account["accountId"] as? String ?? email
        guard !identity.isEmpty else { throw UsageError.invalidData }
        return (Connection.fingerprint(identity), [email, plan].filter { !$0.isEmpty }.joined(separator: " · "))
    }
}
