import XCTest
import Darwin
@testable import QuotaPeekCore

final class CodexProcessTests: XCTestCase {
    func testRepeatedFetchesReapEveryChild() async throws {
        let root = try fixture(mode: "normal")
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 0..<20 {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: root.appendingPathComponent("codex-fixture").path))
            try assertProcessExited(root)
        }
    }
    private func fixture(mode: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("token-plan-rpc-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = """
        #!/usr/bin/python3
        import json, os, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        pid_tmp = root / 'pid.tmp'
        pid_tmp.write_text(str(os.getpid()))
        os.replace(pid_tmp, root / 'pid')
        mode = '\(mode)'
        if mode == 'hang':
            while True: time.sleep(1)
        if mode == 'exit': sys.exit(0)
        reads = 0
        for line in sys.stdin:
            message = json.loads(line)
            method = message['method']
            with (root / 'methods').open('a') as log: log.write(method + '\\n')
            if 'id' not in message: continue
            if method == 'initialize': result = {'userAgent': 'fixture'}
            elif method == 'account/read':
                reads += 1
                identity = 'changed' if mode == 'swap' and reads > 1 else 'fixture'
                result = {'account': {'type': 'chatgpt', 'email': identity + '@example.invalid', 'planType': 'plus'}}
            elif method == 'account/rateLimits/read':
                result = {'rateLimits': {'primary': {'usedPercent': 25, 'windowDurationMins': 300}}}
            else: sys.exit(1)
            print(json.dumps({'id': message['id'], 'result': result}), flush=True)
        """
        let executable = root.appendingPathComponent("codex-fixture")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return root
    }
    func testRPCOnlyReadsAccountAndQuotaThenReapsProcess() async throws {
        let root = try fixture(mode: "normal")
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = try await ProviderClient().fetch(.codex, connection: Connection(cliPath: root.appendingPathComponent("codex-fixture").path))
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 75)
        let methods = try String(contentsOf: root.appendingPathComponent("methods"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(methods, ["initialize", "initialized", "account/read", "account/rateLimits/read", "account/read"])
        try assertProcessExited(root)
    }
    func testAccountSwitchDuringRequestIsRejected() async throws {
        let root = try fixture(mode: "swap")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: root.appendingPathComponent("codex-fixture").path))
            XCTFail("混合账号的快照必须被拒绝")
        } catch { XCTAssertEqual(error as? UsageError, .accountChanged) }
        try assertProcessExited(root)
    }
    func testCancellationStopsUnresponsiveChild() async throws {
        let root = try fixture(mode: "hang")
        defer { try? FileManager.default.removeItem(at: root) }
        let task = Task { try await CodexClient.fetch(connection: Connection(cliPath: root.appendingPathComponent("codex-fixture").path)) }
        for _ in 0..<200 {
            if let text = try? String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8),
               Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let start = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("取消后不能成功返回") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        try assertProcessExited(root)
    }
    func testEarlyChildExitDoesNotWaitForFullTimeout() async throws {
        let root = try fixture(mode: "exit")
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date()
        do {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: root.appendingPathComponent("codex-fixture").path))
            XCTFail("进程已退出不能返回额度")
        } catch { XCTAssertTrue(error is UsageError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        try assertProcessExited(root)
    }
    private func assertProcessExited(_ root: URL) throws {
        let pid = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8)))
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testLocateRejectsDirectoryAndLaunchFailureDoesNotCrash() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-dir-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(CodexClient.locate(customPath: root.path))

        // 坏可执行文件（无效 shebang / 无法 exec）应安全抛错而不崩溃
        let broken = root.appendingPathComponent("broken-codex")
        try "#!/nonexistent/interpreter\n".write(to: broken, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: broken.path)
        do {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: broken.path))
            XCTFail("损坏的 CLI 应当抛出错误")
        } catch {
            XCTAssertTrue(error is UsageError)
        }
    }

    func testHandlesErrorNullTrailingExitAndEmptyAccountID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-edge-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/usr/bin/python3
        import json, os, pathlib, sys
        root = pathlib.Path(__file__).parent
        pid_tmp = root / 'pid.tmp'
        pid_tmp.write_text(str(os.getpid()))
        os.replace(pid_tmp, root / 'pid')
        for line in sys.stdin:
            message = json.loads(line)
            method = message['method']
            if 'id' not in message: continue
            if method == 'initialize':
                result = {'userAgent': 'fixture'}
            elif method == 'account/read':
                result = {'account': {'id': '', 'type': 'chatgpt', 'email': 'fallback@example.invalid', 'planType': 'plus'}}
            elif method == 'account/rateLimits/read':
                result = {'rateLimits': {'primary': {'usedPercent': 20, 'windowDurationMins': 300}}}
            else:
                sys.exit(1)
            print(json.dumps({'id': message['id'], 'result': result, 'error': None}), flush=True)
        """
        let executable = root.appendingPathComponent("codex-edge")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let snapshot = try await CodexClient.fetch(connection: Connection(cliPath: executable.path))
        XCTAssertEqual(snapshot.metrics.first?.remainingPercent, 80)
        XCTAssertEqual(snapshot.accountID, Connection.fingerprint("fallback@example.invalid"))
        try assertProcessExited(root)

        // 写出响应后立即退出（甚至无尾部延迟）不得丢失最后一行
        let fastExit = root.appendingPathComponent("codex-fast-exit")
        let fastScript = """
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            message = json.loads(line)
            if 'id' not in message: continue
            method = message['method']
            if method == 'initialize':
                print(json.dumps({'id': message['id'], 'result': {'ok': True}}), flush=True)
            elif method == 'account/read':
                print(json.dumps({'id': message['id'], 'result': {'account': None}}), flush=True)
                sys.exit(0)
        """
        try fastScript.write(to: fastExit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fastExit.path)
        do {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: fastExit.path))
            XCTFail("应识别未登录错误")
        } catch let error as UsageError {
            XCTAssertEqual(error, .authentication)
        }
    }

    func testRPCAuthenticationErrorMapsToAuthenticationAndCleansGrandchild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-auth-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/usr/bin/python3
        import json, os, pathlib, subprocess, sys
        root = pathlib.Path(__file__).parent
        child = subprocess.Popen([sys.executable, "-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"])
        pid_tmp = root / 'pid.tmp'
        pid_tmp.write_text(str(os.getpid()))
        os.replace(pid_tmp, root / 'pid')
        gc_tmp = root / 'grandchild.tmp'
        gc_tmp.write_text(str(child.pid))
        os.replace(gc_tmp, root / 'grandchild')
        for line in sys.stdin:
            message = json.loads(line)
            if 'id' not in message: continue
            method = message['method']
            if method == 'initialize':
                print(json.dumps({'id': message['id'], 'result': {'ok': True}}), flush=True)
            elif method == 'account/read':
                print(json.dumps({'id': message['id'], 'result': {'account': {'type': 'chatgpt', 'email': 'u@example.invalid'}}}), flush=True)
            elif method == 'account/rateLimits/read':
                print(json.dumps({'id': message['id'], 'error': {'code': -32001, 'message': 'Authentication required'}}), flush=True)
        """
        let executable = root.appendingPathComponent("codex-auth")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        do {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: executable.path))
            XCTFail("应映射为 authentication")
        } catch let error as UsageError {
            XCTAssertEqual(error, .authentication)
        }
        let grandchildPID = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("grandchild"), encoding: .utf8)))
        var exited = false
        for _ in 0..<25 {
            if kill(grandchildPID, 0) == -1 && errno == ESRCH { exited = true; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(exited, "Codex 孙进程应在会话关闭后被清理")
    }

    func testAugmentedPathReachesCodexSubprocess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-path-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("codex-helper-check")
        try "#!/bin/sh\necho ok\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let script = """
        #!/usr/bin/python3
        import json, shutil, sys
        assert shutil.which("codex-helper-check") is not None
        for line in sys.stdin:
            message = json.loads(line)
            if 'id' not in message: continue
            method = message['method']
            if method == 'initialize':
                result = {'ok': True}
            elif method == 'account/read':
                result = {'account': {'type': 'chatgpt', 'email': 'u@example.invalid'}}
            elif method == 'account/rateLimits/read':
                result = {'rateLimits': {'primary': {'usedPercent': 10, 'windowDurationMins': 300}}}
            else:
                sys.exit(1)
            print(json.dumps({'id': message['id'], 'result': result}), flush=True)
        """
        let executable = root.appendingPathComponent("codex-path")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let snapshot = try await CodexClient.fetch(connection: Connection(cliPath: executable.path))
        XCTAssertEqual(snapshot.metrics.first?.remainingPercent, 90)
    }

    func testRelativePathBoolIDTimeoutEOFAndOversizedOutput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-round2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 相对路径（不修改进程级 CWD）+ 忽略 id:true + 无换行 EOF 响应
        let script = """
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            msg = json.loads(line)
            if 'id' not in msg: continue
            method = msg['method']
            if method == 'initialize':
                print(json.dumps({'id': True, 'error': {'message': 'wrong id'}}), flush=True)
                print(json.dumps({'id': msg['id'], 'result': {'ok': True}}), flush=True)
            elif method == 'account/read':
                sys.stdout.write(json.dumps({'id': msg['id'], 'result': {'account': None}}))
                sys.stdout.flush()
                sys.exit(0)
        """
        let exe = root.appendingPathComponent("codex")
        try script.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let relativeExe = relativePath(from: FileManager.default.currentDirectoryPath, to: exe.standardizedFileURL.path)
        XCTAssertFalse(relativeExe.hasPrefix("/"))
        XCTAssertEqual(URL(fileURLWithPath: relativeExe).standardizedFileURL.path, exe.standardizedFileURL.path)
        do {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: relativeExe))
            XCTFail("应返回 authentication")
        } catch let error as UsageError {
            XCTAssertEqual(error, .authentication)
        }

        // RPC 错误含 timeout 必须优先归为 timedOut
        let timeoutScript = """
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            msg = json.loads(line)
            if 'id' not in msg: continue
            if msg['method'] == 'initialize':
                print(json.dumps({'id': msg['id'], 'result': {'ok': True}}), flush=True)
            elif msg['method'] == 'account/read':
                print(json.dumps({'id': msg['id'], 'error': {'message': 'authentication timed out'}}), flush=True)
        """
        let timeoutExe = root.appendingPathComponent("codex-timeout")
        try timeoutScript.write(to: timeoutExe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: timeoutExe.path)
        do {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: timeoutExe.path))
            XCTFail("应返回 timedOut")
        } catch let error as UsageError {
            XCTAssertEqual(error, .timedOut)
        }

        // 超 4MB 输出必须抛 invalidData
        let hugeScript = """
        #!/usr/bin/python3
        import sys
        sys.stdin.readline()
        sys.stdout.write(' ' * 4100000 + '\\n')
        sys.stdout.flush()
        """
        let hugeExe = root.appendingPathComponent("codex-huge")
        try hugeScript.write(to: hugeExe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hugeExe.path)
        do {
            _ = try await CodexClient.fetch(connection: Connection(cliPath: hugeExe.path))
            XCTFail("应拒绝超大输出")
        } catch let error as UsageError {
            XCTAssertEqual(error, .invalidData)
        }

        // 忽略与当前请求同 id 的服务端反向 JSON-RPC 请求（含 method 字段）
        let serverReqScript = """
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            msg = json.loads(line)
            if 'id' not in msg: continue
            method = msg['method']
            print(json.dumps({'id': msg['id'], 'method': 'server/ping', 'params': {}}), flush=True)
            if method == 'initialize':
                result = {'ok': True}
            elif method == 'account/read':
                result = {'account': {'type': 'chatgpt', 'email': 'u@example.invalid'}}
            elif method == 'account/rateLimits/read':
                result = {'rateLimits': {'primary': {'usedPercent': 30, 'windowDurationMins': 300}}}
            else:
                sys.exit(1)
            print(json.dumps({'id': msg['id'], 'result': result}), flush=True)
        """
        let serverReqExe = root.appendingPathComponent("codex-server-req")
        try serverReqScript.write(to: serverReqExe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: serverReqExe.path)
        let serverReqSnapshot = try await CodexClient.fetch(connection: Connection(cliPath: serverReqExe.path))
        XCTAssertEqual(serverReqSnapshot.metrics.first?.remainingPercent, 70)

        // 预先取消的 Task 必须立即取消且不遗留子进程
        let hangRoot = try fixture(mode: "hang")
        defer { try? FileManager.default.removeItem(at: hangRoot) }
        let hangPath = hangRoot.appendingPathComponent("codex-fixture").path
        let preCancelled = Task { () -> Snapshot in
            await Task.yield()
            return try await CodexClient.fetch(connection: Connection(cliPath: hangPath))
        }
        preCancelled.cancel()
        do {
            _ = try await preCancelled.value
            XCTFail("预取消任务不应成功返回")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        if let pidText = try? String(contentsOf: hangRoot.appendingPathComponent("pid"), encoding: .utf8),
           let pid = Int32(pidText) {
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }

    func testMissingOrMalformedAccountFieldThrowsInvalidData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-bad-account-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, payload) in [("missing", "{}"), ("string", "{\"account\":\"unexpected\"}")] {
            let script = """
            #!/usr/bin/python3
            import json, sys
            for line in sys.stdin:
                msg = json.loads(line)
                if 'id' not in msg: continue
                if msg['method'] == 'initialize':
                    print(json.dumps({'id': msg['id'], 'result': {'ok': True}}), flush=True)
                elif msg['method'] == 'account/read':
                    print(json.dumps({'id': msg['id'], 'result': \(payload)}), flush=True)
                    sys.exit(0)
            """
            let exe = root.appendingPathComponent("codex-\(name)")
            try script.write(to: exe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
            do {
                _ = try await CodexClient.fetch(connection: Connection(cliPath: exe.path))
                XCTFail("\(name) 应抛 invalidData")
            } catch let error as UsageError {
                XCTAssertEqual(error, .invalidData)
            }
        }
    }

    private func relativePath(from basePath: String, to targetPath: String) -> String {
        let baseComponents = URL(fileURLWithPath: basePath).standardizedFileURL.pathComponents
        let targetComponents = URL(fileURLWithPath: targetPath).standardizedFileURL.pathComponents
        var common = 0
        while common < min(baseComponents.count, targetComponents.count),
              baseComponents[common] == targetComponents[common] {
            common += 1
        }
        let ups = Array(repeating: "..", count: max(0, baseComponents.count - common))
        let downs = Array(targetComponents[common...])
        let joined = (ups + downs).joined(separator: "/")
        return joined.isEmpty ? "." : "./" + joined
    }
}
