import AppKit
import XCTest
@testable import PinchosCore
@testable import pinchos

@MainActor
private final class FakeManagedItem: ManagedItemLifecycle {
    private let eventLog: EventLog
    private var pendingConfig: ItemConfig?
    private(set) var config: ItemConfig
    private(set) var configurationRevision: UInt64 = 0
    var iconDiagnosticNote: String?
    private(set) var isVisible: Bool
    let initiallyVisible: Bool
    let ownedStatusItem: NSStatusItem?
    private(set) var placement: StatusItemPlacement
    private(set) var relocationCount = 0
    var statusItemFrame: CGRect?
    var runtimeSnapshotValue: ItemRuntimeSnapshot?
    var menuRowSnapshotValues: [CommandRunnerSnapshot?] = []
    var menuRowRuntimeSnapshotValues: [Int: ItemRuntimeSnapshot] = [:]
    var blocksMenuRowSnapshot = false
    private var menuRowSnapshotStartWaiter: CheckedContinuation<Void, Never>?
    private var menuRowSnapshotRelease: CheckedContinuation<Void, Never>?
    private var menuRowSnapshotStarted = false
    private(set) var menuRowSnapshotCalls: [Int] = []
    var blocksPrepareUpdate = false
    private var prepareUpdateStartWaiter: CheckedContinuation<Void, Never>?
    private var prepareUpdateRelease: CheckedContinuation<Void, Never>?
    private var prepareUpdateStarted = false
    /// When set, `prepareUpdate`/`prepareRemoval` sleep for this duration
    /// after logging, letting tests prove operations across many fake items
    /// are fired and awaited concurrently (bounded by the slowest one) under
    /// one shared deadline instead of being summed sequentially.
    var settlementDelay: Duration?

    init(
        config: ItemConfig,
        eventLog: EventLog,
        initiallyVisible: Bool,
        ownedStatusItem: NSStatusItem?,
        placement: StatusItemPlacement
    ) {
        self.placement = placement
        self.config = config
        self.eventLog = eventLog
        self.initiallyVisible = initiallyVisible
        self.ownedStatusItem = ownedStatusItem
        self.isVisible = initiallyVisible
        replaceActionTokens(for: config.menu)
    }

    func owns(statusItem: NSStatusItem) -> Bool {
        ownedStatusItem === statusItem
    }

    func relocateStatusItem(to placement: StatusItemPlacement) {
        self.placement = placement
        relocationCount += 1
    }

    func activate() {
        isVisible = true
        eventLog.append("activate:\(config.name)")
    }

    func setStatusItemVisible(_ visible: Bool) {}

    func prepareUpdate(config: ItemConfig, deadline: ContinuousClock.Instant) async {
        configurationRevision &+= 1
        pendingConfig = config
        eventLog.append("prepare-update:\(config.name)")
        if blocksPrepareUpdate {
            blocksPrepareUpdate = false
            prepareUpdateStarted = true
            prepareUpdateStartWaiter?.resume()
            prepareUpdateStartWaiter = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                prepareUpdateRelease = continuation
            }
        }
        if let settlementDelay {
            try? await Task.sleep(until: .now.advanced(by: settlementDelay))
        }
    }

    func waitForPrepareUpdateStart() async {
        if prepareUpdateStarted { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            prepareUpdateStartWaiter = continuation
        }
    }

    func releasePrepareUpdate() {
        prepareUpdateRelease?.resume()
        prepareUpdateRelease = nil
    }

    func commitPreparedUpdate() {
        configurationRevision &+= 1
        let previousConfig = config
        config = pendingConfig!
        pendingConfig = nil
        if previousConfig.menu != config.menu || previousConfig.timeout != config.timeout {
            replaceActionTokens(for: config.menu)
        }
        if previousConfig.run != config.run
            || previousConfig.interval != config.interval
            || previousConfig.timeout != config.timeout
            || previousConfig.menu != config.menu {
            refreshToken = NSObject()
        }
        isVisible = true
        eventLog.append("commit-update:\(config.name)")
    }

    func prepareRemoval(deadline: ContinuousClock.Instant) async {
        configurationRevision &+= 1
        eventLog.append("prepare-removal:\(config.name)")
        if let settlementDelay {
            try? await Task.sleep(until: .now.advanced(by: settlementDelay))
        }
    }

    func commitRemoval() {
        configurationRevision &+= 1
        eventLog.append("commit-removal:\(config.name)")
    }

    func tearDown(deadline: ContinuousClock.Instant) async {
        await prepareRemoval(deadline: deadline)
        commitRemoval()
    }

    func runnerSnapshot() async -> CommandRunnerSnapshot {
        CommandRunnerSnapshot(isRunning: false, lastExecution: nil, skippedRefreshes: 0)
    }

    func runtimeSnapshot() async -> ItemRuntimeSnapshot {
        runtimeSnapshotValue ?? ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: nil,
            lastAttemptedAt: nil,
            lastUpdatedAt: nil,
            lastExecution: nil,
            staleAfter: nil,
            skippedRefreshes: 0,
            now: Date()
        )
    }

    func menuRowSnapshot(at index: Int) async -> CommandRunnerSnapshot? {
        menuRowSnapshotCalls.append(index)
        if blocksMenuRowSnapshot {
            blocksMenuRowSnapshot = false
            menuRowSnapshotStarted = true
            menuRowSnapshotStartWaiter?.resume()
            menuRowSnapshotStartWaiter = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                menuRowSnapshotRelease = continuation
            }
        }
        guard menuRowSnapshotValues.indices.contains(index) else { return nil }
        return menuRowSnapshotValues[index]
    }

    func waitForMenuRowSnapshotStart() async {
        if menuRowSnapshotStarted { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            menuRowSnapshotStartWaiter = continuation
        }
    }

    func releaseMenuRowSnapshot() {
        menuRowSnapshotRelease?.resume()
        menuRowSnapshotRelease = nil
    }

    func menuRowSnapshot(at index: Int, expecting token: AnyObject) async -> CommandRunnerSnapshot? {
        guard token === actionTokens[index] else { return nil }
        let snapshot = await menuRowSnapshot(at: index)
        guard token === actionTokens[index] else { return nil }
        return snapshot
    }

    func menuRowRuntimeSnapshot(at index: Int) -> ItemRuntimeSnapshot? {
        menuRowRuntimeSnapshotValues[index]
    }

    private var actionTokens: [Int: NSObject] = [:]
    private var refreshToken = NSObject()

    private func replaceActionTokens(for rows: [MenuRowConfig]) {
        actionTokens = rows.indices.reduce(into: [:]) { tokens, index in
            if rows[index].action != nil {
                tokens[index] = NSObject()
            }
        }
    }

    func menuRowActionToken(at index: Int) -> AnyObject? {
        menuRows.indices.contains(index) && menuRows[index].action != nil ? actionTokens[index] : nil
    }

    func invokeMenuRow(at index: Int, expecting token: AnyObject) {
        guard token === actionTokens[index] else { return }
        eventLog.append("action:\(index)")
    }

    var refreshNowToken: AnyObject? { refreshToken }

    func refreshNow(expecting token: AnyObject) {
        guard token === refreshToken else { return }
        eventLog.append("refresh-now:\(config.name)")
    }
}

@MainActor
private final class EventLog {
    private(set) var events: [String] = []

    func append(_ event: String) {
        events.append(event)
    }

    func clear() {
        events.removeAll()
    }
}

@MainActor
private final class FakeStatusItemHost: StatusItemHost {
    private(set) var presented = 0

    func makeStatusItem(placement: StatusItemPlacement?) -> NSStatusItem? { NSStatusItem() }
    func removeStatusItem(_ statusItem: NSStatusItem) {}
    func present(menu: NSMenu, on statusItem: NSStatusItem) {
        presented += 1
    }
}

@MainActor
private final class FakeManagedItemFactory: ManagedItemFactory {
    let eventLog = EventLog()
    private(set) var created: [FakeManagedItem] = []
    var statusItemToOwn: NSStatusItem?

    func make(
        config: ItemConfig,
        menuDelegate: StatusItemMenuDelegate,
        initiallyVisible: Bool,
        placement: StatusItemPlacement
    ) -> any ManagedItemLifecycle {
        let item = FakeManagedItem(
            config: config,
            eventLog: eventLog,
            initiallyVisible: initiallyVisible,
            ownedStatusItem: statusItemToOwn,
            placement: placement
        )
        statusItemToOwn = nil
        created.append(item)
        return item
    }
}

@MainActor
final class StatusItemControllerTests: XCTestCase {
    private func item(_ name: String, run: String? = nil) -> ItemConfig {
        ItemConfig(name: name, run: run ?? "echo \(name)", interval: .scheduled(60))
    }

    private func makeController(
        factory: FakeManagedItemFactory,
        configPath: String = "/tmp/pinchos-test.toml",
        onReload: @escaping () -> Void = {},
        statusItemHost: (any StatusItemHost)? = nil
    ) -> StatusItemController {
        StatusItemController(
            configPath: configPath,
            onReload: onReload,
            itemFactory: factory,
            statusItemHost: statusItemHost
        )
    }

    private func makeBlockController(
        factory: FakeManagedItemFactory,
        pointerDown: @escaping () -> Bool = { false }
    ) -> (StatusItemController, UserDefaults) {
        let suite = "pinchos-block-tests-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        let controller = StatusItemController(
            configPath: "/tmp/pinchos-test.toml",
            onReload: {},
            itemFactory: factory,
            statusItemHost: FakeStatusItemHost(),
            blockGenerationStore: store,
            isPointerDown: pointerDown,
            // Tests drive `verifyBlock` themselves.
            blockCheckDelay: .seconds(3600)
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }
        return (controller, store)
    }

    private func layOut(_ items: [FakeManagedItem], gapAfterFirst: CGFloat = 0) {
        var x: CGFloat = 100
        for (index, item) in items.enumerated() {
            item.statusItemFrame = CGRect(x: x, y: 0, width: 40, height: 24)
            x += 40 + (index == 0 ? gapAfterFirst : 0)
        }
    }

    private func byName(_ factory: FakeManagedItemFactory, _ names: [String]) -> [FakeManagedItem] {
        names.map { name in factory.created.last { $0.config.name == name }! }
    }

    func testItemsArePlacedAsOneBlockInDeclarationOrder() async {
        let factory = FakeManagedItemFactory()
        let (controller, _) = makeBlockController(factory: factory)

        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta"), item("gamma")]))
        var positions = byName(factory, ["alpha", "beta", "gamma"]).map(\.placement.preferredPosition)
        XCTAssertEqual(positions, positions.sorted(by: >))
        XCTAssertEqual(Set(positions).count, 3)
        XCTAssertEqual(
            byName(factory, ["alpha", "beta", "gamma"]).map(\.placement.autosaveName),
            ["pinchos.g0.item.alpha", "pinchos.g0.item.beta", "pinchos.g0.item.gamma"]
        )

        // A prefix addition is applied incrementally and must still land left
        // of the items that were kept.
        await controller.apply(config: PinchosConfig(
            items: [item("first"), item("second"), item("alpha"), item("beta"), item("gamma")]
        ))
        XCTAssertEqual(factory.created.count, 5, "kept items are not recreated")
        positions = byName(factory, ["first", "second", "alpha", "beta", "gamma"]).map(\.placement.preferredPosition)
        XCTAssertEqual(positions, positions.sorted(by: >))
        XCTAssertEqual(Set(positions).count, 5)
    }

    func testSeparatedBlockIsRegatheredUnderANewGeneration() async {
        let factory = FakeManagedItemFactory()
        let (controller, store) = makeBlockController(factory: factory)
        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta"), item("gamma")]))
        let items = byName(factory, ["alpha", "beta", "gamma"])

        layOut(items)
        await controller.verifyBlock()
        XCTAssertEqual(items.map(\.relocationCount), [0, 0, 0], "a contiguous block is left alone")

        layOut(items, gapAfterFirst: 60)
        await controller.verifyBlock()
        XCTAssertEqual(items.map(\.relocationCount), [1, 1, 1])
        XCTAssertEqual(
            items.map(\.placement.autosaveName),
            ["pinchos.g1.item.alpha", "pinchos.g1.item.beta", "pinchos.g1.item.gamma"]
        )
        let positions = items.map(\.placement.preferredPosition)
        XCTAssertEqual(positions, positions.sorted(by: >))
        XCTAssertEqual(store.integer(forKey: "PinchosStatusItemBlockGeneration"), 1)
        XCTAssertEqual(factory.created.count, 3, "regathering moves status items, not managed items")
    }

    func testRegatherIsNotRepeatedUntilTheBlockHasBeenSeenTogetherAgain() async {
        let factory = FakeManagedItemFactory()
        let (controller, _) = makeBlockController(factory: factory)
        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta")]))
        let items = byName(factory, ["alpha", "beta"])

        layOut(items, gapAfterFirst: 60)
        await controller.verifyBlock()
        await controller.verifyBlock()
        await controller.verifyBlock()
        XCTAssertEqual(items.map(\.relocationCount), [1, 1], "a block macOS keeps apart is not regathered in a loop")

        layOut(items)
        await controller.verifyBlock()
        layOut(items, gapAfterFirst: 60)
        await controller.verifyBlock()
        XCTAssertEqual(items.map(\.relocationCount), [2, 2])
    }

    func testOutOfOrderBlockIsRegathered() async {
        let factory = FakeManagedItemFactory()
        let (controller, _) = makeBlockController(factory: factory)
        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta")]))
        let items = byName(factory, ["alpha", "beta"])

        layOut(items.reversed())
        await controller.verifyBlock()
        XCTAssertEqual(items.map(\.relocationCount), [1, 1])
    }

    func testBlockIsNotJudgedMidDragOrWithoutFrames() async {
        let factory = FakeManagedItemFactory()
        var pointerDown = true
        let (controller, store) = makeBlockController(factory: factory, pointerDown: { pointerDown })
        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta")]))
        let items = byName(factory, ["alpha", "beta"])

        layOut(items, gapAfterFirst: 60)
        await controller.verifyBlock()
        XCTAssertEqual(items.map(\.relocationCount), [0, 0], "the pointer is still down")

        pointerDown = false
        items[1].statusItemFrame = nil
        await controller.verifyBlock()
        XCTAssertEqual(items.map(\.relocationCount), [0, 0], "an item with no frame cannot be judged")
        XCTAssertEqual(store.integer(forKey: "PinchosStatusItemBlockGeneration"), 0)

        layOut(items, gapAfterFirst: 60)
        await controller.verifyBlock()
        XCTAssertEqual(items.map(\.relocationCount), [1, 1])
    }

    func testPersistedGenerationIsUsedOnLaunch() async {
        let factory = FakeManagedItemFactory()
        let suite = "pinchos-block-tests-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        store.set(7, forKey: "PinchosStatusItemBlockGeneration")
        let controller = StatusItemController(
            configPath: "/tmp/pinchos-test.toml",
            onReload: {},
            itemFactory: factory,
            statusItemHost: FakeStatusItemHost(),
            blockGenerationStore: store
        )
        addTeardownBlock { @MainActor in await controller.shutdown() }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        XCTAssertEqual(factory.created[0].placement.autosaveName, "pinchos.g7.item.alpha")
    }

    func testLifecycleMenuRendersGenericRowsWithoutExecutingCommands() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let config = ItemConfig(
            name: "alpha",
            run: "echo alpha",
            interval: .manual,
            menu: [
                MenuRowConfig(label: "Reset", value: "2026-09-07"),
                MenuRowConfig(label: "Pace", run: "touch /tmp/pinchos-menu-must-not-run")
            ]
        )
        await controller.apply(config: PinchosConfig(items: [config]))

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0], revealsDiagnostics: false)
        let titles = menu.items.map(\.title)

        XCTAssertTrue(titles.contains("Reset: 2026-09-07"))
        XCTAssertTrue(titles.contains("Pace: Loading…"))
        let staticRow = try XCTUnwrap(menu.items.first(where: { $0.title == "Reset: 2026-09-07" }))
        let dynamicRow = try XCTUnwrap(menu.items.first(where: { $0.title == "Pace: Loading…" }))
        XCTAssertFalse(staticRow.isEnabled)
        XCTAssertNil(staticRow.action)
        XCTAssertFalse(dynamicRow.isEnabled)
        XCTAssertNil(dynamicRow.action)
    }

    func testLifecycleMenuRendersEveryGenericRowShapeInDeclarationOrder() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in await controller.shutdown() }

        let config = ItemConfig(
            name: "alpha",
            run: "echo alpha",
            interval: .manual,
            menu: [
                MenuRowConfig(label: "Static", value: "ready"),
                MenuRowConfig(label: "Dynamic", run: "echo dynamic"),
                MenuRowConfig(label: "Action", action: "echo action"),
                MenuRowConfig(label: "Dynamic action", run: "echo dynamic", action: "echo action"),
                .separator,
            ]
        )
        await controller.apply(config: PinchosConfig(items: [config]))

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0], revealsDiagnostics: false)
        let rows = Array(menu.items.prefix(6))

        XCTAssertEqual(rows.map(\.title), [
            "Static: ready",
            "Dynamic: Loading…",
            "Action",
            "Dynamic action: Loading…",
            "",
            "Refresh Now",
        ])
        XCTAssertFalse(rows[0].isEnabled)
        XCTAssertFalse(rows[1].isEnabled)
        XCTAssertTrue(rows[2].isEnabled)
        XCTAssertTrue(rows[3].isEnabled)
        XCTAssertTrue(rows[2].action != nil)
        XCTAssertTrue(rows[3].action != nil)
        XCTAssertNil(rows[0].action)
        XCTAssertNil(rows[1].action)
        XCTAssertNil(rows[4].action)
    }

    func testLifecycleMenuOffersRefreshNowAndDelegatesToItem() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        factory.eventLog.clear()

        let refresh = try XCTUnwrap(menu.items.first(where: { $0.title == "Refresh Now" }))
        XCTAssertTrue(refresh.isEnabled)
        XCTAssertNotNil(refresh.representedObject)
        XCTAssertTrue(NSApplication.shared.sendAction(refresh.action!, to: refresh.target, from: refresh))
        XCTAssertEqual(factory.eventLog.events, ["refresh-now:alpha"])
        XCTAssertEqual(menu.items.first?.title, "Refresh Now")
        XCTAssertEqual(Array(menu.items.suffix(3).map(\.title)), ["Open Config", "Reload Config", "Quit Pinchos"])
    }

    func testLifecycleMenuOmitsDeprecatedHideAction() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        XCTAssertFalse(menu.items.contains { $0.title == "Hide" })
    }

    func testLifecycleMenuShowsRuntimeStateAndRunnerDiagnostics() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let attempt = Date(timeIntervalSince1970: 1_700_000_000)
        let execution = CommandExecution(
            terminalReason: .exited(code: 7),
            stdout: "full\nvalue\n",
            stderr: "diagnostic\n",
            stdoutBytesRead: 11,
            stderrBytesRead: 11,
            stdoutTruncated: false,
            stderrTruncated: false,
            duration: 0.25
        )
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: "full\nvalue\n",
            lastAttemptedAt: attempt,
            lastUpdatedAt: attempt.addingTimeInterval(-60),
            lastExecution: execution,
            staleAfter: 60,
            skippedRefreshes: 2,
            now: attempt
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)

        XCTAssertTrue(titles.contains("State: error"))
        // Menu titles use DiagnosticPreviewFormatter: newlines collapse to U+240A.
        XCTAssertTrue(titles.contains("Value: full \u{240A} value"))
        XCTAssertTrue(titles.contains("Last attempt: 2023-11-14T22:13:20Z"))
        XCTAssertTrue(titles.contains("Last success: 2023-11-14T22:12:20Z"))
        XCTAssertTrue(titles.contains("Stale: yes"))
        XCTAssertTrue(titles.contains("Last duration: 0.250s"))
        XCTAssertTrue(titles.contains("Last exit: 7"))
        XCTAssertTrue(titles.contains("Error: diagnostic"))
        XCTAssertTrue(titles.contains("Last exit code: 7"))
        XCTAssertTrue(titles.contains("stderr: diagnostic"))
        XCTAssertTrue(titles.contains("Skipped ticks: 2"))
        XCTAssertFalse(titles.contains("Delay: scheduler"))
    }

    func testLifecycleMenuShowsSchedulerDelayForAgeStaleValue() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let success = Date(timeIntervalSince1970: 1_700_000_000)
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: "72%",
            lastAttemptedAt: success,
            lastUpdatedAt: success,
            lastExecution: CommandExecution(
                terminalReason: .exited(code: 0),
                stdout: "72%",
                stderr: "",
                stdoutBytesRead: 3,
                stderrBytesRead: 0,
                stdoutTruncated: false,
                stderrTruncated: false,
                duration: 0.1
            ),
            staleAfter: 60,
            skippedRefreshes: 0,
            now: success.addingTimeInterval(180)
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("State: stale"))
        XCTAssertTrue(titles.contains("Stale: yes"))
        XCTAssertTrue(titles.contains("Delay: scheduler"))
        XCTAssertTrue(titles.contains("Last success: 2023-11-14T22:13:20Z"))
    }

    func testLifecycleMenuOmitsSchedulerDelayWhileAnAgedValueIsRefreshing() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let success = Date(timeIntervalSince1970: 1_700_000_000)
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: true,
            fullOutput: "72%",
            lastAttemptedAt: success.addingTimeInterval(180),
            lastUpdatedAt: success,
            lastExecution: CommandExecution(
                terminalReason: .exited(code: 0),
                stdout: "72%",
                stderr: "",
                stdoutBytesRead: 3,
                stderrBytesRead: 0,
                stdoutTruncated: false,
                stderrTruncated: false,
                duration: 0.1
            ),
            staleAfter: 60,
            skippedRefreshes: 0,
            now: success.addingTimeInterval(180),
            isRefreshing: true
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("State: running"))
        XCTAssertTrue(titles.contains("Stale: yes"))
        XCTAssertFalse(titles.contains("Delay: scheduler"))
    }

    func testCompactLifecycleMenuShowsOnlyActions() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let attempt = Date(timeIntervalSince1970: 1_700_000_000)
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: "full\nvalue\n",
            lastAttemptedAt: attempt,
            lastUpdatedAt: attempt.addingTimeInterval(-60),
            lastExecution: CommandExecution(
                terminalReason: .exited(code: 7),
                stdout: "full\nvalue\n",
                stderr: "diagnostic\n",
                stdoutBytesRead: 11,
                stderrBytesRead: 11,
                stdoutTruncated: false,
                stderrTruncated: false,
                duration: 0.25
            ),
            staleAfter: 60,
            skippedRefreshes: 2,
            now: attempt
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0], revealsDiagnostics: false)
        let titles = menu.items.map(\.title)

        // Refresh Now leads the top group; Hide sits directly under it.
        XCTAssertEqual(Array(titles.prefix(1)), ["Refresh Now"])
        // Collapse Pinchos lives in the shared bottom group, below Reload Config.
        XCTAssertEqual(Array(titles.suffix(3)), ["Open Config", "Reload Config", "Quit Pinchos"])
        // No runtime state, diagnostics, or value summary appears.
        XCTAssertFalse(titles.contains(where: { $0.hasPrefix("State:") }))
        XCTAssertFalse(titles.contains(where: { $0.hasPrefix("Value:") }))
        XCTAssertFalse(titles.contains(where: { $0.hasPrefix("Last attempt:") }))
        XCTAssertFalse(titles.contains(where: { $0.hasPrefix("Skipped ticks:") }))
        XCTAssertFalse(titles.contains(where: { $0.hasPrefix("Scheduler:") }))
        XCTAssertFalse(titles.contains(where: { $0.hasPrefix("Copy Full") }))
        XCTAssertFalse(titles.contains("Delay: scheduler"))
        XCTAssertFalse(titles.contains("full \u{240A} value \u{b7} failed \u{b7} showing last good value"))
    }

    func testLifecycleMenuPlacesDeclarativeActionsBeforeGlobalActions() async throws {
        let toml = """
        [item.codex]
        run = "echo value"

        [[item.codex.menu]]
        label = "Open usage"
        action = "open https://example.com/usage"
        """
        let config = try ConfigParser.parse(toml)
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: config)
        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)

        XCTAssertEqual(Array(titles.prefix(3)), ["Open usage", "", "Refresh Now"])
        XCTAssertTrue(titles.contains("Open usage"))
        XCTAssertTrue(titles.contains("Refresh Now"))
        XCTAssertEqual(Array(titles.suffix(3)), ["Open Config", "Reload Config", "Quit Pinchos"])
    }

    func testLifecycleMenuInvokesDeclarativeActionsInOrder() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let config = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [
                MenuRowConfig(label: "Open usage", action: "echo usage")
            ]
        )

        await controller.apply(config: PinchosConfig(items: [config]))
        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        factory.eventLog.clear()

        for title in ["Open usage"] {
            let action = try XCTUnwrap(menu.items.first(where: { $0.title == title }))
            XCTAssertTrue(NSApplication.shared.sendAction(action.action!, to: action.target, from: action))
        }

        let refresh = try XCTUnwrap(menu.items.first(where: { $0.title == "Refresh Now" }))
        XCTAssertTrue(NSApplication.shared.sendAction(refresh.action!, to: refresh.target, from: refresh))
        XCTAssertEqual(factory.eventLog.events, ["action:0", "refresh-now:codex"])
    }

    func testLifecycleMenuShowsDynamicMenuSourceFreshnessDistinctFromSchedulerDelay() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let config = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .scheduled(60),
            menu: [
                MenuRowConfig(label: "Pace", run: "echo pace", cache: 60),
                MenuRowConfig(label: "Failed", run: "false", cache: 60)
            ]
        )
        await controller.apply(config: PinchosConfig(items: [config]))
        let success = Date(timeIntervalSince1970: 1_700_000_000)
        factory.created[0].menuRowRuntimeSnapshotValues[0] = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: "72%",
            lastAttemptedAt: success,
            lastUpdatedAt: success,
            lastExecution: CommandExecution(
                terminalReason: .exited(code: 0),
                stdout: "72%",
                stderr: "",
                stdoutBytesRead: 3,
                stderrBytesRead: 0,
                stdoutTruncated: false,
                stderrTruncated: false,
                duration: 0.1
            ),
            staleAfter: 60,
            skippedRefreshes: 0,
            now: success.addingTimeInterval(180)
        )
        factory.created[0].menuRowRuntimeSnapshotValues[1] = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: "old",
            lastAttemptedAt: success.addingTimeInterval(180),
            lastUpdatedAt: success,
            lastExecution: CommandExecution(
                terminalReason: .exited(code: 1),
                stdout: "old",
                stderr: "pace failed\n",
                stdoutBytesRead: 3,
                stderrBytesRead: 12,
                stdoutTruncated: false,
                stderrTruncated: false,
                duration: 0.1
            ),
            staleAfter: 60,
            skippedRefreshes: 0,
            now: success.addingTimeInterval(180)
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)

        XCTAssertTrue(titles.contains("Value \"Pace\": State: stale"))
        XCTAssertTrue(titles.contains("Value \"Pace\": Last attempt: 2023-11-14T22:13:20Z"))
        XCTAssertTrue(titles.contains("Value \"Pace\": Last success: 2023-11-14T22:13:20Z"))
        XCTAssertTrue(titles.contains("Value \"Pace\": Delay: scheduler"))
        XCTAssertFalse(titles.contains("Value \"Failed\": Delay: scheduler"))
        XCTAssertTrue(titles.contains("Value \"Failed\": State: error"))
        XCTAssertTrue(titles.contains("Value \"Failed\": Last exit: 1"))
        XCTAssertTrue(titles.contains("Value \"Failed\": Error: pace failed"))
        XCTAssertEqual(Array(titles.suffix(3)), ["Open Config", "Reload Config", "Quit Pinchos"])
    }

    func testLifecycleMenuBoundsLargeDynamicMenuDiagnosticOutput() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let config = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [MenuRowConfig(label: "Pace", run: "echo pace", cache: 60)]
        )
        await controller.apply(config: PinchosConfig(items: [config]))
        let hugeOutput = (1...5000).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let hugeError = String(repeating: "e", count: 64 * 1024)
        factory.created[0].menuRowRuntimeSnapshotValues[0] = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: hugeOutput,
            lastAttemptedAt: Date(),
            lastUpdatedAt: Date(),
            lastExecution: CommandExecution(
                terminalReason: .exited(code: 1),
                stdout: hugeOutput,
                stderr: hugeError,
                stdoutBytesRead: hugeOutput.utf8.count,
                stderrBytesRead: hugeError.utf8.count,
                stdoutTruncated: false,
                stderrTruncated: false,
                duration: 0.1
            ),
            staleAfter: 60,
            skippedRefreshes: 0,
            now: Date()
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)
        let valueTitle = try XCTUnwrap(titles.first(where: { $0.hasPrefix("Value \"Pace\": Value: ") }))
        XCTAssertLessThan(valueTitle.utf8.count, 1024)
        XCTAssertFalse(valueTitle.contains("\n"))
        XCTAssertTrue(valueTitle.contains("5000 line"))

        let totalTitleBytes = menu.items.reduce(0) { $0 + $1.title.utf8.count }
        XCTAssertLessThan(totalTitleBytes, 16 * 1024)

        let copyOutput = try XCTUnwrap(menu.items.first(where: { $0.title == "Copy \"Pace\" Output" }))
        XCTAssertTrue(NSApplication.shared.sendAction(copyOutput.action!, to: copyOutput.target, from: copyOutput))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), hugeOutput)
        XCTAssertEqual(Array(titles.suffix(3)), ["Open Config", "Reload Config", "Quit Pinchos"])
    }

    func testLifecycleMenuShowsDeclarativeActionDiagnostics() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let config = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [MenuRowConfig(label: "Fail action", action: "exit 7")]
        )
        await controller.apply(config: PinchosConfig(items: [config]))
        let execution = CommandExecution(
            terminalReason: .exited(code: 7),
            stdout: "",
            stderr: "action-error\n",
            stdoutBytesRead: 0,
            stderrBytesRead: 13,
            stdoutTruncated: false,
            stderrTruncated: false,
            duration: 0.1
        )
        factory.created[0].menuRowSnapshotValues = [
            CommandRunnerSnapshot(isRunning: false, lastExecution: execution, skippedRefreshes: 2)
        ]

        let build = await controller.makeLifecycleMenuBuild(forManagedItem: factory.created[0])
        XCTAssertTrue(build.isCurrent)
        let titles = build.menu.items.map(\.title)

        XCTAssertTrue(titles.contains("Action \"Fail action\": waiting"))
        XCTAssertTrue(titles.contains("Action \"Fail action\": last exit code: 7"))
        XCTAssertTrue(titles.contains("Action \"Fail action\": stderr: action-error"))
        XCTAssertTrue(titles.contains("Action \"Fail action\": skipped invocations: 2"))
    }

    func testDiagnosticsMenuDiscardsRowShorteningReloadCommittedDuringRunnerSnapshot() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let original = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [
                MenuRowConfig(label: "Old first", action: "echo old-first"),
                MenuRowConfig(label: "Old second", action: "echo old-second")
            ]
        )
        await controller.apply(config: PinchosConfig(items: [original]))
        let item = factory.created[0]
        let runnerSnapshot = CommandRunnerSnapshot(isRunning: false, lastExecution: nil, skippedRefreshes: 0)
        item.menuRowSnapshotValues = [runnerSnapshot, runnerSnapshot]
        item.blocksMenuRowSnapshot = true

        let snapshotStarted = Task { @MainActor in
            await item.waitForMenuRowSnapshotStart()
        }
        let buildTask = Task { @MainActor in
            await controller.makeLifecycleMenuBuild(forManagedItem: item)
        }
        await snapshotStarted.value

        let shortened = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [MenuRowConfig(label: "Replacement", action: "echo replacement")]
        )
        await controller.apply(config: PinchosConfig(items: [shortened]))
        item.releaseMenuRowSnapshot()
        let build = await buildTask.value

        XCTAssertFalse(build.isCurrent)
        XCTAssertTrue(build.menu.items.isEmpty)
        XCTAssertEqual(item.menuRowSnapshotCalls, [0])
    }

    func testDiagnosticsMenuDiscardsSameLengthRowReplacementCommittedDuringRunnerSnapshot() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let original = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [
                MenuRowConfig(label: "Old first", action: "echo old-first"),
                MenuRowConfig(label: "Old second", action: "echo old-second")
            ]
        )
        await controller.apply(config: PinchosConfig(items: [original]))
        let item = factory.created[0]
        let runnerSnapshot = CommandRunnerSnapshot(isRunning: false, lastExecution: nil, skippedRefreshes: 0)
        item.menuRowSnapshotValues = [runnerSnapshot, runnerSnapshot]
        item.blocksMenuRowSnapshot = true

        let snapshotStarted = Task { @MainActor in
            await item.waitForMenuRowSnapshotStart()
        }
        let buildTask = Task { @MainActor in
            await controller.makeLifecycleMenuBuild(forManagedItem: item)
        }
        await snapshotStarted.value

        let replacement = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [
                MenuRowConfig(label: "New first", action: "echo new-first"),
                MenuRowConfig(label: "New second", action: "echo new-second")
            ]
        )
        await controller.apply(config: PinchosConfig(items: [replacement]))
        item.releaseMenuRowSnapshot()
        let build = await buildTask.value

        XCTAssertFalse(build.isCurrent)
        XCTAssertTrue(build.menu.items.isEmpty)
        XCTAssertEqual(item.menuRowSnapshotCalls, [0])
    }

    func testDiagnosticsMenuDiscardsShorterReplacementCommittedDuringPrepareSettlement() async throws {
        try await assertDiagnosticsMenuDiscardsReplacementDuringPrepareSettlement(
            replacementMenu: [MenuRowConfig(label: "Replacement", action: "echo replacement")]
        )
    }

    func testDiagnosticsMenuDiscardsSameLengthReplacementCommittedDuringPrepareSettlement() async throws {
        try await assertDiagnosticsMenuDiscardsReplacementDuringPrepareSettlement(
            replacementMenu: [
                MenuRowConfig(label: "New first", action: "echo new-first"),
                MenuRowConfig(label: "New second", action: "echo new-second")
            ]
        )
    }

    private func assertDiagnosticsMenuDiscardsReplacementDuringPrepareSettlement(
        replacementMenu: [MenuRowConfig]
    ) async throws {
        let factory = FakeManagedItemFactory()
        let host = FakeStatusItemHost()
        let controller = makeController(factory: factory, statusItemHost: host)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let statusItem = NSStatusItem()
        factory.statusItemToOwn = statusItem
        let original = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [
                MenuRowConfig(label: "Old first", action: "echo old-first"),
                MenuRowConfig(label: "Old second", action: "echo old-second")
            ]
        )
        await controller.apply(config: PinchosConfig(items: [original]))
        let item = factory.created[0]
        let firstToken = try XCTUnwrap(item.menuRowActionToken(at: 0))
        let secondToken = try XCTUnwrap(item.menuRowActionToken(at: 1))
        XCTAssertFalse(firstToken === secondToken, "rows must not share one action token")
        let runnerSnapshot = CommandRunnerSnapshot(isRunning: false, lastExecution: nil, skippedRefreshes: 0)
        item.menuRowSnapshotValues = [runnerSnapshot, runnerSnapshot]
        item.blocksMenuRowSnapshot = true
        item.blocksPrepareUpdate = true

        let replacement = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: replacementMenu
        )
        let applyTask = Task { @MainActor in
            await controller.apply(config: PinchosConfig(items: [replacement]))
        }
        await item.waitForPrepareUpdateStart()
        let menuTask = controller.requestDiagnosticsMenu(for: statusItem)
        await item.waitForMenuRowSnapshotStart()

        item.releasePrepareUpdate()
        await applyTask.value
        XCTAssertEqual(item.configurationRevision, 2, "prepare and commit must be distinct revision steps")
        let replacementToken = try XCTUnwrap(item.menuRowActionToken(at: 0))
        XCTAssertFalse(firstToken === replacementToken, "committing replacement rows must replace their action tokens")
        item.releaseMenuRowSnapshot()
        let build = await menuTask.value

        XCTAssertFalse(build.isCurrent)
        XCTAssertTrue(build.menu.items.isEmpty)
        XCTAssertEqual(host.presented, 0)
        XCTAssertEqual(item.menuRowSnapshotCalls, [0])
    }

    func testEnabledItemMenuLeavesActionsEnabledAndOmitsDisabledState() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)

        let refresh = try XCTUnwrap(menu.items.first(where: { $0.title == "Refresh Now" }))
        XCTAssertTrue(refresh.isEnabled)
        XCTAssertFalse(titles.contains("Disabled: yes"))
    }

    func testNoOpReloadLeavesManagedItemsUntouched() async {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        let config = PinchosConfig(items: [item("alpha"), item("beta")])

        await controller.apply(config: config)
        let initialItems = factory.created
        factory.eventLog.clear()

        await controller.apply(config: config)

        XCTAssertEqual(factory.created.count, initialItems.count)
        XCTAssertTrue(factory.eventLog.events.isEmpty)
        XCTAssertTrue(zip(initialItems, factory.created).allSatisfy { $0 === $1 })
    }

    func testModifyUpdatesOnlyTheChangedManagedItem() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta")]))
        let alpha = try XCTUnwrap(factory.created.first(where: { $0.config.name == "alpha" }))
        let beta = try XCTUnwrap(factory.created.first(where: { $0.config.name == "beta" }))
        factory.eventLog.clear()

        await controller.apply(
            config: PinchosConfig(items: [item("alpha"), item("beta", run: "echo changed")])
        )

        XCTAssertTrue(factory.created.contains { $0 === alpha })
        XCTAssertTrue(factory.created.contains { $0 === beta })
        XCTAssertEqual(factory.eventLog.events, [
            "prepare-update:beta",
            "commit-update:beta"
        ])
        XCTAssertEqual(beta.config.run, "echo changed")
    }

    func testIconSourceChangeUpdatesExistingItemInPlace() async {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [
            ItemConfig(name: "alpha", run: "echo alpha", interval: .scheduled(60), icon: "/tmp/a.svg")
        ]))
        let original = factory.created[0]
        factory.eventLog.clear()

        await controller.apply(config: PinchosConfig(items: [
            ItemConfig(name: "alpha", run: "echo alpha", interval: .scheduled(60), symbol: "chart.bar.fill")
        ]))

        XCTAssertTrue(factory.created[0] === original)
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(factory.eventLog.events, [
            "prepare-update:alpha",
            "commit-update:alpha"
        ])
        XCTAssertEqual(original.config.iconSource, .symbol("chart.bar.fill"))
    }

    func testLifecycleMenuSurfacesUnavailableSymbolDiagnostic() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [
            ItemConfig(name: "alpha", run: "echo alpha", interval: .manual, symbol: "missing.symbol")
        ]))
        factory.created[0].iconDiagnosticNote = "symbol 'missing.symbol' is unavailable on this macOS version; rendering text-only"

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        XCTAssertTrue(menu.items.contains(where: {
            $0.title.contains("unavailable") && $0.title.contains("missing.symbol")
        }))
    }

    func testAddAndRemoveCommitAfterAllPreparation() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta")]))
        let alpha = try XCTUnwrap(factory.created.first(where: { $0.config.name == "alpha" }))
        let beta = try XCTUnwrap(factory.created.first(where: { $0.config.name == "beta" }))
        factory.eventLog.clear()

        await controller.apply(
            config: PinchosConfig(items: [item("gamma"), item("alpha", run: "echo changed")])
        )

        XCTAssertTrue(factory.created.contains { $0 === alpha })
        XCTAssertTrue(beta !== factory.created[2])
        XCTAssertEqual(factory.created[2].config.name, "gamma")
        XCTAssertFalse(factory.created[2].initiallyVisible)
        XCTAssertEqual(Set(factory.eventLog.events.prefix(2)), [
            "prepare-update:alpha",
            "prepare-removal:beta"
        ])
        XCTAssertEqual(factory.eventLog.events.suffix(3), [
            "commit-removal:beta",
            "commit-update:alpha",
            "activate:gamma"
        ])
    }

    func testCreatesNativeItemsInReverseConfigOrderForLeftToRightMenuBarOrder() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        let config = try ConfigParser.parse("""
        [item.zebra]
        run = "echo z"

        [item.apple]
        run = "echo a"
        """)
        XCTAssertEqual(config.items.map(\.name), ["zebra", "apple"])

        await controller.apply(config: config)

        XCTAssertEqual(factory.created.map(\.config.name), ["apple", "zebra"])
    }

    func testPrefixAdditionsCreateInReverseOrderWithoutRebuilding() async {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta")]))
        factory.eventLog.clear()

        await controller.apply(config: PinchosConfig(items: [
            item("gamma"),
            item("delta"),
            item("alpha"),
            item("beta")
        ]))

        XCTAssertEqual(factory.created.suffix(2).map(\.config.name), ["delta", "gamma"])
        XCTAssertEqual(factory.eventLog.events, ["activate:gamma", "activate:delta"])
    }

    func testReorderRebuildsAllManagedItemsInOneCommit() async {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        await controller.apply(config: PinchosConfig(items: [item("alpha"), item("beta")]))
        let oldItems = factory.created
        factory.eventLog.clear()

        await controller.apply(config: PinchosConfig(items: [item("beta"), item("alpha")]))

        let newItems = Array(factory.created.dropFirst(2))
        XCTAssertFalse(newItems[0] === oldItems[0])
        XCTAssertFalse(newItems[1] === oldItems[1])
        XCTAssertEqual(newItems.map(\.config.name), ["alpha", "beta"])
        XCTAssertTrue(newItems.allSatisfy { !$0.initiallyVisible })
        // prepareRemoval for old items is fanned out via `withTaskGroup`
        // (see LifecycleSettlement.swift), so alpha/beta may settle in
        // either order; only the deterministic, sequentially-driven suffix
        // (commit-removal, activate) has a fixed order.
        XCTAssertEqual(Set(factory.eventLog.events.prefix(2)), [
            "prepare-removal:alpha",
            "prepare-removal:beta"
        ])
        XCTAssertEqual(factory.eventLog.events.suffix(4), [
            "commit-removal:alpha",
            "commit-removal:beta",
            "activate:beta",
            "activate:alpha"
        ])
    }

    /// Issue #54: removing many items whose `prepareRemoval` each require T
    /// to settle must complete in approximately T, not N*T, proving
    /// cancellation across items is fired and awaited concurrently under one
    /// shared deadline rather than one item after another.
    func testReorderRebuildCancelsAllOldItemsConcurrentlyNotSequentially() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        let itemNames = ["alpha", "beta", "gamma", "delta"]
        await controller.apply(config: PinchosConfig(items: itemNames.map { item($0) }))
        for created in factory.created {
            created.settlementDelay = .milliseconds(150)
        }

        let clock = ContinuousClock()
        let started = clock.now
        // Reordering forces `rebuild(with:)`, which prepares every old item
        // for removal before replacing them.
        await controller.apply(config: PinchosConfig(items: itemNames.reversed().map { item($0) }))
        let elapsed = started.duration(to: clock.now)

        XCTAssertLessThan(
            elapsed, .milliseconds(150) * itemNames.count * 3 / 4,
            "4 items at 150ms settle time each must not sum to ~600ms if prepared concurrently"
        )
    }

    /// Same proof as above for `shutdownNow()`: tearing down N items that
    /// each take T to settle must complete near T, not N*T.
    func testShutdownTearsDownAllItemsConcurrentlyNotSequentially() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)

        let itemNames = ["alpha", "beta", "gamma", "delta"]
        await controller.apply(config: PinchosConfig(items: itemNames.map { item($0) }))
        for created in factory.created {
            created.settlementDelay = .milliseconds(150)
        }

        let clock = ContinuousClock()
        let started = clock.now
        await controller.shutdown()
        let elapsed = started.duration(to: clock.now)

        XCTAssertLessThan(
            elapsed, .milliseconds(150) * itemNames.count * 3 / 4,
            "4 items at 150ms settle time each must not sum to ~600ms during shutdown if torn down concurrently"
        )
    }

    /// Same proof for a live reload that both updates and removes items in
    /// one operation: `apply(diff:)` must fire and await both concurrently.
    func testReloadCancelsChangedAndRemovedItemsConcurrentlyNotSequentially() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [
            item("alpha"), item("beta"), item("gamma"), item("delta")
        ]))
        for created in factory.created {
            created.settlementDelay = .milliseconds(150)
        }

        let clock = ContinuousClock()
        let started = clock.now
        // alpha/beta change (prepareUpdate), gamma/delta are removed
        // (prepareRemoval): four settlement waits that must overlap.
        await controller.apply(config: PinchosConfig(items: [
            item("alpha", run: "echo changed-alpha"),
            item("beta", run: "echo changed-beta")
        ]))
        let elapsed = started.duration(to: clock.now)

        XCTAssertLessThan(
            elapsed, .milliseconds(150) * 4 * 3 / 4,
            "changed and removed items settling at 150ms each must overlap, not sum"
        )
    }

    func testLifecycleMenuBoundsAPathologicalValueAndOffersCopyFullOutput() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let hugeOutput = (1...5000).map { "line \($0)" }.joined(separator: "\n") + "\n"
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: hugeOutput,
            lastAttemptedAt: nil,
            lastUpdatedAt: Date(),
            lastExecution: nil,
            staleAfter: nil,
            skippedRefreshes: 0,
            now: Date()
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)

        let valueTitle = try XCTUnwrap(titles.first(where: { $0.hasPrefix("Value: ") }))
        XCTAssertLessThan(valueTitle.utf8.count, 1024, "a pathological value must not become a pathological menu title")
        XCTAssertFalse(valueTitle.contains("\n"), "the menu title must never contain a raw newline")
        XCTAssertTrue(valueTitle.contains("5000 line"), "the truncation marker must report the true original line count")

        let copyItem = try XCTUnwrap(menu.items.first(where: { $0.title == "Copy Full Output" }))
        XCTAssertTrue(NSApplication.shared.sendAction(copyItem.action!, to: copyItem.target, from: copyItem))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), hugeOutput, "copy must retrieve the exact retained text, not the preview")

        XCTAssertEqual(Array(titles.suffix(3)), ["Open Config", "Reload Config", "Quit Pinchos"], "global actions must stay reachable regardless of output size")
    }

    func testLifecycleMenuValuePreviewIsAccessibleWhenTruncated() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: String(repeating: "x", count: 64 * 1024),
            lastAttemptedAt: nil,
            lastUpdatedAt: Date(),
            lastExecution: nil,
            staleAfter: nil,
            skippedRefreshes: 0,
            now: Date()
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let valueItem = try XCTUnwrap(menu.items.first(where: { $0.title.hasPrefix("Value: ") }))

        XCTAssertNotNil(valueItem.accessibilityLabel())
        XCTAssertNotNil(valueItem.accessibilityHelp())
    }

    func testLifecycleMenuOmitsCopyActionsWhenOutputAndErrorAreEmpty() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: "",
            lastAttemptedAt: nil,
            lastUpdatedAt: Date(),
            lastExecution: nil,
            staleAfter: nil,
            skippedRefreshes: 0,
            now: Date()
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)

        XCTAssertFalse(titles.contains("Copy Full Output"))
        XCTAssertFalse(titles.contains("Copy Full Error"))
    }

    func testLifecycleMenuOffersCopyFullErrorWhenLastExecutionFailedWithStderr() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let execution = CommandExecution(
            terminalReason: .exited(code: 1),
            stdout: "",
            stderr: "boom\nsecond line\n",
            stdoutBytesRead: 0,
            stderrBytesRead: 18,
            stdoutTruncated: false,
            stderrTruncated: false,
            duration: 0.01
        )
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: nil,
            lastAttemptedAt: Date(),
            lastUpdatedAt: nil,
            lastExecution: execution,
            staleAfter: nil,
            skippedRefreshes: 0,
            now: Date()
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let copyItem = try XCTUnwrap(menu.items.first(where: { $0.title == "Copy Full Error" }))
        XCTAssertTrue(NSApplication.shared.sendAction(copyItem.action!, to: copyItem.target, from: copyItem))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "boom\nsecond line\n")
    }

    func testLifecycleMenuSanitizesControlCharactersInValuePreviewAndKeepsGlobalActionsIntact() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let adversarial = "Open Config\u{0000}Reload Config\u{0007}Quit Pinchos\r\n" + String(repeating: "\r\n", count: 20)
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: adversarial,
            lastAttemptedAt: nil,
            lastUpdatedAt: Date(),
            lastExecution: nil,
            staleAfter: nil,
            skippedRefreshes: 0,
            now: Date()
        )

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])
        let titles = menu.items.map(\.title)
        let valueTitle = try XCTUnwrap(titles.first(where: { $0.hasPrefix("Value: ") }))

        XCTAssertFalse(valueTitle.contains("\u{0000}"))
        XCTAssertFalse(valueTitle.contains("\n"))
        XCTAssertEqual(titles.filter { $0 == "Open Config" }.count, 1, "adversarial output must not fake a second global action")
        XCTAssertEqual(Array(titles.suffix(3)), ["Open Config", "Reload Config", "Quit Pinchos"])
    }

    func testLifecycleMenuOffersPerActionCopyOutputAndError() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let config = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [MenuRowConfig(label: "Fail action", action: "exit 7")]
        )
        await controller.apply(config: PinchosConfig(items: [config]))
        let execution = CommandExecution(
            terminalReason: .exited(code: 7),
            stdout: "action stdout\n",
            stderr: "action-error\n",
            stdoutBytesRead: 14,
            stderrBytesRead: 13,
            stdoutTruncated: false,
            stderrTruncated: false,
            duration: 0.1
        )
        factory.created[0].menuRowSnapshotValues = [
            CommandRunnerSnapshot(isRunning: false, lastExecution: execution, skippedRefreshes: 0)
        ]

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])

        let copyOutput = try XCTUnwrap(menu.items.first(where: { $0.title == "Copy \"Fail action\" Output" }))
        XCTAssertTrue(NSApplication.shared.sendAction(copyOutput.action!, to: copyOutput.target, from: copyOutput))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "action stdout\n")

        let copyError = try XCTUnwrap(menu.items.first(where: { $0.title == "Copy \"Fail action\" Error" }))
        XCTAssertTrue(NSApplication.shared.sendAction(copyError.action!, to: copyError.target, from: copyError))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "action-error\n")
    }

    /// Deterministic architectural half of the P4 "menu construction latency"
    /// budget (issue #53): rather than a wall-clock assertion (which this
    /// repo deliberately avoids in hosted CI -- see docs/performance.md),
    /// this proves the thing that actually bounds AppKit's per-open layout
    /// work is structural: the combined size of every menu item title stays
    /// a small, fixed budget no matter how large the retained output is,
    /// because every output-derived title routes through
    /// `DiagnosticPreviewFormatter` instead of embedding the raw string.
    /// Exercises pathological retained output simultaneously across the
    /// primary value, primary stderr, and a menu action's stdout/stderr.
    /// The menu is still cheap to lay out,
    /// and the exact retained text for each stream remains reachable through
    /// its own Copy action.
    func testMenuConstructionCostIsBoundedIndependentOfRetainedOutput() async throws {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }
        let config = ItemConfig(
            name: "codex",
            run: "echo value",
            interval: .manual,
            menu: [MenuRowConfig(label: "Noisy action", action: "false")]
        )
        await controller.apply(config: PinchosConfig(items: [config]))

        let pathologicalOutputBytes = 4 * 1024 * 1024
        let maximalValue = String(repeating: "v", count: pathologicalOutputBytes)
        let maximalStderr = String(repeating: "e", count: pathologicalOutputBytes)
        let execution = CommandExecution(
            terminalReason: .exited(code: 1),
            stdout: maximalValue,
            stderr: maximalStderr,
            stdoutBytesRead: pathologicalOutputBytes,
            stderrBytesRead: pathologicalOutputBytes,
            stdoutTruncated: false,
            stderrTruncated: false,
            duration: 0.1
        )
        factory.created[0].runtimeSnapshotValue = ItemRuntimeSnapshot(
            isRunning: false,
            fullOutput: maximalValue,
            lastAttemptedAt: Date(),
            lastUpdatedAt: Date(),
            lastExecution: execution,
            staleAfter: nil,
            skippedRefreshes: 0,
            now: Date()
        )
        factory.created[0].menuRowSnapshotValues = [
            CommandRunnerSnapshot(isRunning: false, lastExecution: execution, skippedRefreshes: 0)
        ]

        let menu = await controller.makeLifecycleMenu(forManagedItem: factory.created[0])

        let totalTitleBytes = menu.items.reduce(0) { $0 + $1.title.utf8.count }
        XCTAssertLessThan(
            totalTitleBytes, 16 * 1024,
            "the combined size of every menu title must stay a small fixed budget regardless of multi-megabyte retained output"
        )
        XCTAssertEqual(Array(menu.items.suffix(3).map(\.title)), ["Open Config", "Reload Config", "Quit Pinchos"])

        let copyOutput = try XCTUnwrap(menu.items.first(where: { $0.title == "Copy Full Output" }))
        NSApplication.shared.sendAction(copyOutput.action!, to: copyOutput.target, from: copyOutput)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string)?.utf8.count, pathologicalOutputBytes)
    }

    func testInvalidReloadRetainsLastGoodItemsAndCorrectedReloadApplies() async {
        let factory = FakeManagedItemFactory()
        let controller = makeController(factory: factory)
        addTeardownBlock { @MainActor in
            await controller.shutdown()
        }

        await controller.apply(config: PinchosConfig(items: [item("alpha")]))
        let lastGoodItem = factory.created[0]
        factory.eventLog.clear()

        await controller.showParseError(String(describing: ConfigParseError(message: "item.alpha.intervall: unknown key", line: 4)))

        XCTAssertTrue(factory.created[0] === lastGoodItem)
        XCTAssertTrue(factory.eventLog.events.isEmpty)

        await controller.apply(config: PinchosConfig(items: [item("beta")]))

        XCTAssertEqual(factory.created.map(\.config.name), ["alpha", "beta"])
        XCTAssertEqual(factory.eventLog.events, [
            "prepare-removal:alpha",
            "commit-removal:alpha",
            "activate:beta"
        ])
    }
}
