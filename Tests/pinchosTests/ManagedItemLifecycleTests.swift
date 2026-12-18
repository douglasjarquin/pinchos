import AppKit
import XCTest
@testable import pinchos
@testable import PinchosCore

@MainActor
private final class NoopMenuDelegate: StatusItemMenuDelegate {
    func showLifecycleMenu(for statusItem: NSStatusItem) {}
}

/// A gate that holds every caller of `wait()` until `open()` is called, and
/// counts how many callers arrived.
private actor Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    func wait() async {
        arrivals += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}

/// Drives a real headless `ManagedItem` through its lifecycle transitions:
/// live, preparing an update, holding a prepared update, preparing removal,
/// and retired. Commands touch marker files so each assertion is about what
/// actually ran, not about internal state.
final class ManagedItemLifecycleTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinchos-item-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func marker(_ name: String) -> URL {
        root.appendingPathComponent(name)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func config(
        run: String,
        menu: [MenuRowConfig] = []
    ) -> ItemConfig {
        ItemConfig(name: "item", run: run, interval: .manual, menu: menu)
    }

    /// A refresh command that records it ran by creating `markerName`.
    private func touching(_ markerName: String, output: String) -> String {
        "touch '\(marker(markerName).path)'; printf \(output)"
    }

    @MainActor
    private func makeItem(
        config: ItemConfig,
        sourceRegistry: CommandSourceRegistry = CommandSourceRegistry()
    ) -> ManagedItem {
        let item = ManagedItem(
            config: config,
            menuDelegate: NoopMenuDelegate(),
            initiallyVisible: false,
            scheduler: CommandScheduler(),
            sourceRegistry: sourceRegistry,
            statusItemFactory: { _ in nil }
        )
        addTeardownBlock { @MainActor in
            await item.tearDown()
        }
        return item
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Gives any work that was wrongly accepted time to start a process.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(300))
    }

    // MARK: - Update

    @MainActor
    func testConfigurationRevisionAdvancesAgainWhenUpdateAndRemovalCommit() async {
        let item = makeItem(config: config(run: "printf old"))
        let initialRevision = item.configurationRevision

        await item.prepareUpdate(config: config(run: "printf new"))
        let preparedUpdateRevision = item.configurationRevision
        item.commitPreparedUpdate()
        let committedUpdateRevision = item.configurationRevision

        XCTAssertGreaterThan(preparedUpdateRevision, initialRevision)
        XCTAssertGreaterThan(committedUpdateRevision, preparedUpdateRevision)

        await item.prepareRemoval()
        let preparedRemovalRevision = item.configurationRevision
        item.commitRemoval()

        XCTAssertGreaterThan(preparedRemovalRevision, committedUpdateRevision)
        XCTAssertGreaterThan(item.configurationRevision, preparedRemovalRevision)
    }

    @MainActor
    func testRefreshDuringPreparedUpdateIsDroppedAndRefreshAfterCommitRunsNewConfig() async throws {
        let item = makeItem(config: config(run: touching("old", output: "old")))

        await item.prepareUpdate(config: config(run: touching("new", output: "new")))
        item.refreshNow()
        await settle()
        XCTAssertFalse(exists(marker("old")), "a refresh during a prepared update ran the outgoing command")
        XCTAssertFalse(exists(marker("new")), "a refresh during a prepared update ran before commit")

        item.commitPreparedUpdate()
        item.refreshNow()
        let refreshed = await waitUntil { await item.runtimeSnapshot().fullOutput == "new" }
        XCTAssertTrue(refreshed, "a refresh after commit did not run the new command")
        XCTAssertFalse(exists(marker("old")))
    }

    /// Trust boundary (#163): a menu left open across a reload that reorders
    /// rows must not run the command that now sits at the clicked index.
    @MainActor
    func testStaleMenuRowTokenDoesNotRunTheRowThatNowOccupiesItsIndex() async throws {
        let deploy = marker("deploy")
        let wipe = marker("wipe")
        let item = makeItem(config: config(
            run: "printf value",
            menu: [
                MenuRowConfig(label: "Deploy", action: "touch '\(deploy.path)'"),
                MenuRowConfig(label: "Wipe", action: "touch '\(wipe.path)'")
            ]
        ))
        let staleDeployToken = try XCTUnwrap(item.menuRowActionToken(at: 0))

        await item.prepareUpdate(config: config(
            run: "printf value",
            menu: [
                MenuRowConfig(label: "Wipe", action: "touch '\(wipe.path)'"),
                MenuRowConfig(label: "Deploy", action: "touch '\(deploy.path)'")
            ]
        ))
        item.commitPreparedUpdate()

        item.invokeMenuRow(at: 0, expecting: staleDeployToken)
        await settle()
        XCTAssertFalse(exists(wipe), "a stale Deploy menu row ran the Wipe action that replaced it")
        XCTAssertFalse(exists(deploy), "a stale menu row ran an action after its configuration was replaced")

        item.invokeMenuRow(at: 1, expecting: try XCTUnwrap(item.menuRowActionToken(at: 1)))
        let ranDeploy = await waitUntil { self.exists(deploy) }
        XCTAssertTrue(ranDeploy, "a current menu row did not run its action")
        XCTAssertFalse(exists(wipe))
    }

    @MainActor
    func testHeldActionReleasedWhileUpdateIsPreparedDoesNotRunReplacedRunner() async throws {
        try await assertHeldActionDoesNotRunReplacedRunner(releaseAfterCommit: false)
    }

    @MainActor
    func testHeldActionReleasedAfterCommitDoesNotRunReplacedRunner() async throws {
        try await assertHeldActionDoesNotRunReplacedRunner(releaseAfterCommit: true)
    }

    @MainActor
    private func assertHeldActionDoesNotRunReplacedRunner(releaseAfterCommit: Bool) async throws {
        let oldAction = marker("old-action")
        let newAction = marker("new-action")
        let item = makeItem(config: config(
            run: "printf value",
            menu: [MenuRowConfig(label: "Act", action: "touch '\(oldAction.path)'")]
        ))
        let gate = Latch()
        item.actionInvocationTestGate = { await gate.wait() }

        item.invokeMenuRow(at: 0, expecting: try XCTUnwrap(item.menuRowActionToken(at: 0)))
        let held = await waitUntil { await gate.arrivals == 1 }
        XCTAssertTrue(held, "the action never reached the test gate")

        await item.prepareUpdate(config: config(
            run: "printf value",
            menu: [MenuRowConfig(label: "Act", action: "touch '\(newAction.path)'")]
        ))
        if releaseAfterCommit {
            item.commitPreparedUpdate()
        }
        await gate.open()
        let drained = await waitUntil { item.pendingActionInvocationCountForTesting == 0 }
        XCTAssertTrue(drained, "the held action never finished")
        if !releaseAfterCommit {
            item.commitPreparedUpdate()
        }
        await settle()
        XCTAssertFalse(exists(oldAction), "the held action ran the replaced runner")
        XCTAssertFalse(exists(newAction), "the held action ran a runner it was never accepted for")

        item.actionInvocationTestGate = nil
        item.invokeMenuRow(at: 0, expecting: try XCTUnwrap(item.menuRowActionToken(at: 0)))
        let ranNew = await waitUntil { self.exists(newAction) }
        XCTAssertTrue(ranNew, "an action invoked after commit did not run the new runner")
        XCTAssertFalse(exists(oldAction))
    }

    @MainActor
    func testSecondPrepareUpdateWhileFirstIsSettlingIsRejected() async throws {
        let item = makeItem(config: config(run: "printf original"))
        let settlement = Latch()
        item.cancellationSettlementDelayForTesting = { role in
            if role == "primary" {
                await settlement.wait()
            }
        }

        let first = Task { @MainActor in
            await item.prepareUpdate(config: self.config(run: "printf first"))
        }
        let firstSettling = await waitUntil { await settlement.arrivals == 1 }
        XCTAssertTrue(firstSettling, "the first update never reached settlement")

        var secondReturned = false
        let second = Task { @MainActor in
            await item.prepareUpdate(config: self.config(run: "printf second"))
            secondReturned = true
        }
        let rejectedPromptly = await waitUntil(timeout: 1) { secondReturned }
        XCTAssertTrue(rejectedPromptly, "a second prepareUpdate waited on the first instead of being rejected")

        await settlement.open()
        await first.value
        await second.value
        item.cancellationSettlementDelayForTesting = nil
        let settlementArrivals = await settlement.arrivals
        XCTAssertEqual(settlementArrivals, 1, "the rejected update still cancelled runners")

        item.commitPreparedUpdate()
        XCTAssertEqual(item.commandConfig.run, "printf first")
        item.refreshNow()
        let refreshed = await waitUntil { await item.runtimeSnapshot().fullOutput == "first" }
        XCTAssertTrue(refreshed, "the committed update was not the first one")
    }

    @MainActor
    func testCommitPreparedUpdateAfterRemovalBeganDoesNothing() async throws {
        let item = makeItem(config: config(run: touching("old", output: "old")))

        await item.prepareUpdate(config: config(run: touching("new", output: "new")))
        await item.prepareRemoval()
        item.commitPreparedUpdate()

        XCTAssertEqual(item.commandConfig.run, touching("old", output: "old"))
        item.refreshNow()
        await settle()
        XCTAssertFalse(exists(marker("old")))
        XCTAssertFalse(exists(marker("new")))

        item.commitRemoval()
        try await assertRetired(item)
    }

    // MARK: - Removal

    @MainActor
    func testRemovalFromLiveRetiresItem() async throws {
        let item = makeRetirementCandidate()

        await item.prepareRemoval()
        item.commitRemoval()

        try await assertRetired(item)
    }

    @MainActor
    func testRemovalWhileUpdateIsSettlingRetiresItem() async throws {
        let item = makeRetirementCandidate()
        let settlement = Latch()
        item.cancellationSettlementDelayForTesting = { role in
            if role == "primary" {
                await settlement.wait()
            }
        }

        let update = Task { @MainActor in
            await item.prepareUpdate(config: self.config(run: self.touching("updated", output: "updated")))
        }
        let updateSettling = await waitUntil { await settlement.arrivals == 1 }
        XCTAssertTrue(updateSettling, "the update never reached settlement")
        let removal = Task { @MainActor in await item.prepareRemoval() }
        await settlement.open()
        await update.value
        await removal.value
        item.cancellationSettlementDelayForTesting = nil

        item.commitPreparedUpdate()
        XCTAssertEqual(item.commandConfig.run, touching("refresh", output: "value"))
        item.commitRemoval()

        try await assertRetired(item)
        XCTAssertFalse(exists(marker("updated")))
    }

    @MainActor
    func testRemovalFromPreparedUpdateRetiresItem() async throws {
        let item = makeRetirementCandidate()

        await item.prepareUpdate(config: config(run: touching("updated", output: "updated")))
        await item.prepareRemoval()
        item.commitRemoval()

        try await assertRetired(item)
        XCTAssertFalse(exists(marker("updated")))
    }

    @MainActor
    func testRemovalWhileUpdateIsSettlingReleasesTheUpdatesSources() async throws {
        let registry = CommandSourceRegistry()
        let item = makeLeaseHoldingItem(registry: registry)
        let settlement = Latch()
        item.cancellationSettlementDelayForTesting = { role in
            if role == "primary" {
                await settlement.wait()
            }
        }

        let update = Task { @MainActor in
            await item.prepareUpdate(config: self.leaseChangingConfig())
        }
        let updateSettling = await waitUntil { await settlement.arrivals == 1 }
        XCTAssertTrue(updateSettling, "the update never reached settlement")
        let removal = Task { @MainActor in await item.prepareRemoval() }
        await settlement.open()
        await update.value
        await removal.value
        item.cancellationSettlementDelayForTesting = nil
        item.commitRemoval()

        XCTAssertEqual(registry.sourceCount, 0, "a dropped update kept its command sources registered")
    }

    @MainActor
    func testRemovalFromPreparedUpdateReleasesTheUpdatesSources() async throws {
        let registry = CommandSourceRegistry()
        let item = makeLeaseHoldingItem(registry: registry)

        await item.prepareUpdate(config: leaseChangingConfig())
        await item.prepareRemoval()
        item.commitRemoval()

        XCTAssertEqual(registry.sourceCount, 0, "a discarded prepared update kept its command sources registered")
    }

    @MainActor
    private func makeLeaseHoldingItem(registry: CommandSourceRegistry) -> ManagedItem {
        makeItem(
            config: config(
                run: "printf old",
                menu: [MenuRowConfig(label: "Old", run: "printf old-row", cache: 60)]
            ),
            sourceRegistry: registry
        )
    }

    /// Changes both the primary command and a cached menu row, so the update
    /// acquires a replacement primary source and replacement row sources.
    private func leaseChangingConfig() -> ItemConfig {
        config(
            run: "printf new",
            menu: [MenuRowConfig(label: "New", run: "printf new-row", cache: 60)]
        )
    }

    @MainActor
    func testEveryCallOnARetiredItemIsANoOp() async throws {
        let item = makeRetirementCandidate()

        await item.tearDown()
        await item.tearDown()
        await item.prepareRemoval()
        item.commitRemoval()

        try await assertRetired(item)
    }

    @MainActor
    private func makeRetirementCandidate() -> ManagedItem {
        makeItem(config: config(
            run: touching("refresh", output: "value"),
            menu: [MenuRowConfig(label: "Act", action: "touch '\(marker("action").path)'")]
        ))
    }

    /// A retired item starts no work and ignores every further lifecycle call.
    @MainActor
    private func assertRetired(
        _ item: ManagedItem,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let configBefore = item.commandConfig

        item.activate()
        XCTAssertNil(item.refreshNowToken, "a retired item offered Refresh Now", file: file, line: line)
        item.refreshNow(expecting: NSObject())
        XCTAssertNil(item.menuRowActionToken(at: 0), "a retired item offered a menu action", file: file, line: line)
        item.invokeMenuRow(at: 0, expecting: NSObject())
        await item.prepareUpdate(config: config(run: touching("retired-update", output: "x")))
        item.commitPreparedUpdate()
        item.refreshNow()
        await settle()

        XCTAssertEqual(item.commandConfig, configBefore, "a retired item accepted an update", file: file, line: line)
        XCTAssertEqual(item.pendingActionInvocationCountForTesting, 0, file: file, line: line)
        for name in ["old", "new", "refresh", "action", "retired-update"] {
            XCTAssertFalse(exists(marker(name)), "a retired item ran work that touched \(name)", file: file, line: line)
        }
        let snapshot = await item.runnerSnapshot()
        XCTAssertFalse(snapshot.isRunning, file: file, line: line)
        XCTAssertNil(snapshot.lastExecution, "a retired item ran its command", file: file, line: line)
    }
}
