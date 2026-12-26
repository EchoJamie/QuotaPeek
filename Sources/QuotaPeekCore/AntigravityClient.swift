import Foundation
import Darwin

public enum AntigravityClient {
    static let primaryArguments = ["--log-file", "/dev/null", "usage", "--json"]
    static let legacyArguments = ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null"]

    public static func locate(customPath: String = "") -> String? {
        if !customPath.isEmpty {
            return CLIEnvironment.resolveExecutablePath(customPath)
        }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/agy" }
        let candidates = paths + [NSHomeDirectory() + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        for candidate in candidates {
            if let resolved = CLIEnvironment.resolveExecutablePath(candidate) {
                return resolved
            }
        }
        return nil
    }

    public static func fetch(connection: Connection) async throws -> Snapshot {
        guard let path = locate(customPath: connection.cliPath) else {
            throw UsageError.unavailable(LocalizedText("未找到 Antigravity CLI（agy），请先安装并登录"))
        }
        return try await CLIEnvironment.runBlocking { cancellation in
            let primary = try AntigravityProbe.run(
                executable: path,
                arguments: primaryArguments,
                timeout: 45,
                cancellation: cancellation
            )
            let probe: AntigravityProbe
            if shouldFallbackToLegacy(primary) {
                if cancellation.isCancelled { throw CancellationError() }
                probe = try AntigravityProbe.run(
                    executable: path,
                    arguments: legacyArguments,
                    timeout: 45,
                    cancellation: cancellation
                )
            } else {
                probe = primary
            }
            return try AntigravityClient.interpret(probe)
        }
    }

    static func shouldFallbackToLegacy(_ probe: AntigravityProbe) -> Bool {
        guard !probe.timedOut, let exitCode = probe.exitCode, exitCode != 0 else { return false }
        var parts = AntigravityProbe.diagnosticMessages(from: probe.stderrText)
        if !probe.outputLine.isEmpty {
            if let object = (try? JSONSerialization.jsonObject(with: Data(probe.outputLine.utf8))) as? [String: Any] {
                if AntigravityProbe.isUsageEnvelopeJSONObject(object) {
                    return false
                }
                if AntigravityProbe.isExplicitErrorEnvelopeJSONObject(object) {
                    parts.append(contentsOf: AntigravityProbe.extractErrorMessages(from: object))
                } else if AntigravityProbe.isErrorEnvelopeJSONObject(object),
                          !AntigravityProbe.isWarningSeverityJSONObject(object) {
                    parts.append(contentsOf: AntigravityProbe.extractErrorMessages(from: object))
                } else if !AntigravityProbe.isNonErrorLevelJSONObject(object) && !AntigravityProbe.isWarningSeverityJSONObject(object) {
                    parts.append(probe.outputLine)
                }
            } else {
                parts.append(contentsOf: AntigravityProbe.diagnosticPlainLines(from: probe.outputLine))
                parts.append(contentsOf: AntigravityProbe.fallbackErrorMessages(from: probe.outputLine))
            }
        }
        if !probe.rawStdout.isEmpty {
            parts.append(contentsOf: AntigravityProbe.diagnosticPlainLines(from: probe.rawStdout))
            parts.append(contentsOf: AntigravityProbe.fallbackErrorMessages(from: probe.rawStdout))
        }
        let nonEmptyParts = parts.filter { !$0.isEmpty }
        if specificErrorForFailureMessages(nonEmptyParts) != nil {
            return false
        }
        let combined = nonEmptyParts.joined(separator: "\n")
        return [
            "unexpected argument",
            "unknown command",
            "unknown subcommand",
            "flag provided but not defined"
        ].contains { combined.containsASCIICaseInsensitive($0) }
    }

    /// 判读探针结果。超时按网络/响应超时处理，避免将瞬时超时误判为登录失效；
    /// 仅在明确的未登录或认证错误（且不含超时文案）时抛出 `.authentication`。
    static func interpret(_ probe: AntigravityProbe) throws -> Snapshot {
        let stderrMessages = AntigravityProbe.diagnosticMessages(from: probe.stderrText)
        if !probe.outputLine.isEmpty {
            let line = probe.outputLine
            if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
                if AntigravityProbe.isUsageEnvelopeJSONObject(object) {
                    return try UsageParser.antigravity(root: object)
                }
                if AntigravityProbe.isErrorEnvelopeJSONObject(object) {
                    let jsonMessages = AntigravityProbe.extractErrorMessages(from: object)
                    let fallbackStdout = AntigravityProbe.fallbackErrorMessages(from: probe.rawStdout)
                    let plainStdoutLines = AntigravityProbe.diagnosticPlainLines(from: probe.rawStdout)
                    let stderrSpecific = specificErrorForFailureMessages(stderrMessages)
                    let fallbackSpecific = specificErrorForFailureMessages(fallbackStdout)
                    let plainSpecific = specificErrorForFailureMessages(plainStdoutLines)
                    let secondarySpecific = highestPriorityError(in: [stderrSpecific, fallbackSpecific, plainSpecific].compactMap { $0 })
                    if !AntigravityProbe.isWarningSeverityJSONObject(object) {
                        let jsonSpecific = specificErrorForFailureMessages(jsonMessages)
                        if AntigravityProbe.isExplicitErrorEnvelopeJSONObject(object) {
                            if let specific = jsonSpecific ?? secondarySpecific {
                                throw specific
                            }
                            throw errorForFailureMessage(jsonMessages.first ?? "")
                        } else {
                            if let specific = highestPriorityError(in: [jsonSpecific, secondarySpecific].compactMap { $0 }) {
                                throw specific
                            }
                            throw errorForFailureMessage(jsonMessages.first ?? "")
                        }
                    } else {
                        if let specific = secondarySpecific {
                            throw specific
                        }
                        if probe.exitCode == 0 && stderrMessages.isEmpty && AntigravityProbe.containsEmptyUsageEnvelope(in: probe.rawStdout) {
                            throw UsageError.unavailable(LocalizedText("Antigravity 未提供可用额度窗口"))
                        }
                        throw UsageError.unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试"))
                    }
                }
                if probe.timedOut { throw UsageError.timedOut }
                if AntigravityProbe.isNonErrorLevelJSONObject(object) || AntigravityProbe.isWarningSeverityJSONObject(object) {
                    if let specific = highestPriorityError(in: [
                        specificErrorForFailureMessages(stderrMessages),
                        specificErrorForFailureMessages(AntigravityProbe.fallbackErrorMessages(from: probe.rawStdout)),
                        specificErrorForFailureMessages(AntigravityProbe.diagnosticPlainLines(from: probe.rawStdout))
                    ].compactMap { $0 }) {
                        throw specific
                    }
                    if probe.exitCode == 0 && stderrMessages.isEmpty && AntigravityProbe.containsEmptyUsageEnvelope(in: probe.rawStdout) {
                        throw UsageError.unavailable(LocalizedText("Antigravity 未提供可用额度窗口"))
                    }
                    throw UsageError.unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试"))
                }
                if (probe.exitCode ?? 0) != 0 || !stderrMessages.isEmpty {
                    if let specific = highestPriorityError(in: [
                        specificErrorForFailureMessages(stderrMessages),
                        specificErrorForFailureMessage(line),
                        specificErrorForFailureMessages(AntigravityProbe.fallbackErrorMessages(from: probe.rawStdout)),
                        specificErrorForFailureMessages(AntigravityProbe.diagnosticPlainLines(from: probe.rawStdout))
                    ].compactMap { $0 }) {
                        throw specific
                    }
                    throw errorForFailureMessage(line)
                }
                return try UsageParser.antigravity(Data(line.utf8))
            }
        }
        if probe.timedOut { throw UsageError.timedOut }
        if let specific = highestPriorityError(in: [
            specificErrorForFailureMessages(stderrMessages),
            specificErrorForFailureMessages(AntigravityProbe.fallbackErrorMessages(from: probe.outputLine)),
            specificErrorForFailureMessages(AntigravityProbe.diagnosticPlainLines(from: probe.outputLine)),
            specificErrorForFailureMessages(AntigravityProbe.fallbackErrorMessages(from: probe.rawStdout)),
            specificErrorForFailureMessages(AntigravityProbe.diagnosticPlainLines(from: probe.rawStdout))
        ].compactMap { $0 }) {
            throw specific
        }
        if probe.exitCode == 0 && stderrMessages.isEmpty &&
            (AntigravityProbe.containsEmptyUsageEnvelope(in: probe.outputLine) || AntigravityProbe.containsEmptyUsageEnvelope(in: probe.rawStdout)) {
            throw UsageError.unavailable(LocalizedText("Antigravity 未提供可用额度窗口"))
        }
        throw UsageError.unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试"))
    }

    private static func errorPriority(_ error: UsageError) -> Int {
        switch error {
        case .unavailable(let text) where text == LocalizedText("Antigravity 配额仅支持 Google 账号登录"):
            return 3
        case .authentication:
            return 2
        case .timedOut:
            return 1
        default:
            return 0
        }
    }

    private static func highestPriorityError(in errors: [UsageError]) -> UsageError? {
        var best: UsageError?
        var bestRank = -1
        for error in errors {
            let rank = errorPriority(error)
            if rank > bestRank {
                best = error
                bestRank = rank
            }
        }
        return best
    }

    private static func specificErrorForFailureMessages(_ messages: [String]) -> UsageError? {
        highestPriorityError(in: messages.compactMap { specificErrorForFailureMessage($0) })
    }

    private static func specificErrorForFailureMessage(_ message: String) -> UsageError? {
        if isGeminiAPIKeyUnsupportedMessage(message) {
            return .unavailable(LocalizedText("Antigravity 配额仅支持 Google 账号登录"))
        }
        if isTimeoutMessage(message) {
            return .timedOut
        }
        if isAuthenticationMessage(message) {
            return .authentication
        }
        return nil
    }

    private static func isGeminiAPIKeyUnsupportedMessage(_ text: String) -> Bool {
        guard text.containsASCIICaseInsensitive("Gemini API key") else { return false }
        let unconfiguredHints = [
            "not set",
            "not configured",
            "no gemini api key",
            "missing gemini api key",
            "falling back"
        ]
        if unconfiguredHints.contains(where: { text.containsASCIICaseInsensitive($0) }) {
            return false
        }
        return [
            "not available",
            "unavailable",
            "not supported",
            "unsupported",
            "only available",
            "requires google",
            "requires a google account",
            "only supports google",
            "google account only"
        ].contains { text.containsASCIICaseInsensitive($0) }
    }

    private static func errorForFailureMessage(_ message: String) -> UsageError {
        specificErrorForFailureMessage(message) ?? .unavailable(LocalizedText("Antigravity 暂时无法读取额度，请稍后重试"))
    }

    private static func isTimeoutMessage(_ text: String) -> Bool {
        ["timed out", "timeout", "deadline exceeded"].contains { text.containsASCIICaseInsensitive($0) }
    }

    private static func isAuthenticationMessage(_ text: String) -> Bool {
        ["authentication", "unauthorized", "unauthenticated", "not logged in"].contains { text.containsASCIICaseInsensitive($0) }
    }
}

/// 一次 agy 只读探针的产物：`outputLine` 是提取出的完整 JSON 对象文本或原始文本输出。
struct AntigravityProbe {
    let outputLine: String
    let stderrText: String
    let rawStdout: String
    let exitCode: Int32?
    let timedOut: Bool

    init(outputLine: String, stderrText: String, rawStdout: String = "", exitCode: Int32?, timedOut: Bool) {
        self.outputLine = outputLine; self.stderrText = stderrText; self.rawStdout = rawStdout
        self.exitCode = exitCode; self.timedOut = timedOut
    }

    static func extractErrorMessage(from object: [String: Any]) -> String {
        if let errorString = object["error"] as? String {
            let trimmed = errorString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let errorDict = object["error"] as? [String: Any],
           let nested = errorDict["message"] as? String {
            let trimmed = nested.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if isExplicitErrorEnvelopeJSONObject(object),
           let message = object["message"] as? String {
            return message.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    static func extractErrorMessages(from object: [String: Any]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        let single = extractErrorMessage(from: object)
        if !single.isEmpty, seen.insert(single).inserted {
            result.append(single)
        }
        if isExplicitErrorEnvelopeJSONObject(object),
           let message = object["message"] as? String {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        if let errors = object["errors"] as? [String] {
            for raw in errors {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                    result.append(trimmed)
                }
            }
        }
        return result
    }

    static func isUsageEnvelopeJSONObject(_ object: [String: Any]) -> Bool {
        (try? UsageParser.antigravity(root: object)) != nil
    }

    static func isExplicitErrorEnvelopeJSONObject(_ object: [String: Any]) -> Bool {
        guard !isNonErrorLevelJSONObject(object), !isWarningSeverityJSONObject(object) else { return false }
        return (object["status"] as? String)?.equalsASCIICaseInsensitive("ERROR") == true
    }

    static func isWarningSeverityJSONObject(_ object: [String: Any]) -> Bool {
        guard let severity = object["severity"] as? String else { return false }
        return ["trace", "debug", "info", "warn", "warning"].contains { severity.equalsASCIICaseInsensitive($0) }
    }

    static func isNonErrorLevelJSONObject(_ object: [String: Any]) -> Bool {
        guard let rawLevel = object["level"], !(rawLevel is NSNull) else { return false }
        guard let level = rawLevel as? String else { return true }
        return ["trace", "debug", "info", "warn", "warning"].contains { level.equalsASCIICaseInsensitive($0) }
    }

    private static func topLevelJSONObjectSpans(in data: Data) -> (spans: [(Range<Int>, [String: Any])], hasUnclosedBrace: Bool, hadInvalidTopLevelObject: Bool) {
        var spans: [(Range<Int>, [String: Any])] = []
        var depth = 0
        var startIndex: Int?
        var inString = false
        var escaped = false
        var hadInvalidTopLevelObject = false
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            for index in 0..<count {
                let byte = base[index]
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == 92 {
                        escaped = true
                    } else if byte == 34 {
                        inString = false
                    }
                    continue
                }
                if byte == 34 && depth > 0 {
                    inString = true
                    continue
                }
                if byte == 123 {
                    if depth == 0 { startIndex = index }
                    depth += 1
                } else if byte == 125 && depth > 0 {
                    depth -= 1
                    if depth == 0, let start = startIndex {
                        let slice = Data(bytes: base.advanced(by: start), count: index - start + 1)
                        if let object = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any] {
                            spans.append((start..<(index + 1), object))
                        } else {
                            hadInvalidTopLevelObject = true
                        }
                        startIndex = nil
                    }
                }
            }
        }
        return (spans, depth > 0, hadInvalidTopLevelObject)
    }

    private static func stackJSONObjectSpans(
        in data: Data,
        outerBudgetBytes: inout Int,
        failedOuterBudgetCount: inout Int
    ) -> [(Range<Int>, [String: Any])] {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return [] }
            let count = raw.count
            var openStack: [Int] = []
            var outermost: [(Int, Int)] = []
            var inString = false
            var escaped = false
            var index = 0
            while index < count {
                let byte = base[index]
                if inString {
                    if byte == 10 {
                        inString = false
                        escaped = false
                    } else if escaped {
                        escaped = false
                    } else if byte == 92 {
                        escaped = true
                    } else if byte == 34 {
                        inString = false
                    }
                    index += 1
                    continue
                }
                if byte == 34 && !openStack.isEmpty {
                    inString = true
                    index += 1
                    continue
                }
                if byte == 123 {
                    var look = index + 1
                    while look < count && (base[look] == 32 || base[look] == 9 || base[look] == 13 || base[look] == 10) {
                        look += 1
                    }
                    if look < count && (base[look] == 34 || base[look] == 125) {
                        openStack.append(index)
                    }
                } else if byte == 125, let start = openStack.popLast() {
                    if outermost.last.map({ $0.0 > start }) == true {
                        let sliceLength = index - start + 1
                        if failedOuterBudgetCount > 0 && sliceLength <= outerBudgetBytes {
                            outerBudgetBytes -= sliceLength
                            let outerSlice = Data(bytes: base.advanced(by: start), count: sliceLength)
                            if (try? JSONSerialization.jsonObject(with: outerSlice)) is [String: Any] {
                                while let last = outermost.last, last.0 > start {
                                    outermost.removeLast()
                                }
                                outermost.append((start, index))
                            } else {
                                failedOuterBudgetCount -= 1
                            }
                        }
                    } else {
                        outermost.append((start, index))
                    }
                }
                index += 1
            }

            var spans: [(Range<Int>, [String: Any])] = []
            for (start, end) in outermost {
                let slice = Data(bytes: base.advanced(by: start), count: end - start + 1)
                if let object = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any] {
                    spans.append((start..<(end + 1), object))
                }
            }
            return spans
        }
    }

    private static func mergeLineLocalJSONObjectSpans(
        in data: Data,
        into existing: [(Range<Int>, [String: Any])]
    ) -> [(Range<Int>, [String: Any])] {
        guard !data.isEmpty else { return existing }
        var added: [(Range<Int>, [String: Any])] = []
        var removedIndices = IndexSet()
        var spanIdx = 0
        let count = data.count
        var lineStart = 0
        var lineBudgetBytes = 16_000_000
        var lineFailedBudgetCount = 1024
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            while lineStart < count {
                var lineEnd = lineStart
                var hasOpen = false
                var hasClose = false
                while lineEnd < count && base[lineEnd] != 10 {
                    let byte = base[lineEnd]
                    if byte == 123 { hasOpen = true }
                    else if byte == 125 { hasClose = true }
                    lineEnd += 1
                }
                while spanIdx < existing.count && existing[spanIdx].0.upperBound <= lineStart {
                    spanIdx += 1
                }
                let enclosed = spanIdx < existing.count
                    && existing[spanIdx].0.lowerBound <= lineStart
                    && existing[spanIdx].0.upperBound >= lineEnd
                if hasOpen && hasClose && !enclosed {
                    let lineData = Data(bytes: base.advanced(by: lineStart), count: lineEnd - lineStart)
                    var checkIdx = spanIdx
                    for (localRange, object) in stackJSONObjectSpans(in: lineData, outerBudgetBytes: &lineBudgetBytes, failedOuterBudgetCount: &lineFailedBudgetCount) {
                        let globalRange = (lineStart + localRange.lowerBound)..<(lineStart + localRange.upperBound)
                        while checkIdx < existing.count && existing[checkIdx].0.upperBound <= globalRange.lowerBound {
                            checkIdx += 1
                        }
                        var scan = checkIdx
                        var overlaps: [Int] = []
                        var canReplace = true
                        while scan < existing.count && existing[scan].0.lowerBound < globalRange.upperBound {
                            let existingRange = existing[scan].0
                            if globalRange.lowerBound <= existingRange.lowerBound
                                && globalRange.upperBound >= existingRange.upperBound
                                && globalRange != existingRange {
                                overlaps.append(scan)
                            } else {
                                canReplace = false
                                break
                            }
                            scan += 1
                        }
                        guard canReplace else { continue }
                        for idx in overlaps { removedIndices.insert(idx) }
                        added.append((globalRange, object))
                    }
                }
                lineStart = lineEnd + 1
            }
        }
        guard !added.isEmpty else { return existing }
        let kept = existing.enumerated().compactMap { removedIndices.contains($0.offset) ? nil : $0.element }
        return (kept + added).sorted { $0.0.lowerBound < $1.0.lowerBound }
    }

    private static func fallbackJSONObjectSpans(in data: Data) -> [(Range<Int>, [String: Any])] {
        var fullBudgetBytes = 16_000_000
        var fullFailedBudgetCount = 1024
        return mergeLineLocalJSONObjectSpans(
            in: data,
            into: stackJSONObjectSpans(in: data, outerBudgetBytes: &fullBudgetBytes, failedOuterBudgetCount: &fullFailedBudgetCount)
        )
    }

    private static func jsonObjectSpans(in data: Data) -> [(Range<Int>, [String: Any])] {
        let scanned = topLevelJSONObjectSpans(in: data)
        if !scanned.hasUnclosedBrace && !scanned.hadInvalidTopLevelObject {
            return scanned.spans
        }
        let stackSpans = fallbackJSONObjectSpans(in: data)
        return stackSpans.isEmpty ? scanned.spans : stackSpans
    }

    static func containsEmptyUsageEnvelope(in text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let emptyWindowError = UsageError.unavailable(LocalizedText("Antigravity 未提供可用额度窗口"))
        for (_, object) in jsonObjectSpans(in: Data(text.utf8)) {
            do {
                _ = try UsageParser.antigravity(root: object)
            } catch let error as UsageError where error == emptyWindowError {
                return true
            } catch {
                continue
            }
        }
        return false
    }

    static func nonJSONText(from text: String) -> String {
        guard !text.isEmpty else { return "" }
        let data = Data(text.utf8)
        let spans = jsonObjectSpans(in: data)
        if !spans.isEmpty {
            var remaining = Data()
            var cursor = 0
            for (range, _) in spans {
                if range.lowerBound > cursor {
                    remaining.append(data[cursor..<range.lowerBound])
                }
                remaining.append(10)
                cursor = range.upperBound
            }
            if cursor < data.count {
                remaining.append(data[cursor..<data.count])
            }
            return String(decoding: remaining, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let plainLines = text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { rawLine -> String? in
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.first == "{", trimmed.last == "}",
               (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) is [String: Any] {
                return nil
            }
            return trimmed
        }
        return plainLines.joined(separator: "\n")
    }

    static func diagnosticMessages(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let data = Data(text.utf8)
        let spans = jsonObjectSpans(in: data)
        var explicit: [String] = []
        var fallback: [String] = []
        var seen = Set<String>()
        func collect(_ object: [String: Any]) {
            guard isErrorEnvelopeJSONObject(object), !isWarningSeverityJSONObject(object) else { return }
            let targetIsExplicit = isExplicitErrorEnvelopeJSONObject(object)
            for message in extractErrorMessages(from: object) where seen.insert(message).inserted {
                if targetIsExplicit {
                    explicit.append(message)
                } else {
                    fallback.append(message)
                }
            }
        }
        if !spans.isEmpty {
            for (_, object) in spans { collect(object) }
        } else {
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.first == "{", trimmed.last == "}",
                      let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else { continue }
                collect(object)
            }
        }
        var result = explicit
        result.append(contentsOf: fallback)
        result.append(contentsOf: diagnosticPlainLines(from: text))
        return result
    }

    private static let nonErrorPlainLogPattern = #"(?i)\A(?:\[)?(?:trace|debug|info|warn|warning)(?:\]|\s*:)\s*"#

    static func isNonErrorPlainLogLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.range(of: nonErrorPlainLogPattern, options: .regularExpression) != nil
    }

    static func diagnosticPlainLines(from text: String) -> [String] {
        nonJSONLines(from: text).filter { !isNonErrorPlainLogLine($0) }
    }

    static func nonJSONLines(from text: String) -> [String] {
        let plain = nonJSONText(from: text)
        guard !plain.isEmpty else { return [] }
        return plain.split(separator: "\n", omittingEmptySubsequences: true).compactMap { rawLine in
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    static func fallbackErrorMessages(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let data = Data(text.utf8)
        let spans = jsonObjectSpans(in: data)
        var nonWarning: [String] = []
        var seen = Set<String>()
        func collect(_ object: [String: Any]) {
            guard isErrorEnvelopeJSONObject(object),
                  !isExplicitErrorEnvelopeJSONObject(object),
                  !isWarningSeverityJSONObject(object) else { return }
            for message in extractErrorMessages(from: object) where seen.insert(message).inserted {
                nonWarning.append(message)
            }
        }
        if !spans.isEmpty {
            for (_, object) in spans { collect(object) }
        } else {
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.first == "{", trimmed.last == "}",
                      let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else { continue }
                collect(object)
            }
        }
        return nonWarning
    }

    static func isErrorEnvelopeJSONObject(_ object: [String: Any]) -> Bool {
        guard !isNonErrorLevelJSONObject(object) else { return false }
        if let status = object["status"] as? String, status.equalsASCIICaseInsensitive("ERROR") { return true }
        if object["error"] is String { return true }
        if (object["error"] as? [String: Any])?["message"] is String { return true }
        if let errors = object["errors"] as? [String],
           errors.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) { return true }
        return false
    }

    /// 收集多个错误形 JSON 信封，按显式 `status: "ERROR"`、普通错误对象、告警对象三层隔离，避免前置告警遮蔽或污染显式错误。
    private struct ErrorEnvelopeCollector {
        private var explicitEnvelope: String?
        private var explicitMessages: [String] = []
        private var seenExplicitMessages = Set<String>()

        private var fallbackEnvelope: String?
        private var fallbackMessages: [String] = []
        private var seenFallbackMessages = Set<String>()

        private var warningEnvelope: String?
        private var warningMessages: [String] = []
        private var seenWarningMessages = Set<String>()

        mutating func record(_ raw: String, object: [String: Any]) {
            let messages = AntigravityProbe.extractErrorMessages(from: object)
            let hasMessage = !messages.isEmpty
            if AntigravityProbe.isExplicitErrorEnvelopeJSONObject(object) {
                if explicitEnvelope == nil || hasMessage {
                    explicitEnvelope = raw
                }
                for message in messages where seenExplicitMessages.insert(message).inserted {
                    explicitMessages.append(message)
                }
            } else if AntigravityProbe.isWarningSeverityJSONObject(object) {
                if warningEnvelope == nil || hasMessage {
                    warningEnvelope = raw
                }
                for message in messages where seenWarningMessages.insert(message).inserted {
                    warningMessages.append(message)
                }
            } else {
                if fallbackEnvelope == nil || hasMessage {
                    fallbackEnvelope = raw
                }
                for message in messages where seenFallbackMessages.insert(message).inserted {
                    fallbackMessages.append(message)
                }
            }
        }

        mutating func merge(_ other: ErrorEnvelopeCollector) {
            if let explicit = other.explicitEnvelope,
               explicitEnvelope == nil || (!other.explicitMessages.isEmpty && explicitMessages.isEmpty) {
                explicitEnvelope = explicit
            }
            for message in other.explicitMessages where seenExplicitMessages.insert(message).inserted {
                explicitMessages.append(message)
            }
            if let fallback = other.fallbackEnvelope,
               fallbackEnvelope == nil || (!other.fallbackMessages.isEmpty && fallbackMessages.isEmpty) {
                fallbackEnvelope = fallback
            }
            for message in other.fallbackMessages where seenFallbackMessages.insert(message).inserted {
                fallbackMessages.append(message)
            }
            if let warning = other.warningEnvelope,
               warningEnvelope == nil || (!other.warningMessages.isEmpty && warningMessages.isEmpty) {
                warningEnvelope = warning
            }
            for message in other.warningMessages where seenWarningMessages.insert(message).inserted {
                warningMessages.append(message)
            }
        }

        var combinedEnvelope: String? {
            if !explicitMessages.isEmpty {
                if explicitMessages.count > 1,
                   let data = try? JSONSerialization.data(withJSONObject: [
                       "status": "ERROR",
                       "errors": explicitMessages
                   ], options: [.withoutEscapingSlashes]) {
                    return String(decoding: data, as: UTF8.self)
                }
                return explicitEnvelope
            }
            if !fallbackMessages.isEmpty {
                if fallbackMessages.count > 1,
                   let data = try? JSONSerialization.data(withJSONObject: [
                       "errors": fallbackMessages
                   ], options: [.withoutEscapingSlashes]) {
                    return String(decoding: data, as: UTF8.self)
                }
                return fallbackEnvelope
            }
            if !warningMessages.isEmpty {
                if warningMessages.count > 1,
                   let data = try? JSONSerialization.data(withJSONObject: [
                       "severity": "warn",
                       "errors": warningMessages
                   ], options: [.withoutEscapingSlashes]) {
                    return String(decoding: data, as: UTF8.self)
                }
                return warningEnvelope
            }
            return explicitEnvelope ?? fallbackEnvelope ?? warningEnvelope
        }
    }

    /// 增量顶层 `{...}` 扫描器：每次仅扫描新增字节，避免分块读取时的 O(N²) 复制与重复解析。
    private struct TopLevelJSONScanner {
        private var cursor = 0
        private var depth = 0
        private var startIndex: Int?
        private var inString = false
        private var escaped = false
        private(set) var errors = ErrorEnvelopeCollector()
        private(set) var hadInvalidTopLevelObject = false
        var firstError: String? { errors.combinedEnvelope }
        var hasUnclosedBrace: Bool { depth > 0 }
        var needsFallbackScan: Bool { depth > 0 || hadInvalidTopLevelObject }

        mutating func scan(in buffer: Data) -> String? {
            guard cursor < buffer.count else { return nil }
            let found: String? = buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                let count = raw.count
                var index = cursor
                while index < count {
                    let byte = base[index]
                    if inString {
                        if escaped {
                            escaped = false
                        } else if byte == 92 {
                            escaped = true
                        } else if byte == 34 {
                            inString = false
                        }
                        index += 1
                        continue
                    }
                    if byte == 34 && depth > 0 {
                        inString = true
                        index += 1
                        continue
                    }
                    if byte == 123 {
                        if depth == 0 { startIndex = index }
                        depth += 1
                    } else if byte == 125 && depth > 0 {
                        depth -= 1
                        if depth == 0, let start = startIndex {
                            let slice = Data(bytes: base.advanced(by: start), count: index - start + 1)
                            if let object = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any] {
                                if AntigravityProbe.isUsageEnvelopeJSONObject(object) {
                                    cursor = index + 1
                                    startIndex = nil
                                    return String(decoding: slice, as: UTF8.self)
                                }
                                if AntigravityProbe.isErrorEnvelopeJSONObject(object) {
                                    errors.record(String(decoding: slice, as: UTF8.self), object: object)
                                }
                            } else {
                                hadInvalidTopLevelObject = true
                            }
                            startIndex = nil
                        }
                    }
                    index += 1
                }
                cursor = count
                return nil
            }
            return found
        }
    }

    /// 区分配额数据信封与候选错误信封，避免前置告警 JSON 遮蔽后续真实配额/错误 JSON，且不截断中间多行候选。
    static func extractJSONPayloads(from buffer: Data) -> (usage: String?, error: String?) {
        guard !buffer.isEmpty else { return (nil, nil) }
        let data = buffer.startIndex == 0 ? buffer : Data(buffer)
        var collector = ErrorEnvelopeCollector()
        var scanner = TopLevelJSONScanner()
        if let usage = scanner.scan(in: data) {
            return (usage, scanner.firstError)
        }
        collector.merge(scanner.errors)

        // Pass 2: 单遍栈扫描应对前导噪声包含未闭合 `{` 的情形，并补扫未被外层对象覆盖的行内 JSON。
        var pass2Errors = ErrorEnvelopeCollector()
        var pass2Usage: String?
        for (range, object) in fallbackJSONObjectSpans(in: data) {
            if isUsageEnvelopeJSONObject(object) {
                pass2Usage = String(decoding: data[range], as: UTF8.self)
                break
            }
            if isErrorEnvelopeJSONObject(object) {
                pass2Errors.record(String(decoding: data[range], as: UTF8.self), object: object)
            }
        }
        collector.merge(pass2Errors)
        if let usage = pass2Usage {
            return (usage, collector.combinedEnvelope)
        }
        return (nil, collector.combinedEnvelope)
    }

    /// 从缓冲中提取首个合法配额 JSON 对象（兼容缩进单行、前导未闭合 `{`、前导/尾随噪声行 + 多行 JSON、以及前置非 usage 日志 JSON）。
    static func extractJSONPayload(from buffer: Data) -> String? {
        let extracted = extractJSONPayloads(from: buffer)
        return extracted.usage ?? extracted.error
    }

    /// 拉起独立进程组与隔离工作目录的 agy，增量读取输出；提取到完整 JSON 对象后先等待宽限期让进程自然退出，
    /// 同时持续收集 stderr 以保留延迟错误；退出后清理可能残留的孙进程。
    static func run(
        executable: String,
        arguments: [String] = AntigravityClient.primaryArguments,
        workingDirectory: String = FileManager.default.temporaryDirectory.path,
        timeout: TimeInterval,
        gracePeriod: TimeInterval = 5,
        cancellation: ProbeCancellation = ProbeCancellation()
    ) throws -> AntigravityProbe {
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        defer {
            for fd in stdoutPipe + stderrPipe where fd != -1 { close(fd) }
        }
        guard pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
            throw UsageError.unavailable(LocalizedText("无法启动 Antigravity CLI，请检查 CLI 路径与运行权限"))
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], 2)
        CLIEnvironment.spawnWorkingDirectoryAction(&actions, directory: workingDirectory)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // 新进程组 + 默认关闭继承句柄，仅保留上面三个标准流
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        var registeredProcess: SpawnedProcess?
        defer {
            if let registeredProcess { CLIEnvironment.unregisterProcessGroup(registeredProcess) }
        }
        let process = try CLIEnvironment.spawnProcessGroup(
            executable: executable,
            arguments: arguments,
            fileActions: &actions,
            attr: &attr,
            environment: CLIEnvironment.augmentedEnvironment(executablePath: executable),
            cancellation: cancellation,
            launchError: .unavailable(LocalizedText("无法启动 Antigravity CLI，请检查 CLI 路径与运行权限"))
        )
        registeredProcess = process
        // 父进程只保留读端；写端置 -1，避免 defer 重复关闭
        close(stdoutPipe[1]); stdoutPipe[1] = -1
        close(stderrPipe[1]); stderrPipe[1] = -1

        for fd in [stdoutPipe[0], stderrPipe[0]] {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
        let deadline = CLIEnvironment.monotonicNow() + timeout
        var stdoutBuffer = Data()
        var stderrBuffer = Data()
        var stderrDiscardedBytes = 0
        var stdoutOpen = true
        var stderrOpen = true
        var outputFlooded = false
        var outputLine: String?
        var foundUsage = false
        var outputIsExtractedError = false
        var scanner = TopLevelJSONScanner()
        var lastClosingBraceAt: TimeInterval?
        var lastFallbackScanCount = 0
        var exitCode: Int32?
        var reaped = false
        var cancelled = false

        poll: while CLIEnvironment.monotonicNow() < deadline {
            if cancellation.isCancelled || Task.isCancelled { cancelled = true; break poll }
            if stdoutOpen || stderrOpen {
                var descriptors = [
                    pollfd(fd: stdoutOpen ? stdoutPipe[0] : -1, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: stderrOpen ? stderrPipe[0] : -1, events: Int16(POLLIN), revents: 0),
                ]
                let ready = descriptors.withUnsafeMutableBufferPointer { poll($0.baseAddress, 2, 50) }
                if ready < 0 && errno != EINTR { break }
                if descriptors[0].revents & (Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR)) != 0 {
                    let previousCount = stdoutBuffer.count
                    drainPipe(fd: stdoutPipe[0], buffer: &stdoutBuffer, limit: 4_000_001, isOpen: &stdoutOpen)
                    if outputLine == nil, let usage = scanner.scan(in: stdoutBuffer) {
                        outputLine = usage
                        foundUsage = true
                    }
                    if outputLine == nil, scanner.needsFallbackScan, lastClosingBraceAt == nil,
                       stdoutBuffer.count > previousCount, stdoutBuffer[previousCount...].contains(125) {
                        lastClosingBraceAt = CLIEnvironment.monotonicNow()
                    }
                    if outputLine == nil && stdoutBuffer.count >= 4_000_001 {
                        if let usage = extractJSONPayloads(from: stdoutBuffer).usage {
                            outputLine = usage
                            foundUsage = true
                        }
                        if outputLine == nil {
                            outputFlooded = true
                            consumeStderr(fd: stderrPipe[0], buffer: &stderrBuffer, discarded: &stderrDiscardedBytes, isOpen: &stderrOpen, maxBytes: 1_048_576)
                            switch CLIEnvironment.pollReap(process) {
                            case .exited(let status):
                                reaped = true
                                exitCode = CLIEnvironment.exitCode(ofStatus: status)
                            case .alreadyReaped:
                                reaped = true
                            case .stillRunning:
                                break
                            }
                            break poll
                        }
                    }
                }
                if descriptors[1].revents & (Int16(POLLIN) | Int16(POLLHUP) | Int16(POLLERR)) != 0 {
                    consumeStderr(fd: stderrPipe[0], buffer: &stderrBuffer, discarded: &stderrDiscardedBytes, isOpen: &stderrOpen)
                    if stderrDiscardedBytes >= maxStderrDiscardBytes {
                        outputFlooded = true
                        drainPipe(fd: stdoutPipe[0], buffer: &stdoutBuffer, limit: 4_000_001, isOpen: &stdoutOpen, maxBytes: max(0, 4_000_001 - stdoutBuffer.count))
                        switch CLIEnvironment.pollReap(process) {
                        case .exited(let status):
                            reaped = true
                            exitCode = CLIEnvironment.exitCode(ofStatus: status)
                        case .alreadyReaped:
                            reaped = true
                        case .stillRunning:
                            break
                        }
                        break poll
                    }
                }
            } else {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if outputLine == nil, scanner.needsFallbackScan,
               let braceAt = lastClosingBraceAt,
               stdoutBuffer.count > lastFallbackScanCount,
               CLIEnvironment.monotonicNow() - braceAt >= 0.25 {
                lastFallbackScanCount = stdoutBuffer.count
                lastClosingBraceAt = nil
                if let usage = extractJSONPayloads(from: stdoutBuffer).usage {
                    outputLine = usage
                    foundUsage = true
                }
            }
            if outputLine != nil { break }
            switch CLIEnvironment.pollReap(process) {
            case .exited(let status):
                reaped = true
                drainPipe(fd: stdoutPipe[0], buffer: &stdoutBuffer, limit: 4_000_001, isOpen: &stdoutOpen, maxBytes: max(0, 4_000_001 - stdoutBuffer.count))
                consumeStderr(fd: stderrPipe[0], buffer: &stderrBuffer, discarded: &stderrDiscardedBytes, isOpen: &stderrOpen, maxBytes: 1_048_576)
                exitCode = CLIEnvironment.exitCode(ofStatus: status)
                break poll
            case .alreadyReaped:
                reaped = true
                drainPipe(fd: stdoutPipe[0], buffer: &stdoutBuffer, limit: 4_000_001, isOpen: &stdoutOpen, maxBytes: max(0, 4_000_001 - stdoutBuffer.count))
                consumeStderr(fd: stderrPipe[0], buffer: &stderrBuffer, discarded: &stderrDiscardedBytes, isOpen: &stderrOpen, maxBytes: 1_048_576)
                break poll
            case .stillRunning:
                break
            }
        }

        let hitDeadline = CLIEnvironment.monotonicNow() >= deadline
        if outputLine == nil, let usage = scanner.scan(in: stdoutBuffer) {
            outputLine = usage
            foundUsage = true
        }
        if outputLine == nil {
            let extracted = extractJSONPayloads(from: stdoutBuffer)
            if let usage = extracted.usage {
                outputLine = usage
                foundUsage = true
            } else if reaped || !hitDeadline {
                if let errorEnvelope = extracted.error ?? scanner.firstError {
                    outputLine = errorEnvelope
                    outputIsExtractedError = true
                }
            }
        }
        if outputLine == nil, reaped, !stdoutBuffer.isEmpty, stdoutBuffer.count <= 4_000_000 {
            let trimmed = String(decoding: stdoutBuffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { outputLine = trimmed }
        }

        let timedOut = outputLine == nil && !reaped && hitDeadline
        if cancelled {
            if !reaped { CLIEnvironment.terminateProcessGroup(process) }
            else { CLIEnvironment.cleanupResidualProcessGroup(process) }
            throw CancellationError()
        }
        if outputLine != nil && !reaped {
            if hitDeadline || outputFlooded {
                CLIEnvironment.terminateProcessGroup(process)
            } else {
                switch waitForGracefulExit(
                    process: process,
                    stdoutFD: stdoutPipe[0],
                    stderrFD: stderrPipe[0],
                    stdoutOpen: &stdoutOpen,
                    stderrOpen: &stderrOpen,
                    stderrBuffer: &stderrBuffer,
                    stderrDiscardedBytes: &stderrDiscardedBytes,
                    gracePeriod: gracePeriod,
                    cancellation: cancellation
                ) {
                case .exited(let code):
                    reaped = true
                    exitCode = code
                    CLIEnvironment.cleanupResidualProcessGroup(process)
                case .timedOut:
                    CLIEnvironment.terminateProcessGroup(process)
                case .cancelled:
                    CLIEnvironment.terminateProcessGroup(process)
                    throw CancellationError()
                }
            }
        } else if !reaped {
            CLIEnvironment.terminateProcessGroup(process)
        } else {
            CLIEnvironment.cleanupResidualProcessGroup(process)
        }
        let boundedRawStdout: String
        if !foundUsage, !stdoutBuffer.isEmpty, (outputIsExtractedError || (!timedOut && (outputFlooded || reaped))) {
            boundedRawStdout = String(decoding: stdoutBuffer.prefix(4_000_000), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            boundedRawStdout = ""
        }
        guard let line = outputLine, (outputIsExtractedError || line.utf8.count <= 4_000_000) else {
            return AntigravityProbe(outputLine: "", stderrText: String(decoding: stderrBuffer, as: UTF8.self),
                                    rawStdout: boundedRawStdout, exitCode: exitCode, timedOut: timedOut)
        }
        return AntigravityProbe(outputLine: line, stderrText: String(decoding: stderrBuffer, as: UTF8.self),
                                rawStdout: outputIsExtractedError ? boundedRawStdout : "", exitCode: exitCode, timedOut: timedOut)
    }

    private enum GracefulExitResult {
        case exited(Int32?)
        case timedOut
        case cancelled
    }

    private static func drainPipe(fd: Int32, buffer: inout Data, limit: Int, isOpen: inout Bool, maxBytes: Int = 262_144) {
        guard isOpen, buffer.count < limit else { return }
        var chunk = [UInt8](repeating: 0, count: 8192)
        var totalRead = 0
        while totalRead < maxBytes {
            let count = read(fd, &chunk, chunk.count)
            if count > 0 {
                totalRead += count
                let remaining = limit - buffer.count
                if remaining > 0 {
                    buffer.append(contentsOf: chunk.prefix(min(count, remaining)))
                }
                if buffer.count >= limit { return }
            } else if count == 0 {
                isOpen = false
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                isOpen = false
                return
            }
        }
    }

    private static let maxStderrDiscardBytes = 8_000_000
    private static let maxGraceStdoutDiscardBytes = 8_000_000

    private static func consumeStderr(
        fd: Int32,
        buffer: inout Data,
        discarded: inout Int,
        isOpen: inout Bool,
        maxBytes: Int = 262_144
    ) {
        guard isOpen else { return }
        if buffer.count < 1_000_000 {
            drainPipe(fd: fd, buffer: &buffer, limit: 1_000_000, isOpen: &isOpen, maxBytes: maxBytes)
        } else {
            discarded += discardPipe(fd: fd, isOpen: &isOpen, maxBytes: maxBytes)
        }
    }

    @discardableResult
    private static func discardPipe(fd: Int32, isOpen: inout Bool, maxBytes: Int = 65_536) -> Int {
        guard isOpen else { return 0 }
        var chunk = [UInt8](repeating: 0, count: 8192)
        var totalRead = 0
        while totalRead < maxBytes {
            let count = read(fd, &chunk, chunk.count)
            if count > 0 {
                totalRead += count
                continue
            } else if count == 0 {
                isOpen = false
                return totalRead
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return totalRead
            } else {
                isOpen = false
                return totalRead
            }
        }
        return totalRead
    }

    private static func waitForGracefulExit(
        process: SpawnedProcess,
        stdoutFD: Int32,
        stderrFD: Int32,
        stdoutOpen: inout Bool,
        stderrOpen: inout Bool,
        stderrBuffer: inout Data,
        stderrDiscardedBytes: inout Int,
        gracePeriod: TimeInterval,
        cancellation: ProbeCancellation
    ) -> GracefulExitResult {
        let deadline = CLIEnvironment.monotonicNow() + max(0, gracePeriod)
        var stdoutDiscardedBytes = 0
        while true {
            if cancellation.isCancelled || Task.isCancelled { return .cancelled }
            stdoutDiscardedBytes += discardPipe(fd: stdoutFD, isOpen: &stdoutOpen, maxBytes: 262_144)
            consumeStderr(fd: stderrFD, buffer: &stderrBuffer, discarded: &stderrDiscardedBytes, isOpen: &stderrOpen, maxBytes: 262_144)
            switch CLIEnvironment.pollReap(process) {
            case .exited(let status):
                _ = discardPipe(fd: stdoutFD, isOpen: &stdoutOpen, maxBytes: 65_536)
                consumeStderr(fd: stderrFD, buffer: &stderrBuffer, discarded: &stderrDiscardedBytes, isOpen: &stderrOpen, maxBytes: 1_048_576)
                return .exited(CLIEnvironment.exitCode(ofStatus: status))
            case .alreadyReaped:
                _ = discardPipe(fd: stdoutFD, isOpen: &stdoutOpen, maxBytes: 65_536)
                consumeStderr(fd: stderrFD, buffer: &stderrBuffer, discarded: &stderrDiscardedBytes, isOpen: &stderrOpen, maxBytes: 1_048_576)
                return .exited(nil)
            case .stillRunning:
                break
            }
            if stderrDiscardedBytes >= maxStderrDiscardBytes || stdoutDiscardedBytes >= maxGraceStdoutDiscardBytes {
                return .timedOut
            }
            if CLIEnvironment.monotonicNow() >= deadline { return .timedOut }
            Thread.sleep(forTimeInterval: 0.025)
        }
    }
}
