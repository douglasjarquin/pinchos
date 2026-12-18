import AppKit
import Darwin
import Dispatch
import XCTest
@testable import PinchosCore
@testable import pinchos

@MainActor
final class HeadlessManagedItemFactory: ManagedItemFactory {
    private let scheduler: CommandScheduler
    let sourceRegistry: CommandSourceRegistry
    private(set) var created: [ManagedItem] = []

    func forgetCreated() {
        created.removeAll()
    }

    func forget(_ item: ManagedItem?) {
        created.removeAll { $0 === item }
    }

    init(
        scheduler: CommandScheduler,
        sourceRegistry: CommandSourceRegistry = CommandSourceRegistry()
    ) {
        self.scheduler = scheduler
        self.sourceRegistry = sourceRegistry
    }

    func make(
        config: ItemConfig,
        menuDelegate: StatusItemMenuDelegate,
        initiallyVisible: Bool,
        placement: StatusItemPlacement
    ) -> any ManagedItemLifecycle {
        let item = ManagedItem(
            config: config,
            menuDelegate: menuDelegate,
            initiallyVisible: initiallyVisible,
            scheduler: scheduler,
            sourceRegistry: sourceRegistry,
            statusItemFactory: { _ in nil }
        )
        created.append(item)
        return item
    }
}

@MainActor
extension HeadlessManagedItemFactory: StatusItemMenuDelegate {
    func showLifecycleMenu(for statusItem: NSStatusItem) {}
}

private final class FIFOWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var firedStorage = false

    var fired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return firedStorage
    }

    func markFired() {
        lock.lock()
        firedStorage = true
        lock.unlock()
    }

    nonisolated static func release(_ url: URL) {
        let fd = Darwin.open(url.path, O_WRONLY | O_NONBLOCK)
        guard fd >= 0 else { return }
        var byte: UInt8 = 0x78
        _ = Darwin.write(fd, &byte, 1)
        Darwin.close(fd)
    }
}

private actor FairRunRecorder {
    private var startOrder: [Int] = []
    private var activeIndexes: Set<Int> = []
    private var maxActiveCount = 0
    private var releasedIndexes: Set<Int> = []
    private var releaseContinuations: [Int: [CheckedContinuation<Void, Never>]] = [:]

    func start(_ index: Int) {
        startOrder.append(index)
        activeIndexes.insert(index)
        maxActiveCount = max(maxActiveCount, activeIndexes.count)
    }

    func waitForRelease(_ index: Int) async {
        guard !releasedIndexes.contains(index) else { return }
        await withCheckedContinuation { continuation in
            releaseContinuations[index, default: []].append(continuation)
        }
    }

    func finish(_ index: Int) {
        activeIndexes.remove(index)
    }

    func release(_ index: Int) {
        releasedIndexes.insert(index)
        let continuations = releaseContinuations.removeValue(forKey: index) ?? []
        for continuation in continuations {
            continuation.resume()
        }
    }

    func isActive(_ index: Int) -> Bool {
        activeIndexes.contains(index)
    }

    func order() -> [Int] {
        startOrder
    }

    func maxActive() -> Int {
        maxActiveCount
    }
}

private actor FairCommandRunner: CommandSourceRunner {
    private let index: Int
    private let recorder: FairRunRecorder
    private var lastExecution: CommandExecution?

    init(index: Int, recorder: FairRunRecorder) {
        self.index = index
        self.recorder = recorder
    }

    func runIfIdle() async -> CommandRunOutcome {
        await recorder.start(index)
        await recorder.waitForRelease(index)
        let output = "ok-\(index)\n"
        let execution = CommandExecution(
            terminalReason: .exited(code: 0),
            stdout: output,
            stderr: "",
            stdoutBytesRead: output.utf8.count,
            stderrBytesRead: 0,
            stdoutTruncated: false,
            stderrTruncated: false,
            duration: 0
        )
        lastExecution = execution
        await recorder.finish(index)
        return .completed(execution)
    }

    func awaitSettledExecution() async -> CommandExecution? {
        lastExecution
    }

    func cancelActive() async {
        await recorder.release(index)
    }

    func snapshot() async -> CommandRunnerSnapshot {
        let running = await recorder.isActive(index)
        return CommandRunnerSnapshot(isRunning: running, lastExecution: lastExecution, skippedRefreshes: 0)
    }
}

private final class TestPerfClock: @unchecked Sendable {
    var date: Date

    init(_ date: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.date = date
    }

    func now() -> Date { date }
}

// Deterministic architectural invariants for issue #55/#49: these run in
// ordinary hosted CI (no wall-clock/RSS budgets here, see
// docs/performance.md) and prove that the number of live scheduler timer
// registrations tracks the configured item count exactly -- it must never
// grow unboundedly across reconfiguration, reordering, or removal, and
// manual-interval items must never register one at all (guarding the
// P0/P1 "no runaway timer/poll loop" budget). Before issue #49 this asserted
// against a per-item `DispatchSourceTimer` ledger; it now asserts against
// the single application-scoped `CommandScheduler`'s `registeredTimers`
// diagnostic, injected into the controller so the real
// `startTimer`/`prepareUpdate`/`prepareRemoval` code path is exercised.
@MainActor
final class PerformanceInvariantTests: XCTestCase {
    private func scheduledItem(_ name: String, run: String? = nil, interval: TimeInterval = 60) -> ItemConfig {
        ItemConfig(name: name, run: run ?? "printf ok", interval: .scheduled(interval))
    }

    private func manualItem(_ name: String) -> ItemConfig {
        ItemConfig(name: name, run: "printf ok", interval: .manual)
    }

    private func makeController(
        _ path: String,
        scheduler: CommandScheduler,
        factory: HeadlessManagedItemFactory? = nil
    ) -> StatusItemController {
        StatusItemController(
            configPath: path,
            onReload: {},
            itemFactory: factory ?? HeadlessManagedItemFactory(scheduler: scheduler),
            scheduler: scheduler
        )
    }

    /// Timer (de)registration on the scheduler actor completes asynchronously
    /// relative to the synchronous `startTimer`/`cancelRefreshTimer` call
    /// sites, so tests give it a short, fixed window to settle before
    /// asserting the live count.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(200))
    }

    func testTimerSourceCountTracksScheduledItemsAcrossReconfigurationWithoutLeaking() async throws {
        let scheduler = CommandScheduler()
        let controller = makeController("/tmp/pinchos-perf-timer-test.toml", scheduler: scheduler)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [
            scheduledItem("alpha"), scheduledItem("beta"), scheduledItem("gamma")
        ]))
        try await settle()
        var registered = await scheduler.diagnostics().registeredTimers
        XCTAssertEqual(registered, 3, "three scheduled items must hold exactly three live timer registrations")

        await controller.apply(config: PinchosConfig(items: [
            scheduledItem("alpha"), scheduledItem("beta", run: "printf changed"), scheduledItem("gamma")
        ]))
        try await settle()
        registered = await scheduler.diagnostics().registeredTimers
        XCTAssertEqual(registered, 3, "reconfiguring one item's runner must replace its timer, not add a second live one")

        await controller.apply(config: PinchosConfig(items: [
            scheduledItem("alpha"), scheduledItem("gamma")
        ]))
        try await settle()
        registered = await scheduler.diagnostics().registeredTimers
        XCTAssertEqual(registered, 2, "removing an item must cancel its timer registration, not just stop scheduling it")

        await controller.apply(config: PinchosConfig(items: [
            scheduledItem("alpha"), scheduledItem("gamma"), scheduledItem("delta"), scheduledItem("epsilon")
        ]))
        try await settle()
        registered = await scheduler.diagnostics().registeredTimers
        XCTAssertEqual(
            registered, 4,
            "four scheduled items must hold exactly four live timer registrations -- never an accumulation of every timer ever created"
        )
    }

    func testManualIntervalItemsNeverAllocateATimerSource() async throws {
        let scheduler = CommandScheduler()
        let controller = makeController("/tmp/pinchos-perf-timer-test-manual.toml", scheduler: scheduler)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [
            manualItem("alpha"), manualItem("beta"), scheduledItem("gamma")
        ]))
        try await settle()

        let registered = await scheduler.diagnostics().registeredTimers
        XCTAssertEqual(registered, 1, "only the one scheduled item should hold a timer registration")
    }

    func testShutdownCancelsEveryLiveTimerSource() async throws {
        let scheduler = CommandScheduler()
        let controller = makeController("/tmp/pinchos-perf-timer-test-shutdown.toml", scheduler: scheduler)

        await controller.apply(config: PinchosConfig(items: [
            scheduledItem("alpha"), scheduledItem("beta"), scheduledItem("gamma")
        ]))
        try await settle()
        var registered = await scheduler.diagnostics().registeredTimers
        XCTAssertEqual(registered, 3)

        await controller.shutdown()
        try await settle()
        registered = await scheduler.diagnostics().registeredTimers
        XCTAssertEqual(registered, 0, "shutdown must cancel every remaining timer registration, leaving none live")
    }

    // MARK: - Issue #129: request counts, non-blocking menus, lifecycle bounds

    func testDuplicateSourcesAcrossItemsShareOneInvocation() async throws {
        let root = try scratchRoot()
        let log = root.appendingPathComponent("shared.log")
        let command = counting(log, output: "shared")
        let scheduler = CommandScheduler(maxActiveSessions: 2)
        let factory = HeadlessManagedItemFactory(scheduler: scheduler)
        let controller = makeController(
            "/tmp/pinchos-129-reuse.toml",
            scheduler: scheduler,
            factory: factory
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        await controller.apply(config: PinchosConfig(items: [
            ItemConfig(
                name: "alpha",
                run: command,
                interval: .manual,
                menu: [MenuRowConfig(label: "Same", run: command, cache: 60)]
            ),
            ItemConfig(name: "beta", run: command, interval: .manual)
        ]))

        let updated = await waitUntil {
            guard let alpha = self.item(named: "alpha", in: factory),
                  let beta = self.item(named: "beta", in: factory)
            else { return false }
            let alphaSnap = await alpha.runtimeSnapshot()
            let betaSnap = await beta.runtimeSnapshot()
            return alphaSnap.fullOutput == "shared"
                && betaSnap.fullOutput == "shared"
                && alpha.menuRowValue(at: 0) == "shared"
        }
        XCTAssertTrue(updated)
        XCTAssertEqual(lineCount(log), 1, "duplicate primary/menu/item consumers multiplied executions")
        XCTAssertEqual(factory.sourceRegistry.sourceCount, 1)
    }

    func testFreshMenuOpenDoesNotRefreshAndConstructionNeverWaits() async throws {
        let root = try scratchRoot()
        let cachedLog = root.appendingPathComponent("cached.log")
        let manualLog = root.appendingPathComponent("manual.log")
        let scheduler = CommandScheduler()
        let clock = TestPerfClock()
        let factory = HeadlessManagedItemFactory(scheduler: scheduler)
        let item = ManagedItem(
            config: ItemConfig(
                name: "item",
                run: "printf primary",
                interval: .manual,
                menu: [
                    MenuRowConfig(label: "Cached", run: counting(cachedLog, output: "cached"), cache: 60),
                    MenuRowConfig(label: "Manual", run: counting(manualLog, output: "manual"))
                ]
            ),
            menuDelegate: factory,
            initiallyVisible: false,
            scheduler: scheduler,
            sourceRegistry: factory.sourceRegistry,
            now: { clock.now() },
            statusItemFactory: { _ in nil }
        )
        addTeardownBlock { @MainActor in await item.tearDown() }

        _ = item.menuRowValue(at: 0)
        _ = item.menuRowValue(at: 1)
        var ready = await waitUntil { item.menuRowValue(at: 0) == "cached" && item.menuRowValue(at: 1) == "manual" }
        XCTAssertTrue(ready)
        ready = await waitUntil { item.menuRowRefreshTaskCountForTesting == 0 }
        XCTAssertTrue(ready)
        XCTAssertEqual(lineCount(cachedLog), 1)
        XCTAssertEqual(lineCount(manualLog), 1)

        for _ in 0..<8 {
            _ = item.menuRowValue(at: 0)
            _ = item.menuRowValue(at: 1)
        }
        XCTAssertEqual(lineCount(cachedLog), 1, "fresh cached row refreshed on menu open")
        XCTAssertEqual(lineCount(manualLog), 1, "fresh manual row refreshed on menu open")
        XCTAssertEqual(item.menuRowRefreshTaskCountForTesting, 0)

        let controller = makeController(
            "/tmp/pinchos-129-nwait.toml",
            scheduler: scheduler,
            factory: factory
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }
        let primaryFifo = root.appendingPathComponent("primary.fifo")
        let rowFifo = root.appendingPathComponent("row.fifo")
        let primaryStarted = root.appendingPathComponent("primary.started")
        let rowStarted = root.appendingPathComponent("row.started")
        try makeFIFO(primaryFifo)
        try makeFIFO(rowFifo)
        addTeardownBlock {
            FIFOWatchdog.release(primaryFifo)
            FIFOWatchdog.release(rowFifo)
        }
        await controller.apply(config: PinchosConfig(items: [
            ItemConfig(
                name: "slow",
                run: blockOnFIFO(primaryFifo, started: primaryStarted, output: "late"),
                interval: .manual,
                menu: [MenuRowConfig(
                    label: "Slow",
                    run: blockOnFIFO(rowFifo, started: rowStarted, output: "slow-row")
                )]
            )
        ]))
        let slow = try XCTUnwrap(self.item(named: "slow", in: factory))
        let startedPrimary = await waitUntil { FileManager.default.fileExists(atPath: primaryStarted.path) }
        XCTAssertTrue(startedPrimary, "primary command never blocked on the fifo")
        let watchdog = FIFOWatchdog()
        let watchdogWork = DispatchWorkItem {
            watchdog.markFired()
            FIFOWatchdog.release(primaryFifo)
            FIFOWatchdog.release(rowFifo)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdogWork)
        addTeardownBlock { watchdogWork.cancel() }
        let compact = await controller.makeLifecycleMenu(forManagedItem: slow, revealsDiagnostics: false)
        let collapsed = await controller.makeCollapsedMenu(revealsDiagnostics: false)
        let diagnostics = await controller.makeLifecycleMenu(forManagedItem: slow, revealsDiagnostics: true)
        watchdogWork.cancel()
        XCTAssertFalse(
            watchdog.fired,
            "menu construction did not return within 5s; the watchdog released the fifos"
        )
        XCTAssertFalse(compact.items.isEmpty)
        XCTAssertFalse(collapsed.items.isEmpty)
        XCTAssertFalse(diagnostics.items.isEmpty)
        XCTAssertEqual(slow.menuRowValue(at: 0), nil, "menu construction waited on the blocked row command")
        XCTAssertEqual(slow.menuRowRefreshTaskCountForTesting, 1)
    }

    func testBoundedRetriesAndManualRowRecoveryUseExactInvocationCounts() async throws {
        let root = try scratchRoot()
        let staleLog = root.appendingPathComponent("stale.log")
        let manualLog = root.appendingPathComponent("manual.log")
        let clock = TestPerfClock()
        let scheduler = CommandScheduler()
        let item = ManagedItem(
            config: ItemConfig(
                name: "item",
                run: "printf primary",
                interval: .manual,
                menu: [
                    MenuRowConfig(
                        label: "Cached",
                        run: failAfterFirstSuccess(log: staleLog, output: "good"),
                        cache: 60
                    ),
                    MenuRowConfig(
                        label: "Manual",
                        run: failAfterFirstSuccess(log: manualLog, output: "manual")
                    )
                ]
            ),
            menuDelegate: HeadlessManagedItemFactory(scheduler: scheduler),
            initiallyVisible: false,
            scheduler: scheduler,
            now: { clock.now() },
            statusItemFactory: { _ in nil }
        )
        addTeardownBlock { @MainActor in await item.tearDown() }

        _ = item.menuRowValue(at: 0)
        _ = item.menuRowValue(at: 1)
        var ready = await waitUntil {
            item.menuRowValue(at: 0) == "good" && item.menuRowValue(at: 1) == "manual"
        }
        XCTAssertTrue(ready)
        ready = await waitUntil { item.menuRowRefreshTaskCountForTesting == 0 }
        XCTAssertTrue(ready)
        XCTAssertEqual(lineCount(staleLog), 1)
        XCTAssertEqual(lineCount(manualLog), 1)

        clock.date = clock.date.addingTimeInterval(61)
        _ = item.menuRowValue(at: 0)
        ready = await waitUntil { self.lineCount(staleLog) == 2 }
        XCTAssertTrue(ready)
        ready = await waitUntil { item.menuRowRefreshTaskCountForTesting == 0 }
        XCTAssertTrue(ready)

        for _ in 0..<8 {
            _ = item.menuRowValue(at: 0)
            _ = item.menuRowValue(at: 1)
        }
        XCTAssertEqual(lineCount(staleLog), 2, "stale failed row retried before the 30s gate")
        XCTAssertEqual(lineCount(manualLog), 1, "opening the menu must not refresh a successful manual row")

        item.refreshNow()
        ready = await waitUntil { self.lineCount(manualLog) == 2 && self.lineCount(staleLog) == 3 }
        XCTAssertTrue(ready)
        ready = await waitUntil { item.menuRowRefreshTaskCountForTesting == 0 }
        XCTAssertTrue(ready)
        XCTAssertEqual(item.menuRowValue(at: 1), "manual")

        for _ in 0..<8 {
            _ = item.menuRowValue(at: 0)
            _ = item.menuRowValue(at: 1)
        }
        XCTAssertEqual(lineCount(staleLog), 3)
        XCTAssertEqual(lineCount(manualLog), 2)

        clock.date = clock.date.addingTimeInterval(CommandSource.retryInterval)
        _ = item.menuRowValue(at: 0)
        _ = item.menuRowValue(at: 1)
        ready = await waitUntil { self.lineCount(staleLog) == 4 && self.lineCount(manualLog) == 3 }
        XCTAssertTrue(ready, "cadence retry did not run both failed rows")
    }

    func testFairBoundedConcurrencyCapsExactInvocations() async throws {
        let scheduler = CommandScheduler(maxActiveSessions: 2)
        let recorder = FairRunRecorder()
        let sourceRegistry = CommandSourceRegistry()
        let factory = HeadlessManagedItemFactory(
            scheduler: scheduler,
            sourceRegistry: sourceRegistry
        )
        let controller = makeController(
            "/tmp/pinchos-129-fair.toml",
            scheduler: scheduler,
            factory: factory
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        var items: [ItemConfig] = []
        var sourceLeases: [CommandSourceLease] = []
        for index in 0..<5 {
            let command = "fair-invocation-\(index)-\(UUID().uuidString)"
            let configuration = CommandSourceConfiguration(
                command: command,
                timeout: CommandItemConfig.defaultTimeout,
                refreshPolicy: .manual
            )
            sourceLeases.append(sourceRegistry.acquire(
                configuration: configuration,
                scheduler: scheduler,
                runner: FairCommandRunner(index: index, recorder: recorder)
            ))
            items.append(ItemConfig(
                name: "item-\(index)",
                run: command,
                interval: .manual
            ))
        }

        // Prepend so each addition is a native left-edge insert (no full rebuild
        // that would cancel the items already holding permits).
        var applied: [ItemConfig] = []
        for (index, item) in items.enumerated() {
            applied.insert(item, at: 0)
            await controller.apply(config: PinchosConfig(items: applied))
            sourceRegistry.release(sourceLeases[index])
            if index < 2 {
                let started = await waitUntil {
                    await recorder.order() == Array(0...index)
                }
                XCTAssertTrue(started, "item \(index) never acquired a running slot")
            } else {
                let queued = await waitUntil {
                    let diagnostics = await scheduler.diagnostics()
                    return diagnostics.queuedSessions == index - 1
                }
                XCTAssertTrue(queued, "item \(index) was not queued FIFO behind the two running slots")
            }
        }
        var startOrder = await recorder.order()
        XCTAssertEqual(startOrder, [0, 1], "only the first two enqueued items should be running")
        let peakActive = await recorder.maxActive()
        XCTAssertEqual(peakActive, 2, "cap of 2 never overlapped; fairness is unproven")

        await recorder.release(0)
        var nextStarted = await waitUntil { await recorder.order() == [0, 1, 2] }
        XCTAssertTrue(nextStarted, "releasing item 0 did not hand its permit to queued item 2")
        await recorder.release(1)
        nextStarted = await waitUntil { await recorder.order() == [0, 1, 2, 3] }
        XCTAssertTrue(nextStarted, "releasing item 1 did not hand its permit to queued item 3")
        await recorder.release(2)
        nextStarted = await waitUntil { await recorder.order() == [0, 1, 2, 3, 4] }
        XCTAssertTrue(nextStarted, "releasing item 2 did not hand its permit to queued item 4")
        await recorder.release(3)
        await recorder.release(4)

        let allRan = await waitUntil(timeout: 8) {
            let diagnostics = await scheduler.diagnostics()
            let order = await recorder.order()
            return order.count == 5
                && diagnostics.activeSessions == 0
                && diagnostics.queuedSessions == 0
        }
        XCTAssertTrue(allRan)
        startOrder = await recorder.order()
        XCTAssertEqual(startOrder, [0, 1, 2, 3, 4], "queued waiters must start exactly once in FIFO enqueue order")
        let finalPeakActive = await recorder.maxActive()
        XCTAssertLessThanOrEqual(finalPeakActive, 2)
        let diagnostics = await scheduler.diagnostics()
        XCTAssertEqual(diagnostics.activeSessions, 0)
        XCTAssertEqual(diagnostics.queuedSessions, 0)
    }

    func testRepeatedLifecycleWhileCommandsRunDoesNotAccumulateResources() async throws {
        let root = try scratchRoot()
        let scheduler = CommandScheduler(maxActiveSessions: 8)
        let factory = HeadlessManagedItemFactory(scheduler: scheduler)
        let controller = makeController(
            "/tmp/pinchos-129-lifecycle.toml",
            scheduler: scheduler,
            factory: factory
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        var shutdownFDAnchor: Int?
        var liveTimerAnchor: Int?
        var liveSourceAnchor: Int?

        for iteration in 1...3 {
            let pidDir = root.appendingPathComponent("pids-\(iteration)", isDirectory: true)
            try FileManager.default.createDirectory(at: pidDir, withIntermediateDirectories: true)
            factory.forgetCreated()

            func slowItem(_ name: String) -> ItemConfig {
                let pidFile = pidDir.appendingPathComponent("\(name).pid")
                let rowPidFile = pidDir.appendingPathComponent("\(name)-row.pid")
                return ItemConfig(
                    name: name,
                    run: "sleep 30 & echo $! >> '\(pidFile.path)'; wait $!",
                    interval: .scheduled(60),
                    timeout: 60,
                    menu: [MenuRowConfig(
                        label: "Hold",
                        run: "sleep 30 & echo $! >> '\(rowPidFile.path)'; wait $!; printf \(name)-row"
                    )]
                )
            }

            await controller.apply(config: PinchosConfig(items: [
                slowItem("alpha"), slowItem("beta"), slowItem("gamma")
            ]))
            try await settle()
            let started = await waitUntil(timeout: 6) {
                self.pidFileCount(in: pidDir) >= 2 && self.livePids(in: pidDir).count >= 2
            }
            XCTAssertTrue(started, "iteration \(iteration) never recorded grandchild pids")
            XCTAssertGreaterThanOrEqual(pidFileCount(in: pidDir), 2)
            XCTAssertGreaterThanOrEqual(livePids(in: pidDir).count, 2)

            var diagnostics = await scheduler.diagnostics()
            XCTAssertEqual(diagnostics.registeredTimers, 3)
            XCTAssertEqual(factory.sourceRegistry.sourceCount, 6, "each item holds a primary source and a blocking menu-row source")
            if let liveTimerAnchor {
                XCTAssertEqual(diagnostics.registeredTimers, liveTimerAnchor)
            } else {
                liveTimerAnchor = diagnostics.registeredTimers
            }
            if let liveSourceAnchor {
                XCTAssertEqual(factory.sourceRegistry.sourceCount, liveSourceAnchor)
            } else {
                liveSourceAnchor = factory.sourceRegistry.sourceCount
            }

            await controller.apply(config: PinchosConfig(items: [
                slowItem("gamma"), slowItem("alpha"), slowItem("beta")
            ]))
            try await settle()
            diagnostics = await scheduler.diagnostics()
            XCTAssertEqual(diagnostics.registeredTimers, 3)

            var removed: ManagedItem? = try XCTUnwrap(self.item(named: "beta", in: factory))
            let betaRowPidFile = pidDir.appendingPathComponent("beta-row.pid")
            _ = removed?.menuRowValue(at: 0)
            let rowStarted = await waitUntil { (removed?.menuRowRefreshTaskCountForTesting ?? 0) == 1 }
            XCTAssertTrue(rowStarted, "beta menu row never started a refresh task")
            XCTAssertEqual(removed?.menuRowRefreshTaskCountForTesting, 1)
            let rowPidRecorded = await waitUntil {
                !self.recordedPids(inFile: betaRowPidFile).isEmpty
            }
            XCTAssertTrue(rowPidRecorded, "beta-row.pid never recorded a grandchild pid")
            weak let weakRemoved = removed
            factory.forget(removed)
            var menu: NSMenu? = await controller.makeLifecycleMenu(
                forManagedItem: removed,
                revealsDiagnostics: false
            )
            var targeted = menu?.items.first { $0.representedObject != nil }
            weak let weakTarget = targeted?.representedObject as AnyObject?
            weak let weakMenuItem = targeted
            XCTAssertNotNil(weakTarget, "lifecycle menu had no representedObject target")
            menu = nil
            targeted = nil

            await controller.apply(config: PinchosConfig(items: [
                slowItem("alpha"), slowItem("gamma"), slowItem("delta")
            ]))
            try await settle()
            diagnostics = await scheduler.diagnostics()
            XCTAssertEqual(diagnostics.registeredTimers, 3)
            let rowDrained = await waitUntil { (removed?.menuRowRefreshTaskCountForTesting ?? 0) == 0 }
            XCTAssertTrue(rowDrained, "removing beta did not cancel its in-flight menu row task")
            XCTAssertEqual(removed?.menuRowRefreshTaskCountForTesting, 0)
            let betaPidsGone = await waitUntil {
                self.livePids(inFile: pidDir.appendingPathComponent("beta.pid")).isEmpty
            }
            XCTAssertTrue(
                betaPidsGone,
                "removing beta left grandchild pids \(self.livePids(inFile: pidDir.appendingPathComponent("beta.pid")))"
            )
            XCTAssertFalse(
                self.recordedPids(inFile: pidDir.appendingPathComponent("beta.pid")).isEmpty,
                "beta never recorded a grandchild pid"
            )
            XCTAssertFalse(
                self.recordedPids(inFile: betaRowPidFile).isEmpty,
                "beta-row.pid was empty after the row refresh started"
            )
            let betaRowPidsGone = await waitUntil {
                self.livePids(inFile: betaRowPidFile).isEmpty
            }
            XCTAssertTrue(
                betaRowPidsGone,
                "removing beta left row grandchild pids \(self.livePids(inFile: betaRowPidFile))"
            )

            await controller.apply(config: PinchosConfig(items: [
                slowItem("alpha"), slowItem("gamma")
            ]))
            try await settle()
            diagnostics = await scheduler.diagnostics()
            XCTAssertEqual(diagnostics.registeredTimers, 2)
            removed = nil
            let released = await waitUntil(timeout: 4) {
                self.pumpMain()
                return weakRemoved == nil && weakTarget == nil && weakMenuItem == nil
            }
            XCTAssertTrue(released, "removed item or menu target leaked (item=\(weakRemoved != nil) target=\(weakTarget != nil))")

            await controller.shutdown()
            try await settle()
            diagnostics = await scheduler.diagnostics()
            XCTAssertEqual(diagnostics.registeredTimers, 0, "shutdown left timers registered")
            XCTAssertEqual(diagnostics.activeSessions, 0)
            XCTAssertEqual(diagnostics.queuedSessions, 0)
            XCTAssertEqual(factory.sourceRegistry.sourceCount, 0, "shutdown left command sources retained")
            for leftover in factory.created {
                XCTAssertEqual(leftover.menuRowRefreshTaskCountForTesting, 0)
            }
            let recorded = self.recordedPids(in: pidDir)
            XCTAssertFalse(recorded.isEmpty, "iteration \(iteration) recorded no grandchild pids")
            let gone = await waitUntil(timeout: 4) {
                self.livePids(in: pidDir).isEmpty && recorded.allSatisfy { kill($0, 0) != 0 }
            }
            XCTAssertTrue(gone, "shutdown left descendants \(livePids(in: pidDir)) recorded=\(recorded)")

            let shutdownFDs = openDescriptorCount()
            if let shutdownFDAnchor {
                XCTAssertLessThanOrEqual(
                    shutdownFDs,
                    shutdownFDAnchor,
                    "descriptor count grew across lifecycle iterations (\(shutdownFDs) vs \(shutdownFDAnchor))"
                )
            } else {
                shutdownFDAnchor = shutdownFDs
            }
        }
    }

    func testRetainedCacheAndMenuSnapshotSizesAreMeasuredSeparatelyFromActiveBudget() async throws {
        let produced = 96 * 1024
        let cap = 64 * 1024
        let root = try scratchRoot()
        let blob0Log = root.appendingPathComponent("blob0.log")
        let scheduler = CommandScheduler()
        let factory = HeadlessManagedItemFactory(scheduler: scheduler)
        let controller = makeController(
            "/tmp/pinchos-129-cache-ui.toml",
            scheduler: scheduler,
            factory: factory
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let items = (0..<5).map { index -> ItemConfig in
            let command: String
            if index == 0 {
                command = """
                printf 'x\\n' >> '\(blob0Log.path)'; \
                count=$(wc -l < '\(blob0Log.path)' | tr -d ' '); \
                if [ "$count" -eq 1 ]; then head -c \(produced) /dev/zero | tr '\\0' '0'; else printf tiny; fi
                """
            } else {
                command = "head -c \(produced) /dev/zero | tr '\\0' '\(index)'"
            }
            return ItemConfig(
                name: "blob-\(index)",
                run: command,
                interval: .manual,
                menu: [MenuRowConfig(label: "Copy", run: command, cache: 60)]
            )
        }
        await controller.apply(config: PinchosConfig(items: items))
        let blobsReady = await waitUntil(timeout: 8) {
            var ready = 0
            for item in factory.created.suffix(5) {
                let snapshot = await item.runtimeSnapshot()
                if snapshot.lastExecution?.stdoutTruncated == true,
                   (snapshot.fullOutput?.utf8.count ?? 0) <= cap,
                   item.menuRowCachedValueForTesting(at: 0)?.lastExecution?.stdoutTruncated == true
                {
                    ready += 1
                }
            }
            return ready == 5
        }
        XCTAssertTrue(blobsReady)

        var cacheBytes = 0
        var menuTitleBytes = 0
        for item in factory.created.suffix(5) {
            let snapshot = await item.runtimeSnapshot()
            XCTAssertLessThanOrEqual(snapshot.fullOutput?.utf8.count ?? 0, cap)
            XCTAssertEqual(snapshot.lastExecution?.stdoutBytesRead, produced)
            XCTAssertEqual(snapshot.lastExecution?.stdout.utf8.count ?? 0, cap)
            XCTAssertEqual(snapshot.lastExecution?.stdoutTruncated, true, "primary output above the cap must report truncation")
            cacheBytes += retainedSnapshotUTF8Bytes(snapshot)
            if let cached = item.menuRowCachedValueForTesting(at: 0) {
                XCTAssertLessThanOrEqual(cached.value?.utf8.count ?? 0, cap)
                XCTAssertEqual(cached.lastExecution?.stdoutTruncated, true, "cached row output above the cap must report truncation")
                XCTAssertLessThanOrEqual(retainedCachedValueUTF8Bytes(cached), cap * 2)
                cacheBytes += retainedCachedValueUTF8Bytes(cached)
            } else {
                XCTFail("missing cached menu row")
            }
            let menu = await controller.makeLifecycleMenu(forManagedItem: item, revealsDiagnostics: true)
            menuTitleBytes += menu.items.reduce(0) { $0 + $1.title.utf8.count }
        }

        XCTAssertGreaterThan(cacheBytes, 0)
        XCTAssertLessThan(
            menuTitleBytes,
            16 * 1024,
            "UI snapshot/menu titles must stay a small bound independent of completed-cache Strings"
        )
        XCTAssertEqual(factory.sourceRegistry.sourceCount, 5, "duplicate primary/menu commands must share one source per item")

        let blob0 = try XCTUnwrap(self.item(named: "blob-0", in: factory))
        blob0.refreshNow()
        let replaced = await waitUntil(timeout: 8) {
            let snapshot = await blob0.runtimeSnapshot()
            return snapshot.fullOutput == "tiny"
        }
        XCTAssertTrue(replaced, "refresh did not replace the large completed cache")
        let tiny = await blob0.runtimeSnapshot()
        XCTAssertLessThan(retainedSnapshotUTF8Bytes(tiny), 32)
        let cached = try XCTUnwrap(
            blob0.menuRowCachedValueForTesting(at: 0),
            "blob-0 menu row cache missing after refresh"
        )
        XCTAssertLessThan(retainedCachedValueUTF8Bytes(cached), 32)
    }

    private func item(named name: String, in factory: HeadlessManagedItemFactory) -> ManagedItem? {
        factory.created.last { $0.config.name == name }
    }

    private func scratchRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-129-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func counting(_ log: URL, output: String) -> String {
        "printf 'x\\n' >> '\(log.path)'; printf '\(output)'"
    }

    private func failAfterFirstSuccess(log: URL, output: String) -> String {
        """
        printf 'x\\n' >> '\(log.path)'; \
        count=$(wc -l < '\(log.path)' | tr -d ' '); \
        if [ "$count" -eq 1 ]; then printf '\(output)'; else exit 1; fi
        """
    }

    private func blockOnFIFO(_ fifo: URL, started: URL, output: String) -> String {
        "printf x > '\(started.path)'; cat '\(fifo.path)' >/dev/null; printf '\(output)'"
    }

    private func makeFIFO(_ url: URL) throws {
        if mkfifo(url.path, 0o600) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "mkfifo \(url.path) failed"
            ])
        }
    }

    private func pumpMain() {
        for _ in 0..<10 {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    private func lineCount(_ url: URL) -> Int {
        guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { return 0 }
        return text.split(separator: "\n", omittingEmptySubsequences: true).count
    }

    private func openDescriptorCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
    }

    private func pidFileCount(in pidDir: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: pidDir.path)) ?? [])
            .filter { $0.hasSuffix(".pid") }
            .count
    }

    private func recordedPids(in pidDir: URL) -> [Int32] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: pidDir.path)) ?? []
        return names.flatMap { recordedPids(inFile: pidDir.appendingPathComponent($0)) }
    }

    private func recordedPids(inFile url: URL) -> [Int32] {
        guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            Int32(line.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func livePids(in pidDir: URL) -> [Int32] {
        recordedPids(in: pidDir).filter { kill($0, 0) == 0 }
    }

    private func livePids(inFile url: URL) -> [Int32] {
        recordedPids(inFile: url).filter { kill($0, 0) == 0 }
    }

    private func retainedSnapshotUTF8Bytes(_ snapshot: ItemRuntimeSnapshot) -> Int {
        (snapshot.fullOutput?.utf8.count ?? 0)
            + (snapshot.lastExecution?.stdout.utf8.count ?? 0)
            + (snapshot.lastExecution?.stderr.utf8.count ?? 0)
    }

    private func retainedCachedValueUTF8Bytes(_ cached: CachedValue) -> Int {
        (cached.value?.utf8.count ?? 0)
            + (cached.lastExecution?.stdout.utf8.count ?? 0)
            + (cached.lastExecution?.stderr.utf8.count ?? 0)
            + (cached.diagnostic?.utf8.count ?? 0)
    }

    private func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}
