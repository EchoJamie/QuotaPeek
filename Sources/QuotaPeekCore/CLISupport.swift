import Foundation
import Darwin

extension String {
    func containsASCIICaseInsensitive(_ needle: String) -> Bool {
        range(of: needle, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) != nil
    }

    func equalsASCIICaseInsensitive(_ other: String) -> Bool {
        compare(other, options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }
}

final class ProbeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

struct SpawnedProcess: Equatable {
    let pid: pid_t
    let token: UInt64
}

enum CLIEnvironment {
    private static let probeQueue = DispatchQueue(
        label: "com.jamie.quotapeek.cli-probe",
        qos: .utility,
        attributes: .concurrent
    )

    private static let processGroupLock = NSLock()
    private static var nextSpawnToken: UInt64 = 0
    private static var activeProcessGroups: [pid_t: UInt64] = [:]

    static func resolveExecutablePath(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let expanded = NSString(string: path).expandingTildeInPath
        let absolute = URL(fileURLWithPath: expanded).standardizedFileURL.path
        return isRegularExecutableFile(atPath: absolute) ? absolute : nil
    }

    enum ReapResult {
        case stillRunning
        case exited(Int32)
        case alreadyReaped
    }

    static func spawnProcessGroup(
        executable: String,
        arguments: [String],
        fileActions: inout posix_spawn_file_actions_t?,
        attr: inout posix_spawnattr_t?,
        environment: [String: String],
        cancellation: ProbeCancellation,
        launchError: UsageError
    ) throws -> SpawnedProcess {
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argv where pointer != nil { free(pointer) } }
        let envp = makeCEnvironment(environment)
        defer { freeCEnvironment(envp) }

        var pid = pid_t()
        processGroupLock.lock()
        if cancellation.isCancelled {
            processGroupLock.unlock()
            throw CancellationError()
        }
        let spawnResult = posix_spawn(&pid, executable, &fileActions, &attr, argv, envp)
        guard spawnResult == 0 else {
            processGroupLock.unlock()
            throw launchError
        }
        nextSpawnToken &+= 1
        let process = SpawnedProcess(pid: pid, token: nextSpawnToken)
        activeProcessGroups[pid] = process.token
        let cancelled = cancellation.isCancelled
        processGroupLock.unlock()

        if cancelled {
            terminateProcessGroup(process)
            throw CancellationError()
        }
        return process
    }

    static func isActiveProcessGroup(_ process: SpawnedProcess) -> Bool {
        guard process.pid > 0 else { return false }
        processGroupLock.lock()
        defer { processGroupLock.unlock() }
        return activeProcessGroups[process.pid] == process.token
    }

    private static func signalProcessGroupIfActive(_ process: SpawnedProcess, signal: Int32) -> Bool {
        guard process.pid > 0 else { return false }
        processGroupLock.lock()
        defer { processGroupLock.unlock() }
        guard activeProcessGroups[process.pid] == process.token else { return false }
        if signal == 0 {
            return kill(-process.pid, 0) == 0
        }
        kill(-process.pid, signal)
        return true
    }

    static func unregisterProcessGroup(_ process: SpawnedProcess) {
        guard process.pid > 0 else { return }
        processGroupLock.lock()
        if activeProcessGroups[process.pid] == process.token {
            activeProcessGroups.removeValue(forKey: process.pid)
        }
        processGroupLock.unlock()
    }

    static func pollReap(_ process: SpawnedProcess) -> ReapResult {
        guard process.pid > 0 else { return .alreadyReaped }
        processGroupLock.lock()
        defer { processGroupLock.unlock() }
        guard activeProcessGroups[process.pid] == process.token else { return .alreadyReaped }
        var status: Int32 = 0
        let result = waitpid(process.pid, &status, WNOHANG)
        if result == process.pid {
            if kill(-process.pid, 0) != 0 { activeProcessGroups.removeValue(forKey: process.pid) }
            return .exited(status)
        }
        if result < 0 && errno == ECHILD {
            if kill(-process.pid, 0) != 0 { activeProcessGroups.removeValue(forKey: process.pid) }
            return .alreadyReaped
        }
        return .stillRunning
    }

    static func terminateAllActiveProcessGroups() {
        var signalled = Set<UInt64>()
        processGroupLock.lock()
        for (pid, token) in activeProcessGroups where pid > 0 && signalled.insert(token).inserted {
            kill(-pid, SIGTERM)
        }
        var done = activeProcessGroups.isEmpty
        processGroupLock.unlock()
        if done { return }

        let deadline = monotonicNow() + 0.25
        while monotonicNow() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            processGroupLock.lock()
            for (pid, token) in activeProcessGroups where pid > 0 && signalled.insert(token).inserted {
                kill(-pid, SIGTERM)
            }
            done = activeProcessGroups.isEmpty
            processGroupLock.unlock()
            if done { return }
        }
        processGroupLock.lock()
        for (pid, _) in activeProcessGroups where pid > 0 {
            if kill(-pid, 0) == 0 { kill(-pid, SIGKILL) }
        }
        processGroupLock.unlock()
    }

    static func isRegularExecutableFile(atPath path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory)
        return exists && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: resolved)
    }

    static func augmentedEnvironment(
        executablePath: String,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = base
        var paths: [String] = []
        func appendUnique(_ entry: String) {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !paths.contains(trimmed) else { return }
            paths.append(trimmed)
        }
        if let existing = base["PATH"] {
            for entry in existing.split(separator: ":") {
                appendUnique(String(entry))
            }
        }
        if !executablePath.isEmpty {
            appendUnique(URL(fileURLWithPath: executablePath).standardizedFileURL.deletingLastPathComponent().path)
            appendUnique(URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().deletingLastPathComponent().path)
        }
        for standard in [
            NSHomeDirectory() + "/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ] {
            appendUnique(standard)
        }
        environment["PATH"] = paths.joined(separator: ":")
        return environment
    }

    static func makeCEnvironment(_ environment: [String: String]) -> [UnsafeMutablePointer<CChar>?] {
        environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    }

    static func freeCEnvironment(_ envp: [UnsafeMutablePointer<CChar>?]) {
        for pointer in envp where pointer != nil {
            free(pointer)
        }
    }

    static func monotonicNow() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    static func spawnWorkingDirectoryAction(_ actions: inout posix_spawn_file_actions_t?, directory: String) {
        guard !directory.isEmpty else { return }
        if #available(macOS 26.0, *) {
            posix_spawn_file_actions_addchdir(&actions, directory)
        } else {
            posix_spawn_file_actions_addchdir_np(&actions, directory)
        }
    }

    static func exitCode(ofStatus status: Int32) -> Int32 {
        let signal = status & 0x7F
        if signal == 0 {
            return (status >> 8) & 0xFF
        }
        return 128 + signal
    }

    static func terminateProcessGroup(_ process: SpawnedProcess, termGrace: TimeInterval = 1) {
        guard process.pid > 0, isActiveProcessGroup(process) else { return }
        defer { unregisterProcessGroup(process) }
        guard signalProcessGroupIfActive(process, signal: SIGTERM) else { return }
        let deadline = monotonicNow() + max(0, termGrace)
        var status: Int32 = 0
        var reaped = false
        var groupDrainDeadline: TimeInterval?

        while true {
            if !reaped {
                switch pollReap(process) {
                case .exited, .alreadyReaped:
                    reaped = true
                    if !isActiveProcessGroup(process) { return }
                    groupDrainDeadline = min(deadline, monotonicNow() + 0.2)
                case .stillRunning:
                    break
                }
            }
            if reaped {
                if !signalProcessGroupIfActive(process, signal: 0) { return }
                if let groupDrainDeadline, monotonicNow() >= groupDrainDeadline { break }
            } else if monotonicNow() >= deadline {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        var shouldWait = false
        processGroupLock.lock()
        if activeProcessGroups[process.pid] == process.token {
            if !reaped || kill(-process.pid, 0) == 0 {
                kill(-process.pid, SIGKILL)
            }
            activeProcessGroups.removeValue(forKey: process.pid)
            shouldWait = !reaped
        }
        processGroupLock.unlock()
        if shouldWait {
            while waitpid(process.pid, &status, 0) < 0 && errno == EINTR {}
        }
    }

    static func cleanupResidualProcessGroup(_ process: SpawnedProcess) {
        guard process.pid > 0, isActiveProcessGroup(process) else { return }
        defer { unregisterProcessGroup(process) }
        guard signalProcessGroupIfActive(process, signal: 0) else { return }
        guard signalProcessGroupIfActive(process, signal: SIGTERM) else { return }
        let deadline = monotonicNow() + 0.2
        while monotonicNow() < deadline {
            if !signalProcessGroupIfActive(process, signal: 0) { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
        _ = signalProcessGroupIfActive(process, signal: SIGKILL)
    }

    static func runBlocking<T: Sendable>(
        _ work: @escaping @Sendable (ProbeCancellation) throws -> T
    ) async throws -> T {
        let cancellation = ProbeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                probeQueue.async {
                    do {
                        if cancellation.isCancelled { throw CancellationError() }
                        let value = try work(cancellation)
                        continuation.resume(returning: value)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}
