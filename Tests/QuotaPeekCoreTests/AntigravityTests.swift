import XCTest
import Darwin
@testable import QuotaPeekCore

final class AntigravityTests: XCTestCase {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    /// 2026-12-03 用 agy 1.5.22 真实探针输出精简而成。
    private let realPayload = #"{"status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t2%","command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"You have used some of your weekly limit, it will fully refresh in 4 days, 17 hours.","window":"weekly","remaining_fraction":0.024438049644231796,"reset_time":"2026-12-08T06:04:37Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"2026-12-03T17:47:26Z"}]},{"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","description":"You have used some of your weekly limit, it will fully refresh in 5 days, 19 hours.","window":"weekly","remaining_fraction":0.5,"reset_time":"2026-12-09T08:25:04Z"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}"#

    func testParsesRealProbePayload() throws {
        let snapshot = try UsageParser.antigravity(json(realPayload))
        XCTAssertEqual(snapshot.provider, .antigravity)
        XCTAssertEqual(snapshot.metrics.count, 3)
        let weekly = try XCTUnwrap(snapshot.metrics.first { $0.id == "antigravity/gemini-weekly" })
        XCTAssertEqual(weekly.remainingPercent ?? 0, 2.44, accuracy: 0.01)
        XCTAssertEqual(weekly.resetsAt, ISO8601DateFormatter().date(from: "2026-12-08T06:04:37Z"))
        XCTAssertEqual(weekly.title, L10n.text("本周额度"))
        let session = try XCTUnwrap(snapshot.metrics.first { $0.id == "antigravity/gemini-5h" })
        XCTAssertEqual(session.remainingPercent, 100)
        XCTAssertNotNil(session.resetsAt)
        let thirdParty = try XCTUnwrap(snapshot.metrics.first { $0.id == "antigravity/3p-weekly" })
        XCTAssertEqual(thirdParty.remainingPercent, 50)
        XCTAssertEqual(thirdParty.title, "Claude / GPT · " + L10n.text("本周额度"))
    }

    func testUntouchedThirdPartyBucketIsHidden() throws {
        // 真实 payload 里 3p-5h 是 epoch-0 占位 + 满额，属于从未使用，不展示。
        let snapshot = try UsageParser.antigravity(json(realPayload))
        XCTAssertNil(snapshot.metrics.first { $0.id == "antigravity/3p-5h" })
    }

    func testEpochZeroResetMeansNoResetForGeminiToo() throws {
        let data = json(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}"#)
        let snapshot = try UsageParser.antigravity(data)
        XCTAssertEqual(snapshot.metrics.count, 1)
        XCTAssertNil(snapshot.metrics[0].resetsAt)
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 100)
    }

    func testTouchedThirdPartyBucketsAreKept() throws {
        let data = json(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0.25,"reset_time":"2026-12-09T08:25:04Z"},{"id":"3p-5h","window":"5h","remaining_fraction":0.9,"reset_time":"2026-12-03T18:00:00Z"}]}]}}}"#)
        let snapshot = try UsageParser.antigravity(data)
        XCTAssertEqual(Set(snapshot.metrics.map(\.id)), ["antigravity/3p-weekly", "antigravity/3p-5h"])
    }

    func testUnknownWindowsDuplicateBucketsAndMissingGroupsAreTolerated() throws {
        let data = json(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5},{"id":"gemini-5h","window":"5h","remaining_fraction":0.1},{"id":"gemini-daily","window":"daily","remaining_fraction":0.1}]},{"name":"No buckets"}]}}}"#)
        let snapshot = try UsageParser.antigravity(data)
        XCTAssertEqual(snapshot.metrics.count, 1)
        XCTAssertEqual(snapshot.metrics[0].remainingPercent, 50)
        XCTAssertNil(snapshot.metrics[0].resetsAt)
    }

    func testMalformedPayloadsThrow() {
        XCTAssertThrowsError(try UsageParser.antigravity(json(#"{"status":"SUCCESS"}"#)))
        XCTAssertThrowsError(try UsageParser.antigravity(json(#"{"command":{"name":"usage","data":{"groups":[]}}}"#)))
        XCTAssertThrowsError(try UsageParser.antigravity(json("not json")))
        XCTAssertThrowsError(try UsageParser.antigravity(json(#"{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h"}]}]}}}"#)))
    }

    func testProcessOutcomesMapToUsageErrors() {
        // 超时按超时处理，不再误判为登录失效
        do {
            _ = try AntigravityClient.interpret(AntigravityProbe(outputLine: "", stderrText: "", exitCode: nil, timedOut: true))
            XCTFail("应当抛出错误")
        } catch let error as UsageError {
            XCTAssertEqual(error, .timedOut)
        } catch { XCTFail("\(error)") }
        // API Key 登录不支持 /usage
        do {
            _ = try AntigravityClient.interpret(AntigravityProbe(
                outputLine: #"{"status":"ERROR","error":"/usage failed: not available with a Gemini API key"}"#,
                stderrText: "", exitCode: 2, timedOut: false))
            XCTFail("应当抛出错误")
        } catch let error as UsageError {
            XCTAssertEqual(error.errorDescription, L10n.text("Antigravity 配额仅支持 Google 账号登录"))
        } catch { XCTFail("\(error)") }
        // 含超时语义的认证错误按超时处理
        do {
            _ = try AntigravityClient.interpret(AntigravityProbe(
                outputLine: #"{"status":"ERROR","error":"authentication failed or timed out"}"#,
                stderrText: "", exitCode: 1, timedOut: false))
            XCTFail("应当抛出错误")
        } catch let error as UsageError {
            XCTAssertEqual(error, .timedOut)
        } catch { XCTFail("\(error)") }
        // 明确的认证失败仍按登录失效处理
        do {
            _ = try AntigravityClient.interpret(AntigravityProbe(
                outputLine: #"{"status":"ERROR","error":"authentication required"}"#,
                stderrText: "", exitCode: 1, timedOut: false))
            XCTFail("应当抛出错误")
        } catch let error as UsageError {
            XCTAssertEqual(error, .authentication)
        } catch { XCTFail("\(error)") }
        do {
            _ = try AntigravityClient.interpret(AntigravityProbe(
                outputLine: "", stderrText: "Error: You are not logged into Antigravity.", exitCode: 1, timedOut: false))
            XCTFail("应当抛出错误")
        } catch let error as UsageError {
            XCTAssertEqual(error, .authentication)
        } catch { XCTFail("\(error)") }
        do {
            _ = try AntigravityClient.interpret(AntigravityProbe(
                outputLine: "", stderrText: "request timed out", exitCode: 1, timedOut: false))
            XCTFail("应当抛出错误")
        } catch let error as UsageError {
            XCTAssertEqual(error, .timedOut)
        } catch { XCTFail("\(error)") }
        // 非零退出且无 JSON → 通用不可用
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(outputLine: "", stderrText: "", exitCode: 1, timedOut: false)))
        // 成功输出放行
        XCTAssertNoThrow(try AntigravityClient.interpret(AntigravityProbe(outputLine: realPayload, stderrText: "", exitCode: nil, timedOut: false)))
    }

    func testUsageSubcommandPreferredAndReapsGracefullyWithoutKill() async throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/usr/bin/python3
        import os, pathlib, signal, sys, time
        root = pathlib.Path(__file__).parent
        (root / 'pid').write_text(str(os.getpid()))
        (root / 'cwd').write_text(os.getcwd())
        (root / 'args').write_text('\\n'.join(sys.argv[1:]))
        def on_term(signum, frame):
            (root / 'sigterm').write_text('1')
            sys.exit(143)
        signal.signal(signal.SIGTERM, on_term)
        assert sys.argv[1:] == ['--log-file', '/dev/null', 'usage', '--json'], repr(sys.argv[1:])
        print(\(String(reflecting: realPayload)), flush=True)
        time.sleep(0.25)
        """
        let executable = try writeExecutable(script, to: root.appendingPathComponent("agy-fixture"))
        let snapshot = try await AntigravityClient.fetch(connection: Connection(cliPath: executable.path))
        XCTAssertEqual(snapshot.provider, .antigravity)
        XCTAssertEqual(snapshot.metrics.count, 3)
        let recordedArgs = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(recordedArgs, ["--log-file", "/dev/null", "usage", "--json"])
        let actualCwd = URL(fileURLWithPath: try String(contentsOf: root.appendingPathComponent("cwd"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
            .standardizedFileURL.resolvingSymlinksInPath()
        let expectedCwd = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        XCTAssertEqual(actualCwd, expectedCwd)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("sigterm").path), "正常退出期间不应发送 SIGTERM")
        try assertProcessExited(root)
    }

    func testFallsBackToLegacyPrintModeWhenUsageSubcommandUnsupported() async throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/usr/bin/python3
        import pathlib, sys
        root = pathlib.Path(__file__).parent
        with (root / 'calls').open('a') as f:
            f.write(' '.join(sys.argv[1:]) + '\\n')
        if 'usage' in sys.argv[1:]:
            sys.stderr.write('Error: unexpected argument "usage"\\n')
            sys.stderr.flush()
            sys.exit(2)
        if '-p' in sys.argv[1:] and '/usage' in sys.argv[1:]:
            print(\(String(reflecting: realPayload)), flush=True)
            sys.exit(0)
        sys.exit(3)
        """
        let executable = try writeExecutable(script, to: root.appendingPathComponent("agy-legacy"))
        let snapshot = try await AntigravityClient.fetch(connection: Connection(cliPath: executable.path))
        XCTAssertEqual(snapshot.provider, .antigravity)
        XCTAssertEqual(snapshot.metrics.count, 3)
        let calls = try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(calls, [
            "--log-file /dev/null usage --json",
            "-p /usage --output-format json --log-file /dev/null"
        ])
    }

    func testLingeringChildAfterOutputIsTerminatedAfterGracePeriod() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/usr/bin/python3
        import os, pathlib, time
        root = pathlib.Path(__file__).parent
        (root / 'pid').write_text(str(os.getpid()))
        print(\(String(reflecting: realPayload)), flush=True)
        while True:
            time.sleep(1)
        """
        let executable = try writeExecutable(script, to: root.appendingPathComponent("agy-linger"))
        let start = Date()
        let probe = try AntigravityProbe.run(executable: executable.path, timeout: 5, gracePeriod: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertFalse(probe.timedOut)
        XCTAssertEqual(probe.outputLine, realPayload)
        try assertProcessExited(root)
    }

    func testTimeoutReturnsTimedOutAndReapsChild() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/bin/sh
        printf '%s' $$ > "\(root.appendingPathComponent("pid.tmp").path)"
        mv "\(root.appendingPathComponent("pid.tmp").path)" "\(root.appendingPathComponent("pid").path)"
        while true; do
            sleep 1
        done
        """
        let executable = try writeExecutable(script, to: root.appendingPathComponent("agy-timeout"))
        let probe = try AntigravityProbe.run(executable: executable.path, timeout: 1.8, gracePeriod: 0.2)
        XCTAssertTrue(probe.timedOut)
        XCTAssertThrowsError(try AntigravityClient.interpret(probe)) { error in
            XCTAssertEqual(error as? UsageError, .timedOut)
        }
        try assertProcessExited(root)
    }

    func testCancellationTerminatesHangingChild() async throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/usr/bin/python3
        import os, pathlib, time
        root = pathlib.Path(__file__).parent
        pid_tmp = root / 'pid.tmp'
        pid_tmp.write_text(str(os.getpid()))
        os.replace(pid_tmp, root / 'pid')
        while True:
            time.sleep(1)
        """
        let executable = try writeExecutable(script, to: root.appendingPathComponent("agy-hang"))
        let task = Task { try await AntigravityClient.fetch(connection: Connection(cliPath: executable.path)) }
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

    private func makeFixtureDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quotapeek-agy-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @discardableResult private func writeExecutable(_ script: String, to url: URL) throws -> URL {
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func assertProcessExited(_ root: URL) throws {
        let pid = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8)))
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testLocateResolvesCustomExecutablePath() throws {
        // 自定义路径必须指向常规可执行文件，不存在或目录时均返回 nil
        XCTAssertNil(AntigravityClient.locate(customPath: "/nonexistent/agy"))
        let dir = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertNil(AntigravityClient.locate(customPath: dir.path), "目录不应被识别为可执行 CLI")
        let url = dir.appendingPathComponent("agy")
        try writeExecutable("#!/bin/sh\n", to: url)
        XCTAssertEqual(AntigravityClient.locate(customPath: url.path), url.path)
    }

    func testParsesTopLevelGroupsFractionalResetAndSkipsNegativeOrUnusedThirdParty() throws {
        let topLevel = json(#"{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-08T06:04:37.123456Z"},{"id":"gemini-weekly","window":"weekly","remaining_fraction":-1}]},{"name":"Claude unused","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]},{"name":"Claude active","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0.4,"reset_time":"2026-12-09T08:25:04.5Z"}]}]}"#)
        let snapshot = try UsageParser.antigravity(topLevel)
        XCTAssertEqual(snapshot.metrics.count, 2)
        let gemini = try XCTUnwrap(snapshot.metrics.first { $0.id == "antigravity/gemini-5h" })
        XCTAssertEqual(gemini.remainingPercent, 75)
        XCTAssertNotNil(gemini.resetsAt)
        XCTAssertNil(snapshot.metrics.first { $0.id == "antigravity/gemini-weekly" })
        let thirdParty = try XCTUnwrap(snapshot.metrics.first { $0.id == "antigravity/3p-weekly" })
        XCTAssertEqual(thirdParty.remainingPercent, 40)
        XCTAssertNotNil(thirdParty.resetsAt)
    }

    func testExtractsJSONPastBlankLinesWarningsAndMultilinePayload() async throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // 前导空行 + 警告行 + 单行 JSON
        let noisyScript = """
        #!/usr/bin/python3
        print("", flush=True)
        print("WARN: transient notice", flush=True)
        print(\(String(reflecting: realPayload)), flush=True)
        """
        let noisyExe = try writeExecutable(noisyScript, to: root.appendingPathComponent("agy-noisy"))
        let noisySnapshot = try await AntigravityClient.fetch(connection: Connection(cliPath: noisyExe.path))
        XCTAssertEqual(noisySnapshot.metrics.count, 3)

        // 格式化多行 JSON
        let pretty = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.6 }
                  ]
                }
              ]
            }
          }
        }
        """
        XCTAssertNotNil(AntigravityProbe.extractJSONPayload(from: Data(pretty.utf8)))
        let prettyScript = """
        #!/usr/bin/python3
        print(\(String(reflecting: pretty)), flush=True)
        """
        let prettyExe = try writeExecutable(prettyScript, to: root.appendingPathComponent("agy-pretty"))
        let prettySnapshot = try await AntigravityClient.fetch(connection: Connection(cliPath: prettyExe.path))
        XCTAssertEqual(prettySnapshot.metrics.first?.remainingPercent, 60)
    }

    func testCapturesDelayedStderrAfterJSONError() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/usr/bin/python3
        import sys, time
        print('{"status":"ERROR","error":""}', flush=True)
        time.sleep(0.08)
        sys.stderr.write("Error: You are not logged into Antigravity.\\n")
        sys.stderr.flush()
        """
        let executable = try writeExecutable(script, to: root.appendingPathComponent("agy-delayed-stderr"))
        let probe = try AntigravityProbe.run(executable: executable.path, timeout: 5, gracePeriod: 1)
        XCTAssertTrue(probe.stderrText.contains("not logged into Antigravity"))
        XCTAssertThrowsError(try AntigravityClient.interpret(probe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
    }

    func testSignalTerminationReportsNonZeroExitCodeAndCleansGrandchild() throws {
        let killedStatus = Int32(SIGKILL) // WIFSIGNALED -> 128 + 9
        XCTAssertEqual(CLIEnvironment.exitCode(ofStatus: killedStatus), 128 + SIGKILL)
        XCTAssertEqual(CLIEnvironment.exitCode(ofStatus: 2 << 8), 2)
        XCTAssertEqual(CLIEnvironment.exitCode(ofStatus: 0), 0)

        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
        #!/usr/bin/python3
        import os, pathlib, subprocess, sys
        root = pathlib.Path(__file__).parent
        child = subprocess.Popen([sys.executable, "-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"])
        (root / 'grandchild').write_text(str(child.pid))
        print(\(String(reflecting: realPayload)), flush=True)
        """
        let executable = try writeExecutable(script, to: root.appendingPathComponent("agy-grandchild"))
        let probe = try AntigravityProbe.run(executable: executable.path, timeout: 5, gracePeriod: 1)
        XCTAssertFalse(probe.timedOut)
        let grandchildPID = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("grandchild"), encoding: .utf8)))
        var exited = false
        for _ in 0..<25 {
            if kill(grandchildPID, 0) == -1 && errno == ESRCH { exited = true; break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(exited, "孙进程应在主进程退出后被清理")
    }

    func testAugmentedPathFindsSiblingHelperExecutable() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("quotapeek-helper-check")
        try writeExecutable("#!/bin/sh\necho ok\n", to: helper)
        let env = CLIEnvironment.augmentedEnvironment(
            executablePath: root.appendingPathComponent("agy").path,
            base: ["PATH": "/usr/bin:/bin"]
        )
        let pathEntries = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        XCTAssertTrue(pathEntries.contains(root.standardizedFileURL.path)
                      || pathEntries.contains(root.resolvingSymlinksInPath().path))
        XCTAssertTrue(pathEntries.contains("/opt/homebrew/bin"))

        let runner = """
        #!/usr/bin/python3
        import shutil, sys
        assert shutil.which("quotapeek-helper-check") is not None, "helper not found on PATH"
        print(\(String(reflecting: realPayload)), flush=True)
        """
        let executable = try writeExecutable(runner, to: root.appendingPathComponent("agy-path"))
        let probe = try AntigravityProbe.run(executable: executable.path, timeout: 5, gracePeriod: 1)
        XCTAssertEqual(probe.exitCode, 0)
        XCTAssertEqual(probe.outputLine, realPayload)
    }

    func testExtractsIndentedNoisyMultilineAndSkipsLogJSON() async throws {
        // 缩进单行 JSON
        let indented = Data("WARN: notice\n  \(realPayload)\n".utf8)
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: indented), realPayload)

        // 噪声前后包裹格式化多行 JSON
        let noisyMultiline = """
        WARN: startup
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": { "groups": [ { "name": "Gemini Models", "buckets": [ { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.5 } ] } ] }
          }
        }
        INFO: update available
        """
        let extracted = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(noisyMultiline.utf8)))
        let parsed = try UsageParser.antigravity(Data(extracted.utf8))
        XCTAssertEqual(parsed.metrics.first?.remainingPercent, 50)

        // 前置非 usage 结构化日志 JSON 不应截断后续 usage JSON
        let withLogJSON = Data((#"{"level":"warn","msg":"cache miss"}"# + "\n" + realPayload + "\n").utf8)
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: withLogJSON), realPayload)

        // 相对路径会被规范化为绝对路径并成功启动（不修改进程级 CWD）
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = "#!/usr/bin/python3\nprint(\(String(reflecting: realPayload)), flush=True)\n"
        let agyExe = try writeExecutable(script, to: root.appendingPathComponent("agy"))
        let relativeAgy = relativePath(from: FileManager.default.currentDirectoryPath, to: agyExe.standardizedFileURL.path)
        XCTAssertFalse(relativeAgy.hasPrefix("/"))
        XCTAssertEqual(URL(fileURLWithPath: relativeAgy).standardizedFileURL.path, agyExe.standardizedFileURL.path)
        let relativeSnapshot = try await AntigravityClient.fetch(connection: Connection(cliPath: relativeAgy))
        XCTAssertEqual(relativeSnapshot.metrics.count, 3)
    }

    func testErrorCombiningLowercaseUnauthorizedAndOversizedOutput() throws {
        // 泛化 JSON error 不吞掉 stderr 里的未登录根因
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"status":"error","error":"command failed"}"#,
            stderrText: "HTTP 401 unauthorized: not logged in",
            exitCode: 1, timedOut: false))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        // 无 status 字段但含 error 字段
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"error":"unauthorized access"}"#,
            stderrText: "",
            exitCode: 1, timedOut: false))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        // 超 4MB 输出必须被截断拒绝
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = "#!/usr/bin/python3\nimport sys\nsys.stdout.write(' ' * 4100000 + '\\n')\n"
        let hugeExe = try writeExecutable(script, to: root.appendingPathComponent("agy-huge"))
        let probe = try AntigravityProbe.run(executable: hugeExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertEqual(probe.outputLine, "")
    }

    func testStrictEnvelopeFilteringUnclosedBraceTrailingBurstAndPreCancelledRun() throws {
        // 结构化日志 JSON 必须被忽略
        let logLines = [
            #"{"status":"info","msg":"loading"}"#,
            #"{"level":"debug","data":{"cache":true}}"#,
            #"{"level":"warn","error":"cache miss"}"#,
            #"{"level":"info","error":null}"#,
            #"{"level":"warn","status":"error","msg":"retrying"}"#
        ].joined(separator: "\n")
        XCTAssertNil(AntigravityProbe.extractJSONPayload(from: Data(logLines.utf8)))
        let logPlusReal = Data((logLines + "\n" + realPayload + "\n").utf8)
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: logPlusReal), realPayload)

        // 前导未闭合 `{` 不应阻断后续多行 JSON 提取
        let unclosedPrefix = """
        WARN: bad { token
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": { "groups": [ { "name": "Gemini Models", "buckets": [ { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.45 } ] } ] }
          }
        }
        """
        let extracted = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(unclosedPrefix.utf8)))
        XCTAssertEqual(try UsageParser.antigravity(Data(extracted.utf8)).metrics.first?.remainingPercent, 45)

        // 同一读取突发中有效 JSON 后紧跟 >4MB 尾随垃圾时不得丢弃已提取的合法 JSON
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let burstScript = """
        #!/usr/bin/python3
        import sys
        sys.stdout.write(\(String(reflecting: realPayload)) + '\\n' + ' ' * 4100000 + '\\n')
        sys.stdout.flush()
        """
        let burstExe = try writeExecutable(burstScript, to: root.appendingPathComponent("agy-burst"))
        let burstProbe = try AntigravityProbe.run(executable: burstExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertEqual(burstProbe.outputLine, realPayload)

        // 预先取消的 ProbeCancellation 在 spawn 后必须立即抛出 CancellationError 并回收子进程
        let cancelScript = """
        #!/bin/sh
        printf '%s' $$ > "\(root.appendingPathComponent("pid.tmp").path)"
        mv "\(root.appendingPathComponent("pid.tmp").path)" "\(root.appendingPathComponent("pid").path)"
        while true; do sleep 1; done
        """
        let cancelExe = try writeExecutable(cancelScript, to: root.appendingPathComponent("agy-precancel"))
        let cancellation = ProbeCancellation()
        cancellation.cancel()
        XCTAssertThrowsError(try AntigravityProbe.run(executable: cancelExe.path, timeout: 5, gracePeriod: 0.2, cancellation: cancellation)) { error in
            XCTAssertTrue(error is CancellationError)
        }
        if let pidText = try? String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8),
           let pid = Int32(pidText) {
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }

    func testWarningErrorJSONDoesNotMaskSubsequentUsageAndTerminateAllKillsGrandchild() async throws {
        // 无 level 的前置告警 JSON 不得遮蔽后续真实配额 JSON（静态提取 + 端到端延迟输出）
        let warningLine = #"{"severity":"warn","error":"telemetry failed"}"#
        let combined = Data((warningLine + "\n" + realPayload + "\n").utf8)
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: combined), realPayload)

        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let delayedUsageScript = """
        #!/usr/bin/python3
        import time
        print(\(String(reflecting: warningLine)), flush=True)
        time.sleep(0.15)
        print(\(String(reflecting: realPayload)), flush=True)
        """
        let delayedExe = try writeExecutable(delayedUsageScript, to: root.appendingPathComponent("agy-warn-then-usage"))
        let probe = try AntigravityProbe.run(executable: delayedExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertEqual(probe.outputLine, realPayload)
        XCTAssertFalse(probe.timedOut)

        // terminateAllActiveProcessGroups 必须清理忽略 SIGTERM 的孙进程（即使父进程先退出）
        let grandchildRoot = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: grandchildRoot) }
        let grandchildScript = """
        #!/usr/bin/python3
        import os, pathlib, signal, subprocess, sys, time
        root = pathlib.Path(__file__).parent
        def on_term(signum, frame):
            sys.exit(0)
        signal.signal(signal.SIGTERM, on_term)
        child = subprocess.Popen([sys.executable, "-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"])
        pid_tmp = root / 'pid.tmp'
        pid_tmp.write_text(str(os.getpid()))
        os.replace(pid_tmp, root / 'pid')
        gc_tmp = root / 'grandchild.tmp'
        gc_tmp.write_text(str(child.pid))
        os.replace(gc_tmp, root / 'grandchild')
        while True:
            time.sleep(1)
        """
        let grandchildExe = try writeExecutable(grandchildScript, to: grandchildRoot.appendingPathComponent("agy-gc"))
        let coordinator = await MainActor.run {
            let coord = RefreshCoordinator(fetch: { _, connection in
                try await AntigravityClient.fetch(connection: connection)
            })
            coord.configure(.antigravity, connection: Connection(cliPath: grandchildExe.path))
            coord.refresh(.antigravity, force: true)
            return coord
        }
        var parsedParentPID: Int32?
        var parsedGrandchildPID: Int32?
        for _ in 0..<200 {
            if let pText = try? String(contentsOf: grandchildRoot.appendingPathComponent("pid"), encoding: .utf8),
               let gText = try? String(contentsOf: grandchildRoot.appendingPathComponent("grandchild"), encoding: .utf8),
               let p = Int32(pText.trimmingCharacters(in: .whitespacesAndNewlines)),
               let g = Int32(gText.trimmingCharacters(in: .whitespacesAndNewlines)) {
                parsedParentPID = p
                parsedGrandchildPID = g
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let parentPID = try XCTUnwrap(parsedParentPID)
        let grandchildPID = try XCTUnwrap(parsedGrandchildPID)
        await MainActor.run {
            coordinator.terminateActiveCLIProcesses()
        }
        var parentDead = false
        var grandchildDead = false
        for _ in 0..<40 {
            if kill(parentPID, 0) == -1 && errno == ESRCH { parentDead = true }
            if kill(grandchildPID, 0) == -1 && errno == ESRCH { grandchildDead = true }
            if parentDead && grandchildDead { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(parentDead, "父 CLI 进程应在 terminateActiveCLIProcesses 后退出")
        XCTAssertTrue(grandchildDead, "忽略 SIGTERM 的孙进程应在 terminateActiveCLIProcesses 后被清理")
    }

    func testStructuredLogFallbackTimeoutPrecedenceAndManyPass2Candidates() async throws {
        // 1. 非配额、非错误结构化日志 JSON 不得吞掉 stderr 认证错误
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"level":"info","msg":"loading"}"#,
            stderrText: "Error: You are not logged into Antigravity.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 2. 前置告警 JSON + stderr 未知命令应允许 legacy 回退并成功读取
        let warningLine = #"{"severity":"warn","error":"telemetry failed"}"#
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: warningLine,
            stderrText: "Error: unexpected argument \"usage\"",
            exitCode: 2,
            timedOut: false
        )))
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fallbackScript = """
        #!/usr/bin/python3
        import sys
        if 'usage' in sys.argv[1:]:
            print(\(String(reflecting: warningLine)), flush=True)
            sys.stderr.write('Error: unexpected argument "usage"\\n')
            sys.stderr.flush()
            sys.exit(2)
        print(\(String(reflecting: realPayload)), flush=True)
        """
        let fallbackExe = try writeExecutable(fallbackScript, to: root.appendingPathComponent("agy-warn-fallback"))
        let fallbackSnapshot = try await AntigravityClient.fetch(connection: Connection(cliPath: fallbackExe.path))
        XCTAssertEqual(fallbackSnapshot.metrics.count, 3)

        // 3. 超时前输出的告警 JSON（含认证字样）不得覆盖 .timedOut
        let timeoutWarnScript = """
        #!/usr/bin/python3
        import time
        print('{"severity":"warn","error":"unauthorized telemetry"}', flush=True)
        time.sleep(10)
        """
        let timeoutWarnExe = try writeExecutable(timeoutWarnScript, to: root.appendingPathComponent("agy-timeout-warn"))
        let timeoutProbe = try AntigravityProbe.run(executable: timeoutWarnExe.path, timeout: 1.8, gracePeriod: 0.2)
        XCTAssertTrue(timeoutProbe.timedOut)
        XCTAssertEqual(timeoutProbe.outputLine, "")
        XCTAssertThrowsError(try AntigravityClient.interpret(timeoutProbe)) { error in
            XCTAssertEqual(error as? UsageError, .timedOut)
        }

        // 4. Pass 2 存在 >70 个候选对象且前导有未闭合 `{` 时，中间的多行配额 JSON 不得被截断丢弃
        var chunks = ["WARN: bad { token"]
        for i in 0..<40 {
            chunks.append("{\"level\":\"info\",\"idx\":\(i)}")
        }
        chunks.append("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": { "groups": [ { "name": "Gemini Models", "buckets": [ { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.35 } ] } ] }
          }
        }
        """)
        for i in 40..<80 {
            chunks.append("{\"level\":\"info\",\"idx\":\(i)}")
        }
        let manyData = Data(chunks.joined(separator: "\n").utf8)
        let middlePayload = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: manyData))
        XCTAssertEqual(try UsageParser.antigravity(Data(middlePayload.utf8)).metrics.first?.remainingPercent, 35)
    }

    func testWarningBeforeErrorEnvelopeUsageErrorGuardAndPass2StrayClosingBrace() throws {
        // 1. 前置告警 JSON 不得遮蔽后续显式 status: "ERROR" 的认证或未知命令根因
        let warnThenAuth = Data((#"{"severity":"warn","error":"telemetry failed"}"# + "\n" + #"{"status":"ERROR","error":"authentication required"}"#).utf8)
        let combinedAuth = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: warnThenAuth))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: combinedAuth, stderrText: "", exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        let warnThenUnknown = Data((#"{"severity":"warn","error":"telemetry failed"}"# + "\n" + #"{"status":"ERROR","error":"unknown command 'usage'"}"#).utf8)
        let combinedUnknown = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: warnThenUnknown))
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: combinedUnknown, stderrText: "", exitCode: 2, timedOut: false
        )))

        // 2. 带 command.name == "usage" 的错误信封不得误判为配额信封
        let usageErrorLine = #"{"status":"ERROR","command":{"name":"usage"},"error":"authentication required"}"#
        let usageErrorObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(usageErrorLine.utf8)) as? [String: Any])
        XCTAssertFalse(AntigravityProbe.isUsageEnvelopeJSONObject(usageErrorObj))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: usageErrorLine, stderrText: "", exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 3. 含 level 字段但带 groups 数组的调试日志不得截断后续真实配额 JSON
        let levelGroups = Data((#"{"level":"debug","data":{"groups":[]}}"# + "\n" + realPayload + "\n").utf8)
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: levelGroups), realPayload)

        // 4. Pass 2 前导未闭合 `{"...` 与尾随孤立 `}` 配对时不得驱逐中间合法多行配额 JSON
        let strayBraces = """
        WARN: bad { "token
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": { "groups": [ { "name": "Gemini Models", "buckets": [ { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.5 } ] } ] }
          }
        }
        WARN: trailing }
        """
        let rescued = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(strayBraces.utf8)))
        XCTAssertEqual(try UsageParser.antigravity(Data(rescued.utf8)).metrics.first?.remainingPercent, 50)
    }

    func testRunawayStdoutStderrFloodsAndEmptyStatusErrorDoesNotMaskMessage() throws {
        // 1. 持续刷 stdout 必须被单次读取预算与上限及时截断并回收子进程
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stdoutFlood = """
        #!/usr/bin/python3
        import os, pathlib, sys
        root = pathlib.Path(__file__).parent
        (root / 'pid').write_text(str(os.getpid()))
        chunk = 'x' * 8192
        while True:
            sys.stdout.write(chunk)
            sys.stdout.flush()
        """
        let stdoutExe = try writeExecutable(stdoutFlood, to: root.appendingPathComponent("agy-stdout-flood"))
        let startOut = Date()
        let outProbe = try AntigravityProbe.run(executable: stdoutExe.path, timeout: 10, gracePeriod: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(startOut), 5)
        XCTAssertEqual(outProbe.outputLine, "")
        try assertProcessExited(root)

        // 2. 打印合法 JSON 后持续刷 stderr 不得阻塞优雅退出宽限期或阻止清理
        let errRoot = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: errRoot) }
        let stderrFlood = """
        #!/usr/bin/python3
        import os, pathlib, sys
        root = pathlib.Path(__file__).parent
        (root / 'pid').write_text(str(os.getpid()))
        print(\(String(reflecting: realPayload)), flush=True)
        chunk = 'e' * 8192
        while True:
            sys.stderr.write(chunk)
            sys.stderr.flush()
        """
        let stderrExe = try writeExecutable(stderrFlood, to: errRoot.appendingPathComponent("agy-stderr-flood"))
        let startErr = Date()
        let errProbe = try AntigravityProbe.run(executable: stderrExe.path, timeout: 10, gracePeriod: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(startErr), 5)
        XCTAssertEqual(errProbe.outputLine, realPayload)
        try assertProcessExited(errRoot)

        // 3. 空/缺失 error 字段的 status: "ERROR" 不得覆盖先前已提取的非空错误根因
        let authThenEmpty = Data((#"{"error":"authentication required"}"# + "\n" + #"{"status":"ERROR","error":""}"#).utf8)
        let extractedAuth = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: authThenEmpty))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedAuth, stderrText: "", exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let unknownThenEmpty = Data((#"{"status":"ERROR","error":"unknown command 'usage'"}"# + "\n" + #"{"status":"ERROR","error":""}"#).utf8)
        let extractedUnknown = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: unknownThenEmpty))
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: extractedUnknown, stderrText: "", exitCode: 2, timedOut: false
        )))
    }

    func testLargeFiniteStderrAndUnclosedBraceLingeringChild() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 错误 JSON + 1.1 MB stderr + exit(1) 不得阻塞到超时，必须保留 .authentication
        let errLargeStderr = """
        #!/usr/bin/python3
        import sys
        print('{"status":"ERROR","error":"authentication required"}', flush=True)
        sys.stderr.write('e' * 1100000)
        sys.stderr.flush()
        sys.exit(1)
        """
        let errExe = try writeExecutable(errLargeStderr, to: root.appendingPathComponent("agy-err-1mb"))
        let t0 = Date()
        let errProbe = try AntigravityProbe.run(executable: errExe.path, timeout: 10, gracePeriod: 1)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 4)
        XCTAssertFalse(errProbe.timedOut)
        XCTAssertThrowsError(try AntigravityClient.interpret(errProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 2. 合法配额 JSON + 1.1 MB stderr + exit(0) 应在 gracePeriod 内自然退出且不发送 SIGTERM
        let okLargeStderr = """
        #!/usr/bin/python3
        import pathlib, signal, sys
        root = pathlib.Path(__file__).parent
        def on_term(signum, frame):
            (root / 'sigterm').write_text('1')
            sys.exit(143)
        signal.signal(signal.SIGTERM, on_term)
        print(\(String(reflecting: realPayload)), flush=True)
        sys.stderr.write('w' * 1100000)
        sys.stderr.flush()
        sys.exit(0)
        """
        let okExe = try writeExecutable(okLargeStderr, to: root.appendingPathComponent("agy-ok-1mb"))
        let okProbe = try AntigravityProbe.run(executable: okExe.path, timeout: 10, gracePeriod: 3)
        XCTAssertEqual(okProbe.outputLine, realPayload)
        XCTAssertEqual(okProbe.exitCode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("sigterm").path), "有限大 stderr 应自然排空退出而不发送 SIGTERM")

        // 3. 前导未闭合 `{` + 合法多行配额 JSON + 子进程挂起时应通过节流 Pass 2 快速挽救，不必空等超时
        let unclosedLinger = """
        #!/usr/bin/python3
        import time
        print('WARN: bad { token', flush=True)
        print('''{
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": { "groups": [ { "name": "Gemini Models", "buckets": [ { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.42 } ] } ] }
          }
        }''', flush=True)
        time.sleep(60)
        """
        let lingerExe = try writeExecutable(unclosedLinger, to: root.appendingPathComponent("agy-unclosed-linger"))
        let t1 = Date()
        let lingerProbe = try AntigravityProbe.run(executable: lingerExe.path, timeout: 10, gracePeriod: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(t1), 5)
        XCTAssertFalse(lingerProbe.timedOut)
        XCTAssertEqual(try UsageParser.antigravity(Data(lingerProbe.outputLine.utf8)).metrics.first?.remainingPercent, 42)
    }

    func testWarningEnvelopeRawStdoutDiagnosticsContinuousBraceDebounceAndPostExitDrain() async throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 前置告警 JSON + stdout 纯文本未登录错误（stderr 为空）必须保留 .authentication
        let warnPlusAuthScript = """
        #!/usr/bin/python3
        import sys
        print('{"severity":"warn","error":"telemetry failed"}', flush=True)
        print('Error: You are not logged in.', flush=True)
        sys.exit(1)
        """
        let warnPlusAuthExe = try writeExecutable(warnPlusAuthScript, to: root.appendingPathComponent("agy-warn-auth-stdout"))
        let warnPlusAuthProbe = try AntigravityProbe.run(executable: warnPlusAuthExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertFalse(warnPlusAuthProbe.rawStdout.isEmpty)
        XCTAssertThrowsError(try AntigravityClient.interpret(warnPlusAuthProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 2. 前置告警 JSON + stdout 纯文本 unexpected argument "usage"（stderr 为空）必须允许 legacy 回退并成功读取
        let warnPlusFallbackScript = """
        #!/usr/bin/python3
        import sys
        if 'usage' in sys.argv[1:]:
            print('{"severity":"warn","error":"telemetry failed"}', flush=True)
            print('Error: unexpected argument "usage"', flush=True)
            sys.exit(2)
        print(\(String(reflecting: realPayload)), flush=True)
        """
        let warnPlusFallbackExe = try writeExecutable(warnPlusFallbackScript, to: root.appendingPathComponent("agy-warn-fallback-stdout"))
        let warnPlusFallbackProbe = try AntigravityProbe.run(executable: warnPlusFallbackExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(warnPlusFallbackProbe))
        let fallbackSnapshot = try await AntigravityClient.fetch(connection: Connection(cliPath: warnPlusFallbackExe.path))
        XCTAssertEqual(fallbackSnapshot.metrics.count, 3)

        // 3. 显式认证错误信封前带包含 timeout= 的调试日志不得被误判为 .timedOut
        let debugTimeoutAuthProbe = AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"authentication required"}"#,
            stderrText: "",
            rawStdout: "{\"level\":\"debug\",\"msg\":\"http timeout=45s\"}\n{\"status\":\"ERROR\",\"error\":\"authentication required\"}",
            exitCode: 1,
            timedOut: false
        )
        XCTAssertThrowsError(try AntigravityClient.interpret(debugTimeoutAuthProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 4. 前导未闭合 `{` + 合法多行配额 JSON + 每 0.05s 持续输出带 `}` 调试日志时不得重置 0.25s Pass 2 节流窗口
        let continuousBraceScript = """
        #!/usr/bin/python3
        import time
        print('WARN: bad { token', flush=True)
        print('''{
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": { "groups": [ { "name": "Gemini Models", "buckets": [ { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.61 } ] } ] }
          }
        }''', flush=True)
        for i in range(200):
            print('{"level":"debug","tick":%d}' % i, flush=True)
            time.sleep(0.05)
        """
        let continuousBraceExe = try writeExecutable(continuousBraceScript, to: root.appendingPathComponent("agy-continuous-brace"))
        let t0 = Date()
        let continuousProbe = try AntigravityProbe.run(executable: continuousBraceExe.path, timeout: 10, gracePeriod: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 4)
        XCTAssertFalse(continuousProbe.timedOut)
        XCTAssertEqual(try UsageParser.antigravity(Data(continuousProbe.outputLine.utf8)).metrics.first?.remainingPercent, 61)

        // 5. 单次输出 >1.3 MB stdout（前导噪声 + 合法配额 JSON）并立即退出时，exit 排空不得在 1 MB 处截断
        let largeStdoutScript = """
        #!/usr/bin/python3
        import sys
        sys.stdout.write('n' * 1350000 + '\\n' + \(String(reflecting: realPayload)) + '\\n')
        sys.stdout.flush()
        sys.exit(0)
        """
        let largeStdoutExe = try writeExecutable(largeStdoutScript, to: root.appendingPathComponent("agy-large-stdout-exit"))
        let largeProbe = try AntigravityProbe.run(executable: largeStdoutExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertEqual(largeProbe.exitCode, 0)
        XCTAssertEqual(largeProbe.outputLine, realPayload)
    }

    func testWarningTimeoutNeverMasksExplicitOrPlaintextAuthenticationErrors() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 无 level 前置告警超时 JSON + 显式 status: "ERROR" 认证错误（静态提取 + 端到端探针）
        let warnTimeoutPlusExplicitAuth = """
        {"severity":"warn","error":"telemetry upload timed out"}
        {"status":"ERROR","error":"authentication required"}
        """
        let extracted1 = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(warnTimeoutPlusExplicitAuth.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extracted1, stderrText: "", rawStdout: warnTimeoutPlusExplicitAuth, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        let s1 = """
        #!/usr/bin/python3
        import sys
        print('{"severity":"warn","error":"telemetry upload timed out"}', flush=True)
        print('{"status":"ERROR","error":"authentication required"}', flush=True)
        sys.exit(1)
        """
        let e1 = try writeExecutable(s1, to: root.appendingPathComponent("agy-warn-timeout-explicit-auth"))
        let p1 = try AntigravityProbe.run(executable: e1.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p1)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 2. 无 level 前置告警超时 JSON + stdout 纯文本未登录错误（stderr 为空）
        let s2 = """
        #!/usr/bin/python3
        import sys
        print('{"severity":"warn","error":"http timeout=30s"}', flush=True)
        print('Error: You are not logged in.', flush=True)
        sys.exit(1)
        """
        let e2 = try writeExecutable(s2, to: root.appendingPathComponent("agy-warn-timeout-plain-auth"))
        let p2 = try AntigravityProbe.run(executable: e2.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p2)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 3. 多行前置告警超时 JSON + stdout 纯文本未登录错误
        let s3 = """
        #!/usr/bin/python3
        import sys
        print('''{
          "severity": "warn",
          "error": "http timeout=30s"
        }''', flush=True)
        print('Error: You are not logged in.', flush=True)
        sys.exit(1)
        """
        let e3 = try writeExecutable(s3, to: root.appendingPathComponent("agy-multiline-warn-plain-auth"))
        let p3 = try AntigravityProbe.run(executable: e3.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p3)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 4. 显式 status: "ERROR" 认证错误 + stderr 超时告警
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"authentication required"}"#,
            stderrText: "WARN: telemetry request timed out",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 5. 前置告警超时 JSON + 无 status 的认证错误对象
        let warnTimeoutPlusFallbackAuth = """
        {"severity":"warn","error":"telemetry timed out"}
        {"error":"authentication required"}
        """
        let extracted5 = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(warnTimeoutPlusFallbackAuth.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extracted5, stderrText: "", rawStdout: warnTimeoutPlusFallbackAuth, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 6. 带 level 的调试超时日志 + 泛化显式错误应回退通用 .unavailable（而非 .timedOut）
        let debugTimeoutPlusGeneric = """
        {"level":"debug","msg":"http timeout=45s"}
        {"status":"ERROR","error":"command failed"}
        """
        let extracted6 = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(debugTimeoutPlusGeneric.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extracted6, stderrText: "", rawStdout: debugTimeoutPlusGeneric, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        // 7. 无 level 认证错误对象 + 泛化显式 status: "ERROR" 仍应还原为 .authentication
        let fallbackAuthPlusGeneric = """
        {"error":"authentication required"}
        {"status":"ERROR","error":"command failed"}
        """
        let extracted7 = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(fallbackAuthPlusGeneric.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extracted7, stderrText: "", rawStdout: fallbackAuthPlusGeneric, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
    }

    func testEmptyExplicitErrorTierPreservationUnclosedBraceMultilineAndDebugLogImmunity() throws {
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 告警超时 JSON + 空消息显式 ERROR + stderr 未登录 -> .authentication
        let s1 = """
        #!/usr/bin/python3
        import sys
        print('{"severity":"warn","error":"http timeout=30s"}', flush=True)
        print('{"status":"ERROR","error":""}', flush=True)
        sys.stderr.write('Error: You are not logged in.\\n')
        sys.stderr.flush()
        sys.exit(1)
        """
        let e1 = try writeExecutable(s1, to: root.appendingPathComponent("agy-warn-empty-stderr-auth"))
        let p1 = try AntigravityProbe.run(executable: e1.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p1)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 2. 告警超时 JSON + 空消息显式 ERROR + stdout 纯文本未登录（stderr 为空） -> .authentication
        let s2 = """
        #!/usr/bin/python3
        import sys
        print('{"severity":"warn","error":"http timeout=30s"}', flush=True)
        print('{"status":"ERROR","error":""}', flush=True)
        print('Error: You are not logged in.', flush=True)
        sys.exit(1)
        """
        let e2 = try writeExecutable(s2, to: root.appendingPathComponent("agy-warn-empty-plain-auth"))
        let p2 = try AntigravityProbe.run(executable: e2.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p2)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 3. 普通错误超时 JSON + 空消息显式 ERROR + stderr Gemini API key -> 专用提示
        let s3 = """
        #!/usr/bin/python3
        import sys
        print('{"error":"telemetry timed out"}', flush=True)
        print('{"status":"ERROR","error":""}', flush=True)
        sys.stderr.write('Error: Gemini API key is not supported\\n')
        sys.stderr.flush()
        sys.exit(1)
        """
        let e3 = try writeExecutable(s3, to: root.appendingPathComponent("agy-fallback-empty-apikey"))
        let p3 = try AntigravityProbe.run(executable: e3.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p3)) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录")))
        }

        // 4. 前导未闭合 `{` + 多行告警超时 JSON + stdout 纯文本未登录 -> .authentication
        let s4 = """
        #!/usr/bin/python3
        import sys
        print('WARN: bad { token', flush=True)
        print('''{
          "severity": "warn",
          "error": "http timeout=30s"
        }''', flush=True)
        print('Error: You are not logged in.', flush=True)
        sys.exit(1)
        """
        let e4 = try writeExecutable(s4, to: root.appendingPathComponent("agy-unclosed-multiline-warn"))
        let p4 = try AntigravityProbe.run(executable: e4.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p4)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 5. 前导未闭合 `{` + 多行 level:debug 超时日志 + 泛化显式 ERROR -> 通用 .unavailable（非 .timedOut）
        let s5 = """
        #!/usr/bin/python3
        import sys
        print('WARN: bad { token', flush=True)
        print('''{
          "level": "debug",
          "msg": "http timeout=45s"
        }''', flush=True)
        print('{"status":"ERROR","error":"command failed"}', flush=True)
        sys.exit(1)
        """
        let e5 = try writeExecutable(s5, to: root.appendingPathComponent("agy-unclosed-multiline-debug"))
        let p5 = try AntigravityProbe.run(executable: e5.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p5)) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        // 6. 前导未闭合 `{` + 多行普通认证错误 JSON + 泛化显式 ERROR -> .authentication
        let s6 = """
        #!/usr/bin/python3
        import sys
        print('WARN: bad { token', flush=True)
        print('''{
          "error": "authentication required"
        }''', flush=True)
        print('{"status":"ERROR","error":"command failed"}', flush=True)
        sys.exit(1)
        """
        let e6 = try writeExecutable(s6, to: root.appendingPathComponent("agy-unclosed-multiline-auth"))
        let p6 = try AntigravityProbe.run(executable: e6.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p6)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 7. 结构化 level:debug 超时日志 + 纯文本未登录 -> .authentication；单独 debug 日志 -> 通用 .unavailable
        let s7a = """
        #!/usr/bin/python3
        import sys
        print('{"level":"debug","msg":"http timeout=45s"}', flush=True)
        print('Error: You are not logged in.', flush=True)
        sys.exit(1)
        """
        let e7a = try writeExecutable(s7a, to: root.appendingPathComponent("agy-debug-plus-plain-auth"))
        let p7a = try AntigravityProbe.run(executable: e7a.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p7a)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"level":"debug","msg":"http timeout=45s"}"#,
            stderrText: "",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        // 8. 成对孤立 `{ ... }` 包裹 debug 超时/认证日志 + 泛化显式 ERROR -> 通用 .unavailable
        let s8a = """
        #!/usr/bin/python3
        import sys
        print('WARN: bad { token', flush=True)
        print('{"level":"debug","msg":"http timeout=45s"}', flush=True)
        print('WARN: trailing }', flush=True)
        print('{"status":"ERROR","error":"command failed"}', flush=True)
        sys.exit(1)
        """
        let e8a = try writeExecutable(s8a, to: root.appendingPathComponent("agy-paired-stray-debug-timeout"))
        let p8a = try AntigravityProbe.run(executable: e8a.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p8a)) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        let s8b = """
        #!/usr/bin/python3
        import sys
        print('WARN: bad { token', flush=True)
        print('{"level":"debug","msg":"unauthorized check skipped"}', flush=True)
        print('WARN: trailing }', flush=True)
        print('{"status":"ERROR","error":"command failed"}', flush=True)
        sys.exit(1)
        """
        let e8b = try writeExecutable(s8b, to: root.appendingPathComponent("agy-paired-stray-debug-auth"))
        let p8b = try AntigravityProbe.run(executable: e8b.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p8b)) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        // 9. 成对孤立 `{ ... }` 包裹多行告警超时 JSON + stdout 纯文本未登录 -> .authentication
        let s9 = """
        #!/usr/bin/python3
        import sys
        print('WARN: bad { token', flush=True)
        print('''{
          "severity": "warn",
          "error": "http timeout=30s"
        }''', flush=True)
        print('WARN: trailing }', flush=True)
        print('Error: You are not logged in.', flush=True)
        sys.exit(1)
        """
        let e9 = try writeExecutable(s9, to: root.appendingPathComponent("agy-paired-stray-multiline-warn"))
        let p9 = try AntigravityProbe.run(executable: e9.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(p9)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
    }

    func testLevelLogRejectedOnExitZeroAndDoesNotTriggerLegacyFallback() async throws {
        // 1. exitCode == 0、stderr 为空且仅输出带 level 字段的配额形状 JSON 时，Parser 与 interpret 都必须拒绝
        let debugGroupsLine = #"{"level":"debug","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}}"#
        XCTAssertThrowsError(try UsageParser.antigravity(Data(debugGroupsLine.utf8))) { error in
            XCTAssertEqual(error as? UsageError, .invalidData)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: debugGroupsLine, stderrText: "", exitCode: 0, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"level":"info","msg":"loading"}"#, stderrText: "", exitCode: 0, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        // 2. 带 level 字段的调试日志包含未知命令关键词时，不得触发 legacy 回退或掩盖主探针认证错误
        let debugUnknown = #"{"level":"debug","msg":"unknown command cache skipped"}"#
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"authentication required"}"#,
            stderrText: "",
            rawStdout: debugUnknown + "\n" + #"{"status":"ERROR","error":"authentication required"}"#,
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"command failed"}"#,
            stderrText: "",
            rawStdout: debugUnknown + "\n" + #"{"status":"ERROR","error":"command failed"}"#,
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: debugUnknown,
            stderrText: "",
            exitCode: 1,
            timedOut: false
        )))

        // 3. 端到端 AntigravityClient.fetch 不应误切 legacy 模式，应直接抛出 .authentication
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacyMarker = root.appendingPathComponent("legacy-called")
        let script = """
        #!/usr/bin/python3
        import pathlib, sys
        if '-p' in sys.argv[1:]:
            pathlib.Path(\(String(reflecting: legacyMarker.path))).write_text('1')
            print(\(String(reflecting: realPayload)), flush=True)
            sys.exit(0)
        print(\(String(reflecting: debugUnknown)), flush=True)
        print('{"status":"ERROR","error":"authentication required"}', flush=True)
        sys.exit(1)
        """
        let exe = try writeExecutable(script, to: root.appendingPathComponent("agy-debug-unknown-auth"))
        do {
            _ = try await AntigravityClient.fetch(connection: Connection(cliPath: exe.path))
            XCTFail("应当抛出 .authentication")
        } catch let error as UsageError {
            XCTAssertEqual(error, .authentication)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyMarker.path))

        // 4. 非错误型 severity 日志与 level 日志对称拦截，且告警对象仅检查 error 字段而不受 msg 关键词误触发回退
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"severity":"debug","msg":"http timeout=45s"}"#,
            stderrText: "",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"severity":"debug","msg":"unknown command cache skipped"}"#,
            stderrText: "",
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"severity":"warn","error":"telemetry failed","msg":"unknown command cache skipped"}"#,
            stderrText: "",
            exitCode: 1,
            timedOut: false
        )))
        let severityGroupsLine = #"{"severity":"debug","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}}"#
        XCTAssertThrowsError(try UsageParser.antigravity(Data(severityGroupsLine.utf8))) { error in
            XCTAssertEqual(error as? UsageError, .invalidData)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: severityGroupsLine, stderrText: "", exitCode: 0, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        // 5. 带 severity 的 status:"ERROR" 日志不得混入显式错误层或触发 legacy 回退，也不得污染泛化错误
        let warnStatusTimeoutPlusFallbackAuth = """
        {"severity":"warn","status":"ERROR","error":"telemetry upload timed out"}
        {"error":"authentication required"}
        """
        let extractedWarnAuth = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(warnStatusTimeoutPlusFallbackAuth.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedWarnAuth, stderrText: "", rawStdout: warnStatusTimeoutPlusFallbackAuth, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"severity":"warn","status":"ERROR","error":"telemetry upload timed out"}"#,
            stderrText: "Error: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let warnStatusTimeoutPlusExplicitAuth = """
        {"severity":"warn","status":"ERROR","error":"telemetry upload timed out"}
        {"status":"ERROR","error":"authentication required"}
        """
        let extractedWarnExplicitAuth = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(warnStatusTimeoutPlusExplicitAuth.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedWarnExplicitAuth, stderrText: "", rawStdout: warnStatusTimeoutPlusExplicitAuth, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let debugStatusUnknown = #"{"severity":"debug","status":"ERROR","error":"unknown command cache skipped"}"#
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: debugStatusUnknown, stderrText: "", exitCode: 1, timedOut: false
        )))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: debugStatusUnknown, stderrText: "", exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        let warnTimeoutPlusGeneric = """
        {"severity":"warn","error":"telemetry upload timed out"}
        {"status":"ERROR","error":"command failed"}
        """
        let extractedWarnGeneric = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(warnTimeoutPlusGeneric.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedWarnGeneric, stderrText: "", rawStdout: warnTimeoutPlusGeneric, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        let warnUnknownPlusGeneric = """
        {"severity":"warn","error":"unknown command 'telemetry' ignored"}
        {"status":"ERROR","error":"command failed"}
        """
        let extractedWarnUnknown = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(warnUnknownPlusGeneric.utf8)))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: extractedWarnUnknown, stderrText: "", rawStdout: warnUnknownPlusGeneric, exitCode: 1, timedOut: false
        )))

        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"severity":"warn","error":"telemetry upload timed out"}"#,
            stderrText: "",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        // 6. stderr 中的结构化 level / 非错误 severity 日志同样不得污染错误分类或误触发 legacy 回退
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"severity":"warn","error":"telemetry failed"}"#,
            stderrText: #"{"level":"debug","msg":"http timeout=45s"}"#,
            rawStdout: "{\"severity\":\"warn\",\"error\":\"telemetry failed\"}\nError: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"severity":"warn","error":"telemetry failed"}"#,
            stderrText: #"{"severity":"warn","error":"telemetry upload timed out"}"#,
            rawStdout: "{\"severity\":\"warn\",\"error\":\"telemetry failed\"}\nError: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "",
            stderrText: "{\"severity\":\"warn\",\"error\":\"telemetry upload timed out\"}\nError: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"command failed"}"#,
            stderrText: #"{"level":"debug","msg":"http timeout=45s"}"#,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"level":"info","msg":"loading"}"#,
            stderrText: #"{"level":"debug","msg":"http timeout=45s"}"#,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"command failed"}"#,
            stderrText: #"{"level":"debug","msg":"unknown command cache skipped"}"#,
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"command failed"}"#,
            stderrText: #"{"severity":"warn","error":"unknown command 'telemetry' ignored"}"#,
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "",
            stderrText: "{\"level\":\"debug\",\"msg\":\"http timeout=45s\"}\n{\"status\":\"ERROR\",\"error\":\"authentication required\"}",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 7. 非显式非告警错误信封命中终局错误时同样短路 legacy 回退；纯未知命令仍允许回退
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"error":"authentication required"}"#,
            stderrText: "Error: unexpected argument \"usage\"",
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"error":"Gemini API key is not supported"}"#,
            stderrText: "Error: unknown command \"usage\"",
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"error":"unknown command 'usage'"}"#,
            stderrText: "",
            exitCode: 2,
            timedOut: false
        )))

        // 8. 任意有效诊断来源命中终局错误时均统一短路 legacy 回退，而 warning-severity 超时日志不阻断真实回退
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"command failed"}"#,
            stderrText: "Error: unexpected argument \"usage\"",
            rawStdout: "{\"error\":\"authentication required\"}\n{\"status\":\"ERROR\",\"error\":\"command failed\"}",
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"severity":"warn","error":"telemetry failed"}"#,
            stderrText: "Error: unknown command \"usage\"",
            rawStdout: "{\"severity\":\"warn\",\"error\":\"telemetry failed\"}\nError: You are not logged in.",
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"command failed"}"#,
            stderrText: "Error: You are not logged in.\nError: unknown command \"usage\"",
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: "",
            stderrText: "Error: You are not logged in.\nError: unknown command \"usage\"",
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: "Error: You are not logged in.",
            stderrText: "Error: unexpected argument \"usage\"",
            exitCode: 1,
            timedOut: false
        )))
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"severity":"warn","error":"http timeout=30s"}"#,
            stderrText: "Error: unexpected argument \"usage\"",
            rawStdout: #"{"severity":"warn","error":"http timeout=30s"}"#,
            exitCode: 2,
            timedOut: false
        )))
    }

    func testNonExplicitErrorPrecedenceAndEmptyGroupsHandling() {
        // 1. 非显式非告警错误信封的认证根因不被外围 stderr/stdout 超时警告覆盖
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"error":"authentication required"}"#,
            stderrText: "WARN: telemetry request timed out",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"error":"authentication required"}"#,
            stderrText: "",
            rawStdout: "WARN: http timeout=30s\n{\"error\":\"authentication required\"}",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"command failed"}"#,
            stderrText: "WARN: telemetry timeout\n{\"error\":\"authentication required\"}",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 2. 空 groups: [] 不再被视作合法配额信封：正常退出仍报无可用窗口，非零退出保留 stderr 根因，且不遮蔽后续载荷
        let emptyGroups = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: emptyGroups,
            stderrText: "",
            exitCode: 0,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 未提供可用额度窗口")))
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: emptyGroups,
            stderrText: "Error: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: emptyGroups,
            stderrText: "Error: You are not logged in.",
            exitCode: 1,
            timedOut: false
        )))

        let emptyThenReal = Data((#"{"groups":[]}"# + "\n" + realPayload + "\n").utf8)
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: emptyThenReal), realPayload)

        let emptyThenError = #"{"groups":[]}"# + "\n" + #"{"status":"ERROR","error":"authentication required"}"#
        let extractedError = AntigravityProbe.extractJSONPayload(from: Data(emptyThenError.utf8))
        XCTAssertEqual(extractedError, #"{"status":"ERROR","error":"authentication required"}"#)
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedError ?? "",
            stderrText: "",
            rawStdout: emptyThenError,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 3. 非空 groups 但空 buckets 在非零退出时同样优先保留 stderr 诊断根因
        let emptyBuckets = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[]}]}}}"#
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: emptyBuckets,
            stderrText: "Error: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 4. 前导未闭合 `{ "` 后接带未配对引号的非 `{` 行内 JSON：提取、诊断与非 JSON 过滤保持一致
        let mixedErrorLine = "WARN: bad { \"token\nWARN: stray \" quote {\"status\":\"ERROR\",\"error\":\"authentication required\"}"
        let extractedMixedError = AntigravityProbe.extractJSONPayload(from: Data(mixedErrorLine.utf8))
        XCTAssertEqual(extractedMixedError, #"{"status":"ERROR","error":"authentication required"}"#)
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedMixedError ?? "",
            stderrText: "",
            rawStdout: mixedErrorLine,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        let filteredMixed = AntigravityProbe.nonJSONText(from: mixedErrorLine)
        XCTAssertTrue(filteredMixed.contains("WARN: stray"))
        XCTAssertFalse(filteredMixed.contains("authentication required"))

        let mixedUsageLine = "WARN: bad { \"token\nWARN: stray \" quote \(realPayload)"
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: Data(mixedUsageLine.utf8)), realPayload)

        let multiObjLine = "WARN: bad { \"token\n{\"level\":\"info\",\"msg\":\"ok\"} WARN: stray \" quote {\"status\":\"ERROR\",\"error\":\"authentication required\"}"
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: Data(multiObjLine.utf8)), #"{"status":"ERROR","error":"authentication required"}"#)

        XCTAssertTrue(AntigravityProbe.diagnosticMessages(from: mixedErrorLine).contains("authentication required"))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "",
            stderrText: mixedErrorLine,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
    }

    func testExplicitErrorPrecedenceFloodTerminationAndNestedStackBudget() throws {
        // 1. 显式 status:"ERROR" 错误根因不被 stderr/plainStdout 中的 "Gemini API key" 字样覆盖
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"authentication required"}"#,
            stderrText: "INFO: Gemini API key not set; falling back to Google login",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"status":"ERROR","error":"request timed out"}"#,
            stderrText: "INFO: Gemini API key not set; falling back to Google login",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .timedOut)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"error":"authentication required"}"#,
            stderrText: "INFO: Gemini API key not set; falling back to Google login",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 2. stdout 泛洪中断轮询后不得再白等 5s gracePeriod，必须立即终止子进程并保留已提取错误信封
        let root = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let floodScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stdout.write('{"status":"ERROR","error":"authentication required"}\\n')
        sys.stdout.write(' ' * 4050000)
        sys.stdout.flush()
        time.sleep(60)
        """
        let floodExe = try writeExecutable(floodScript, to: root.appendingPathComponent("agy-error-flood"))
        let floodStart = Date()
        let floodProbe = try AntigravityProbe.run(executable: floodExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertLessThan(Date().timeIntervalSince(floodStart), 2.5)
        XCTAssertThrowsError(try AntigravityClient.interpret(floodProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 3. 深层畸形嵌套 `{"a": bad ` 病态输入受外层探测预算保护，仍可快速提取内层有效配额载荷
        let padding = String(repeating: " ", count: 900_000)
        let nested = Data(("WARN: bad { token\n" + String(repeating: "{\"a\": bad ", count: 400) + padding + realPayload + String(repeating: "}", count: 400)).utf8)
        let parseStart = Date()
        let extractedNested = AntigravityProbe.extractJSONPayload(from: nested)
        XCTAssertLessThan(Date().timeIntervalSince(parseStart), 2.0)
        XCTAssertEqual(extractedNested, realPayload)

        // 4. 前导未闭合 `{` + 260 行合法嵌套日志不得耗尽 Pass 2 外层预算，单行/多行配额及嵌套错误信封均应完整提取
        let nestedLogs = (0..<260).map { #"{"level":"info","meta":{"i":\#($0)}}"# }.joined(separator: "\n")
        let manyNestedSingle = Data(("WARN: bad { token\n" + nestedLogs + "\n" + realPayload + "\n").utf8)
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: manyNestedSingle), realPayload)

        let multilinePayload = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": { "groups": [ { "name": "Gemini Models", "buckets": [ { "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.4 } ] } ] }
          }
        }
        """
        let manyNestedMulti = Data(("WARN: bad { token\n" + nestedLogs + "\n" + multilinePayload + "\n").utf8)
        let extractedMulti = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: manyNestedMulti))
        XCTAssertEqual(try UsageParser.antigravity(Data(extractedMulti.utf8)).metrics.first?.remainingPercent, 40)

        let nestedAuthError = #"{"status":"ERROR","command":{"name":"usage"},"error":"authentication required"}"#
        let manyNestedError = "WARN: bad { token\n" + nestedLogs + "\n" + nestedAuthError + "\n"
        let extractedNestedErr = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(manyNestedError.utf8)))
        XCTAssertEqual(extractedNestedErr, nestedAuthError)
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedNestedErr,
            stderrText: "",
            rawStdout: manyNestedError,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let strayQuoteLogs = (0..<260).map { #"WARN: stray " quote {"level":"info","meta":{"i":\#($0)}}"# }.joined(separator: "\n")
        let strayQuoteError = "WARN: bad { \"token\n" + strayQuoteLogs + "\nWARN: stray \" quote " + nestedAuthError + "\n"
        let extractedStrayErr = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(strayQuoteError.utf8)))
        XCTAssertEqual(extractedStrayErr, nestedAuthError)
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedStrayErr,
            stderrText: "",
            rawStdout: strayQuoteError,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 5. 空显式错误信封存在时，stderr 超时告警不得覆盖非显式 JSON 错误里的 .authentication 根因
        let emptyThenFallbackAuth = "{\"status\":\"ERROR\",\"error\":\"\"}\n{\"error\":\"authentication required\"}"
        let extractedEmptyFallback = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(emptyThenFallbackAuth.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedEmptyFallback,
            stderrText: "WARN: telemetry request timed out",
            rawStdout: emptyThenFallbackAuth,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 6. level: "error" / "fatal" 结构化错误正常提取与短路回退，同时继续拒绝带 level 的配额伪装对象
        for levelErr in [
            #"{"level":"error","error":"authentication required"}"#,
            #"{"level":"fatal","status":"ERROR","error":"not logged in"}"#
        ] {
            let extracted = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(levelErr.utf8)))
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: extracted, stderrText: "", rawStdout: levelErr, exitCode: 1, timedOut: false
            ))) { error in
                XCTAssertEqual(error as? UsageError, .authentication)
            }
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: "", stderrText: levelErr, exitCode: 1, timedOut: false
            ))) { error in
                XCTAssertEqual(error as? UsageError, .authentication)
            }
            XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
                outputLine: extracted, stderrText: "Error: unexpected argument \"usage\"", rawStdout: levelErr, exitCode: 1, timedOut: false
            )))
        }
        let levelErrorGroups = #"{"level":"error","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}}"#
        XCTAssertNil(AntigravityProbe.extractJSONPayload(from: Data(levelErrorGroups.utf8)))
        XCTAssertThrowsError(try UsageParser.antigravity(Data(levelErrorGroups.utf8))) { error in
            XCTAssertEqual(error as? UsageError, .invalidData)
        }

        // 7. Gemini API key 提示日志不得误报为不支持或阻断回退；非 JSON 行按行判读
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "",
            stderrText: "INFO: Gemini API key not set; falling back to Google login\nError: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: "",
            stderrText: "INFO: Gemini API key not set; falling back to Google login\nError: unexpected argument \"usage\"",
            exitCode: 2,
            timedOut: false
        )))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "",
            stderrText: "INFO: Gemini API key not set; falling back to Google login\nError: service temporarily unavailable",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }

        // 8. severity: error/fatal/非字符串均拒绝作为配额信封；level: null 仍正常识别为错误信封
        for badSeverity in [
            #"{"severity":"error","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}}"#,
            #"{"severity":"fatal","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}}"#,
            #"{"severity":3,"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}}"#
        ] {
            XCTAssertNil(AntigravityProbe.extractJSONPayload(from: Data(badSeverity.utf8)))
            XCTAssertThrowsError(try UsageParser.antigravity(Data(badSeverity.utf8))) { error in
                XCTAssertEqual(error as? UsageError, .invalidData)
            }
        }
        let nullLevelAuth = #"{"level":null,"error":"authentication required"}"#
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: Data(nullLevelAuth.utf8)), nullLevelAuth)
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: nullLevelAuth, stderrText: "", exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"level":null,"status":"ERROR","error":"unknown command 'usage'"}"#,
            stderrText: "", exitCode: 2, timedOut: false
        )))

        // 9. 空显式错误信封存在时，stderr 超时告警也不得覆盖非显式 JSON 的 Gemini API key 错误
        let emptyThenGeminiKey = "{\"status\":\"ERROR\",\"error\":\"\"}\n{\"error\":\"Gemini API key is not supported\"}"
        let extractedEmptyGemini = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(emptyThenGeminiKey.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedEmptyGemini,
            stderrText: "WARN: telemetry request timed out",
            rawStdout: emptyThenGeminiKey,
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录")))
        }

        // 10. 前置纯文本 WARN: 超时日志不得掩盖后续 .authentication 或阻断 legacy 回退；
        //     多条独立错误信封不因合并字符串而让超时抢占认证；非零 startIndex Data 切片不得越界
        for outLine in ["", #"{"severity":"warn","error":"telemetry failed"}"#, #"{"status":"ERROR","error":"command failed"}"#] {
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: outLine,
                stderrText: "WARN: telemetry request timed out\nError: You are not logged in.",
                exitCode: 1,
                timedOut: false
            ))) { error in
                XCTAssertEqual(error as? UsageError, .authentication)
            }
        }
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: "",
            stderrText: "WARN: telemetry request timed out\nError: unexpected argument \"usage\"",
            exitCode: 2,
            timedOut: false
        )))
        let multiExplicit = "{\"status\":\"ERROR\",\"error\":\"telemetry timed out\"}\n{\"status\":\"ERROR\",\"error\":\"authentication required\"}"
        let extractedMultiExplicit = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(multiExplicit.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedMultiExplicit, stderrText: "", rawStdout: multiExplicit, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        let multiFallback = "{\"error\":\"telemetry timed out\"}\n{\"error\":\"authentication required\"}"
        let extractedMultiFallback = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(multiFallback.utf8)))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: extractedMultiFallback, stderrText: "", rawStdout: multiFallback, exitCode: 1, timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"error":"telemetry timed out"}"#,
            stderrText: "",
            rawStdout: "{\"error\":\"telemetry timed out\"}\nError: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        let sliced = Data(("xxWARN: bad { token\n" + realPayload).utf8).dropFirst(2)
        XCTAssertEqual(AntigravityProbe.extractJSONPayload(from: sliced), realPayload)

        // 11. 未配置 Gemini API key / 回退 Google 账号提示不得误判为 Gemini API key 不支持错误或阻断 legacy 回退
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "",
            stderrText: "Error: Gemini API key not set; falling back to Google account login\nError: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: "",
            stderrText: "Gemini API key not configured; sign in with a Google account\nError: unexpected argument \"usage\"",
            exitCode: 2,
            timedOut: false
        )))
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "",
            stderrText: "Using Google account instead of Gemini API key\nError: You are not logged in.",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        for unsupportedMessage in [
            "/usage failed: not available with a Gemini API key",
            "Error: Gemini API key is not supported",
            "Usage requires a Google account, not a Gemini API key"
        ] {
            let probe = AntigravityProbe(
                outputLine: "",
                stderrText: unsupportedMessage,
                exitCode: 1,
                timedOut: false
            )
            XCTAssertThrowsError(try AntigravityClient.interpret(probe)) { error in
                XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录")))
            }
            XCTAssertFalse(AntigravityClient.shouldFallbackToLegacy(probe))
        }

        // 12. 跨来源错误判读统一采用 highestPriorityError，避免低优先级 stderr 超时掩盖更高优先级根因
        for highPriorityRaw in [
            #"{"error":"authentication required"}"#,
            "Error: You are not logged in.",
            "Error: Gemini API key is not supported"
        ] {
            let expected: UsageError = highPriorityRaw.contains("Gemini API key")
                ? .unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录"))
                : .authentication
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: #"{"status":"ERROR","error":"command failed"}"#,
                stderrText: "Error: telemetry upload timed out",
                rawStdout: highPriorityRaw + "\n" + #"{"status":"ERROR","error":"command failed"}"#,
                exitCode: 1,
                timedOut: false
            ))) { error in
                XCTAssertEqual(error as? UsageError, expected)
            }
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: #"{"severity":"warn","error":"telemetry failed"}"#,
                stderrText: "Error: telemetry upload timed out",
                rawStdout: "{\"severity\":\"warn\",\"error\":\"telemetry failed\"}\n" + highPriorityRaw,
                exitCode: 1,
                timedOut: false
            ))) { error in
                XCTAssertEqual(error as? UsageError, expected)
            }
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "Error: You are not logged in.",
            stderrText: "Error: telemetry upload timed out",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"message":"authentication required"}"#,
            stderrText: "Error: telemetry upload timed out",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 13. 大体积多错误信封（~2.1MB，低于 4MB 上限）合并时不重复序列化正文，不触发长度丢弃；含非空 errors 的配额形 JSON 应被拒绝
        let largeErrorRoot = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: largeErrorRoot) }
        let largeExplicitScript = """
        #!/usr/bin/python3
        import json, sys
        blob = ("a/b/c/" * 350000)
        print(json.dumps({"status": "ERROR", "error": blob}), flush=True)
        print(json.dumps({"status": "ERROR", "error": "authentication required"}), flush=True)
        sys.exit(1)
        """
        let largeExplicitExe = try writeExecutable(largeExplicitScript, to: largeErrorRoot.appendingPathComponent("agy-large-explicit-errors"))
        let largeExplicitProbe = try AntigravityProbe.run(executable: largeExplicitExe.path, timeout: 10, gracePeriod: 1)
        XCTAssertLessThan(largeExplicitProbe.outputLine.utf8.count, 4_000_000)
        XCTAssertThrowsError(try AntigravityClient.interpret(largeExplicitProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }
        let largeFallbackScript = """
        #!/usr/bin/python3
        import json, sys
        blob = ("x/y/z/" * 350000)
        print(json.dumps({"error": blob}), flush=True)
        print(json.dumps({"error": "unknown command 'usage'"}), flush=True)
        sys.exit(2)
        """
        let largeFallbackExe = try writeExecutable(largeFallbackScript, to: largeErrorRoot.appendingPathComponent("agy-large-fallback-errors"))
        let largeFallbackProbe = try AntigravityProbe.run(executable: largeFallbackExe.path, timeout: 10, gracePeriod: 1)
        XCTAssertLessThan(largeFallbackProbe.outputLine.utf8.count, 4_000_000)
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(largeFallbackProbe))

        let usageWithErrors = #"{"errors":["failed"],"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}}"#
        let usageWithErrorsObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(usageWithErrors.utf8)) as? [String: Any])
        XCTAssertFalse(AntigravityProbe.isUsageEnvelopeJSONObject(usageWithErrorsObj))
        XCTAssertThrowsError(try UsageParser.antigravity(Data(usageWithErrors.utf8))) { error in
            XCTAssertEqual(error as? UsageError, .invalidData)
        }

        // 14. stdout 泛洪触及 4MB+1 哨兵值时，保留截断至 4MB 的 rawStdout 以保住伴随错误根因与 legacy 回退线索
        let floodExplicitScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stdout.write('{"status":"ERROR","error":"command failed"}\\n')
        sys.stdout.write('Error: You are not logged in.\\n')
        sys.stdout.write(' ' * 4050000)
        sys.stdout.flush()
        time.sleep(60)
        """
        let floodExplicitExe = try writeExecutable(floodExplicitScript, to: largeErrorRoot.appendingPathComponent("agy-flood-explicit-raw"))
        let floodExplicitStart = Date()
        let floodExplicitProbe = try AntigravityProbe.run(executable: floodExplicitExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertLessThan(Date().timeIntervalSince(floodExplicitStart), 2.5)
        XCTAssertFalse(floodExplicitProbe.rawStdout.isEmpty)
        XCTAssertLessThanOrEqual(floodExplicitProbe.rawStdout.utf8.count, 4_000_000)
        XCTAssertThrowsError(try AntigravityClient.interpret(floodExplicitProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let floodWarnAuthScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stdout.write('{"severity":"warn","error":"telemetry failed"}\\n')
        sys.stdout.write('{"error":"authentication required"}\\n')
        sys.stdout.write(' ' * 4050000)
        sys.stdout.flush()
        time.sleep(60)
        """
        let floodWarnAuthExe = try writeExecutable(floodWarnAuthScript, to: largeErrorRoot.appendingPathComponent("agy-flood-warn-auth-raw"))
        let floodWarnAuthStart = Date()
        let floodWarnAuthProbe = try AntigravityProbe.run(executable: floodWarnAuthExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertLessThan(Date().timeIntervalSince(floodWarnAuthStart), 2.5)
        XCTAssertFalse(floodWarnAuthProbe.rawStdout.isEmpty)
        XCTAssertLessThanOrEqual(floodWarnAuthProbe.rawStdout.utf8.count, 4_000_000)
        XCTAssertThrowsError(try AntigravityClient.interpret(floodWarnAuthProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let floodWarnFallbackScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stdout.write('{"severity":"warn","error":"telemetry failed"}\\n')
        sys.stdout.write('Error: unexpected argument "usage"\\n')
        sys.stdout.write(' ' * 4050000)
        sys.stdout.flush()
        time.sleep(60)
        """
        let floodWarnFallbackExe = try writeExecutable(floodWarnFallbackScript, to: largeErrorRoot.appendingPathComponent("agy-flood-warn-fallback-raw"))
        let floodWarnFallbackProbe = try AntigravityProbe.run(executable: floodWarnFallbackExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertTrue(floodWarnFallbackProbe.rawStdout.contains("unexpected argument \"usage\""))
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: floodWarnFallbackProbe.outputLine,
            stderrText: floodWarnFallbackProbe.stderrText,
            rawStdout: floodWarnFallbackProbe.rawStdout,
            exitCode: 2,
            timedOut: false
        )))

        // 15. 非空 groups 但空 buckets（无法解析为有效 Snapshot）不触发 foundUsage 提前退出，保留后续 stdout 诊断与 legacy 回退
        let emptyBucketsLine = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[]}]}}}"#
        let emptyBucketsCases: [(String, String, Int32, UsageError)] = [
            ("plain-auth", "Error: You are not logged in.", 1, .authentication),
            ("json-auth", #"{"error":"authentication required"}"#, 1, .authentication),
            ("gemini-key", "Error: Gemini API key is not supported", 1, .unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录")))
        ]
        for (label, trailing, code, expectedError) in emptyBucketsCases {
            let script = """
            #!/usr/bin/python3
            import sys
            print(\(String(reflecting: emptyBucketsLine)), flush=True)
            print(\(String(reflecting: trailing)), flush=True)
            sys.exit(\(code))
            """
            let exe = try writeExecutable(script, to: largeErrorRoot.appendingPathComponent("agy-empty-buckets-\(label)"))
            let probe = try AntigravityProbe.run(executable: exe.path, timeout: 5, gracePeriod: 1)
            XCTAssertThrowsError(try AntigravityClient.interpret(probe), label) { error in
                XCTAssertEqual(error as? UsageError, expectedError, label)
            }
        }
        let emptyBucketsFallbackScript = """
        #!/usr/bin/python3
        import sys
        print(\(String(reflecting: emptyBucketsLine)), flush=True)
        print('Error: unexpected argument "usage"', flush=True)
        sys.exit(2)
        """
        let emptyBucketsFallbackExe = try writeExecutable(emptyBucketsFallbackScript, to: largeErrorRoot.appendingPathComponent("agy-empty-buckets-fallback"))
        let emptyBucketsFallbackProbe = try AntigravityProbe.run(executable: emptyBucketsFallbackExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(emptyBucketsFallbackProbe))

        let emptyBucketsOnlyScript = """
        #!/usr/bin/python3
        import sys
        print(\(String(reflecting: emptyBucketsLine)), flush=True)
        sys.exit(0)
        """
        let emptyBucketsOnlyExe = try writeExecutable(emptyBucketsOnlyScript, to: largeErrorRoot.appendingPathComponent("agy-empty-buckets-only"))
        let emptyBucketsOnlyProbe = try AntigravityProbe.run(executable: emptyBucketsOnlyExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(emptyBucketsOnlyProbe)) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 未提供可用额度窗口")))
        }

        // 16. 成对孤立 `{ ... }` 包裹合法配额 JSON 且子进程驻留时，通过 Pass 2 快速挽救而非空等超时
        let pairedBraceLingerScript = """
        #!/usr/bin/python3
        import time
        print('WARN: bad { token', flush=True)
        print(\(String(reflecting: realPayload)), flush=True)
        print('WARN: trailing }', flush=True)
        time.sleep(60)
        """
        let pairedBraceLingerExe = try writeExecutable(pairedBraceLingerScript, to: largeErrorRoot.appendingPathComponent("agy-paired-brace-linger"))
        let pairedStart = Date()
        let pairedProbe = try AntigravityProbe.run(executable: pairedBraceLingerExe.path, timeout: 10, gracePeriod: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(pairedStart), 3.0)
        XCTAssertFalse(pairedProbe.timedOut)
        XCTAssertEqual(try AntigravityClient.interpret(pairedProbe).metrics.count, 3)

        // 17. 大体积 stderr（400KB 日志 + 尾部未登录错误）退出排空不得截断在 256KB
        let largeStderrAuthScript = """
        #!/usr/bin/python3
        import sys, time
        print('{"status":"ERROR","error":"command failed"}', flush=True)
        time.sleep(0.05)
        sys.stderr.write('w' * 400000 + '\\nError: You are not logged in.\\n')
        sys.stderr.flush()
        sys.exit(1)
        """
        let largeStderrAuthExe = try writeExecutable(largeStderrAuthScript, to: largeErrorRoot.appendingPathComponent("agy-large-stderr-tail-auth"))
        let largeStderrAuthProbe = try AntigravityProbe.run(executable: largeStderrAuthExe.path, timeout: 5, gracePeriod: 1)
        XCTAssertThrowsError(try AntigravityClient.interpret(largeStderrAuthProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 18. 无 JSON 错误/告警信封的 stdout/stderr 泛洪同样保留截断至 4MB 的 rawStdout 诊断与回退线索
        let floodPlainAuthScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stdout.write('Error: You are not logged in.\\n')
        sys.stdout.write(' ' * 4050000)
        sys.stdout.flush()
        time.sleep(60)
        """
        let floodPlainAuthExe = try writeExecutable(floodPlainAuthScript, to: largeErrorRoot.appendingPathComponent("agy-flood-plain-auth"))
        let floodPlainAuthStart = Date()
        let floodPlainAuthProbe = try AntigravityProbe.run(executable: floodPlainAuthExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertLessThan(Date().timeIntervalSince(floodPlainAuthStart), 2.5)
        XCTAssertEqual(floodPlainAuthProbe.outputLine, "")
        XCTAssertFalse(floodPlainAuthProbe.rawStdout.isEmpty)
        XCTAssertLessThanOrEqual(floodPlainAuthProbe.rawStdout.utf8.count, 4_000_000)
        XCTAssertThrowsError(try AntigravityClient.interpret(floodPlainAuthProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let floodInfoGeminiScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stdout.write('{"level":"info","msg":"loading"}\\n')
        sys.stdout.write('Error: Gemini API key is not supported\\n')
        sys.stdout.write(' ' * 4050000)
        sys.stdout.flush()
        time.sleep(60)
        """
        let floodInfoGeminiExe = try writeExecutable(floodInfoGeminiScript, to: largeErrorRoot.appendingPathComponent("agy-flood-info-gemini"))
        let floodInfoGeminiProbe = try AntigravityProbe.run(executable: floodInfoGeminiExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertEqual(floodInfoGeminiProbe.outputLine, "")
        XCTAssertThrowsError(try AntigravityClient.interpret(floodInfoGeminiProbe)) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录")))
        }

        let floodStderrWithPlainStdoutScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stdout.write('Error: You are not logged in.\\n')
        sys.stdout.flush()
        chunk = 'x' * 65536
        for _ in range(145):
            sys.stderr.write(chunk)
        sys.stderr.flush()
        time.sleep(60)
        """
        let floodStderrWithPlainStdoutExe = try writeExecutable(floodStderrWithPlainStdoutScript, to: largeErrorRoot.appendingPathComponent("agy-flood-stderr-plain-stdout"))
        let floodStderrStart = Date()
        let floodStderrProbe = try AntigravityProbe.run(executable: floodStderrWithPlainStdoutExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertLessThan(Date().timeIntervalSince(floodStderrStart), 3.0)
        XCTAssertFalse(floodStderrProbe.rawStdout.isEmpty)
        XCTAssertThrowsError(try AntigravityClient.interpret(floodStderrProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let floodPlainFallbackScript = """
        #!/usr/bin/python3
        import sys
        prefix = 'Error: unexpected argument "usage"\\n'
        sys.stdout.write(prefix + ' ' * (4000005 - len(prefix)))
        sys.stdout.flush()
        sys.exit(2)
        """
        let floodPlainFallbackExe = try writeExecutable(floodPlainFallbackScript, to: largeErrorRoot.appendingPathComponent("agy-flood-plain-fallback"))
        let floodPlainFallbackProbe = try AntigravityProbe.run(executable: floodPlainFallbackExe.path, timeout: 10, gracePeriod: 1)
        XCTAssertEqual(floodPlainFallbackProbe.outputLine, "")
        XCTAssertTrue(floodPlainFallbackProbe.rawStdout.contains("unexpected argument \"usage\""))
        if floodPlainFallbackProbe.exitCode == 2 {
            XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(floodPlainFallbackProbe))
        }
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: "",
            stderrText: "",
            rawStdout: floodPlainFallbackProbe.rawStdout,
            exitCode: 2,
            timedOut: false
        )))

        // 19. 显式 status:"ERROR" 信封仅携带或同时携带顶层 message 时应提取诊断文案，非错误 level/severity 仍不得泄露 message
        for payload in [
            #"{"status":"ERROR","message":"authentication required"}"#,
            #"{"status":"ERROR","error":"","message":"authentication required"}"#,
            #"{"status":"ERROR","error":"command failed","message":"authentication required"}"#
        ] {
            let extracted = try XCTUnwrap(AntigravityProbe.extractJSONPayload(from: Data(payload.utf8)))
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: payload,
                stderrText: "",
                exitCode: 1,
                timedOut: false
            )), payload) { error in
                XCTAssertEqual(error as? UsageError, .authentication, payload)
            }
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: extracted,
                stderrText: "",
                rawStdout: payload,
                exitCode: 1,
                timedOut: false
            )), payload) { error in
                XCTAssertEqual(error as? UsageError, .authentication, payload)
            }
        }
        XCTAssertTrue(AntigravityClient.shouldFallbackToLegacy(AntigravityProbe(
            outputLine: #"{"status":"ERROR","message":"unknown command 'usage'"}"#,
            stderrText: "",
            exitCode: 2,
            timedOut: false
        )))
        for nonErrorPayload in [
            #"{"severity":"warn","status":"ERROR","message":"http timeout=30s"}"#,
            #"{"level":"debug","status":"ERROR","message":"http timeout=30s"}"#
        ] {
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: nonErrorPayload,
                stderrText: "",
                exitCode: 1,
                timedOut: false
            )), nonErrorPayload) { error in
                XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")), nonErrorPayload)
            }
        }

        // 20. exitCode == 0 且 stderr 仅含被过滤的非错误日志时，保留 UsageParser.antigravity 的真实错误分类
        let emptyGroupsLine = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#
        for noiseStderr in [
            "WARN: telemetry failed",
            "INFO: Gemini API key not set; falling back to Google login",
            #"{"level":"debug","msg":"http timeout=45s"}"#
        ] {
            XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
                outputLine: emptyGroupsLine,
                stderrText: noiseStderr,
                exitCode: 0,
                timedOut: false
            )), noiseStderr) { error in
                XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 未提供可用额度窗口")), noiseStderr)
            }
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"status":"SUCCESS","msg":"not logged in hint"}"#,
            stderrText: "INFO: update available",
            exitCode: 0,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .invalidData)
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: emptyGroupsLine,
            stderrText: "Error: You are not logged in.",
            exitCode: 0,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        // 21. 泛洪中断时对另一条管道的最终排空不提前截断在 256KB
        let stdoutFloodLargeStderrScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stderr.write('w' * 400000 + '\\nError: You are not logged in.\\n')
        sys.stderr.flush()
        time.sleep(0.05)
        sys.stdout.write(' ' * 4050000)
        sys.stdout.flush()
        time.sleep(60)
        """
        let stdoutFloodLargeStderrExe = try writeExecutable(stdoutFloodLargeStderrScript, to: largeErrorRoot.appendingPathComponent("agy-stdout-flood-large-stderr"))
        let stdoutFloodLargeStderrProbe = try AntigravityProbe.run(executable: stdoutFloodLargeStderrExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertThrowsError(try AntigravityClient.interpret(stdoutFloodLargeStderrProbe)) { error in
            XCTAssertEqual(error as? UsageError, .authentication)
        }

        let stderrFloodLargeStdoutScript = """
        #!/usr/bin/python3
        import sys, time
        sys.stdout.write('n' * 350000 + '\\n' + \(String(reflecting: realPayload)) + '\\n')
        sys.stdout.flush()
        time.sleep(0.05)
        chunk = 'x' * 65536
        for _ in range(145):
            sys.stderr.write(chunk)
        sys.stderr.flush()
        time.sleep(60)
        """
        let stderrFloodLargeStdoutExe = try writeExecutable(stderrFloodLargeStdoutScript, to: largeErrorRoot.appendingPathComponent("agy-stderr-flood-large-stdout"))
        let stderrFloodLargeStdoutProbe = try AntigravityProbe.run(executable: stderrFloodLargeStdoutExe.path, timeout: 10, gracePeriod: 5)
        XCTAssertEqual(try AntigravityClient.interpret(stderrFloodLargeStdoutProbe).metrics.count, 3)

        // 22. 空 groups / 空 buckets 响应前带任意日志行（exit 0、stderr 为空）时仍保留“未提供可用额度窗口”文案
        let emptyWindowCases: [(String, String)] = [
            ("info-plus-empty-groups", "{\"level\":\"info\",\"msg\":\"loading\"}\n" + emptyGroupsLine),
            ("warn-plus-empty-buckets", "WARN: notice\n" + emptyBucketsLine),
            ("warn-json-plus-empty-groups", "{\"severity\":\"warn\",\"error\":\"telemetry failed\"}\n" + emptyGroupsLine)
        ]
        for (label, output) in emptyWindowCases {
            let script = """
            #!/usr/bin/python3
            import sys
            print(\(String(reflecting: output)), flush=True)
            sys.exit(0)
            """
            let exe = try writeExecutable(script, to: largeErrorRoot.appendingPathComponent("agy-\(label)"))
            let probe = try AntigravityProbe.run(executable: exe.path, timeout: 5, gracePeriod: 1)
            XCTAssertThrowsError(try AntigravityClient.interpret(probe), label) { error in
                XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 未提供可用额度窗口")), label)
            }
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: #"{"level":"debug","data":{"groups":[]}}"#,
            stderrText: "",
            exitCode: 0,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
        }
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(
            outputLine: "WARN: notice\n" + emptyGroupsLine,
            stderrText: "",
            exitCode: 1,
            timedOut: false
        ))) { error in
            XCTAssertEqual(error as? UsageError, .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试")))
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
