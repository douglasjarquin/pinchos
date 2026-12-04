import Darwin
import Foundation
import XCTest
@testable import PinchosCore

final class CommandExecutionTests: XCTestCase {
    func testSuccessfulExecutionCapturesStdoutAndDuration() async throws {
        let runner = CommandRunner(command: "printf 'ok\\n'", timeout: 1, maxOutputBytes: 64)
        let outcome = await runner.runIfIdle()

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        XCTAssertEqual(execution.stdout, "ok\n")
        XCTAssertEqual(execution.stderr, "")
        XCTAssertGreaterThan(execution.duration, 0)
        XCTAssertFalse(execution.stdoutTruncated)
    }

    func testConfiguredEnvironmentOverridesPolicyValuesAndUsesWorkingDirectory() async throws {
        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-command-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workingDirectory) }

        let inheritedHome = try XCTUnwrap(ProcessInfo.processInfo.environment["HOME"])
        let configuredPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        let runner = CommandRunner(
            command: "printf '%s\\n%s\\n%s\\n' \"$HOME\" \"$PATH\" \"$PINCHOS_TEST_OVERRIDE\"; pwd",
            timeout: 1,
            maxOutputBytes: 512,
            shell: ["/bin/sh", "-c"],
            workingDirectory: workingDirectory.path,
            environment: [
                "PATH": configuredPath,
                "PINCHOS_TEST_OVERRIDE": "configured's value"
            ]
        )

        let outcome = await runner.runIfIdle()
        guard case .completed(let execution) = outcome else {
            return XCTFail("expected configured execution to complete, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        let outputLines = execution.stdout.split(whereSeparator: \.isNewline).map(String.init)
        guard outputLines.count == 4 else {
            return XCTFail("expected four output lines, got \(outputLines)")
        }
        XCTAssertEqual(outputLines[0], inheritedHome)
        XCTAssertEqual(outputLines[1], configuredPath)
        XCTAssertEqual(outputLines[2], "configured's value")
        XCTAssertEqual(URL(fileURLWithPath: outputLines[3]).lastPathComponent, workingDirectory.lastPathComponent)
    }

    /// Trust boundary (#163): a command receives `/dev/null` as stdin and only
    /// its own stdout/stderr pipes - never the host's stdin (a terminal under
    /// `pinchos run`), app-owned descriptors, or another concurrent
    /// command's pipes that are not yet marked close-on-exec.
    func testCommandInheritsOnlyDevNullStdinAndItsOwnOutputPipes() async throws {
        let leakedDescriptor = open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(leakedDescriptor, 0)
        defer { close(leakedDescriptor) }
        XCTAssertEqual(fcntl(leakedDescriptor, F_GETFD) & FD_CLOEXEC, 0, "the probe descriptor must be inheritable")

        let runner = CommandRunner(
            command: """
            [ -e /dev/fd/\(leakedDescriptor) ] && echo leaked || echo isolated
            [ "$(/usr/bin/stat -L -f %Z /dev/stdin)" = "$(/usr/bin/stat -L -f %Z /dev/null)" ] && echo devnull || echo inherited-stdin
            """,
            timeout: 2,
            maxOutputBytes: 256
        )
        let outcome = await runner.runIfIdle()
        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0), execution.stderr)
        XCTAssertEqual(execution.stdout, "isolated\ndevnull\n")
    }

    func testPolicyPATHAndWorkingDirectoryMatchUnderGUIAndTerminalInheritedEnvironments() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-policy-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let secret = "pinchos-secret-should-never-leak-\(UUID().uuidString)"
        let guiPolicy = CommandExecutionPolicy(inheritedEnvironment: [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": home.path,
            "USER": "pinchos-gui",
            "PINCHOS_SECRET": secret,
            "AWS_SECRET_ACCESS_KEY": secret
        ])
        let terminalPolicy = CommandExecutionPolicy(inheritedEnvironment: [
            "PATH": "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/custom/bin",
            "HOME": home.path,
            "USER": "pinchos-term",
            "TERM": "xterm-256color",
            "PINCHOS_SECRET": secret,
            "AWS_SECRET_ACCESS_KEY": secret
        ])

        let jqPath = "/opt/homebrew/bin/jq"
        let hasJQ = FileManager.default.isExecutableFile(atPath: jqPath)
        let command = hasJQ
            ? "command -v ls; command -v jq; printf '%s\\n' \"$PATH\"; pwd; printf 'secret<%s>\\n' \"${PINCHOS_SECRET-}\""
            : "command -v ls; printf '%s\\n' \"$PATH\"; pwd; printf 'secret<%s>\\n' \"${PINCHOS_SECRET-}\""
        func run(_ policy: CommandExecutionPolicy) async throws -> [String] {
            let runner = CommandRunner(
                command: command,
                timeout: 2,
                maxOutputBytes: 1024,
                policy: policy
            )
            guard case .completed(let execution) = await runner.runIfIdle() else {
                XCTFail("expected policy execution to complete")
                return []
            }
            XCTAssertEqual(execution.terminalReason, .exited(code: 0), "\(execution.stderr)")
            XCTAssertFalse(execution.stdout.contains(secret))
            XCTAssertFalse(execution.stderr.contains(secret))
            return execution.stdout.split(whereSeparator: \.isNewline).map(String.init)
        }

        let gui = try await run(guiPolicy)
        let terminal = try await run(terminalPolicy)
        XCTAssertEqual(gui, terminal)
        XCTAssertEqual(gui.first, "/bin/ls")
        let pathIndex = hasJQ ? 2 : 1
        if hasJQ {
            XCTAssertEqual(gui.dropFirst().first, jqPath)
        }
        XCTAssertEqual(gui.dropFirst(pathIndex).first, CommandExecutionPolicy.pathEntries.joined(separator: ":"))
        let pwd = try XCTUnwrap(gui.dropFirst(pathIndex + 1).first)
        XCTAssertEqual(
            URL(fileURLWithPath: pwd).resolvingSymlinksInPath().path,
            home.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(gui.last, "secret<>")
    }

    func testSSHAuthSockIsNotPassedThroughToSpawnedCommands() async throws {
        let sock = "/tmp/pinchos-ssh-agent-\(UUID().uuidString).sock"
        let policy = CommandExecutionPolicy(inheritedEnvironment: [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "SSH_AUTH_SOCK": sock
        ])
        let runner = CommandRunner(
            command: "printf 'sock<%s>\\n' \"${SSH_AUTH_SOCK-}\"",
            timeout: 1,
            maxOutputBytes: 256,
            policy: policy
        )
        guard case .completed(let execution) = await runner.runIfIdle() else {
            return XCTFail("expected SSH_AUTH_SOCK execution to complete")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0), "\(execution.stderr)")
        XCTAssertEqual(execution.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "sock<>")
        XCTAssertFalse(execution.stdout.contains(sock))
        XCTAssertFalse(execution.stderr.contains(sock))
    }

    func testAbsentToolIsReportedWithoutDumpingInheritedSecrets() async throws {
        let secret = "pinchos-absent-secret-\(UUID().uuidString)"
        let policy = CommandExecutionPolicy(inheritedEnvironment: [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "PINCHOS_SECRET": secret
        ])
        let runner = CommandRunner(
            command: "definitely_missing_pinchos_command_125",
            timeout: 1,
            maxOutputBytes: 512,
            policy: policy
        )
        guard case .completed(let execution) = await runner.runIfIdle() else {
            return XCTFail("expected missing-tool execution to complete")
        }
        XCTAssertEqual(execution.exitCode, 127)
        let combined = execution.stdout + execution.stderr
        XCTAssertTrue(
            combined.contains("definitely_missing_pinchos_command_125"),
            "missing-tool diagnostic omitted the command: \(combined)"
        )
        XCTAssertTrue(
            combined.lowercased().contains("not found") || combined.contains("No such file"),
            "missing-tool diagnostic was not helpful: \(combined)"
        )
        XCTAssertFalse(combined.contains(secret))
        XCTAssertFalse(combined.contains("PINCHOS_SECRET"))
    }

    func testDefaultWorkingDirectoryIsHome() async throws {
        let runner = CommandRunner(command: "pwd", timeout: 1, maxOutputBytes: 256)
        guard case .completed(let execution) = await runner.runIfIdle() else {
            return XCTFail("expected pwd execution to complete")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        let pwd = execution.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(pwd, CommandExecutionPolicy.current.workingDirectory)
    }

    func testUnresolvableConfiguredShellReportsItsPath() async {
        let shell = "/definitely/missing/pinchos-shell"
        let runner = CommandRunner(
            command: "printf ok",
            timeout: 1,
            maxOutputBytes: 64,
            shell: [shell, "-lc"]
        )

        guard case .completed(let execution) = await runner.runIfIdle() else {
            return XCTFail("expected a completed launch failure")
        }
        guard case .launchFailed(let message) = execution.terminalReason else {
            return XCTFail("expected shell launch failure, got \(execution.terminalReason)")
        }
        XCTAssertTrue(message.contains(shell), "launch diagnostic omitted shell path: \(message)")
    }

    func testUnresolvableWorkingDirectoryReportsItsPath() async {
        let workingDirectory = "/definitely/missing/pinchos-directory"
        let runner = CommandRunner(
            command: "printf ok",
            timeout: 1,
            maxOutputBytes: 64,
            workingDirectory: workingDirectory
        )

        guard case .completed(let execution) = await runner.runIfIdle() else {
            return XCTFail("expected a completed launch failure")
        }
        guard case .launchFailed(let message) = execution.terminalReason else {
            return XCTFail("expected working-directory launch failure, got \(execution.terminalReason)")
        }
        XCTAssertTrue(message.contains(workingDirectory), "launch diagnostic omitted working directory: \(message)")
    }

    func testInvalidConfiguredEnvironmentNameReportsDiagnostic() async {
        let runner = CommandRunner(
            command: "printf ok",
            timeout: 1,
            maxOutputBytes: 64,
            environment: ["BAD-NAME": "value"]
        )

        guard case .completed(let execution) = await runner.runIfIdle() else {
            return XCTFail("expected an environment launch failure")
        }
        guard case .launchFailed(let message) = execution.terminalReason else {
            return XCTFail("expected environment launch failure, got \(execution.terminalReason)")
        }
        XCTAssertTrue(message.contains("BAD-NAME"), "launch diagnostic omitted environment name: \(message)")
    }

    func testPreservesNonZeroExitCodeAndStderr() async {
        let runner = CommandRunner(command: "printf 'boom\\n' >&2; exit 7", timeout: 1, maxOutputBytes: 64)
        let outcome = await runner.runIfIdle()

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 7))
        XCTAssertEqual(execution.stderr, "boom\n")
        XCTAssertGreaterThan(execution.duration, 0)
    }

    func testExtremelyLargeTimeoutDoesNotTrapDuringTimerSetup() async {
        let runner = CommandRunner(command: "sleep 0.1", timeout: .greatestFiniteMagnitude, maxOutputBytes: 64)
        let outcome = await runner.runIfIdle()

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
    }

    func testSimultaneousLargeStdoutAndStderrAreDrainedAndBounded() async {
        let runner = CommandRunner(
            command: "(yes O | head -c 1048576) & (yes E | head -c 1048576 >&2) & wait",
            timeout: 5,
            maxOutputBytes: 1024
        )
        let outcome = await runner.runIfIdle()

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        XCTAssertGreaterThanOrEqual(execution.stdoutBytesRead, 1024 * 1024)
        XCTAssertGreaterThanOrEqual(execution.stderrBytesRead, 1024 * 1024)
        XCTAssertLessThanOrEqual(execution.stdout.utf8.count, 1024)
        XCTAssertLessThanOrEqual(execution.stderr.utf8.count, 1024)
        XCTAssertTrue(execution.stdoutTruncated)
        XCTAssertTrue(execution.stderrTruncated)
        XCTAssertFalse(execution.stderr.isEmpty)
    }

    func testAggregateOutputBudgetCapsRetainedBytesAcrossManyRunners() async {
        // Each runner is individually configured to retain far more than
        // its fair share of the shared budget; the budget - not the
        // per-runner retention limit - is what actually bounds retained
        // memory once many runners produce output concurrently.
        let budget = OutputMemoryBudget(totalBytes: 256 * 1024)
        let perStreamLimit = 256 * 1024
        let runnerCount = 12
        let payloadBytes = 300 * 1024

        let runners = (0..<runnerCount).map { _ in
            CommandRunner(
                command: "yes A | head -c \(payloadBytes)",
                timeout: 5,
                maxOutputBytes: perStreamLimit,
                outputBudget: budget
            )
        }

        let outcomes = await withTaskGroup(of: CommandRunOutcome.self, returning: [CommandRunOutcome].self) { group in
            for runner in runners {
                group.addTask { await runner.runIfIdle() }
            }
            var results = [CommandRunOutcome]()
            for await outcome in group {
                results.append(outcome)
            }
            return results
        }

        XCTAssertEqual(outcomes.count, runnerCount)
        for outcome in outcomes {
            guard case .completed(let execution) = outcome else {
                return XCTFail("expected every stress runner to complete, got \(outcome)")
            }
            XCTAssertEqual(execution.terminalReason, .exited(code: 0))
            XCTAssertGreaterThan(execution.stdoutBytesRead, 0)
        }
        XCTAssertLessThanOrEqual(budget.reservedBytesSnapshot, budget.totalBytes)
    }

    func testCollectorReleasesAggregateBudgetPromptlyAfterCompletion() async {
        let budget = OutputMemoryBudget(totalBytes: 256 * 1024)
        let runner = CommandRunner(
            command: "yes A | head -c 200000",
            timeout: 2,
            maxOutputBytes: 128 * 1024,
            outputBudget: budget
        )

        let outcome = await runner.runIfIdle()
        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        XCTAssertEqual(
            budget.reservedBytesSnapshot, 0,
            "collector output buffers should release their aggregate reservation once the run settles"
        )
    }

    func testTimeoutKillsProcessGroup() async throws {
        let childPIDURL = temporaryURL("timeout-child")
        defer { try? FileManager.default.removeItem(at: childPIDURL) }
        let command = "trap '' TERM; (trap '' TERM; while :; do sleep 1; done) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; wait \"$child\""
        let runner = CommandRunner(command: command, timeout: 0.8, maxOutputBytes: 64)

        let task = Task { await runner.runIfIdle() }
        let childPID = try await waitForPID(at: childPIDURL)
        let outcome = await task.value

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .timedOut)
        XCTAssertTrue(waitUntilGone(childPID), "timeout left child process \(childPID) alive")
    }

    func testCancellationKillsProcessGroup() async throws {
        let childPIDURL = temporaryURL("cancel-child")
        defer { try? FileManager.default.removeItem(at: childPIDURL) }
        let command = "trap '' TERM; (trap '' TERM; while :; do sleep 1; done) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; wait \"$child\""
        let runner = CommandRunner(command: command, timeout: 30, maxOutputBytes: 64)

        let task = Task { await runner.runIfIdle() }
        let childPID = try await waitForPID(at: childPIDURL)
        await runner.cancelActive()
        let outcome = await task.value

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .cancelled)
        XCTAssertTrue(waitUntilGone(childPID), "cancellation left child process \(childPID) alive")
        let snapshot = await runner.snapshot()
        XCTAssertFalse(snapshot.isRunning)
    }

    func testCancellationKillsForegroundCommandBeforeItsTimeout() async throws {
        let pidURL = temporaryURL("cancel-foreground-pid")
        defer { try? FileManager.default.removeItem(at: pidURL) }
        let runner = CommandRunner(
            command: "printf '%s' \"$$\" > '\(pidURL.path)'; exec sleep 30",
            timeout: 30,
            maxOutputBytes: 64
        )
        let startedAt = Date()
        let task = Task { await runner.runIfIdle() }
        let processID = try await waitForPID(at: pidURL)
        XCTAssertEqual(kill(processID, 0), 0)

        await runner.cancelActive()
        let outcome = await task.value

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed cancellation, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)
        let snapshot = await runner.snapshot()
        XCTAssertFalse(snapshot.isRunning)
    }

    func testRapidGroupReuseDuringCancellationLeavesNoLingeringRuns() async throws {
        let childPIDURL = temporaryURL("stress-cancel-child")
        defer { try? FileManager.default.removeItem(at: childPIDURL) }
        let command = "trap '' TERM; (trap '' TERM; while :; do sleep 1; done) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; wait \"$child\""
        let lingeringRunner = CommandRunner(command: command, timeout: 30, maxOutputBytes: 64)
        let lingeringTask = Task { await lingeringRunner.runIfIdle() }
        let childPID = try await waitForPID(at: childPIDURL)
        let fastRunners = (0..<12).map { _ in
            CommandRunner(command: "printf ok", timeout: 2, maxOutputBytes: 64)
        }
        let fastRuns = Task {
            await withTaskGroup(of: CommandRunOutcome.self, returning: [CommandRunOutcome].self) { group in
                for runner in fastRunners {
                    group.addTask { await runner.runIfIdle() }
                }
                var outcomes = [CommandRunOutcome]()
                for await outcome in group {
                    outcomes.append(outcome)
                }
                return outcomes
            }
        }

        await lingeringRunner.cancelActive()
        let lingeringOutcome = await lingeringTask.value
        let fastOutcomes = await fastRuns.value

        guard case .completed(let execution) = lingeringOutcome else {
            return XCTFail("expected a completed cancellation, got \(lingeringOutcome)")
        }
        XCTAssertEqual(execution.terminalReason, .cancelled)
        XCTAssertEqual(fastOutcomes.count, fastRunners.count)
        for outcome in fastOutcomes {
            guard case .completed(let execution) = outcome else {
                return XCTFail("expected every stress run to complete, got \(outcome)")
            }
            XCTAssertEqual(execution.terminalReason, .exited(code: 0))
            XCTAssertEqual(execution.stdout, "ok")
        }
        XCTAssertTrue(waitUntilGone(childPID), "stress cancellation left child process \(childPID) alive")
        let snapshot = await lingeringRunner.snapshot()
        XCTAssertFalse(snapshot.isRunning)
    }

    func testCancelActiveCompletesWhenFinishActiveRunRacesTeardown() async throws {
        let readinessURL = temporaryURL("cancel-race-ready")
        defer { try? FileManager.default.removeItem(at: readinessURL) }
        guard mkfifo(readinessURL.path, 0o600) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "mkfifo \(readinessURL.path) failed"
            ])
        }
        let readinessFD = Darwin.open(readinessURL.path, O_RDONLY | O_NONBLOCK)
        guard readinessFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "open \(readinessURL.path) failed"
            ])
        }
        defer { close(readinessFD) }

        let command = "trap '' TERM; (trap '' TERM; while :; do sleep 1; done) & child=$!; printf '%s\\n' \"$child\" > '\(readinessURL.path)'; wait \"$child\""
        let runner = CommandRunner(command: command, timeout: 30, maxOutputBytes: 64)
        let started = await runner.beginIfIdle()
        XCTAssertTrue(started)
        let finishTask = Task { await runner.finishActiveRun() }
        var childPID: Int32?
        defer {
            if let childPID {
                _ = kill(childPID, SIGKILL)
                _ = waitUntilGone(childPID)
            }
        }

        do {
            childPID = try await waitForPID(readingFrom: readinessFD)
        } catch {
            await runner.cancelActive()
            _ = await finishTask.value
            throw error
        }
        let pid = try XCTUnwrap(childPID)
        let cancellationTask = Task { await runner.cancelActive() }
        let outcome = await finishTask.value
        await cancellationTask.value

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed cancellation, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .cancelled)
        XCTAssertTrue(waitUntilGone(pid), "teardown left child process \(pid) alive")
        let snapshot = await runner.snapshot()
        XCTAssertFalse(snapshot.isRunning)
    }

    func testTimeoutDoesNotWaitForDetachedPipeHolder() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/perl"))
        let childPIDURL = temporaryURL("detached-child")
        defer { try? FileManager.default.removeItem(at: childPIDURL) }
        var childPID: Int32?
        defer {
            if let childPID {
                _ = kill(childPID, SIGKILL)
                _ = waitUntilGone(childPID)
            }
        }

        let command = "/usr/bin/perl -MPOSIX -e 'POSIX::setsid(); print qq(escaped\\n); sleep 30' & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; wait \"$child\""
        let runner = CommandRunner(command: command, timeout: 0.2, maxOutputBytes: 64)
        let startedAt = Date()
        let task = Task { await runner.runIfIdle() }
        childPID = try await waitForPID(at: childPIDURL)
        let outcome = await task.value

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 3)
    }

    func testNormalExitRetainsBackgroundProcessGroupUntilCancellation() async throws {
        let childPIDURL = temporaryURL("natural-exit-child")
        defer { try? FileManager.default.removeItem(at: childPIDURL) }
        var childPID: Int32?
        defer {
            if let childPID {
                _ = kill(childPID, SIGKILL)
                _ = waitUntilGone(childPID)
            }
        }

        let command = "(trap '' TERM; while :; do printf x; done) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; exit 0"
        let runner = CommandRunner(command: command, timeout: 5, maxOutputBytes: 64)
        let outcome = await runner.runIfIdle()

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        let child = try await waitForPID(at: childPIDURL)
        childPID = child
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        let activeSnapshot = await runner.snapshot()
        XCTAssertTrue(activeSnapshot.isRunning)
        XCTAssertNotEqual(kill(child, 0), -1)

        await runner.cancelActive()

        XCTAssertTrue(waitUntilGone(child), "cancellation left natural-exit child process \(child) alive")
        let finalSnapshot = await runner.snapshot()
        XCTAssertFalse(finalSnapshot.isRunning)
    }

    func testNaturalExitBackgroundProcessHonorsTimeout() async throws {
        let childPIDURL = temporaryURL("natural-timeout-child")
        defer { try? FileManager.default.removeItem(at: childPIDURL) }
        var childPID: Int32?
        defer {
            if let childPID {
                _ = kill(childPID, SIGKILL)
                _ = waitUntilGone(childPID)
            }
        }

        let command = "(trap '' TERM; while :; do printf x; done) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; exit 0"
        let runner = CommandRunner(command: command, timeout: 0.2, maxOutputBytes: 64)
        let outcome = await runner.runIfIdle()
        let child = try await waitForPID(at: childPIDURL)
        childPID = child

        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        let activeSnapshot = await runner.snapshot()
        XCTAssertTrue(activeSnapshot.isRunning)

        try await Task.sleep(nanoseconds: 1_400_000_000)

        XCTAssertTrue(waitUntilGone(child), "timeout left natural-exit child process \(child) alive")
        let finalSnapshot = await runner.snapshot()
        XCTAssertFalse(finalSnapshot.isRunning)
    }

    func testNaturalExitDescendantFinishingDuringDrainGraceDoesNotStayActive() async throws {
        let childPIDURL = temporaryURL("natural-grace-child")
        defer { try? FileManager.default.removeItem(at: childPIDURL) }
        let command = "(sleep 0.05) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; exit 0"
        let runner = CommandRunner(command: command, timeout: 1, maxOutputBytes: 64)

        let outcome = await runner.runIfIdle()
        let child = try await waitForPID(at: childPIDURL)
        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        XCTAssertTrue(waitUntilGone(child))
        let finalSnapshot = await waitForRunnerIdle(runner)
        XCTAssertFalse(finalSnapshot.isRunning, "runner still reported running after its descendant exited")

        try await Task.sleep(nanoseconds: 1_200_000_000)
        guard case .completed(let rerun) = await runner.runIfIdle() else {
            return XCTFail("expected a subsequent run after a grace-period descendant exit")
        }
        XCTAssertEqual(rerun.terminalReason, .exited(code: 0))
    }

    func testNaturalExitRetainsLateStderrForLastExecution() async throws {
        let runner = CommandRunner(
            command: "(sleep 0.5; printf 'late-diagnostic\\n' >&2) & exit 0",
            timeout: 2,
            maxOutputBytes: 64
        )

        let outcome = await runner.runIfIdle()
        guard case .completed(let execution) = outcome else {
            return XCTFail("expected a completed execution, got \(outcome)")
        }
        XCTAssertEqual(execution.terminalReason, .exited(code: 0))
        let activeSnapshot = await runner.snapshot()
        XCTAssertTrue(activeSnapshot.isRunning)

        try await Task.sleep(nanoseconds: 800_000_000)

        let snapshot = await runner.snapshot()
        XCTAssertFalse(snapshot.isRunning)
        XCTAssertEqual(snapshot.lastExecution?.stderr, "late-diagnostic\n")
    }

    func testAwaitSettledExecutionIncludesLateStdoutFromDescendant() async throws {
        let runner = CommandRunner(
            command: "(sleep 0.3; printf 'late-value\\n') & exit 0",
            timeout: 2,
            maxOutputBytes: 64
        )

        let outcome = await runner.runIfIdle()
        guard case .completed(let preliminary) = outcome else {
            return XCTFail("expected a completed preliminary execution, got \(outcome)")
        }
        XCTAssertEqual(preliminary.terminalReason, .exited(code: 0))

        let settled = await runner.awaitSettledExecution()
        XCTAssertEqual(settled?.terminalReason, .exited(code: 0))
        XCTAssertEqual(lastTrimmedLine(of: settled?.stdout ?? ""), "late-value")
        let snapshot = await runner.snapshot()
        XCTAssertFalse(snapshot.isRunning)
    }

    func testAwaitSettledExecutionTimesOutLingeringDescendant() async throws {
        let runner = CommandRunner(
            command: "(trap '' TERM; sleep 30) & exit 0",
            timeout: 0.4,
            maxOutputBytes: 64
        )

        let outcome = await runner.runIfIdle()
        guard case .completed(let preliminary) = outcome else {
            return XCTFail("expected a completed preliminary execution, got \(outcome)")
        }
        XCTAssertEqual(preliminary.terminalReason, .exited(code: 0))

        let settled = await runner.awaitSettledExecution()
        XCTAssertEqual(settled?.terminalReason, .timedOut)
        let snapshot = await runner.snapshot()
        XCTAssertFalse(snapshot.isRunning)
    }

    func testCancellationAfterNaturalShellExitYieldsCancelledDefinitiveReason() async throws {
        let childPIDURL = temporaryURL("cancel-after-natural-exit-child")
        defer { try? FileManager.default.removeItem(at: childPIDURL) }
        var childPID: Int32?
        defer {
            if let childPID {
                _ = kill(childPID, SIGKILL)
                _ = waitUntilGone(childPID)
            }
        }

        let command = "(trap '' TERM; while :; do sleep 1; done) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; exit 0"
        let runner = CommandRunner(command: command, timeout: 30, maxOutputBytes: 64)

        let outcome = await runner.runIfIdle()
        guard case .completed(let preliminary) = outcome else {
            return XCTFail("expected a completed preliminary execution, got \(outcome)")
        }
        XCTAssertEqual(preliminary.terminalReason, .exited(code: 0))
        let child = try await waitForPID(at: childPIDURL)
        childPID = child

        await runner.cancelActive()

        XCTAssertTrue(waitUntilGone(child), "cancellation left natural-exit child process \(child) alive")
        let settled = await runner.awaitSettledExecution()
        XCTAssertEqual(settled?.terminalReason, .cancelled, "definitive reason must not stay .exited(0) once cancellation claims a lingering descendant")
        let snapshot = await runner.snapshot()
        XCTAssertFalse(snapshot.isRunning)
    }

    func testCancellationDoesNotSignalARecycledProcessGroupAfterSessionOwnershipEnds() {
        let signalBackend = FakeSignalBackend()
        let originalTarget = FakeSignalTarget()
        let original = FakeProcessSession(
            numericGroupID: 71,
            signalBackend: signalBackend,
            signalTarget: originalTarget,
            isOwned: true,
            hasDescendants: true
        )
        original.release()

        let unrelatedTarget = FakeSignalTarget()
        let unrelated = FakeProcessSession(
            numericGroupID: original.numericGroupID,
            signalBackend: signalBackend,
            signalTarget: unrelatedTarget,
            isOwned: true,
            hasDescendants: true
        )
        let controller = ProcessGroupController(session: original)

        _ = controller.beginTermination(.cancelled)

        XCTAssertEqual(original.numericGroupID, unrelated.numericGroupID)
        XCTAssertTrue(signalBackend.target(for: original.numericGroupID) === unrelatedTarget)
        XCTAssertEqual(original.terminationRequestCount, 0)
        XCTAssertEqual(unrelated.terminationRequestCount, 0)
        XCTAssertEqual(originalTarget.signalCount, 0)
        XCTAssertEqual(unrelatedTarget.signalCount, 0)
    }

    func testOwnedProcessSessionReceivesOneTerminationSequenceForRepeatedClaims() {
        let session = FakeProcessSession(isOwned: true, hasDescendants: true)
        let controller = ProcessGroupController(session: session)

        _ = controller.beginTermination(.cancelled)
        _ = controller.beginTermination(.timedOut)
        controller.requestGroupTermination()

        XCTAssertEqual(session.terminationRequestCount, 1)
    }

    /// Killing the supervisor races its reaper, so a planned control-pipe
    /// write lands on a dead reader in most iterations. Without SIGPIPE
    /// suppression on that pipe, any one of those writes kills this test
    /// process with signal 13 instead of returning.
    /// A failure after the first supervisor pipe is allocated must close
    /// that pipe instead of leaking it (#163 review).
    func testSupervisorLaunchClosesFirstPipeWhenSecondAllocationFails() throws {
        struct InjectedFailure: Error {}
        var allocated: [Int32] = []
        var calls = 0
        XCTAssertThrowsError(try SupervisorProcessSession.launch(
            stdoutWrite: STDOUT_FILENO,
            stderrWrite: STDERR_FILENO,
            environment: [:],
            makePipe: {
                calls += 1
                guard calls == 1 else { throw InjectedFailure() }
                let pipe = try SupervisorProcessSession.makePipe()
                allocated = [pipe.read, pipe.write]
                return pipe
            }
        )) { error in
            XCTAssertTrue(error is InjectedFailure, "unexpected error \(error)")
        }
        XCTAssertEqual(allocated.count, 2)
        for descriptor in allocated {
            errno = 0
            XCTAssertEqual(fcntl(descriptor, F_GETFD), -1, "descriptor \(descriptor) leaked")
            XCTAssertEqual(errno, EBADF)
        }
    }

    func testSupervisorDyingBeforeSendDoesNotKillHostProcess() async throws {
        for _ in 0..<40 {
            var stdoutPipe = [Int32](repeating: -1, count: 2)
            var stderrPipe = [Int32](repeating: -1, count: 2)
            XCTAssertEqual(pipe(&stdoutPipe), 0)
            XCTAssertEqual(pipe(&stderrPipe), 0)
            defer {
                for fileDescriptor in stdoutPipe + stderrPipe { close(fileDescriptor) }
            }
            let session = try SupervisorProcessSession.launch(
                stdoutWrite: stdoutPipe[1],
                stderrWrite: stderrPipe[1],
                environment: [:]
            )
            try session.start()

            _ = kill(session.processGroupID, SIGKILL)
            usleep(200)
            session.commandDidExit()
            session.release()
            await session.waitForExit()

            XCTAssertFalse(session.isOwned)
        }
    }

    private func temporaryURL(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("pinchos-\(prefix)-\(UUID().uuidString)")
    }

    private func waitForPID(at url: URL) async throws -> Int32 {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let value = try? String(contentsOf: url), let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "CommandExecutionTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "timed out waiting for \(url.path)"])
    }

    private func waitForPID(readingFrom fileDescriptor: Int32) async throws -> Int32 {
        let deadline = Date().addingTimeInterval(10)
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64)
        while Date() < deadline {
            let count = Darwin.read(fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                bytes.append(contentsOf: buffer.prefix(count))
                if let newline = bytes.firstIndex(of: 10) {
                    let text = String(decoding: bytes[..<newline], as: UTF8.self)
                    if let pid = Int32(text) {
                        return pid
                    }
                    throw NSError(domain: "CommandExecutionTests", code: 4, userInfo: [
                        NSLocalizedDescriptionKey: "malformed readiness pid \(text)"
                    ])
                }
            } else if count < 0 && errno != EAGAIN && errno != EINTR {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                    NSLocalizedDescriptionKey: "readiness fifo read failed"
                ])
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "CommandExecutionTests", code: 5, userInfo: [
            NSLocalizedDescriptionKey: "timed out waiting for command readiness"
        ])
    }

    private func waitUntilGone(_ pid: Int32) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        repeat {
            if kill(pid, 0) == -1, errno == ESRCH {
                return true
            }
            usleep(10_000)
        } while Date() < deadline
        return false
    }

    /// `CommandRunnerSnapshot.isRunning` only clears once the process-session
    /// supervisor observes the process group is empty. That observation is a
    /// polling loop (see `ProcessSessionSpawner.supervisorScript`) that forks
    /// `ps`/`awk` on a fixed interval, so it can lag noticeably behind the
    /// descendant actually exiting under CI load. Poll for idle instead of
    /// asserting immediately after the descendant is confirmed gone.
    private func waitForRunnerIdle(_ runner: CommandRunner, timeout: TimeInterval = 5) async -> CommandRunnerSnapshot {
        let deadline = Date().addingTimeInterval(timeout)
        var snapshot = await runner.snapshot()
        while snapshot.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            snapshot = await runner.snapshot()
        }
        return snapshot
    }
}

private final class FakeSignalTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var signalCountStorage = 0

    var signalCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return signalCountStorage
    }

    func receiveSignal() {
        lock.lock()
        signalCountStorage += 1
        lock.unlock()
    }
}

private final class FakeSignalBackend: @unchecked Sendable {
    private let lock = NSLock()
    private var targets = [pid_t: FakeSignalTarget]()

    func register(groupID: pid_t, target: FakeSignalTarget) {
        lock.lock()
        targets[groupID] = target
        lock.unlock()
    }

    func unregister(groupID: pid_t, target: FakeSignalTarget) {
        lock.lock()
        if targets[groupID] === target {
            targets[groupID] = nil
        }
        lock.unlock()
    }

    func target(for groupID: pid_t) -> FakeSignalTarget? {
        lock.lock()
        defer { lock.unlock() }
        return targets[groupID]
    }

    func signal(groupID: pid_t) {
        target(for: groupID)?.receiveSignal()
    }
}

private final class FakeProcessSession: ProcessSessionIdentity, @unchecked Sendable {
    let numericGroupID: pid_t
    private let signalBackend: FakeSignalBackend
    private let signalTarget: FakeSignalTarget
    var isOwned: Bool
    var hasDescendants: Bool
    private(set) var terminationRequestCount = 0

    init(
        numericGroupID: pid_t = 0,
        signalBackend: FakeSignalBackend = FakeSignalBackend(),
        signalTarget: FakeSignalTarget = FakeSignalTarget(),
        isOwned: Bool,
        hasDescendants: Bool
    ) {
        self.numericGroupID = numericGroupID
        self.signalBackend = signalBackend
        self.signalTarget = signalTarget
        self.isOwned = isOwned
        self.hasDescendants = hasDescendants
        signalBackend.register(groupID: numericGroupID, target: signalTarget)
    }

    func requestTermination() {
        terminationRequestCount += 1
        signalBackend.signal(groupID: numericGroupID)
    }

    func commandDidExit() {}

    func release() {
        isOwned = false
        hasDescendants = false
        signalBackend.unregister(groupID: numericGroupID, target: signalTarget)
    }

    func waitForExit() async {}
}
