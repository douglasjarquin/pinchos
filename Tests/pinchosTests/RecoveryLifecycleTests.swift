import AppKit
import Darwin
import XCTest
@testable import pinchos
@testable import PinchosCore

private final class CallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var valueStorage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return valueStorage
    }

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        valueStorage += 1
        return valueStorage
    }
}

@MainActor
private final class NoopStatusItemMenuDelegate: StatusItemMenuDelegate {
    func showLifecycleMenu(for statusItem: NSStatusItem) {}
}

final class RecoveryLifecycleTests: XCTestCase {
    /// How long a poll waits for a condition before failing. Polls return as
    /// soon as the condition holds, so this only bounds a real failure; it is
    /// generous because the full suite runs process-spawning tests back to back.
    private let pollTimeout: TimeInterval = 10

    /// A fresh `CommandScheduler` per test (rather than `.shared`) so
    /// diagnostics assertions like "no timer got registered" can't be
    /// polluted by another test's items.
    @MainActor
    private func makeHeadlessItem(
        config: ItemConfig,
        menuDelegate: StatusItemMenuDelegate? = nil,
        initiallyVisible: Bool = true,
        now: @escaping () -> Date = Date.init,
        scheduler: CommandScheduler = CommandScheduler(),
        sourceRegistry: CommandSourceRegistry = CommandSourceRegistry()
    ) -> ManagedItem {
        ManagedItem(
            config: config,
            menuDelegate: menuDelegate ?? NoopStatusItemMenuDelegate(),
            initiallyVisible: initiallyVisible,
            scheduler: scheduler,
            sourceRegistry: sourceRegistry,
            now: now,
            statusItemFactory: { _ in nil }
        )
    }

    @MainActor
    func testManualItemRunsOnceOnActivationWithoutPeriodicTimer() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "manual",
                run: "printf 'manual\\n'",
                interval: .manual
            ),
            menuDelegate: NoopStatusItemMenuDelegate(),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.activate()
        let first = try await waitForExecution(item)
        XCTAssertEqual(first.lastExecution?.stdout, "manual\n")

        try await Task.sleep(for: .milliseconds(200))
        let settled = await item.runnerSnapshot()
        XCTAssertEqual(settled.skippedRefreshes, 0)
        XCTAssertEqual(settled.lastExecution?.stdout, "manual\n")
    }

    @MainActor
    func testManualActivationDoesNotCreatePeriodicTimer() async throws {
        let scheduler = CommandScheduler()
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "manual",
                run: "printf manual",
                interval: .manual
            ),
            menuDelegate: NoopStatusItemMenuDelegate(),
            initiallyVisible: false,
            scheduler: scheduler
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.activate()
        _ = try await waitForExecution(item)
        try await Task.sleep(for: .milliseconds(200))

        let diagnostics = await scheduler.diagnostics()
        XCTAssertEqual(diagnostics.registeredTimers, 0)
    }

    @MainActor
    func testIdenticalPrimarySourcesShareOneExecutionAndCache() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-shared-source-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let registry = CommandSourceRegistry()
        let scheduler = CommandScheduler(maxActiveSessions: 1)
        let config = ItemConfig(
            name: "shared",
            run: "count=$(cat '\(marker.path)' 2>/dev/null || echo 0); count=$((count + 1)); printf '%s' \"$count\" > '\(marker.path)'; sleep 0.1; printf 'shared\\n'",
            interval: .manual
        )
        let first = makeHeadlessItem(
            config: config,
            initiallyVisible: false,
            scheduler: scheduler,
            sourceRegistry: registry
        )
        let second = makeHeadlessItem(
            config: ItemConfig(name: "another-label", run: config.run, interval: .manual),
            initiallyVisible: false,
            scheduler: scheduler,
            sourceRegistry: registry
        )
        addTeardownBlock { @MainActor in
            await first.tearDown()
            await second.tearDown()
        }

        first.refreshNow()
        second.refreshNow()
        _ = try await waitForExecution(first)
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(try String(contentsOf: marker), "1")
        let firstSnapshot = await first.runnerSnapshot()
        let secondSnapshot = await second.runnerSnapshot()
        XCTAssertEqual(firstSnapshot.lastExecution?.stdout, "shared\n")
        XCTAssertEqual(secondSnapshot.lastExecution?.stdout, "shared\n")
        _ = await second.runtimeSnapshot()
        XCTAssertEqual(second.renderedTitle, "shared")
        XCTAssertEqual(registry.sourceCount, 1)
    }

    @MainActor
    func testManualRefreshKeepsLastGoodValueWhileAnotherRefreshRuns() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-manual-refresh-\(UUID().uuidString)")
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "manual",
                run: "if [ ! -e '\(marker.path)' ]; then printf 'old\\n'; touch '\(marker.path)'; else sleep 0.3; printf 'new\\n'; fi",
                interval: .manual
            ),
            menuDelegate: NoopStatusItemMenuDelegate(),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
            try? FileManager.default.removeItem(at: marker)
        }

        item.refreshNow()
        _ = try await waitForExecution(item)
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "old\n" && item.renderedTitle == "old"
        }

        try await startAndWaitForRunning(item)
        item.refreshNow()
        _ = try await waitForSkippedRefresh(item)

        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.isRunning && snapshot.fullOutput == "old\n" && item.renderedTitle == "old"
        }
        try await waitForIdle(item)
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "new\n" && item.renderedTitle == "new"
        }
        XCTAssertEqual(item.renderedTitle, "new")
    }

    @MainActor
    func testSuccessFailureRecoveryTracksIndependentAttemptAndSuccessState() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-11-recovery-\(UUID().uuidString)")
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "recovery",
                run: "count=$(cat '\(marker.path)' 2>/dev/null || echo 0); count=$((count + 1)); printf '%s' \"$count\" > '\(marker.path)'; if [ \"$count\" -eq 1 ]; then printf 'good\\n'; elif [ \"$count\" -eq 2 ]; then printf 'transient diagnostic\\n' >&2; exit 7; else printf 'recovered\\n'; fi",
                interval: .manual
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
            try? FileManager.default.removeItem(at: marker)
        }

        let success = try await waitForAcceptedRefresh(item) { snapshot in
            snapshot.status == .fresh
                && snapshot.fullOutput == "good\n"
                && snapshot.lastExecution?.exitCode == 0
                && snapshot.lastUpdatedAt != nil
        }
        let firstAttempt = try XCTUnwrap(success.lastAttemptedAt)
        let firstUpdate = try XCTUnwrap(success.lastUpdatedAt)
        XCTAssertEqual(success.status, .fresh)
        XCTAssertEqual(success.fullOutput, "good\n")
        XCTAssertEqual(success.lastExecution?.exitCode, 0)

        let failure = try await waitForAcceptedRefresh(item) { snapshot in
            snapshot.status == .error
                && snapshot.lastAttemptedAt != firstAttempt
                && snapshot.lastUpdatedAt == firstUpdate
                && snapshot.fullOutput == "good\n"
                && snapshot.lastExecution?.exitCode == 7
                && snapshot.errorSummary == "transient diagnostic"
        }
        XCTAssertGreaterThan(try XCTUnwrap(failure.lastAttemptedAt), firstAttempt)
        XCTAssertEqual(failure.lastUpdatedAt, firstUpdate)
        XCTAssertEqual(failure.fullOutput, "good\n")
        XCTAssertEqual(failure.lastExecution?.exitCode, 7)
        XCTAssertEqual(failure.errorSummary, "transient diagnostic")

        let recovery = try await waitForAcceptedRefresh(item) { snapshot in
            snapshot.status == .fresh
                && snapshot.fullOutput == "recovered\n"
                && snapshot.lastAttemptedAt != failure.lastAttemptedAt
                && (snapshot.lastUpdatedAt ?? .distantPast) > firstUpdate
                && snapshot.lastExecution?.exitCode == 0
        }
        XCTAssertGreaterThan(try XCTUnwrap(recovery.lastAttemptedAt), try XCTUnwrap(failure.lastAttemptedAt))
        XCTAssertGreaterThan(try XCTUnwrap(recovery.lastUpdatedAt), firstUpdate)
        XCTAssertEqual(recovery.fullOutput, "recovered\n")
        XCTAssertEqual(recovery.lastExecution?.exitCode, 0)
    }

    @MainActor
    func testFirstRunFailureHasAttemptAndErrorButNoLastGoodValue() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "first-failure",
                run: "printf 'first failure\\n' >&2; exit 9",
                interval: .manual
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        let state = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.status == .error
        }

        XCTAssertNil(state.fullOutput)
        XCTAssertNil(state.lastUpdatedAt)
        XCTAssertNotNil(state.lastAttemptedAt)
        XCTAssertEqual(state.lastExecution?.exitCode, 9)
        XCTAssertEqual(state.errorSummary, "first failure")
    }

    @MainActor
    func testRunningRefreshRecordsAttemptStartAndKeepsLastValue() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "running",
                run: "sleep 0.4; printf running",
                interval: .manual
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        try await waitForRunning(item)
        let running = await item.runtimeSnapshot()

        XCTAssertEqual(running.status, .running)
        XCTAssertNotNil(running.lastAttemptedAt)

        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.status == .fresh && snapshot.fullOutput == "running"
        }
    }

    @MainActor
    func testLateStdoutFromLingeringDescendantUpdatesFinalOutputAndTimestamp() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "late-output",
                run: "(sleep 0.3; printf 'late\\n') & exit 0",
                interval: .manual
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        try await waitForRunning(item)

        // The shell already exited, but a same-group descendant is still
        // writing output. The item must not have committed anything from the
        // preliminary shell exit while that descendant lingers.
        let whileLingering = await item.runtimeSnapshot()
        XCTAssertTrue(whileLingering.isRunning)
        XCTAssertNil(whileLingering.fullOutput)
        XCTAssertNil(whileLingering.lastUpdatedAt)

        // Settlement is the item's flight ending, not only the runner: the
        // refreshing state follows the flight (docs/pinchos/runtime.md).
        let settled = try await waitForRuntimeSnapshot(item) { snapshot in
            !snapshot.isRunning && snapshot.status != .running && snapshot.fullOutput != nil
        }
        XCTAssertEqual(settled.fullOutput, "late\n")
        XCTAssertNotNil(settled.lastUpdatedAt)
        XCTAssertEqual(settled.status, .fresh)
        XCTAssertEqual(item.renderedTitle, "late")
    }

    @MainActor
    func testConfigReloadTerminatesLingeringDescendantBeforeReplacingRunner() async throws {
        let childPIDURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-reload-child-\(UUID().uuidString)")
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "reload",
                run: "(trap '' TERM; while :; do sleep 1; done) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; exit 0",
                interval: .manual
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
            try? FileManager.default.removeItem(at: childPIDURL)
        }

        item.refreshNow()
        let childPID = try await waitForPID(at: childPIDURL)
        try await waitForRunning(item)

        await item.prepareUpdate(config: ItemConfig(
            name: "reload",
            run: "printf reloaded",
            interval: .manual
        ))
        let reloadChildGone = await waitUntilGone(childPID)
        XCTAssertTrue(reloadChildGone, "config reload left child process \(childPID) alive")
        item.commitPreparedUpdate()

        item.refreshNow()
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.status == .fresh && snapshot.fullOutput == "reloaded"
        }
    }

    @MainActor
    func testItemShutdownTerminatesLingeringDescendant() async throws {
        let childPIDURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-shutdown-child-\(UUID().uuidString)")
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "shutdown",
                run: "(trap '' TERM; while :; do sleep 1; done) & child=$!; printf '%s' \"$child\" > '\(childPIDURL.path)'; exit 0",
                interval: .manual
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
            try? FileManager.default.removeItem(at: childPIDURL)
        }

        item.refreshNow()
        let childPID = try await waitForPID(at: childPIDURL)
        try await waitForRunning(item)

        await item.tearDown()

        let shutdownChildGone = await waitUntilGone(childPID)
        XCTAssertTrue(shutdownChildGone, "item shutdown left child process \(childPID) alive")
        let snapshot = await item.runnerSnapshot()
        XCTAssertFalse(snapshot.isRunning)
    }

    @MainActor
    func testItemShutdownCancelsPrimaryAndDeclarativeActionRunners() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-shutdown-runners-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let mainPIDURL = root.appendingPathComponent("main.pid")
        let actionPIDURL = root.appendingPathComponent("action.pid")
        let command: (URL) -> String = { marker in
            "(trap '' TERM INT; while :; do sleep 1; done) & child=$!; printf '%s' \"$child\" > '\(marker.path)'; wait \"$child\""
        }
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "shutdown-runners",
                run: command(mainPIDURL),
                interval: .manual,
                menu: [MenuRowConfig(label: "Run action", action: command(actionPIDURL))]
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
            try? FileManager.default.removeItem(at: root)
        }

        item.refreshNow()
        item.invokeMenuRow(at: 0, expecting: try XCTUnwrap(item.menuRowActionToken(at: 0)))

        let mainPID = try await waitForPID(at: mainPIDURL)
        let actionPID = try await waitForPID(at: actionPIDURL)
        try await waitForRunning(item)
        try await waitForMenuRowRunning(item, at: 0)

        await item.tearDown()

        let mainGone = await waitUntilGone(mainPID)
        let actionGone = await waitUntilGone(actionPID)
        let runnerSnapshot = await item.runnerSnapshot()
        let menuRowSnapshot = await item.menuRowSnapshot(at: 0)
        XCTAssertTrue(mainGone, "item shutdown left main descendant \(mainPID) alive")
        XCTAssertTrue(actionGone, "item shutdown left action descendant \(actionPID) alive")
        XCTAssertFalse(runnerSnapshot.isRunning)
        XCTAssertFalse(menuRowSnapshot?.isRunning ?? true)
    }

    /// Issue #54: a single item's primary and action runner cancellation
    /// must be initiated concurrently rather than one after another. Real
    /// runner cancellation is normally too fast (SIGKILL settles almost
    /// immediately) to distinguish concurrent from serial execution, so
    /// this test uses the item's test-only settlement-delay seam to require
    /// all roles to start before any one role settles.
    @MainActor
    func testItemShutdownCancelsPrimaryAndActionRunnersConcurrentlyNotSequentially() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "concurrent-cancel",
                run: "printf primary",
                interval: .manual,
                menu: [MenuRowConfig(label: "Run action", action: "printf action")]
            ),
            initiallyVisible: false
        )
        let perRoleSettle: Duration = .milliseconds(150)
        let allRolesStarted = expectation(description: "all runner cancellations start before any settles")
        let tracker = CancellationRoleTracker(expectedRoleCount: 2)
        item.cancellationSettlementDelayForTesting = { role in
            if await tracker.recordStart(role) {
                allRolesStarted.fulfill()
            }
            try? await Task.sleep(for: perRoleSettle)
            await tracker.recordSettle(role)
        }

        let shutdownTask = Task { @MainActor in await item.tearDown() }
        await fulfillment(of: [allRolesStarted], timeout: 1)
        await shutdownTask.value

        let prematureSettles = await tracker.prematureSettles
        XCTAssertTrue(
            prematureSettles.isEmpty,
            "roles settled before all cancellation roles had started: \(prematureSettles)"
        )
        let startedRoles = await tracker.startedRoles
        XCTAssertEqual(startedRoles.count, 2)
    }

    /// A per-item lifecycle operation must still respect the shared
    /// operation-level deadline: if settlement cannot complete in time, the
    /// call returns near the deadline (not near the slower settle time) and
    /// reports the outstanding runner identities rather than hanging.
    @MainActor
    func testPrepareRemovalReturnsNearTheDeadlineWhenARunnerCannotSettleInTime() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "deadline-bound",
                run: "printf primary",
                interval: .manual,
                menu: [MenuRowConfig(label: "Run action", action: "printf action")]
            ),
            initiallyVisible: false
        )
        item.cancellationSettlementDelayForTesting = { role in
            if role == "menu-row:0" {
                try? await Task.sleep(for: .seconds(2))
            }
        }
        var reportedTimeouts: [LifecycleSettlementTimeout] = []
        item.lifecycleSettlementTimeoutHandlerForTesting = { timeouts in
            reportedTimeouts = timeouts
        }

        let clock = ContinuousClock()
        let started = clock.now
        await item.prepareRemoval(deadline: clock.now.advanced(by: .milliseconds(150)))
        let elapsed = started.duration(to: clock.now)

        XCTAssertLessThan(elapsed, .seconds(2), "prepareRemoval must not block past its shared deadline")
        XCTAssertEqual(reportedTimeouts.map(\.identity), ["deadline-bound:menu-row[0]"])

        item.cancellationSettlementDelayForTesting = nil
        item.commitRemoval()
    }

    @MainActor
    func testScheduledRefreshAndManualRefreshShareTheExecutionGate() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "scheduled",
                run: "sleep 0.3; printf scheduled",
                interval: .scheduled(1)
            ),
            menuDelegate: NoopStatusItemMenuDelegate()
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        try await waitForRunning(item)
        item.refreshNow()
        let snapshot = try await waitForSkippedRefresh(item)

        XCTAssertEqual(snapshot.skippedRefreshes, 1)
        try await waitForIdle(item)
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "scheduled" && item.renderedTitle == "scheduled"
        }
        XCTAssertEqual(item.renderedTitle, "scheduled")
    }

    @MainActor
    func testManualItemDoesNotRefreshAfterRunnerConfigurationUpdate() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "manual",
                run: "printf old",
                interval: .manual
            ),
            menuDelegate: NoopStatusItemMenuDelegate(),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.activate()
        _ = try await waitForExecution(item)
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "old" && item.renderedTitle == "old"
        }

        await item.prepareUpdate(config: ItemConfig(
            name: "manual",
            run: "printf updated",
            interval: .manual
        ))
        item.commitPreparedUpdate()

        _ = try await waitForRuntimeSnapshot(item) { _ in
            item.renderedTitle == "old"
        }
    }

    @MainActor
    func testPrimaryReloadDoesNotPoisonMenuRowRefreshBookkeeping() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-menu-row-reload-\(UUID().uuidString)")
        let rowCommand = "printf started > '\(marker.path)'; sleep 0.5; printf row"
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "reload",
                run: "printf old",
                interval: .manual,
                menu: [MenuRowConfig(label: "Dynamic", run: rowCommand, cache: 60)]
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
            try? FileManager.default.removeItem(at: marker)
        }

        item.activate()
        let firstDeadline = Date().addingTimeInterval(pollTimeout)
        while Date() < firstDeadline {
            if (try? String(contentsOf: marker)) == "started" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try String(contentsOf: marker), "started")

        await item.prepareUpdate(config: ItemConfig(
            name: "reload",
            run: "printf updated",
            interval: .manual,
            menu: [MenuRowConfig(label: "Dynamic", run: rowCommand, cache: 60)]
        ))
        item.commitPreparedUpdate()

        let settleDeadline = Date().addingTimeInterval(3)
        while Date() < settleDeadline, item.menuRowRefreshTaskCountForTesting != 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(item.menuRowRefreshTaskCountForTesting, 0)
    }

    @MainActor
    func testFormatUpdateRecomputesExistingSuccessfulTitle() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "format",
                run: "printf value",
                interval: .manual,
                format: "old-{output}"
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "value" && item.renderedTitle == "old-value"
        }

        await item.prepareUpdate(config: ItemConfig(
            name: "format",
            run: "printf value",
            interval: .manual,
            format: "new-{output}"
        ))
        item.commitPreparedUpdate()

        _ = try await waitForRuntimeSnapshot(item) { _ in
            item.renderedTitle == "new-value"
        }
        XCTAssertEqual(item.renderedTitle, "new-value")
    }

    @MainActor
    func testFailedRefreshClearsRunningFeedback() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "manual",
                run: "exit 1",
                interval: .manual
            ),
            menuDelegate: NoopStatusItemMenuDelegate(),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        let state = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.status == .error
        }

        XCTAssertEqual(state.errorSummary, "1")
        XCTAssertEqual(item.renderedTitle, "– ⚠︎")
    }

    @MainActor
    func testRenderedTitleUsesFixedConciseLimitButKeepsFullOutputForDiagnostics() async throws {
        let output = String(repeating: "v", count: 70)
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "concise-title",
                run: "printf '\(output)'",
                interval: .manual
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        let snapshot = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == output
        }

        XCTAssertEqual(item.renderedTitle, String(output.prefix(59)) + "\u{2026}")
        XCTAssertEqual(snapshot.fullOutput, output)
    }

    @MainActor
    func testConfiguredIconKeepsDisplayedTitleAndFullTitle() async throws {
        let iconURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-icon-only-\(UUID().uuidString).png")
        try writeTestIcon(to: iconURL)
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "icon-only",
                run: "printf value",
                interval: .manual,
                icon: iconURL.path
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
            try? FileManager.default.removeItem(at: iconURL)
        }

        item.refreshNow()
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "value"
        }

        XCTAssertEqual(item.renderedTitle, "value")
        XCTAssertEqual(item.renderedButtonTitle, "value")
    }

    @MainActor
    func testUnreadableConfiguredIconFallsBackToText() async throws {
        let item = makeHeadlessItem(
            config: ItemConfig(
                name: "icon-only-missing",
                run: "printf value",
                interval: .manual,
                icon: "/nonexistent/path/to/pinchos-test-icon.png"
            ),
            initiallyVisible: false
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "value"
        }

        XCTAssertEqual(item.renderedButtonTitle, "value")
    }

    @MainActor
    func testUnavailableSymbolFallsBackToTextWithoutCrashing() async throws {
        let renderer = StatusItemIconRenderer(
            loadFileImage: { NSImage(contentsOfFile: $0) },
            loadSymbolImage: { _ in nil }
        )
        let item = ManagedItem(
            config: ItemConfig(
                name: "missing-symbol",
                run: "printf value",
                interval: .manual,
                symbol: "pinchos.definitely.not.a.real.symbol"
            ),
            menuDelegate: NoopStatusItemMenuDelegate(),
            initiallyVisible: false,
            scheduler: CommandScheduler(),
            iconRenderer: renderer,
            statusItemFactory: { _ in nil }
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "value"
        }

        XCTAssertFalse(item.iconIsLoaded)
        XCTAssertEqual(item.renderedButtonTitle, "value")
        XCTAssertTrue(item.iconDiagnosticNote?.contains("unavailable") == true)
    }

    @MainActor
    func testKnownSymbolKeepsDisplayedTitleThroughRendererSeam() async throws {
        let renderer = StatusItemIconRenderer(
            loadFileImage: { _ in nil },
            loadSymbolImage: { name in
                XCTAssertEqual(name, "chart.bar.fill")
                return NSImage(size: NSSize(width: 32, height: 32))
            }
        )
        let item = ManagedItem(
            config: ItemConfig(
                name: "symbol-only",
                run: "printf value",
                interval: .manual,
                symbol: "chart.bar.fill"
            ),
            menuDelegate: NoopStatusItemMenuDelegate(),
            initiallyVisible: false,
            scheduler: CommandScheduler(),
            iconRenderer: renderer,
            statusItemFactory: { _ in nil }
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }

        item.refreshNow()
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "value"
        }

        XCTAssertTrue(item.iconIsLoaded)
        XCTAssertEqual(item.renderedTitle, "value")
        XCTAssertEqual(item.renderedButtonTitle, "value")
        XCTAssertNil(item.iconDiagnosticNote)
    }

    @MainActor
    func testIconSourceReloadPreservesIdentityTimerRunnerAndLastOutput() async throws {
        let scheduler = CommandScheduler()
        let iconURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-icon-reload-\(UUID().uuidString).png")
        try writeTestIcon(to: iconURL)
        let renderer = StatusItemIconRenderer(
            loadFileImage: { NSImage(contentsOfFile: $0) },
            loadSymbolImage: { _ in NSImage(size: NSSize(width: 16, height: 16)) }
        )
        let item = ManagedItem(
            config: ItemConfig(
                name: "reload-icon",
                run: "printf value",
                interval: .manual,
                icon: iconURL.path
            ),
            menuDelegate: NoopStatusItemMenuDelegate(),
            initiallyVisible: false,
            scheduler: scheduler,
            iconRenderer: renderer,
            statusItemFactory: { _ in nil }
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
            try? FileManager.default.removeItem(at: iconURL)
        }

        item.activate()
        _ = try await waitForRuntimeSnapshot(item) { snapshot in
            snapshot.fullOutput == "value"
        }
        let outputBefore = try await waitForRuntimeSnapshot(item) { $0.fullOutput != nil }
        let executionBefore = await item.runnerSnapshot()
        let timersBefore = await scheduler.diagnostics().registeredTimers

        await item.prepareUpdate(config: ItemConfig(
            name: "reload-icon",
            run: "printf value",
            interval: .manual,
            symbol: "chart.bar.fill"
        ))
        item.commitPreparedUpdate()

        let outputAfter = await item.runtimeSnapshot()
        let executionAfter = await item.runnerSnapshot()
        let timersAfter = await scheduler.diagnostics().registeredTimers

        XCTAssertEqual(outputAfter.fullOutput, outputBefore.fullOutput)
        XCTAssertEqual(executionAfter.lastExecution?.stdout, executionBefore.lastExecution?.stdout)
        XCTAssertEqual(timersAfter, timersBefore)
        XCTAssertTrue(item.iconIsLoaded)
        XCTAssertEqual(item.commandConfig.iconSource, .symbol("chart.bar.fill"))
    }

    private func writeTestIcon(to url: URL) throws {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4,
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bitmapFormat: [],
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let png = bitmap.representation(using: .png, properties: [:]) else {
            throw NSError(
                domain: "RecoveryLifecycleTests",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "failed to synthesize a test icon"]
            )
        }
        try png.write(to: url)
    }

    @MainActor
    private func waitForExecution(_ item: ManagedItem) async throws -> CommandRunnerSnapshot {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            let snapshot = await item.runnerSnapshot()
            if snapshot.lastExecution != nil {
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "manual item did not perform its initial run"]
        )
    }

    @MainActor
    private func waitForPID(at url: URL) async throws -> Int32 {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            if let value = try? String(contentsOf: url),
                let pid = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return pid
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 13,
            userInfo: [NSLocalizedDescriptionKey: "timed out waiting for \(url.path)"]
        )
    }

    @MainActor
    private func waitUntilGone(_ pid: Int32) async -> Bool {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            if kill(pid, 0) == -1, errno == ESRCH {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    /// Polls until `predicate` matches, issuing another refresh only while the
    /// previous request was coalesced and never started a new attempt.
    @MainActor
    private func waitForAcceptedRefresh(
        _ item: ManagedItem,
        matching predicate: (ItemRuntimeSnapshot) -> Bool
    ) async throws -> ItemRuntimeSnapshot {
        let before = await item.runtimeSnapshot().lastAttemptedAt
        var accepted = false
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let snapshot = await item.runtimeSnapshot()
            if !accepted, snapshot.lastAttemptedAt != before {
                accepted = true
            }
            if predicate(snapshot) {
                return snapshot
            }
            if !accepted {
                item.refreshNow()
                await Task.yield()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "runtime snapshot did not reach the expected state"]
        )
    }

    @MainActor
    private func waitForRuntimeSnapshot(
        _ item: ManagedItem,
        matching predicate: (ItemRuntimeSnapshot) -> Bool
    ) async throws -> ItemRuntimeSnapshot {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            let snapshot = await item.runtimeSnapshot()
            if predicate(snapshot) {
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "runtime snapshot did not reach the expected state"]
        )
    }

    @MainActor
    private func waitForRunning(_ item: ManagedItem) async throws {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            if await item.runnerSnapshot().isRunning {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "manual refresh did not become active"]
        )
    }

    /// Refresh Now can no-op while a just-finished apply-task still occupies
    /// `pendingRefreshPermitTask`. Keep clicking until a run is actually active.
    @MainActor
    private func startAndWaitForRunning(_ item: ManagedItem) async throws {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            item.refreshNow()
            if await item.runnerSnapshot().isRunning {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "manual refresh did not become active"]
        )
    }

    @MainActor
    private func waitForSkippedRefresh(_ item: ManagedItem) async throws -> CommandRunnerSnapshot {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            let snapshot = await item.runnerSnapshot()
            if snapshot.skippedRefreshes > 0 {
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 5,
            userInfo: [NSLocalizedDescriptionKey: "manual refresh was not coalesced while active"]
        )
    }

    @MainActor
    private func waitForMenuRowRunning(_ item: ManagedItem, at index: Int) async throws {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            if await item.menuRowSnapshot(at: index)?.isRunning == true {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 10,
            userInfo: [NSLocalizedDescriptionKey: "menu row command did not become active"]
        )
    }

    @MainActor
    private func waitForMenuRowSkipped(_ item: ManagedItem, at index: Int) async throws -> CommandRunnerSnapshot {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            if let snapshot = await item.menuRowSnapshot(at: index), snapshot.skippedRefreshes > 0 {
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 11,
            userInfo: [NSLocalizedDescriptionKey: "repeated menu row command was not coalesced while active"]
        )
    }

    @MainActor
    private func waitForMenuRowExecution(_ item: ManagedItem, at index: Int) async throws -> CommandRunnerSnapshot {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            if let snapshot = await item.menuRowSnapshot(at: index), snapshot.lastExecution != nil {
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 12,
            userInfo: [NSLocalizedDescriptionKey: "menu row command did not finish"]
        )
    }

    @MainActor
    private func waitForIdle(_ item: ManagedItem) async throws {
        let deadline = Date().addingTimeInterval(pollTimeout)
        while Date() < deadline {
            if !(await item.runnerSnapshot().isRunning) {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "RecoveryLifecycleTests",
            code: 6,
            userInfo: [NSLocalizedDescriptionKey: "manual refresh did not settle"]
        )
    }

    @MainActor
    func testExampleConfigCreationReportsFileFailure() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-6-directory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let configURL = blocker.appendingPathComponent("pinchos.toml")
        let controller = StatusItemController(configPath: configURL.path, onReload: {})
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try controller.writeExampleConfig())
    }

    func testMissingConfigWatcherNotifiesWhenFileAppears() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-6-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        let callback = expectation(description: "config watcher callback")
        let watcher = ConfigWatcher(path: configURL.path) {
            callback.fulfill()
        }
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        try await Task.sleep(for: .milliseconds(150))
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        [item.clock]
        run = "echo clock"
        """.write(to: configURL, atomically: true, encoding: .utf8)

        await fulfillment(of: [callback], timeout: 3)
        let loaded = try ConfigParser.parse(String(contentsOf: configURL, encoding: .utf8))
        XCTAssertEqual(loaded.items.map(\.name), ["clock"])
    }

    func testRapidConfigWritesAreCoalescedIntoOneReloadNotification() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-7-debounce-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "initial".write(to: configURL, atomically: true, encoding: .utf8)

        let counter = CallbackCounter()
        let initialCallback = expectation(description: "initial config watcher callback")
        initialCallback.assertForOverFulfill = false
        let watcher = ConfigWatcher(path: configURL.path) {
            if counter.increment() == 1 {
                initialCallback.fulfill()
            }
        }
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        await fulfillment(of: [initialCallback], timeout: 3)
        try await Task.sleep(for: .milliseconds(150))
        let settledCallbackCount = counter.value

        try "first".write(to: configURL, atomically: false, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(40))
        try "second".write(to: configURL, atomically: false, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(counter.value - settledCallbackCount, 1)
    }

    func testMissingConfigWatcherDoesNotRetryPeriodicallyWhileFilesystemIsUnchanged() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-51-idle-\(UUID().uuidString)", isDirectory: true)
        // Create a private empty ancestor so the watcher attaches here instead of
        // the shared system temp directory (which receives unrelated write events
        // from other tests and would force spurious reattach).
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        let attempts = CallbackCounter()
        let watcher = ConfigWatcher(
            path: configURL.path,
            onChange: {},
            onAttachAttempt: { _ = attempts.increment() }
        )
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        try await Task.sleep(for: .milliseconds(200))
        let attemptsAfterInitialAttach = attempts.value
        XCTAssertEqual(attemptsAfterInitialAttach, 1, "start() should attach exactly once for a missing config")

        // The old implementation retried every 500ms; wait several multiples of
        // that and confirm the attempt count is still flat with nothing on disk
        // having changed.
        try await Task.sleep(for: .milliseconds(1_600))
        XCTAssertEqual(
            attempts.value,
            attemptsAfterInitialAttach,
            "watcher must not re-open while the filesystem is unchanged"
        )
    }

    func testDeeplyMissingAncestorChainStillNotifiesOnceFullyCreated() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-51-deep-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("a/b/c/pinchos.toml")
        let callback = expectation(description: "deep ancestor config watcher callback")
        let watcher = ConfigWatcher(path: configURL.path) {
            callback.fulfill()
        }
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        try await Task.sleep(for: .milliseconds(150))
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "value = 1".write(to: configURL, atomically: true, encoding: .utf8)

        await fulfillment(of: [callback], timeout: 3)
    }

    func testAtomicReplaceTriggersCallbackAndLeavesReplacementWatched() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-51-atomic-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "initial".write(to: configURL, atomically: true, encoding: .utf8)

        let counter = CallbackCounter()
        let initialCallback = expectation(description: "initial callback")
        initialCallback.assertForOverFulfill = false
        let watcher = ConfigWatcher(path: configURL.path) {
            if counter.increment() == 1 {
                initialCallback.fulfill()
            }
        }
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        await fulfillment(of: [initialCallback], timeout: 3)
        try await Task.sleep(for: .milliseconds(150))
        let afterInitial = counter.value

        // Simulate the temp-file + rename atomic-save pattern common editors use.
        try "replaced".write(to: configURL, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, counter.value == afterInitial {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(counter.value, afterInitial, "atomic replace should trigger a reload callback")

        // The replacement file must still be the one being watched: another
        // write after the replace should also trigger a callback.
        let afterReplace = counter.value
        try await Task.sleep(for: .milliseconds(150))
        try "written-after-replace".write(to: configURL, atomically: false, encoding: .utf8)

        let secondDeadline = Date().addingTimeInterval(3)
        while Date() < secondDeadline, counter.value == afterReplace {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(counter.value, afterReplace, "writes to the replacement file should still be watched")
    }

    func testDeleteThenRecreateNotifiesWithoutPeriodicRetryInBetween() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-51-delete-recreate-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "initial".write(to: configURL, atomically: true, encoding: .utf8)

        let counter = CallbackCounter()
        let attempts = CallbackCounter()
        let initialCallback = expectation(description: "initial callback")
        initialCallback.assertForOverFulfill = false
        let watcher = ConfigWatcher(
            path: configURL.path,
            onChange: {
                if counter.increment() == 1 {
                    initialCallback.fulfill()
                }
            },
            onAttachAttempt: { _ = attempts.increment() }
        )
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        await fulfillment(of: [initialCallback], timeout: 3)
        try await Task.sleep(for: .milliseconds(150))

        try FileManager.default.removeItem(at: configURL)
        // Give the delete event time to be delivered and settle onto the parent
        // directory watch, then confirm the watcher stays idle while the file
        // remains absent, rather than retrying on a timer.
        try await Task.sleep(for: .milliseconds(200))
        let attemptsWhileMissing = attempts.value
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(
            attempts.value,
            attemptsWhileMissing,
            "watcher must not poll while the config stays deleted"
        )

        let afterDelete = counter.value
        try "recreated".write(to: configURL, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, counter.value == afterDelete {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(counter.value, afterDelete, "recreating the config should trigger a reload callback")
    }

    func testRenamingParentDirectoryAwayAndRecreatingIsHandled() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-51-rename-parent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configDir = root.appendingPathComponent("pinchos")
        let configURL = configDir.appendingPathComponent("pinchos.toml")
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try "initial".write(to: configURL, atomically: true, encoding: .utf8)

        let counter = CallbackCounter()
        let initialCallback = expectation(description: "initial callback")
        initialCallback.assertForOverFulfill = false
        let watcher = ConfigWatcher(path: configURL.path) {
            if counter.increment() == 1 {
                initialCallback.fulfill()
            }
        }
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        await fulfillment(of: [initialCallback], timeout: 3)
        try await Task.sleep(for: .milliseconds(150))
        let afterInitial = counter.value

        let renamedDir = root.appendingPathComponent("pinchos-moved")
        try FileManager.default.moveItem(at: configDir, to: renamedDir)
        try await Task.sleep(for: .milliseconds(300))

        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try "recreated-after-parent-rename".write(to: configURL, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, counter.value == afterInitial {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(counter.value, afterInitial, "recreating the renamed-away parent directory should be picked up")
    }

    func testStartCalledTwiceDoesNotDuplicateNotifications() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-51-double-start-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        let counter = CallbackCounter()
        let watcher = ConfigWatcher(path: configURL.path) {
            _ = counter.increment()
        }
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        watcher.start()
        try await Task.sleep(for: .milliseconds(150))

        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "value = 1".write(to: configURL, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, counter.value == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(counter.value, 1, "double start() must not register duplicate sources")
    }

    func testStopPreventsAlreadyScheduledDebounceCallback() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-51-stop-debounce-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "initial".write(to: configURL, atomically: true, encoding: .utf8)

        let counter = CallbackCounter()
        let initialCallback = expectation(description: "initial callback")
        initialCallback.assertForOverFulfill = false
        let watcher = ConfigWatcher(path: configURL.path) {
            if counter.increment() == 1 {
                initialCallback.fulfill()
            }
        }

        watcher.start()
        await fulfillment(of: [initialCallback], timeout: 3)
        try await Task.sleep(for: .milliseconds(150))
        let afterInitial = counter.value

        // Trigger the ~0.25s debounce, then stop before it can fire.
        try "changed".write(to: configURL, atomically: false, encoding: .utf8)
        watcher.stop()

        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(counter.value, afterInitial, "stop() must cancel already-scheduled debounce callbacks")

        try? FileManager.default.removeItem(at: root)
    }

    func testUnrelatedChurnInWatchedAncestorDoesNotReattach() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-watcher-ancestor-churn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        let attempts = CallbackCounter()
        let changes = CallbackCounter()
        let watcher = ConfigWatcher(
            path: configURL.path,
            onChange: { _ = changes.increment() },
            onAttachAttempt: { _ = attempts.increment() }
        )
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(attempts.value, 1)

        for index in 0..<5 {
            let sibling = root.appendingPathComponent("unrelated-\(index).txt")
            try "noise".write(to: sibling, atomically: false, encoding: .utf8)
            try FileManager.default.removeItem(at: sibling)
        }
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertEqual(attempts.value, 1, "sibling churn that leaves the deepest ancestor unchanged must not reattach")
        XCTAssertEqual(changes.value, 0)
    }

    func testStopWhileWatchingAncestorIgnoresLaterFileCreation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-watcher-stop-ancestor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configURL = root.appendingPathComponent("pinchos.toml")
        let attempts = CallbackCounter()
        let changes = CallbackCounter()
        let watcher = ConfigWatcher(
            path: configURL.path,
            onChange: { _ = changes.increment() },
            onAttachAttempt: { _ = attempts.increment() }
        )
        defer { try? FileManager.default.removeItem(at: root) }

        watcher.start()
        try await Task.sleep(for: .milliseconds(150))
        watcher.stop()
        try await Task.sleep(for: .milliseconds(50))

        try "value = 1".write(to: configURL, atomically: true, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(attempts.value, 1, "a stopped watcher must not reattach on ancestor events")
        XCTAssertEqual(changes.value, 0, "a stopped watcher must not report a change")
    }

    func testStopWhileBackingOffCancelsRetry() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-watcher-stop-backoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configURL = root.appendingPathComponent("pinchos.toml")
        try "value = 1".write(to: configURL, atomically: false, encoding: .utf8)
        // The file exists but cannot be opened, so every attach falls into backoff.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: configURL.path)
        let attempts = CallbackCounter()
        let changes = CallbackCounter()
        let watcher = ConfigWatcher(
            path: configURL.path,
            onChange: { _ = changes.increment() },
            backoffDelay: 0.05,
            onAttachAttempt: { _ = attempts.increment() }
        )
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: configURL.path)
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, attempts.value < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(attempts.value, 3, "an unopenable file should retry after each backoff delay")

        watcher.stop()
        try await Task.sleep(for: .milliseconds(50))
        let attemptsAfterStop = attempts.value
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: configURL.path)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(attempts.value, attemptsAfterStop, "stop() must cancel the pending backoff retry")
        XCTAssertEqual(changes.value, 0)
    }

    func testBackoffRetryAttachesOnceFileBecomesOpenable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-watcher-backoff-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configURL = root.appendingPathComponent("pinchos.toml")
        try "value = 1".write(to: configURL, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: configURL.path)
        let attempts = CallbackCounter()
        let callback = expectation(description: "change after backoff retry")
        let watcher = ConfigWatcher(
            path: configURL.path,
            onChange: { callback.fulfill() },
            backoffDelay: 0.05,
            onAttachAttempt: { _ = attempts.increment() }
        )
        defer {
            watcher.stop()
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: configURL.path)
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, attempts.value < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: configURL.path)

        await fulfillment(of: [callback], timeout: 3)
        let attemptsAfterAttach = attempts.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(attempts.value, attemptsAfterAttach, "a successful attach must end the backoff retries")
    }

    func testStartAfterStopAttachesAgain() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-watcher-restart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configURL = root.appendingPathComponent("pinchos.toml")
        try "initial".write(to: configURL, atomically: true, encoding: .utf8)
        let attempts = CallbackCounter()
        let changes = CallbackCounter()
        let watcher = ConfigWatcher(
            path: configURL.path,
            onChange: { _ = changes.increment() },
            onAttachAttempt: { _ = attempts.increment() }
        )
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: root)
        }

        watcher.start()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(changes.value, 1, "attaching to an existing file reports one change")
        watcher.stop()
        watcher.start()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(attempts.value, 2, "start() after stop() must attach again")
        XCTAssertEqual(changes.value, 2, "the new attachment reports its own change")

        try "edited".write(to: configURL, atomically: false, encoding: .utf8)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, changes.value == 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(changes.value, 3, "the restarted watcher must report a later write exactly once")
    }

    func testRepeatedStartStopDeleteRecreateKeepsDescriptorCountStable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-issue-51-descriptor-stress-\(UUID().uuidString)", isDirectory: true)
        let configURL = root.appendingPathComponent("pinchos/pinchos.toml")
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        func openDescriptorCount() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
        }

        try await Task.sleep(for: .milliseconds(30))
        let baseline = openDescriptorCount()
        XCTAssertGreaterThanOrEqual(baseline, 0)

        for iteration in 0..<8 {
            let counter = CallbackCounter()
            let callback = expectation(description: "cycle \(iteration) callback")
            let watcher = ConfigWatcher(path: configURL.path) {
                _ = counter.increment()
                callback.fulfill()
            }
            watcher.start()
            try "cycle-\(iteration)".write(to: configURL, atomically: true, encoding: .utf8)
            await fulfillment(of: [callback], timeout: 3)
            watcher.stop()
            try? FileManager.default.removeItem(at: configURL)
            try await Task.sleep(for: .milliseconds(30))
        }

        try? FileManager.default.removeItem(at: root)
        try await Task.sleep(for: .milliseconds(50))
        let settled = openDescriptorCount()
        XCTAssertLessThanOrEqual(
            settled,
            baseline + 2,
            "repeated start/stop/delete/recreate cycles must not leak descriptors"
        )
    }
}

private actor CancellationRoleTracker {
    private let expectedRoleCount: Int
    private(set) var startedRoles: Set<String> = []
    private(set) var prematureSettles: [String] = []

    init(expectedRoleCount: Int) {
        self.expectedRoleCount = expectedRoleCount
    }

    func recordStart(_ role: String) -> Bool {
        startedRoles.insert(role)
        return startedRoles.count == expectedRoleCount
    }

    func recordSettle(_ role: String) {
        if startedRoles.count < expectedRoleCount {
            prematureSettles.append(role)
        }
    }
}

@MainActor
private final class RecoveryStatusItemHost: StatusItemHost {
    private(set) var live: [NSStatusItem] = []

    func makeStatusItem(placement: StatusItemPlacement?) -> NSStatusItem? {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        live.append(item)
        return item
    }

    func removeStatusItem(_ statusItem: NSStatusItem) {
        live.removeAll { $0 === statusItem }
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    func present(menu: NSMenu, on statusItem: NSStatusItem) {}
}

/// What the menu bar shows for configuration recovery, read through the
/// controller's real entry points: the warning status item and the recovery
/// row of the collapsed menu.
@MainActor
final class RecoveryPresentationTests: XCTestCase {
    private struct Shown: Equatable {
        var warningTitle: String
        var menuTitles: [String]
    }

    private let missingActions = ["Create Example Config", "Open Config", "Open Config Directory", "Reload", "Quit"]
    private let existingActions = ["Open Config", "Open Config Directory", "Reload", "Quit"]
    private let warningTitle = "pinchos \u{26A0}\u{FE0E}"

    private func makeController(configPath: String? = nil) -> (StatusItemController, RecoveryStatusItemHost) {
        let host = RecoveryStatusItemHost()
        let controller = StatusItemController(
            configPath: configPath ?? "/tmp/pinchos-recovery-\(UUID().uuidString)/pinchos.toml",
            onReload: {},
            statusItemHost: host
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }
        return (controller, host)
    }

    /// Returns nil when no recovery UI is visible.
    private func shown(_ controller: StatusItemController, _ host: RecoveryStatusItemHost) async throws -> Shown? {
        let collapsed = await controller.makeCollapsedMenu()
        guard let row = collapsed.items.first(where: { $0.title.hasPrefix("pinchos") }) else {
            XCTAssertTrue(host.live.isEmpty, "warning item outlived the recovery row")
            return nil
        }
        let warning = try XCTUnwrap(host.live.first, "recovery row without a warning item")
        let warningTitle = try XCTUnwrap(warning.button?.title)
        XCTAssertEqual(row.title, warningTitle)
        let submenu = try XCTUnwrap(row.submenu)
        return Shown(
            warningTitle: warningTitle,
            menuTitles: submenu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        )
    }

    private func configWithItems() -> PinchosConfig {
        PinchosConfig(items: [ItemConfig(name: "clock", run: "echo clock", interval: .manual)])
    }

    func testEmptyConfigShowsRecoveryWithoutCreateAction() async throws {
        let (controller, host) = makeController()
        await controller.apply(config: PinchosConfig(items: []))

        let shown = try await shown(controller, host)
        XCTAssertEqual(shown, Shown(warningTitle: "pinchos", menuTitles: existingActions))
    }

    func testMissingConfigShowsRecoveryWithCreateAction() async throws {
        let (controller, host) = makeController()
        await controller.showMissingConfig()

        let shown = try await shown(controller, host)
        XCTAssertEqual(shown, Shown(warningTitle: "pinchos", menuTitles: missingActions))
    }

    func testParseErrorShowsMessageAndWarningTitle() async throws {
        let (controller, host) = makeController()
        await controller.showParseError("item.alpha: unknown key")

        let shown = try await shown(controller, host)
        XCTAssertEqual(shown, Shown(
            warningTitle: warningTitle,
            menuTitles: ["item.alpha: unknown key", "---"] + existingActions
        ))
    }

    func testFailedRecoveryActionWhileConfigIsMissingKeepsMissingConfigActions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-recovery-blocked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocker = root.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let (controller, host) = makeController(
            configPath: blocker.appendingPathComponent("pinchos.toml").path
        )
        await controller.showMissingConfig()

        let collapsed = await controller.makeCollapsedMenu()
        let row = try XCTUnwrap(collapsed.items.first(where: { $0.title.hasPrefix("pinchos") }))
        let create = try XCTUnwrap(row.submenu?.items.first(where: { $0.title == "Create Example Config" }))
        XCTAssertTrue(NSApplication.shared.sendAction(create.action!, to: create.target, from: create))

        let afterFailure = try await shown(controller, host)
        let shown = try XCTUnwrap(afterFailure)
        XCTAssertEqual(shown.warningTitle, warningTitle)
        XCTAssertEqual(shown.menuTitles.count, missingActions.count + 2)
        XCTAssertFalse(shown.menuTitles[0].isEmpty)
        XCTAssertEqual(shown.menuTitles[1], "---")
        XCTAssertEqual(Array(shown.menuTitles.dropFirst(2)), missingActions)
    }

    func testConfigWithItemsHidesRecoveryFromEveryVisibleCase() async throws {
        let entries: [(String, (StatusItemController) async -> Void)] = [
            ("empty config", { await $0.apply(config: PinchosConfig(items: [])) }),
            ("missing config", { await $0.showMissingConfig() }),
            ("parse error", { await $0.showParseError("broken") }),
        ]
        for (name, enter) in entries {
            let (controller, host) = makeController()
            await enter(controller)
            let visible = try await shown(controller, host)
            XCTAssertNotNil(visible, name)

            await controller.apply(config: configWithItems())
            let hidden = try await shown(controller, host)
            XCTAssertNil(hidden, name)
        }
    }

    func testParseErrorReplacesMissingConfig() async throws {
        let (controller, host) = makeController()
        await controller.showMissingConfig()
        await controller.showParseError("broken")

        let shown = try await shown(controller, host)
        XCTAssertEqual(shown, Shown(
            warningTitle: warningTitle,
            menuTitles: ["broken", "---"] + existingActions
        ))
    }

    func testParseErrorWarningUsesSpokenLabelInsteadOfGlyph() async throws {
        let (controller, host) = makeController()
        await controller.showParseError("item.alpha: unknown key")

        let warning = try XCTUnwrap(host.live.first?.button)
        XCTAssertEqual(warning.title, warningTitle)
        XCTAssertEqual(warning.accessibilityLabel(), "pinchos, configuration error")
        XCTAssertFalse(warning.accessibilityLabel()?.contains("\u{26A0}") == true)

        let collapsed = await controller.makeCollapsedMenu()
        let row = try XCTUnwrap(collapsed.items.first(where: { $0.title.hasPrefix("pinchos") }))
        XCTAssertEqual(row.accessibilityLabel(), "pinchos, configuration error")

        let errorRow = try XCTUnwrap(row.submenu?.items.first)
        XCTAssertEqual(errorRow.title, "item.alpha: unknown key")
        XCTAssertFalse(errorRow.isEnabled)
        XCTAssertNil(errorRow.action)
        for title in existingActions {
            let action = try XCTUnwrap(row.submenu?.items.first(where: { $0.title == title }))
            XCTAssertTrue(action.isEnabled, title)
            XCTAssertNotNil(action.action, title)
            XCTAssertTrue(action.target === controller, title)
        }
    }

    func testMissingConfigWarningSpokenLabel() async throws {
        let (controller, host) = makeController()
        await controller.showMissingConfig()

        XCTAssertEqual(host.live.first?.button?.accessibilityLabel(), "pinchos, no configuration found")
        let collapsed = await controller.makeCollapsedMenu()
        let row = try XCTUnwrap(collapsed.items.first(where: { $0.title.hasPrefix("pinchos") }))
        XCTAssertEqual(row.accessibilityLabel(), "pinchos, no configuration found")
        XCTAssertEqual(row.title, "pinchos")
    }

    func testEmptyConfigWarningSpokenLabel() async throws {
        let (controller, host) = makeController()
        await controller.apply(config: PinchosConfig(items: []))

        XCTAssertEqual(host.live.first?.button?.accessibilityLabel(), "pinchos, no items configured")
        let collapsed = await controller.makeCollapsedMenu()
        let row = try XCTUnwrap(collapsed.items.first(where: { $0.title.hasPrefix("pinchos") }))
        XCTAssertEqual(row.accessibilityLabel(), "pinchos, no items configured")
    }
}
