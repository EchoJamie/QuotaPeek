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
        (root / 'pid').write_text(str(os.getpid()))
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
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("pid").path) { break }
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
}
