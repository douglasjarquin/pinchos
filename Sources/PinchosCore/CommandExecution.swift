import Darwin
import Foundation

public enum CommandTerminalReason: Equatable, Sendable {
    case exited(code: Int32)
    case signaled(signal: Int32)
    case timedOut
    case cancelled
    case launchFailed(String)
}

public struct CommandExecution: Equatable, Sendable {
    public let terminalReason: CommandTerminalReason
    public let stdout: String
    public let stderr: String
    public let stdoutBytesRead: Int
    public let stderrBytesRead: Int
    public let stdoutTruncated: Bool
    public let stderrTruncated: Bool
    public let duration: TimeInterval

    public var exitCode: Int32? {
        guard case .exited(let code) = terminalReason else { return nil }
        return code
    }

    public init(
        terminalReason: CommandTerminalReason,
        stdout: String,
        stderr: String,
        stdoutBytesRead: Int,
        stderrBytesRead: Int,
        stdoutTruncated: Bool,
        stderrTruncated: Bool,
        duration: TimeInterval
    ) {
        self.terminalReason = terminalReason
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutBytesRead = stdoutBytesRead
        self.stderrBytesRead = stderrBytesRead
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
        self.duration = duration
    }
}

public enum CommandRunOutcome: Equatable, Sendable {
    case completed(CommandExecution)
    case skipped
}

public struct CommandRunnerSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let lastExecution: CommandExecution?
    public let skippedRefreshes: Int

    public init(isRunning: Bool, lastExecution: CommandExecution?, skippedRefreshes: Int) {
        self.isRunning = isRunning
        self.lastExecution = lastExecution
        self.skippedRefreshes = skippedRefreshes
    }
}

public enum ItemRuntimeStatus: String, Equatable, Sendable {
    case running
    case fresh
    case warning
    case stale
    case error
    case unavailable
}

public struct ItemRuntimeSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let fullOutput: String?
    public let lastAttemptedAt: Date?
    public let lastUpdatedAt: Date?
    public let lastExecution: CommandExecution?
    public let staleAfter: TimeInterval?
    public let skippedRefreshes: Int
    public let freshness: ValueFreshness
    public let isStale: Bool
    public let status: ItemRuntimeStatus

    public init(
        isRunning: Bool,
        fullOutput: String?,
        lastAttemptedAt: Date?,
        lastUpdatedAt: Date?,
        lastExecution: CommandExecution?,
        staleAfter: TimeInterval?,
        skippedRefreshes: Int,
        now: Date,
        isRefreshing: Bool? = nil
    ) {
        self.isRunning = isRunning
        self.fullOutput = fullOutput
        self.lastAttemptedAt = lastAttemptedAt
        self.lastUpdatedAt = lastUpdatedAt
        self.lastExecution = lastExecution
        self.staleAfter = staleAfter
        self.skippedRefreshes = skippedRefreshes
        let lastExecutionFailed = lastExecution.map { $0.terminalReason != .exited(code: 0) } ?? false
        let freshness = ValueFreshness.interpret(
            value: fullOutput,
            isRefreshing: isRefreshing ?? isRunning,
            lastSuccessfulAt: lastUpdatedAt,
            lastAttemptedAt: lastAttemptedAt,
            lastExecutionFailed: lastExecutionFailed,
            freshnessInterval: staleAfter,
            now: now
        )
        self.freshness = freshness
        self.isStale = freshness.isAgeExpired
        self.status = freshness.runtimeStatus
    }

    public var lastRunDuration: TimeInterval? {
        lastExecution?.duration
    }

    public var exitStatus: String? {
        guard let lastExecution else { return nil }
        switch lastExecution.terminalReason {
        case .exited(let code):
            return String(code)
        case .signaled(let signal):
            return "signal \(signal)"
        case .timedOut:
            return "timed out"
        case .cancelled:
            return "cancelled"
        case .launchFailed(let message):
            return message.isEmpty ? "launch failed" : "launch failed: \(message)"
        }
    }

    public var errorSummary: String? {
        guard let lastExecution, lastExecution.terminalReason != .exited(code: 0) else {
            return nil
        }
        let stderr = lastTrimmedLine(of: lastExecution.stderr)
        if !stderr.isEmpty {
            return stderr
        }
        return exitStatus
    }

    public var runnerSnapshot: CommandRunnerSnapshot {
        CommandRunnerSnapshot(
            isRunning: isRunning,
            lastExecution: lastExecution,
            skippedRefreshes: skippedRefreshes
        )
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let budget: OutputMemoryBudget?
    private let lock = NSLock()
    private var buffer: TailByteBuffer
    private var bytesRead = 0
    private var truncated = false

    init(limit: Int, budget: OutputMemoryBudget? = nil) {
        self.budget = budget
        self.buffer = TailByteBuffer(capacity: limit, budget: budget)
    }

    deinit {
        if let budget, buffer.reservedCapacity > 0 {
            budget.release(buffer.reservedCapacity)
        }
    }

    /// Appends bytes read directly from the raw drain buffer. Taking a
    /// pointer (rather than a `Data`) avoids allocating and copying an
    /// intermediate `Data` for every 16KiB chunk read off the pipe; the
    /// pointer is only read synchronously within this call.
    func append(_ bytes: UnsafeRawBufferPointer) {
        guard !bytes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        let (newTotal, totalOverflowed) = bytesRead.addingReportingOverflow(bytes.count)
        bytesRead = totalOverflowed ? Int.max : newTotal

        buffer.append(bytes)
        if totalOverflowed || buffer.didEvict {
            truncated = true
        }
    }

    func snapshot() -> (data: Data, bytesRead: Int, truncated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (buffer.snapshot(), bytesRead, truncated)
    }
}

private final class DrainController: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    var shouldStop: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

private final class LingeringOutput: @unchecked Sendable {
    let stdoutTask: Task<Void, Never>
    let stderrTask: Task<Void, Never>
    private let controller: DrainController

    init(stdoutTask: Task<Void, Never>, stderrTask: Task<Void, Never>, controller: DrainController) {
        self.stdoutTask = stdoutTask
        self.stderrTask = stderrTask
        self.controller = controller
    }

    func stop() {
        controller.stop()
    }

    func stopAndWait() async {
        stop()
        _ = await stdoutTask.value
        _ = await stderrTask.value
    }
}

final class ProcessGroupController: @unchecked Sendable {
    enum Claim: Equatable {
        case natural
        case timedOut
        case cancelled
    }

    private let lock = NSLock()
    private var session: ProcessSessionIdentity?
    private var claim: Claim?
    private var cleanupRequested = false

    init(session: ProcessSessionIdentity? = nil) {
        self.session = session
    }

    func install(session: ProcessSessionIdentity) {
        lock.lock()
        self.session = session
        let shouldTerminate = claim == .timedOut || claim == .cancelled
        lock.unlock()

        if shouldTerminate {
            requestGroupTermination()
        }
    }

    func claimNatural() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard claim == nil else { return false }
        claim = .natural
        return true
    }

    func beginTermination(_ reason: Claim) -> Bool {
        lock.lock()
        let canClaim = claim == nil || claim == reason || claim == .natural
        // A `.natural` claim only records that the shell leader exited; it must
        // not block a later timeout/cancellation from becoming the definitive
        // reason once same-group descendants outlive the shell. Overwriting it
        // here is what lets `claimDescription()` (and therefore
        // `LingeringProcess.currentExecution()`) report `.timedOut`/`.cancelled`
        // instead of silently keeping a stale `.exited(0)` claim.
        if claim == nil || claim == .natural {
            claim = reason
        }
        let shouldRequest = session != nil && !cleanupRequested
        lock.unlock()
        if shouldRequest {
            requestGroupTermination()
        }
        return canClaim
    }

    func requestGroupTermination() {
        lock.lock()
        guard !cleanupRequested, let session else {
            lock.unlock()
            return
        }
        cleanupRequested = true
        lock.unlock()

        if session.isOwned {
            session.requestTermination()
        }
    }

    func claimDescription() -> CommandTerminalReason? {
        lock.lock()
        defer { lock.unlock() }
        switch claim {
        case .natural, nil:
            return nil
        case .timedOut:
            return .timedOut
        case .cancelled:
            return .cancelled
        }
    }

    func hasDescendants() -> Bool {
        lock.lock()
        guard let session else {
            lock.unlock()
            return false
        }
        lock.unlock()
        return session.hasDescendants
    }

    func commandDidExit() {
        lock.lock()
        let session = self.session
        lock.unlock()
        session?.commandDidExit()
    }

    func release() {
        lock.lock()
        let session = self.session
        lock.unlock()
        session?.release()
    }

    func waitForExit() async {
        await currentSession()?.waitForExit()
    }

    private func currentSession() -> ProcessSessionIdentity? {
        lock.lock()
        let session = self.session
        lock.unlock()
        return session
    }
}

private struct LingeringProcess: Sendable {
    let controller: ProcessGroupController
    let output: LingeringOutput
    let timeoutTask: Task<Void, Never>
    let execution: CommandExecution
    let stdout: OutputCollector
    let stderr: OutputCollector
    let startedAt: UInt64

    /// The session-level result: the shell's preliminary terminal reason,
    /// overridden by a later timeout/cancellation claim against the owned
    /// process group, together with output drained since the shell exited
    /// and a duration spanning the full owned session (shell + descendants),
    /// not just the shell leader's lifetime.
    func currentExecution(finishedAt: UInt64 = DispatchTime.now().uptimeNanoseconds) -> CommandExecution {
        let stdoutSnapshot = stdout.snapshot()
        let stderrSnapshot = stderr.snapshot()
        let terminalReason = controller.claimDescription() ?? execution.terminalReason
        let elapsed = finishedAt &- startedAt
        return CommandExecution(
            terminalReason: terminalReason,
            stdout: String(decoding: stdoutSnapshot.data, as: UTF8.self),
            stderr: String(decoding: stderrSnapshot.data, as: UTF8.self),
            stdoutBytesRead: stdoutSnapshot.bytesRead,
            stderrBytesRead: stderrSnapshot.bytesRead,
            stdoutTruncated: stdoutSnapshot.truncated,
            stderrTruncated: stderrSnapshot.truncated,
            duration: Double(elapsed) / 1_000_000_000
        )
    }
}

private struct CommandExecutionResult: Sendable {
    let execution: CommandExecution
    let lingeringProcess: LingeringProcess?
}

private enum CommandExecutionEngine {
    private static let drainGraceNanoseconds: UInt64 = 300_000_000

    private enum SpawnError: Error, CustomStringConvertible {
        case posix(Int32, context: String? = nil)

        var description: String {
            switch self {
            case .posix(let code, let context):
                if let context {
                    return "\(context): posix_spawn failed with status \(code)"
                }
                return "posix_spawn failed with status \(code)"
            }
        }
    }

    private enum WaitResult: Sendable {
        case exited(Int32)
        case signaled(Int32)
        case unknown
    }

    private enum Event: Sendable {
        case process(WaitResult)
        case timeout
        case cancellation
    }

    private final class EventRace: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Event, Never>?
        private var pending: Event?

        func install(_ continuation: CheckedContinuation<Event, Never>) {
            lock.lock()
            if let pending {
                self.pending = nil
                lock.unlock()
                continuation.resume(returning: pending)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func resume(_ event: Event) {
            lock.lock()
            guard pending == nil else {
                lock.unlock()
                return
            }
            guard let continuation = self.continuation else {
                pending = event
                lock.unlock()
                return
            }
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: event)
        }
    }

    static func run(
        command: String,
        shell: [String],
        workingDirectory: String?,
        environment: [String: String],
        policy: CommandExecutionPolicy,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        controller: ProcessGroupController,
        outputBudget: OutputMemoryBudget
    ) async -> CommandExecutionResult {
        let race = EventRace()
        return await withTaskCancellationHandler(
            operation: {
                await runProcess(
                    command: command,
                    shell: shell,
                    workingDirectory: workingDirectory,
                    environment: environment,
                    policy: policy,
                    timeout: timeout,
                    maxOutputBytes: maxOutputBytes,
                    controller: controller,
                    outputBudget: outputBudget,
                    race: race
                )
            },
            onCancel: {
                _ = controller.beginTermination(.cancelled)
                race.resume(.cancellation)
            })
    }

    private static func runProcess(
        command: String,
        shell: [String],
        workingDirectory: String?,
        environment: [String: String],
        policy: CommandExecutionPolicy,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        controller: ProcessGroupController,
        outputBudget: OutputMemoryBudget,
        race: EventRace
    ) async -> CommandExecutionResult {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let resolvedWorkingDirectory = workingDirectory ?? policy.workingDirectory
        let resolvedEnvironment = policy.environment(overlay: environment)
        guard let shellExecutable = shell.first, !shellExecutable.isEmpty else {
            return launchFailure(
                "shell argument vector must include an executable",
                maxOutputBytes: maxOutputBytes,
                outputBudget: outputBudget,
                startedAt: startedAt
            )
        }
        guard FileManager.default.isExecutableFile(atPath: shellExecutable) else {
            return launchFailure(
                "shell executable cannot be resolved: \(shellExecutable)",
                maxOutputBytes: maxOutputBytes,
                outputBudget: outputBudget,
                startedAt: startedAt
            )
        }
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: resolvedWorkingDirectory, isDirectory: &isDirectory), isDirectory.boolValue else {
            return launchFailure(
                "working directory cannot be resolved: \(resolvedWorkingDirectory)",
                maxOutputBytes: maxOutputBytes,
                outputBudget: outputBudget,
                startedAt: startedAt
            )
        }
        if let invalidEnvironmentName = environment.keys.sorted().first(where: { !isValidEnvironmentName($0) }) {
            return launchFailure(
                "environment variable name cannot be exported: \(invalidEnvironmentName)",
                maxOutputBytes: maxOutputBytes,
                outputBudget: outputBudget,
                startedAt: startedAt
            )
        }
        if let invalidEnvironmentValue = environment.keys.sorted().first(where: {
            environment[$0]?.unicodeScalars.contains(where: { $0.value == 0 }) == true
        }) {
            return launchFailure(
                "environment variable contains a NUL byte: \(invalidEnvironmentValue)",
                maxOutputBytes: maxOutputBytes,
                outputBudget: outputBudget,
                startedAt: startedAt
            )
        }
        var stdoutFileDescriptors = [Int32](repeating: -1, count: 2)
        var stderrFileDescriptors = [Int32](repeating: -1, count: 2)

        guard Darwin.pipe(&stdoutFileDescriptors) == 0,
            Darwin.pipe(&stderrFileDescriptors) == 0
        else {
            let errorCode = errno
            closeIfOpen(stdoutFileDescriptors)
            closeIfOpen(stderrFileDescriptors)
            return CommandExecutionResult(
                execution: makeExecution(
                    reason: .launchFailed(String(cString: strerror(errorCode))),
                    stdout: OutputCollector(limit: maxOutputBytes, budget: outputBudget),
                    stderr: OutputCollector(limit: maxOutputBytes, budget: outputBudget),
                    startedAt: startedAt
                ),
                lingeringProcess: nil
            )
        }
        guard setCloseOnExec(stdoutFileDescriptors[0]),
            setCloseOnExec(stdoutFileDescriptors[1]),
            setCloseOnExec(stderrFileDescriptors[0]),
            setCloseOnExec(stderrFileDescriptors[1])
        else {
            let errorCode = errno
            closeIfOpen(stdoutFileDescriptors)
            closeIfOpen(stderrFileDescriptors)
            return CommandExecutionResult(
                execution: makeExecution(
                    reason: .launchFailed(String(cString: strerror(errorCode))),
                    stdout: OutputCollector(limit: maxOutputBytes, budget: outputBudget),
                    stderr: OutputCollector(limit: maxOutputBytes, budget: outputBudget),
                    startedAt: startedAt
                ),
                lingeringProcess: nil
            )
        }

        let processID: pid_t
        do {
            let session = try SupervisorProcessSession.launch(
                stdoutWrite: stdoutFileDescriptors[1],
                stderrWrite: stderrFileDescriptors[1],
                environment: resolvedEnvironment
            )
            controller.install(session: session)
            processID = try spawn(
                command: command,
                shell: shell,
                workingDirectory: resolvedWorkingDirectory,
                overlayEnvironment: environment,
                spawnEnvironment: resolvedEnvironment,
                processGroupID: session.processGroupID,
                stdoutWrite: stdoutFileDescriptors[1],
                stderrWrite: stderrFileDescriptors[1]
            )
            try session.start()
        } catch {
            controller.requestGroupTermination()
            await controller.waitForExit()
            closeIfOpen(stdoutFileDescriptors)
            closeIfOpen(stderrFileDescriptors)
            return CommandExecutionResult(
                execution: makeExecution(
                    reason: .launchFailed(String(describing: error)),
                    stdout: OutputCollector(limit: maxOutputBytes, budget: outputBudget),
                    stderr: OutputCollector(limit: maxOutputBytes, budget: outputBudget),
                    startedAt: startedAt
                ),
                lingeringProcess: nil
            )
        }

        close(stdoutFileDescriptors[1])
        stdoutFileDescriptors[1] = -1
        close(stderrFileDescriptors[1])
        stderrFileDescriptors[1] = -1
        let stdoutReadFileDescriptor = stdoutFileDescriptors[0]
        let stderrReadFileDescriptor = stderrFileDescriptors[0]

        let stdout = OutputCollector(limit: maxOutputBytes, budget: outputBudget)
        let stderr = OutputCollector(limit: maxOutputBytes, budget: outputBudget)
        let drainController = DrainController()
        let stdoutTask = Task {
            await drainAsync(
                fileDescriptor: stdoutReadFileDescriptor,
                into: stdout,
                controller: drainController
            )
        }
        let stderrTask = Task {
            await drainAsync(
                fileDescriptor: stderrReadFileDescriptor,
                into: stderr,
                controller: drainController
            )
        }
        let waitTask = Task { await waitForProcessAsync(processID) }
        let timerTask = Task {
            do {
                try await Task.sleep(nanoseconds: nanoseconds(for: timeout))
                drainController.stop()
                _ = controller.beginTermination(.timedOut)
                race.resume(.timeout)
            } catch {
                return
            }
        }
        let processEventTask = Task {
            race.resume(.process(await waitTask.value))
        }
        let firstEvent = await withCheckedContinuation { (continuation: CheckedContinuation<Event, Never>) in
            race.install(continuation)
        }
        let terminalAt = DispatchTime.now().uptimeNanoseconds

        let reason: CommandTerminalReason
        let keepProcessGroup: Bool
        switch firstEvent {
        case .timeout:
            timerTask.cancel()
            if !controller.beginTermination(.timedOut), let claimed = controller.claimDescription() {
                reason = claimed
            } else {
                reason = .timedOut
            }
            _ = await waitTask.value
            keepProcessGroup = controller.hasDescendants()
        case .cancellation:
            timerTask.cancel()
            if !controller.beginTermination(.cancelled), let claimed = controller.claimDescription() {
                reason = claimed
            } else {
                reason = .cancelled
            }
            _ = await waitTask.value
            keepProcessGroup = controller.hasDescendants()
        case .process(let waitResult):
            let naturalExit = controller.claimNatural()
            if naturalExit {
                reason = terminalReason(for: waitResult)
            } else {
                reason = controller.claimDescription() ?? terminalReason(for: waitResult)
            }
            if naturalExit {
                controller.commandDidExit()
            }
            keepProcessGroup = controller.hasDescendants()
            if !keepProcessGroup {
                timerTask.cancel()
            }
        }

        _ = await processEventTask.value

        let lingeringOutput = await finishDraining(
            stdoutTask: stdoutTask,
            stderrTask: stderrTask,
            controller: drainController,
            keepRunning: keepProcessGroup
        )
        if lingeringOutput == nil {
            controller.release()
            await controller.waitForExit()
        }
        let execution = makeExecution(
            reason: reason,
            stdout: stdout,
            stderr: stderr,
            startedAt: startedAt,
            finishedAt: terminalAt
        )
        return CommandExecutionResult(
            execution: execution,
            lingeringProcess: lingeringOutput.map {
                LingeringProcess(
                    controller: controller,
                    output: $0,
                    timeoutTask: timerTask,
                    execution: execution,
                    stdout: stdout,
                    stderr: stderr,
                    startedAt: startedAt
                )
            }
        )
    }

    private static func spawn(
        command: String,
        shell: [String],
        workingDirectory: String,
        overlayEnvironment: [String: String],
        spawnEnvironment: [String: String],
        processGroupID: pid_t,
        stdoutWrite: Int32,
        stderrWrite: Int32
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attributes, processGroupID))

        var fileActions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&fileActions))
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        let chdirStatus = workingDirectory.withCString {
            posix_spawn_file_actions_addchdir_np(&fileActions, $0)
        }
        try check(chdirStatus, context: "unable to set working directory '\(workingDirectory)'")
        try check(posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&fileActions, stdoutWrite, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&fileActions, stderrWrite, STDERR_FILENO))

        var arguments = [UnsafeMutablePointer<CChar>?]()
        for argument in shell {
            guard let argumentCopy = strdup(argument) else {
                for argument in arguments {
                    if let argument { free(argument) }
                }
                throw SpawnError.posix(ENOMEM, context: "unable to construct shell arguments")
            }
            arguments.append(argumentCopy)
        }
        let effectiveCommand = commandWithConfiguredEnvironment(command: command, environment: overlayEnvironment)
        guard let commandCopy = strdup(effectiveCommand) else {
            for argument in arguments {
                if let argument { free(argument) }
            }
            throw SpawnError.posix(ENOMEM, context: "unable to construct command argument")
        }
        arguments.append(commandCopy)
        arguments.append(nil)
        defer {
            for argument in arguments {
                if let argument { free(argument) }
            }
        }

        var environmentEntries = spawnEnvironment.keys.sorted().map { key in
            strdup("\(key)=\(spawnEnvironment[key]!)")
        }
        guard environmentEntries.allSatisfy({ $0 != nil }) else {
            for value in environmentEntries {
                if let value { free(value) }
            }
            throw SpawnError.posix(ENOMEM, context: "unable to construct process environment")
        }
        environmentEntries.append(nil)
        defer {
            for value in environmentEntries {
                if let value { free(value) }
            }
        }

        var processID: pid_t = 0
        let status = arguments.withUnsafeMutableBufferPointer { argumentsBuffer in
            environmentEntries.withUnsafeMutableBufferPointer { environmentBuffer in
                shell[0].withCString { shellPath in
                    posix_spawn(
                        &processID,
                        shellPath,
                        &fileActions,
                        &attributes,
                        argumentsBuffer.baseAddress,
                        environmentBuffer.baseAddress
                    )
                }
            }
        }
        try check(status, context: "unable to launch shell '\(shell[0])'")
        return processID
    }

    private static func check(_ status: Int32, context: String? = nil) throws {
        guard status == 0 else { throw SpawnError.posix(status, context: context) }
    }

    private static func commandWithConfiguredEnvironment(command: String, environment: [String: String]) -> String {
        guard !environment.isEmpty else { return command }
        let exports = environment.keys.sorted().map { key in
            "export \(key)=\(shellQuote(environment[key]!))"
        }
        return exports.joined(separator: "; ") + "; " + command
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func isValidEnvironmentName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard let first = bytes.first else { return false }
        guard first == 95 || first >= 65 && first <= 90 || first >= 97 && first <= 122 else {
            return false
        }
        return bytes.dropFirst().allSatisfy { byte in
            byte == 95 || byte >= 48 && byte <= 57 || byte >= 65 && byte <= 90 || byte >= 97 && byte <= 122
        }
    }

    private static func drain(
        fileDescriptor: Int32,
        into collector: OutputCollector,
        controller: DrainController
    ) {
        defer { close(fileDescriptor) }
        var descriptor = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while !controller.shouldStop {
            let pollResult = Darwin.poll(&descriptor, 1, 50)
            if pollResult == 0 {
                continue
            }
            if pollResult < 0 {
                if errno == EINTR {
                    continue
                }
                return
            }
            let count = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                let readCount = Darwin.read(fileDescriptor, baseAddress, rawBuffer.count)
                if readCount > 0 {
                    collector.append(UnsafeRawBufferPointer(start: baseAddress, count: readCount))
                }
                return readCount
            }
            if count > 0 {
                continue
            } else if count == 0 {
                return
            } else if errno != EINTR {
                return
            }
        }
    }

    private static func drainAsync(
        fileDescriptor: Int32,
        into collector: OutputCollector,
        controller: DrainController
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                drain(fileDescriptor: fileDescriptor, into: collector, controller: controller)
                continuation.resume()
            }
        }
    }

    private static func finishDraining(
        stdoutTask: Task<Void, Never>,
        stderrTask: Task<Void, Never>,
        controller: DrainController,
        keepRunning: Bool
    ) async -> LingeringOutput? {
        if keepRunning {
            return LingeringOutput(
                stdoutTask: stdoutTask,
                stderrTask: stderrTask,
                controller: controller
            )
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = await stdoutTask.value
                _ = await stderrTask.value
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: drainGraceNanoseconds)
                controller.stop()
            }
            _ = await group.next()
            group.cancelAll()
        }
        _ = await stdoutTask.value
        _ = await stderrTask.value
        return nil
    }

    private static func waitForProcess(_ processID: pid_t) -> WaitResult {
        var status: Int32 = 0
        while true {
            let result = waitpid(processID, &status, 0)
            if result == processID {
                let signal = status & 0x7f
                if signal == 0 {
                    return .exited((status >> 8) & 0xff)
                }
                if signal != 0x7f {
                    return .signaled(signal)
                }
                return .unknown
            }
            if result == -1, errno == EINTR {
                continue
            }
            return .unknown
        }
    }

    private static func waitForProcessAsync(_ processID: pid_t) async -> WaitResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<WaitResult, Never>) in
            DispatchQueue.global().async {
                continuation.resume(returning: waitForProcess(processID))
            }
        }
    }

    private static func terminalReason(for result: WaitResult) -> CommandTerminalReason {
        switch result {
        case .exited(let code):
            return .exited(code: code)
        case .signaled(let signal):
            return .signaled(signal: signal)
        case .unknown:
            return .launchFailed("waitpid did not return a terminal status")
        }
    }

    private static func makeExecution(
        reason: CommandTerminalReason,
        stdout: OutputCollector,
        stderr: OutputCollector,
        startedAt: UInt64,
        finishedAt: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> CommandExecution {
        let stdoutSnapshot = stdout.snapshot()
        let stderrSnapshot = stderr.snapshot()
        let elapsed = finishedAt &- startedAt
        return CommandExecution(
            terminalReason: reason,
            stdout: String(decoding: stdoutSnapshot.data, as: UTF8.self),
            stderr: String(decoding: stderrSnapshot.data, as: UTF8.self),
            stdoutBytesRead: stdoutSnapshot.bytesRead,
            stderrBytesRead: stderrSnapshot.bytesRead,
            stdoutTruncated: stdoutSnapshot.truncated,
            stderrTruncated: stderrSnapshot.truncated,
            duration: Double(elapsed) / 1_000_000_000
        )
    }

    private static func launchFailure(
        _ message: String,
        maxOutputBytes: Int,
        outputBudget: OutputMemoryBudget,
        startedAt: UInt64
    ) -> CommandExecutionResult {
        CommandExecutionResult(
            execution: makeExecution(
                reason: .launchFailed(message),
                stdout: OutputCollector(limit: maxOutputBytes, budget: outputBudget),
                stderr: OutputCollector(limit: maxOutputBytes, budget: outputBudget),
                startedAt: startedAt
            ),
            lingeringProcess: nil
        )
    }

    private static func nanoseconds(for timeout: TimeInterval) -> UInt64 {
        let maximum = UInt64(Int64.max)
        let value = timeout * 1_000_000_000
        guard value.isFinite, value < Double(maximum) else {
            return maximum
        }
        return UInt64(max(1, value))
    }

    private static func setCloseOnExec(_ fileDescriptor: Int32) -> Bool {
        let flags = fcntl(fileDescriptor, F_GETFD)
        guard flags >= 0 else { return false }
        return fcntl(fileDescriptor, F_SETFD, flags | FD_CLOEXEC) >= 0
    }

    private static func closeIfOpen(_ fileDescriptors: [Int32]) {
        for fileDescriptor in fileDescriptors where fileDescriptor >= 0 {
            close(fileDescriptor)
        }
    }
}

public actor CommandRunner {
    static let defaultShell = ["/bin/sh", "-c"]
    private static let defaultMaxOutputBytes = 64 * 1024
    private let command: String
    private let shell: [String]
    private let workingDirectory: String?
    private let environment: [String: String]
    private let policy: CommandExecutionPolicy
    private let timeout: TimeInterval
    private let maxOutputBytes: Int
    private let outputBudget: OutputMemoryBudget
    private var phase = RunPhase.idle
    private var lastExecution: CommandExecution?
    private var skippedRefreshes = 0
    private var runGeneration: UInt64 = 0

    /// Where the runner is in its lifecycle. Every resource that exists only
    /// in one phase travels with that case.
    private enum RunPhase {
        /// Nothing is running; `beginIfIdle()` may start a run.
        case idle
        /// The shell is running, or its result is still being finished.
        case running(ActiveRun)
        /// The shell exited but left descendants in its process group.
        case lingering(LingeringProcess)
        /// A cancellation is in flight and ends in `destination`.
        case cancelling(destination: CancellationDestination)
        /// Terminal: the runner never runs again.
        case shutDown
    }

    private enum CancellationDestination {
        case idle
        case shutDown
    }

    private struct ActiveRun {
        let task: Task<CommandExecutionResult, Never>
        let controller: ProcessGroupController
    }

    public init(command: String, timeout: TimeInterval, policy: CommandExecutionPolicy = .current) {
        self.init(
            command: command,
            timeout: timeout,
            maxOutputBytes: Self.defaultMaxOutputBytes,
            shell: Self.defaultShell,
            workingDirectory: nil,
            environment: [:],
            outputBudget: .shared,
            policy: policy
        )
    }

    init(
        command: String,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        shell: [String] = CommandRunner.defaultShell,
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        policy: CommandExecutionPolicy = .current
    ) {
        self.init(
            command: command,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            shell: shell,
            workingDirectory: workingDirectory,
            environment: environment,
            outputBudget: .shared,
            policy: policy
        )
    }

    init(command: String, timeout: TimeInterval, maxOutputBytes: Int, outputBudget: OutputMemoryBudget) {
        self.init(
            command: command,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            shell: Self.defaultShell,
            workingDirectory: nil,
            environment: [:],
            outputBudget: outputBudget,
            policy: .current
        )
    }

    /// Test-only entry point for exercising a private, non-default
    /// `OutputMemoryBudget` (e.g. a small budget shared across many
    /// runners to prove aggregate retained-output memory stays bounded)
    /// without mutating the process-wide `OutputMemoryBudget.shared`
    /// singleton other concurrently-running tests also rely on.
    private init(
        command: String,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        shell: [String],
        workingDirectory: String?,
        environment: [String: String],
        outputBudget: OutputMemoryBudget,
        policy: CommandExecutionPolicy
    ) {
        precondition(timeout > 0, "command timeout must be positive")
        precondition(maxOutputBytes > 0, "maximum command output must be positive")
        self.command = command
        self.shell = shell
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.policy = policy
        self.timeout = timeout
        self.maxOutputBytes = maxOutputBytes
        self.outputBudget = outputBudget
    }

    deinit {
        if case .lingering(let process) = phase {
            process.timeoutTask.cancel()
            process.output.stop()
            process.controller.requestGroupTermination()
        }
    }

    public func beginIfIdle() async -> Bool {
        let generation = runGeneration
        await settleLingeringProcess()
        guard generation == runGeneration, case .idle = phase else {
            skippedRefreshes += 1
            return false
        }

        let controller = ProcessGroupController()
        let command = self.command
        let shell = self.shell
        let workingDirectory = self.workingDirectory
        let environment = self.environment
        let policy = self.policy
        let timeout = self.timeout
        let maxOutputBytes = self.maxOutputBytes
        let outputBudget = self.outputBudget
        let task = Task.detached {
            await withTaskCancellationHandler {
                await CommandExecutionEngine.run(
                    command: command,
                    shell: shell,
                    workingDirectory: workingDirectory,
                    environment: environment,
                    policy: policy,
                    timeout: timeout,
                    maxOutputBytes: maxOutputBytes,
                    controller: controller,
                    outputBudget: outputBudget
                )
            } onCancel: {
                _ = controller.beginTermination(.cancelled)
            }
        }
        phase = .running(ActiveRun(task: task, controller: controller))
        return true
    }

    public func finishActiveRun() async -> CommandRunOutcome {
        guard case .running(let run) = phase else { return .skipped }
        let generation = runGeneration
        let result = await run.task.value
        if generation != runGeneration {
            // A cancellation took this run over while it finished; that
            // cancellation owns the phase, so only report the cancelled result.
            return .completed(await finishCancelledRun(result))
        }
        var completedExecution = result.execution
        lastExecution = completedExecution
        if let process = result.lingeringProcess {
            guard let settled = await settledExecution(of: process) else {
                if isCurrent(run) {
                    phase = .lingering(process)
                }
                return .completed(completedExecution)
            }
            completedExecution = settled
            lastExecution = settled
        }
        if isCurrent(run) {
            phase = .idle
        }
        return .completed(completedExecution)
    }

    public func runIfIdle() async -> CommandRunOutcome {
        guard await beginIfIdle() else { return .skipped }
        return await finishActiveRun()
    }

    /// Waits for the definitive result of the command session: the shell
    /// process, every same-process-group descendant it left behind, and both
    /// output pipes.
    ///
    /// `finishActiveRun()`/`runIfIdle()` intentionally return as soon as the
    /// shell leader exits, even if it left descendants in its process group
    /// running (`snapshot().isRunning` stays `true` in that case). That
    /// preliminary result must not be published as the command's final
    /// success, output, or terminal reason: a lingering descendant can still
    /// write output, and a lingering group that later hits the configured
    /// timeout must be reclassified as `.timedOut` rather than keeping the
    /// shell's `.exited(0)`.
    ///
    /// This method waits until every owned descendant has exited and both
    /// pipes are drained (or the owned session was terminated by timeout or
    /// cancellation) and returns the resulting `CommandExecution`. When there
    /// is nothing left to settle - the common case, where the shell exited
    /// with no lingering descendants - it returns immediately with no added
    /// latency. It is bounded by the same timeout/cancellation machinery that
    /// bounds the run itself, so it never waits forever for an escaped
    /// process. Returns `nil` only if no run has ever completed.
    ///
    /// Callers that need the authoritative result (UI success/output/
    /// timestamps, `pinchos run`'s exit status) must call this after
    /// `finishActiveRun()`/`runIfIdle()` instead of trusting the preliminary
    /// execution directly.
    public func awaitSettledExecution() async -> CommandExecution? {
        if case .running = phase {
            _ = await finishActiveRun()
        }
        while true {
            switch phase {
            case .lingering(let process):
                // The supervisor process stays alive until `release()`; do not
                // `waitForExit()` here or we hang until the timeout kills the
                // group. Poll descendant emptiness (which refreshes supervisor
                // status) until the group is empty or timeout/cancel claims it.
                while process.controller.hasDescendants() {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                await settleLingeringProcess()
            case .cancelling:
                // The in-flight cancellation records the definitive result.
                try? await Task.sleep(nanoseconds: 20_000_000)
            case .idle, .running, .shutDown:
                return lastExecution
            }
        }
    }

    /// Cancels any active work and moves the runner to its terminal phase.
    /// Joining a cancellation already in flight redirects it to shut down
    /// instead of starting a second one.
    public func cancelForShutdown() async {
        switch phase {
        case .shutDown:
            return
        case .cancelling:
            phase = .cancelling(destination: .shutDown)
        case .idle, .running, .lingering:
            await cancel(endingIn: .shutDown)
        }
    }

    public func cancelActive() async {
        await cancel(endingIn: .idle)
    }

    /// Counts a refresh that was coalesced into the run already in flight.
    /// Only counts: recording a skip never starts a run, even when the busy
    /// run could settle to idle at this moment.
    public func recordSkippedRefresh() async {
        skippedRefreshes += 1
    }

    public func snapshot() async -> CommandRunnerSnapshot {
        await settleLingeringProcess()
        let isRunning: Bool
        switch phase {
        case .running, .lingering, .cancelling:
            isRunning = true
        case .idle, .shutDown:
            isRunning = false
        }
        return CommandRunnerSnapshot(
            isRunning: isRunning,
            lastExecution: lastExecution,
            skippedRefreshes: skippedRefreshes
        )
    }

    /// The single cancellation path. A call that arrives while another
    /// cancellation is in flight returns at once; the in-flight one finishes.
    private func cancel(endingIn destination: CancellationDestination) async {
        switch phase {
        case .cancelling, .shutDown:
            return
        case .idle:
            // Invalidates a `beginIfIdle()` still suspended while settling.
            runGeneration &+= 1
            if destination == .shutDown {
                phase = .shutDown
            }
            return
        case .running(let run):
            runGeneration &+= 1
            phase = .cancelling(destination: destination)
            run.task.cancel()
            run.controller.requestGroupTermination()
            _ = await run.task.value
        case .lingering(let process):
            runGeneration &+= 1
            phase = .cancelling(destination: destination)
            await terminate(process)
            if let execution = await settledExecution(of: process) {
                lastExecution = execution
            }
        }

        // Re-read after the awaits: shutdown may have joined this cancellation.
        guard case .cancelling(let finalDestination) = phase else { return }
        switch finalDestination {
        case .idle:
            phase = .idle
        case .shutDown:
            phase = .shutDown
        }
    }

    private func isCurrent(_ run: ActiveRun) -> Bool {
        guard case .running(let current) = phase else { return false }
        return current.controller === run.controller
    }

    private func terminate(_ process: LingeringProcess) async {
        process.timeoutTask.cancel()
        process.output.stop()
        _ = process.controller.beginTermination(.cancelled)
        await process.controller.waitForExit()
        process.controller.release()
        await process.output.stopAndWait()
    }

    private func finishCancelledRun(_ result: CommandExecutionResult) async -> CommandExecution {
        var execution = result.execution
        if let process = result.lingeringProcess {
            await terminate(process)
            execution = process.currentExecution()
        }
        lastExecution = execution
        return execution
    }

    /// Moves a lingering run to idle once its descendants are gone.
    private func settleLingeringProcess() async {
        guard case .lingering(let process) = phase,
            let execution = await settledExecution(of: process)
        else { return }
        // Re-read after the awaits: a cancellation may have taken this
        // process over, and it then records the definitive result itself.
        guard case .lingering(let current) = phase, current.controller === process.controller else { return }
        lastExecution = execution
        phase = .idle
    }

    /// Releases a lingering process whose descendants are gone and returns
    /// its definitive execution, or `nil` while descendants remain.
    private func settledExecution(of process: LingeringProcess) async -> CommandExecution? {
        guard !process.controller.hasDescendants() else { return nil }
        process.timeoutTask.cancel()
        process.controller.release()
        await process.controller.waitForExit()
        await process.output.stopAndWait()
        return process.currentExecution()
    }

}

public func lastTrimmedLine(of output: String) -> String {
    let utf8 = output.utf8
    if let result = utf8.withContiguousStorageIfAvailable({ buffer -> String in
        var lineEnd = buffer.count
        var lineEndIndex = utf8.endIndex
        while lineEnd > 0 {
            var lineStart = lineEnd
            while lineStart > 0 {
                let byte = buffer[lineStart - 1]
                if byte == 0x0A || byte == 0x0D {
                    break
                }
                lineStart -= 1
            }
            let lineStartIndex = utf8.index(lineEndIndex, offsetBy: lineStart - lineEnd)
            if lineStart < lineEnd {
                let trimmed = output[lineStartIndex..<lineEndIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
            guard lineStart > 0 else { break }
            var nextEnd = lineStart - 1
            if buffer[nextEnd] == 0x0A, nextEnd > 0, buffer[nextEnd - 1] == 0x0D {
                nextEnd -= 1
            }
            lineEndIndex = utf8.index(lineStartIndex, offsetBy: nextEnd - lineStart)
            lineEnd = nextEnd
        }
        return ""
    }) {
        return result
    }
    let lines = DiagnosticPreviewFormatter.normalizedLines(of: output)
    for line in lines.reversed() {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
    }
    return ""
}
