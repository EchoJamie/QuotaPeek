import Foundation
import Darwin

public enum AntigravityClient {
    public static func locate(customPath: String = "") -> String? {
        if !customPath.isEmpty {
            let path = NSString(string: customPath).expandingTildeInPath
            return FileManager.default.isExecutableFile(atPath: path) ? path : nil
        }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/agy" }
        let candidates = paths + [NSHomeDirectory() + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func fetch(connection: Connection) async throws -> Snapshot {
        guard let path = locate(customPath: connection.cliPath) else {
            throw UsageError.unavailable(LocalizedText("未找到 Antigravity CLI（agy），请先安装并登录"))
        }
        let task = Task.detached(priority: .utility) { () throws -> Snapshot in
            let probe = try AntigravityProbe.run(executable: path, timeout: 45)
            return try AntigravityClient.interpret(probe)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    /// 判读探针结果。agy 会在 2-3 秒内先输出 JSON，但进程退出可能拖到数十秒，
    /// 因此拿到完整输出行即视为成功；未登录时 agy 会挂起约 60 秒等待授权，超时按登录问题处理。
    static func interpret(_ probe: AntigravityProbe) throws -> Snapshot {
        if !probe.outputLine.isEmpty {
            let line = probe.outputLine
            if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
                if object["status"] as? String == "ERROR" {
                    let message = (object["error"] as? String) ?? probe.stderrText
                    if message.localizedCaseInsensitiveContains("authentication") { throw UsageError.authentication }
                    throw message.localizedCaseInsensitiveContains("Gemini API key")
                        ? UsageError.unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录"))
                        : UsageError.unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试"))
                }
                return try UsageParser.antigravity(Data(line.utf8))
            }
        }
        if probe.timedOut { throw UsageError.authentication }
        let output = probe.stderrText + probe.outputLine
        throw output.localizedCaseInsensitiveContains("Gemini API key")
            ? UsageError.unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录"))
            : UsageError.unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试"))
    }
}

/// 一次 agy 只读探针的产物：`outputLine` 是 stdout 首行（单个 JSON 对象）。
struct AntigravityProbe {
    let outputLine: String
    let stderrText: String
    let exitCode: Int32?
    let timedOut: Bool

    init(outputLine: String, stderrText: String, exitCode: Int32?, timedOut: Bool) {
        self.outputLine = outputLine; self.stderrText = stderrText; self.exitCode = exitCode; self.timedOut = timedOut
    }

    /// 拉起独立进程组的 agy，增量读取输出；拿到完整 JSON 行即终止整个进程组，
    /// 避免内嵌 language_server 缓慢退出拖住刷新，也防止其残留为孤儿进程。
    static func run(executable: String, timeout: TimeInterval) throws -> AntigravityProbe {
        var stdoutPipe: [Int32] = [0, 0]
        var stderrPipe: [Int32] = [0, 0]
        guard pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
            throw UsageError.unavailable(LocalizedText("无法启动 Antigravity CLI，请检查 CLI 路径与运行权限"))
        }
        defer {
            for fd in stdoutPipe + stderrPipe where fd != -1 { close(fd) }
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], 2)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // 新进程组 + 默认关闭继承句柄，仅保留上面三个标准流
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let arguments = ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null"]
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argv where pointer != nil { free(pointer) } }
        var pid = pid_t()
        let spawnResult = posix_spawn(&pid, executable, &actions, &attr, argv, environ)
        guard spawnResult == 0 else {
            throw UsageError.unavailable(LocalizedText("无法启动 Antigravity CLI，请检查 CLI 路径与运行权限"))
        }
        // 父进程只保留读端；写端置 -1，避免 defer 重复关闭
        close(stdoutPipe[1]); stdoutPipe[1] = -1
        close(stderrPipe[1]); stderrPipe[1] = -1

        for fd in [stdoutPipe[0], stderrPipe[0]] {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
        let deadline = Date().addingTimeInterval(timeout)
        var stdoutBuffer = Data()
        var stderrBuffer = Data()
        var outputLine: String?
        var exitCode: Int32?
        var cancelled = false

        poll: while Date() < deadline {
            do { try Task.checkCancellation() } catch { cancelled = true; break poll }
            var descriptors = [
                pollfd(fd: stdoutPipe[0], events: Int16(POLLIN), revents: 0),
                pollfd(fd: stderrPipe[0], events: Int16(POLLIN), revents: 0),
            ]
            let ready = descriptors.withUnsafeMutableBufferPointer { poll($0.baseAddress, 2, 200) }
            if ready < 0 && errno != EINTR { break }
            for descriptor in descriptors where descriptor.revents & (Int16(POLLIN) | Int16(POLLHUP)) != 0 {
                var chunk = [UInt8](repeating: 0, count: 8192)
                let count = read(descriptor.fd, &chunk, chunk.count)
                guard count >= 0 else { continue }
                if descriptor.fd == stdoutPipe[0] {
                    stdoutBuffer.append(contentsOf: chunk.prefix(count))
                    if outputLine == nil, let newline = stdoutBuffer.firstIndex(of: 10) {
                        outputLine = String(decoding: stdoutBuffer[..<newline], as: UTF8.self)
                    }
                } else if count > 0 {
                    stderrBuffer.append(contentsOf: chunk.prefix(count))
                }
            }
            if outputLine != nil { break }
            var status: Int32 = 0
            let waitResult = waitpid(pid, &status, WNOHANG)
            if waitResult == pid {
                exitCode = Self.exitCode(ofStatus: status)
                break
            }
        }

        let timedOut = outputLine == nil && exitCode == nil
        if cancelled {
            terminateGroup(pid)
            throw CancellationError()
        }
        if outputLine != nil || timedOut {
            terminateGroup(pid)
        } else {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            exitCode = Self.exitCode(ofStatus: status)
        }
        guard let line = outputLine, stdoutBuffer.count <= 4_000_000 else {
            return AntigravityProbe(outputLine: "", stderrText: String(decoding: stderrBuffer, as: UTF8.self),
                                    exitCode: exitCode, timedOut: timedOut)
        }
        return AntigravityProbe(outputLine: line, stderrText: String(decoding: stderrBuffer, as: UTF8.self),
                                exitCode: exitCode, timedOut: timedOut)
    }

    private static func exitCode(ofStatus status: Int32) -> Int32 { (status >> 8) & 0xFF }

    private static func terminateGroup(_ pid: pid_t) {
        kill(-pid, SIGTERM)
        let deadline = Date().addingTimeInterval(1)
        var status: Int32 = 0
        while Date() < deadline {
            if waitpid(pid, &status, WNOHANG) == pid { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
        kill(-pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    }
}
