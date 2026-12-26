import Foundation
import CoreFoundation
import Darwin

public enum CodexClient {
    public static func locate(customPath: String = "") -> String? {
        if !customPath.isEmpty {
            return CLIEnvironment.resolveExecutablePath(customPath)
        }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/codex" }
        let candidates = paths + ["/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex", NSHomeDirectory() + "/.local/bin/codex",
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        for candidate in candidates {
            if let resolved = CLIEnvironment.resolveExecutablePath(candidate) {
                return resolved
            }
        }
        return nil
    }

    public static func fetch(connection: Connection) async throws -> Snapshot {
        guard let path = locate(customPath: connection.cliPath) else {
            throw UsageError.unavailable(LocalizedText("未找到 Codex，请在设置中指定 CLI 路径"))
        }
        let clientVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return try await CLIEnvironment.runBlocking { cancellation in
            let rpc = try RPCProcess(executable: path, cancellation: cancellation)
            defer { rpc.close() }
            _ = try rpc.request("initialize", params: ["clientInfo": ["name": "quotapeek", "version": clientVersion]], timeout: 20)
            try rpc.notify("initialized")
            let before = try rpc.account()
            let limits = try rpc.request("account/rateLimits/read", timeout: 15)
            let after = try rpc.account()
            guard before.id == after.id else { throw UsageError.accountChanged }
            return try UsageParser.codex(JSONSerialization.data(withJSONObject: limits), accountID: before.id, label: before.label)
        }
    }
}

private final class RPCProcess {
    private var process: SpawnedProcess?
    private var stdinWriteFD: Int32 = -1
    private var stdoutReadFD: Int32 = -1
    private var stdoutEOF = false
    private var buffer = Data()
    private var nextID = 0
    private var bytesRead = 0
    private var closed = false
    private let cancellation: ProbeCancellation

    init(executable: String, cancellation: ProbeCancellation) throws {
        self.cancellation = cancellation
        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        defer {
            for fd in stdinPipe + stdoutPipe where fd != -1 { Darwin.close(fd) }
        }
        guard pipe(&stdinPipe) == 0, pipe(&stdoutPipe) == 0 else {
            throw UsageError.unavailable(LocalizedText("无法启动 Codex，请检查 CLI 路径与运行权限"))
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        CLIEnvironment.spawnWorkingDirectoryAction(&actions, directory: FileManager.default.temporaryDirectory.path)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let arguments = ["-s", "read-only", "-a", "never", "app-server", "--stdio"]
        let spawned = try CLIEnvironment.spawnProcessGroup(
            executable: executable,
            arguments: arguments,
            fileActions: &actions,
            attr: &attr,
            environment: CLIEnvironment.augmentedEnvironment(executablePath: executable),
            cancellation: cancellation,
            launchError: .unavailable(LocalizedText("无法启动 Codex，请检查 CLI 路径与运行权限"))
        )
        Darwin.close(stdinPipe[0]); stdinPipe[0] = -1
        Darwin.close(stdoutPipe[1]); stdoutPipe[1] = -1
        process = spawned
        stdinWriteFD = stdinPipe[1]; stdinPipe[1] = -1
        stdoutReadFD = stdoutPipe[0]; stdoutPipe[0] = -1
        _ = fcntl(stdinWriteFD, F_SETNOSIGPIPE, 1)
        _ = fcntl(stdoutReadFD, F_SETFL, fcntl(stdoutReadFD, F_GETFL) | O_NONBLOCK)
    }

    deinit { close() }

    func close() {
        guard !closed else { return }
        closed = true
        if stdinWriteFD != -1 {
            Darwin.close(stdinWriteFD)
            stdinWriteFD = -1
        }
        if let process {
            let deadline = CLIEnvironment.monotonicNow() + 0.5
            var reaped = false
            while CLIEnvironment.monotonicNow() < deadline {
                switch CLIEnvironment.pollReap(process) {
                case .exited, .alreadyReaped:
                    reaped = true
                case .stillRunning:
                    break
                }
                if reaped { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            if reaped {
                CLIEnvironment.cleanupResidualProcessGroup(process)
            } else {
                CLIEnvironment.terminateProcessGroup(process, termGrace: 1)
            }
            CLIEnvironment.unregisterProcessGroup(process)
            self.process = nil
        }
        if stdoutReadFD != -1 {
            Darwin.close(stdoutReadFD)
            stdoutReadFD = -1
        }
    }

    func notify(_ method: String) throws { try write(["method": method]) }

    private func write(_ message: [String: Any]) throws {
        if cancellation.isCancelled { throw CancellationError() }
        guard stdinWriteFD != -1 else { throw UsageError.unavailable(LocalizedText("Codex 通信已中断")) }
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                if cancellation.isCancelled { throw CancellationError() }
                let written = Darwin.write(stdinWriteFD, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    throw UsageError.unavailable(LocalizedText("Codex 通信已中断"))
                }
            }
        }
    }

    private func parseResponse(from line: Data, expectedID: Int) throws -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["method"] == nil,
              let rawID = object["id"] as? NSNumber,
              CFGetTypeID(rawID) != CFBooleanGetTypeID(),
              rawID.doubleValue == Double(expectedID) else { return nil }
        if let errorValue = object["error"], !(errorValue is NSNull) {
            let message: String
            if let dict = errorValue as? [String: Any], let text = dict["message"] as? String {
                message = text
            } else if let text = errorValue as? String {
                message = text
            } else {
                message = ""
            }
            if ["timed out", "timeout", "deadline exceeded"]
                .contains(where: { message.containsASCIICaseInsensitive($0) }) {
                throw UsageError.timedOut
            }
            if ["authentication", "unauthorized", "unauthenticated", "not logged in"]
                .contains(where: { message.containsASCIICaseInsensitive($0) }) {
                throw UsageError.authentication
            }
            throw UsageError.unavailable(LocalizedText("Codex 无法读取额度，请确认已登录订阅账号"))
        }
        guard let result = object["result"] as? [String: Any] else { throw UsageError.invalidData }
        return result
    }

    private func extractResponse(expectedID: Int) throws -> [String: Any]? {
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if let result = try parseResponse(from: line, expectedID: expectedID) {
                return result
            }
        }
        return nil
    }

    func request(_ method: String, params: [String: Any]? = nil, timeout: TimeInterval = 12) throws -> [String: Any] {
        nextID += 1
        var message: [String: Any] = ["id": nextID, "method": method]
        if let params { message["params"] = params }
        try write(message)
        let deadline = CLIEnvironment.monotonicNow() + timeout
        while true {
            if cancellation.isCancelled { throw CancellationError() }
            if let result = try extractResponse(expectedID: nextID) { return result }
            if stdoutEOF {
                if !buffer.isEmpty {
                    let trailing = buffer
                    buffer.removeAll()
                    if let result = try parseResponse(from: trailing, expectedID: nextID) {
                        return result
                    }
                }
                throw UsageError.unavailable(LocalizedText("Codex 已退出，请检查登录状态"))
            }
            let remaining = deadline - CLIEnvironment.monotonicNow()
            if remaining <= 0 { throw UsageError.timedOut }
            let pollTimeout = Int32(max(1, min(50, Int((remaining * 1000).rounded(.up)))))
            var descriptor = pollfd(fd: stdoutReadFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, pollTimeout)
            if ready < 0 && errno != EINTR { throw UsageError.network }
            if ready > 0 && descriptor.revents & (Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR)) != 0 {
                var chunk = [UInt8](repeating: 0, count: 8192)
                while true {
                    let count = Darwin.read(stdoutReadFD, &chunk, chunk.count)
                    if count > 0 {
                        bytesRead += count
                        guard bytesRead <= 4_000_000 else { throw UsageError.invalidData }
                        buffer.append(contentsOf: chunk.prefix(count))
                    } else if count == 0 {
                        stdoutEOF = true
                        break
                    } else if errno == EINTR {
                        continue
                    } else if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    } else {
                        throw UsageError.network
                    }
                }
            }
        }
    }

    func account() throws -> (id: String, label: String) {
        let response = try request("account/read", params: ["refreshToken": false])
        guard let rawAccount = response["account"] else { throw UsageError.invalidData }
        guard !(rawAccount is NSNull) else { throw UsageError.authentication }
        guard let account = rawAccount as? [String: Any] else { throw UsageError.invalidData }
        guard account["type"] as? String == "chatgpt" else {
            throw UsageError.unavailable(LocalizedText("请在 Codex 中使用 ChatGPT 订阅账号登录"))
        }
        let email = account["email"] as? String ?? ""
        let plan = account["planType"] as? String ?? ""
        let identity = [account["id"] as? String, account["accountId"] as? String, email]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        guard !identity.isEmpty else { throw UsageError.invalidData }
        return (Connection.fingerprint(identity), [email, plan].filter { !$0.isEmpty }.joined(separator: " · "))
    }
}
