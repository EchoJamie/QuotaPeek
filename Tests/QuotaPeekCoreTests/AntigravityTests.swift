import XCTest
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
        // 未登录时 agy 挂起等待授权 → 超时按登录问题处理
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(outputLine: "", stderrText: "", exitCode: nil, timedOut: true)))
        // API Key 登录不支持 /usage
        do {
            _ = try AntigravityClient.interpret(AntigravityProbe(
                outputLine: #"{"status":"ERROR","error":"/usage failed: not available with a Gemini API key"}"#,
                stderrText: "", exitCode: 2, timedOut: false))
            XCTFail("应当抛出错误")
        } catch let error as UsageError {
            XCTAssertEqual(error.errorDescription, L10n.text("Antigravity 配额仅支持 Google 账号登录"))
        } catch { XCTFail("\(error)") }
        do {
            _ = try AntigravityClient.interpret(AntigravityProbe(
                outputLine: #"{"status":"ERROR","error":"authentication failed or timed out"}"#,
                stderrText: "", exitCode: 1, timedOut: false))
            XCTFail("应当抛出错误")
        } catch let error as UsageError {
            XCTAssertEqual(error, .authentication)
        } catch { XCTFail("\(error)") }
        // 非零退出且无 JSON → 通用不可用
        XCTAssertThrowsError(try AntigravityClient.interpret(AntigravityProbe(outputLine: "", stderrText: "", exitCode: 1, timedOut: false)))
        // 成功输出放行
        XCTAssertNoThrow(try AntigravityClient.interpret(AntigravityProbe(outputLine: realPayload, stderrText: "", exitCode: nil, timedOut: false)))
    }

    func testLocateResolvesCustomExecutablePath() throws {
        // 自定义路径必须指向可执行文件，不存在时返回 nil；不依赖本机是否安装 agy
        XCTAssertNil(AntigravityClient.locate(customPath: "/nonexistent/agy"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(AntigravityClient.locate(customPath: url.path), url.path)
    }
}
