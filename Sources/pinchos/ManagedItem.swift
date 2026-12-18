import AppKit
import PinchosCore

private final class ManagedItemSourceClock: CommandSourceClock, @unchecked Sendable {
    private let read: () -> Date

    init(read: @escaping () -> Date) {
        self.read = read
    }

    func now() -> Date { read() }
}

@MainActor
final class ManagedItem: ManagedItemLifecycle {
    private(set) var statusItem: NSStatusItem?
    private var placement: StatusItemPlacement?
    private let statusItemFactory: @MainActor (StatusItemPlacement?) -> NSStatusItem?
    private(set) var renderedTitle: String
    private(set) var renderedButtonTitle: String = ""
    private(set) var isVisible = true
    private(set) var commandConfig: CommandItemConfig
    var config: ItemConfig { commandConfig }
    private(set) var menuRows: [MenuRowConfig]
    private(set) var iconIsLoaded = false
    private(set) var iconDiagnosticNote: String?
    private let iconRenderer: StatusItemIconRenderer
    private var primarySource: CommandSource
    private var menuRowRunners: [Int: CommandRunner]
    private var menuRowSources: [Int: CommandSource]
    private var primarySourceLease: CommandSourceLease
    private var menuRowSourceLeases: [Int: CommandSourceLease]
    private var menuRowCaches: [Int: CachedValue] = [:]
    private var menuRowRefreshTasks: [Int: Task<Void, Never>] = [:]
    private var menuRowRefreshTokens: [Int: UUID] = [:]
    private var menuRowTimerTokens: [Int: CommandScheduler.ItemToken] = [:]
    private let sourceClock: ManagedItemSourceClock
    private let sourceRegistry: CommandSourceRegistry
    /// The one application-scoped `CommandScheduler` bounding this item's
    /// scheduled refreshes, manual refreshes, and command actions alongside
    /// every other item's, replacing the per-item `DispatchQueue`/
    /// `DispatchSourceTimer` this class used to own.
    private let scheduler: CommandScheduler
    private var refreshTimerToken: CommandScheduler.ItemToken?
    /// The primary flight a new refresh request coalesces into: set when a
    /// request is admitted and cleared as soon as `primarySource.refresh()`
    /// returns, so it covers only the queued or running command. A request
    /// in that window is recorded as coalesced/skipped instead of
    /// enqueuing a second waiter. The flight's post-run snapshot and
    /// presentation tail is outside the window, so a Refresh Now or tick
    /// that lands there starts a new command (issue #203).
    private var pendingRefreshPermitTask: Task<Void, Never>?
    /// Identifies the flight `pendingRefreshPermitTask` belongs to, so a
    /// finishing flight never clears a newer one.
    private var pendingRefreshFlightID: UInt64?
    private var nextRefreshFlightID: UInt64 = 0
    /// The newest primary flight including its presentation tail; tests
    /// await it through `awaitPrimaryRefreshForTesting`.
    private var latestRefreshFlightTask: Task<Void, Never>?
    private var presentationUpdateTask: Task<Void, Never>?
    private var pendingActionPermitTasks: [Int: Task<Void, Never>] = [:]
    private weak var menuDelegate: StatusItemMenuDelegate?
    private let now: () -> Date
    private var lifecycle: Lifecycle = .live
    private var configurationGeneration = 0
    private var configurationRevisionValue: UInt64 = 0
    /// Replaced whenever a commit swaps the primary source or the menu rows,
    /// so a Refresh Now from a menu built before that commit is rejected.
    private var refreshSources = RefreshSourcesToken()
    private var pendingRefreshInvocations = 0
    private var refreshInvocationsDrained: CheckedContinuation<Void, Never>?
    private var pendingActionInvocations = 0
    private var actionInvocationsDrained: CheckedContinuation<Void, Never>?
    private var lastSuccessfulOutput: String?
    private var lastAttemptedAt: Date?
    private var lastUpdatedAt: Date?
    private var lastSuccessfulTitle: String?
    /// Settle revision of the newest cache entry this item has painted.
    /// Revisions are monotonic within one source; a replacement source starts
    /// this ordering domain over in `commitPreparedUpdate`.
    private var lastPaintedPrimarySettledRevision: UInt64 = 0
    /// Incremented when a commit replaces the primary source. Snapshot
    /// readers capture it with the source cache so a resumed read from the
    /// prior source cannot enter the replacement's revision domain.
    private var primaryPaintDomainGeneration: UInt64 = 0
    private(set) var renderedAccessibilityLabel = "unavailable"
    private var statusItemSuppressed = false

    /// Test-only seam that pauses a queued action invocation after it has been
    /// accepted (bookkeeping incremented) but before it re-checks lifecycle state
    /// and touches its captured runner. This lets tests deterministically land a
    /// config reload or removal in the acceptance-to-start window without racing
    /// on timing. Production code always passes `nil`, so this is a no-op outside
    /// tests.
    var actionInvocationTestGate: (() async -> Void)?

    /// Test-only seam awaited after a primary flight's command settled and
    /// its post-run snapshot was read, before that snapshot is mirrored into
    /// submenu rows and painted. Tests hold it to land a Refresh Now or tick inside that
    /// presentation tail deterministically. Production code leaves it `nil`.
    var primaryRefreshTailTestGate: (() async -> Void)?

    /// Test-only seam awaited after a non-flight runtime snapshot has read the
    /// source cache, before adopting or painting it. Tests hold it to commit a
    /// newer primary flight in that suspension window deterministically.
    /// Production code leaves it `nil`.
    var runtimeSnapshotTestGate: (() async -> Void)?

    /// Count of paints `settleRefreshFlight` has rendered, so tests can prove
    /// each exit path from a flight ends with exactly one settle paint.
    private(set) var settledFlightPaintCountForTesting = 0

    /// Test-only seam awaited alongside each runner's real cancellation during
    /// `prepareUpdate`/`prepareRemoval`, keyed by role ("primary" or
    /// "action:<index>"). Real runner cancellation is normally too fast to
    /// distinguish concurrent from sequential execution in a test; this lets
    /// tests inject a controllable settle time per role and prove that all
    /// roles for one item are cancelled concurrently -- every role starts
    /// before any role settles, rather than settling one after another.
    /// Production code always leaves this `nil`.
    var cancellationSettlementDelayForTesting: ((String) async -> Void)?

    /// Test-only observer invoked with the identities reported by
    /// `settleConcurrently` whenever a `prepareUpdate`/`prepareRemoval`
    /// cancellation phase misses its shared deadline.
    var lifecycleSettlementTimeoutHandlerForTesting: (([LifecycleSettlementTimeout]) -> Void)?

    /// Where this item is in its lifecycle. Only `live` accepts new work
    /// (refreshes, menu-row refreshes, actions, clicks); every other
    /// non-retired case still lets work that was already accepted settle.
    /// A prepared update exists only inside `updateReady`.
    private enum Lifecycle {
        case live
        case preparingUpdate
        case updateReady(PendingUpdate)
        case preparingRemoval
        case retired
    }

    private var isLive: Bool {
        if case .live = lifecycle { return true }
        return false
    }

    private var isRetired: Bool {
        if case .retired = lifecycle { return true }
        return false
    }

    var configurationRevision: UInt64 { configurationRevisionValue }

    private struct PendingUpdate {
        let commandConfig: CommandItemConfig
        let primarySource: CommandSource?
        let menuRowRunners: [Int: CommandRunner]?
        let menuRowSources: [Int: CommandSource]?
        let primarySourceLease: CommandSourceLease?
        let menuRowSourceLeases: [Int: CommandSourceLease]?
        let menuRowsChanged: Bool
        let timerNeedsRestart: Bool
        let presentationNeedsUpdate: Bool
    }

    init(
        config: ItemConfig,
        menuDelegate: StatusItemMenuDelegate,
        initiallyVisible: Bool = true,
        scheduler: CommandScheduler = .shared,
        sourceRegistry: CommandSourceRegistry = CommandSourceRegistry(),
        now: @escaping () -> Date = Date.init,
        iconRenderer: StatusItemIconRenderer = .system,
        placement: StatusItemPlacement? = nil,
        statusItemFactory: @escaping @MainActor (StatusItemPlacement?) -> NSStatusItem? = SystemStatusBar.makeStatusItem
    ) {
        let commandConfig = config
        self.commandConfig = commandConfig
        self.menuRows = commandConfig.menu
        self.menuDelegate = menuDelegate
        self.scheduler = scheduler
        self.sourceRegistry = sourceRegistry
        self.now = now
        let sourceClock = ManagedItemSourceClock(read: now)
        self.sourceClock = sourceClock
        self.iconRenderer = iconRenderer
        self.renderedTitle = "–"
        let primaryRunner = CommandRunner(
            command: commandConfig.run,
            timeout: commandConfig.timeout
        )
        let primaryLease = sourceRegistry.acquire(
            configuration: Self.sourceConfiguration(for: commandConfig),
            scheduler: scheduler,
            clock: self.sourceClock,
            runner: primaryRunner
        )
        self.primarySource = primaryLease.source
        self.primarySourceLease = primaryLease
        self.menuRowRunners = Self.makeMenuRowRunners(for: commandConfig.menu, config: commandConfig)
        let rowLeases = Self.makeMenuRowSourceLeases(
            for: commandConfig.menu,
            config: commandConfig,
            scheduler: scheduler,
            registry: sourceRegistry,
            clock: sourceClock
        )
        self.menuRowSourceLeases = rowLeases
        self.menuRowSources = rowLeases.mapValues(\.source)
        self.statusItemFactory = statusItemFactory
        installStatusItem(placement: placement)
        setVisibility(initiallyVisible)
        if initiallyVisible {
            startTimer()
            startMenuRowSources()
        }
    }

    func activate() {
        guard !isRetired else { return }
        setVisibility(true)
        startTimer()
        startMenuRowSources()
    }

    func setStatusItemVisible(_ visible: Bool) {
        statusItemSuppressed = !visible
        statusItem?.setVisible(visible && isVisible, at: placement)
    }

    var statusItemFrame: CGRect? { statusItem?.menuBarFrame }

    /// Swaps only the native status item for one at `placement`. The value,
    /// runners, and schedule are untouched, so the item reappears with what
    /// it was already showing.
    func relocateStatusItem(to placement: StatusItemPlacement) {
        guard !isRetired else { return }
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        installStatusItem(placement: placement)
        statusItem?.setVisible(isVisible && !statusItemSuppressed, at: placement)
    }

    private func installStatusItem(placement: StatusItemPlacement?) {
        let statusItem = statusItemFactory(placement)
        self.statusItem = statusItem
        self.placement = placement
        statusItem?.button?.target = self
        statusItem?.button?.action = #selector(handleClick)
        statusItem?.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        applyIcon()
        applyDisplayedTitle()
    }

    func owns(statusItem: NSStatusItem) -> Bool {
        guard let ownedStatusItem = self.statusItem else { return false }
        return ownedStatusItem === statusItem
    }

    private func applyIcon(source: ItemIconSource? = nil) {
        // Loading is intentionally independent of `statusItem` (nil in headless
        // tests) so `iconIsLoaded` reflects whether the configured source
        // actually resolved, not whether there is a real status item to paint
        // it onto. An unavailable SF Symbol name stays a valid config and
        // falls back to text-only with a diagnostic note.
        let rendered = iconRenderer.render(source ?? commandConfig.iconSource)
        iconRenderer.apply(rendered, to: statusItem?.button)
        iconIsLoaded = rendered.isLoaded
        iconDiagnosticNote = rendered.diagnosticNote
    }

    func prepareUpdate(
        config: ItemConfig,
        deadline: ContinuousClock.Instant = LifecycleDeadline.makeInstant()
    ) async {
        guard isLive else { return }
        configurationRevisionValue &+= 1
        lifecycle = .preparingUpdate
        let newCommandConfig = config

        let previousConfig = self.commandConfig

        let runnerConfigurationChanged = previousConfig.run != newCommandConfig.run
            || previousConfig.timeout != newCommandConfig.timeout
        let timerNeedsRestart = runnerConfigurationChanged
            || previousConfig.interval != newCommandConfig.interval
        let presentationNeedsUpdate = previousConfig.format != newCommandConfig.format
            || previousConfig.iconSource != newCommandConfig.iconSource
        if timerNeedsRestart {
            cancelRefreshTimer()
        }

        // Quiesce every runner whose configuration is changing before this
        // function awaits anything: `configurationGeneration` has already
        // been bumped for the primary runner and the item left `live`
        // above, so no new scheduled/manual/click/action work can start
        // against the old runners from this point on. Cancellation requests
        // for all of them are then fired and awaited concurrently under one
        // shared deadline instead of one after another.
        var replacementPrimarySource: CommandSource?
        var replacementPrimarySourceLease: CommandSourceLease?
        let sourceConfigurationChanged = runnerConfigurationChanged
            || previousConfig.interval != newCommandConfig.interval
        let runnerNeedsCancel = sourceConfigurationChanged
        if runnerNeedsCancel {
            configurationGeneration &+= 1
            if runnerConfigurationChanged {
                let newRunner = CommandRunner(
                    command: newCommandConfig.run,
                    timeout: newCommandConfig.timeout
                )
                let lease = sourceRegistry.acquire(
                    configuration: Self.sourceConfiguration(for: newCommandConfig),
                    scheduler: scheduler,
                    clock: sourceClock,
                    runner: newRunner
                )
                replacementPrimarySource = lease.source
                replacementPrimarySourceLease = lease
            } else if sourceConfigurationChanged {
                let lease = sourceRegistry.acquire(
                    configuration: Self.sourceConfiguration(for: newCommandConfig),
                    scheduler: scheduler,
                    clock: sourceClock,
                    runner: nil
                )
                replacementPrimarySource = lease.source
                replacementPrimarySourceLease = lease
            }
        }

        let menuRowsChanged = previousConfig.menu != newCommandConfig.menu
            || previousConfig.timeout != newCommandConfig.timeout
        let replacementMenuRowRunners = menuRowsChanged
            ? Self.makeMenuRowRunners(for: newCommandConfig.menu, config: newCommandConfig)
            : nil
        let replacementMenuRowLeases = menuRowsChanged
            ? Self.makeMenuRowSourceLeases(
                for: newCommandConfig.menu,
                config: newCommandConfig,
                scheduler: scheduler,
                registry: sourceRegistry,
                clock: sourceClock
            )
            : nil
        let replacementMenuRowSources = replacementMenuRowLeases?.mapValues(\.source)
        let menuRowsNeedCancel = menuRowsChanged

        // A permit request only queued (not yet running) for a runner whose
        // configuration is changing belongs to the outgoing generation, so it
        // is cancelled here alongside that runner's cancellation rather than
        // left to eventually acquire a permit and no-op against the new
        // config. A permit wait for an unaffected runner (e.g. a
        // presentation-only update) is left alone and runs normally once
        // this update commits.
        if runnerNeedsCancel {
            pendingRefreshPermitTask?.cancel()
        }
        if menuRowsChanged {
            for task in menuRowRefreshTasks.values {
                task.cancel()
            }
            menuRowRefreshTasks.removeAll()
            menuRowRefreshTokens.removeAll()
            cancelMenuRowTimers()
        }
        if menuRowsNeedCancel {
            for task in pendingActionPermitTasks.values {
                task.cancel()
            }
        }

        await settleConcurrently(
            cancellationOperations(
                includingPrimary: runnerNeedsCancel,
                includingMenuRows: menuRowsNeedCancel
            ),
            deadline: deadline,
            onTimeout: { [weak self] timeouts in
                self?.handleLifecycleSettlementTimeout(timeouts, phase: "update")
            }
        )

        let pendingUpdate = PendingUpdate(
            commandConfig: newCommandConfig,
            primarySource: replacementPrimarySource,
            menuRowRunners: replacementMenuRowRunners,
            menuRowSources: replacementMenuRowSources,
            primarySourceLease: replacementPrimarySourceLease,
            menuRowSourceLeases: replacementMenuRowLeases,
            menuRowsChanged: menuRowsChanged,
            timerNeedsRestart: timerNeedsRestart,
            presentationNeedsUpdate: presentationNeedsUpdate
        )
        // Removal may have begun while this update was settling; it owns the
        // item from then on, so the prepared update is dropped.
        guard case .preparingUpdate = lifecycle else {
            releaseSources(of: pendingUpdate)
            return
        }
        lifecycle = .updateReady(pendingUpdate)
    }

    /// Releases the replacement sources a prepared update acquired, for an
    /// update that will never be committed.
    private func releaseSources(of pendingUpdate: PendingUpdate) {
        if let lease = pendingUpdate.primarySourceLease {
            sourceRegistry.release(lease)
        }
        for lease in (pendingUpdate.menuRowSourceLeases ?? [:]).values {
            sourceRegistry.release(lease)
        }
    }

    func commitPreparedUpdate() {
        guard case .updateReady(let pendingUpdate) = lifecycle else { return }
        configurationRevisionValue &+= 1
        // The item stays in `updateReady` until the new configuration is fully
        // installed. `requestMenuRowRefresh` no-ops until `.live`, so new or
        // changed cached rows are requested after that flip. A retained cached
        // row with no carried value is requested too: its first attempt may
        // have been cancelled while still queued. Manual rows wait for the
        // next menu open. Retained rows that already have a cache are seeded.
        commandConfig = pendingUpdate.commandConfig
        if let primarySource = pendingUpdate.primarySource {
            if primarySource !== self.primarySource {
                lastPaintedPrimarySettledRevision = 0
                primaryPaintDomainGeneration &+= 1
            }
            self.primarySource = primarySource
            primarySourceLease = pendingUpdate.primarySourceLease!
        }
        if pendingUpdate.primarySource != nil || pendingUpdate.menuRowsChanged {
            refreshSources = RefreshSourcesToken()
        }
        var rowsToRefreshAfterLive: [Int] = []
        if pendingUpdate.menuRowsChanged {
            let incomingSources = pendingUpdate.menuRowSources ?? Self.makeMenuRowSourceLeases(
                for: commandConfig.menu,
                config: commandConfig,
                scheduler: scheduler,
                registry: sourceRegistry,
                clock: sourceClock
            ).mapValues(\.source)
            var carried: [Int: CachedValue] = [:]
            var retainedIndexes: Set<Int> = []
            for (newIndex, newSource) in incomingSources {
                if let old = menuRowSources.first(where: { $0.value === newSource }) {
                    retainedIndexes.insert(newIndex)
                    if let cached = menuRowCaches[old.key] {
                        carried[newIndex] = cached
                    }
                }
            }
            menuRows = commandConfig.menu
            menuRowRunners = pendingUpdate.menuRowRunners ?? Self.makeMenuRowRunners(for: menuRows, config: commandConfig)
            menuRowSources = incomingSources
            menuRowSourceLeases = pendingUpdate.menuRowSourceLeases ?? [:]
            menuRowCaches = carried
            cancelMenuRowTimers()
            for (index, _) in incomingSources {
                let shouldRefreshAfterLive = menuRows[index].cache != nil
                    && (!retainedIndexes.contains(index) || carried[index] == nil)
                if shouldRefreshAfterLive {
                    rowsToRefreshAfterLive.append(index)
                } else if retainedIndexes.contains(index) {
                    seedMenuRowCache(at: index)
                }
                registerMenuRowTimer(at: index, initialDelay: menuRows[index].cache ?? 0)
            }
        }
        applyIcon()
        if pendingUpdate.timerNeedsRestart {
            startTimer(runInitialRefresh: false)
        }
        if pendingUpdate.presentationNeedsUpdate {
            lastSuccessfulTitle = lastSuccessfulOutput.map { applyFormat(commandConfig.format, output: lastTrimmedLine(of: $0)) }
        }
        // A mid-flight source replacement returns from refresh() without the
        // closing paint. The timer restart fires on the next driver pass.
        if pendingUpdate.presentationNeedsUpdate || pendingUpdate.primarySource != nil {
            requestPresentationUpdate()
        }
        lifecycle = .live
        for index in rowsToRefreshAfterLive {
            requestMenuRowRefresh(at: index)
        }
    }

    func prepareRemoval(deadline: ContinuousClock.Instant = LifecycleDeadline.makeInstant()) async {
        switch lifecycle {
        case .updateReady(let pendingUpdate):
            releaseSources(of: pendingUpdate)
            lifecycle = .preparingRemoval
        case .live, .preparingUpdate:
            lifecycle = .preparingRemoval
        case .preparingRemoval, .retired:
            return
        }
        configurationRevisionValue &+= 1
        configurationGeneration &+= 1
        cancelRefreshTimer()
        cancelMenuRowTimers()
        for task in menuRowRefreshTasks.values {
            task.cancel()
        }
        menuRowRefreshTasks.removeAll()
        menuRowRefreshTokens.removeAll()
        pendingRefreshPermitTask?.cancel()
        for task in pendingActionPermitTasks.values {
            task.cancel()
        }

        // Everything above is synchronous quiescing: no scheduled, manual,
        // or action invocation can start against this item past this point.
        // All primary/action cancellation, plus draining any action
        // invocation already accepted before quiescing, is then fired and
        // awaited concurrently under one shared deadline.
        let name = config.name
        var operations = cancellationOperations(
            includingPrimary: true,
            includingMenuRows: true
        )
        if pendingActionInvocations > 0 {
            operations.append((identity: "\(name):action-drain", run: { [weak self] in
                await self?.drainActionInvocations()
            }))
        }

        await settleConcurrently(
            operations,
            deadline: deadline,
            onTimeout: { [weak self] timeouts in
                self?.handleLifecycleSettlementTimeout(timeouts, phase: "removal")
            }
        )
    }

    func commitRemoval() {
        guard case .preparingRemoval = lifecycle else { return }
        configurationRevisionValue &+= 1
        lifecycle = .retired
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
        sourceRegistry.release(primarySourceLease)
        for lease in menuRowSourceLeases.values {
            sourceRegistry.release(lease)
        }
    }

    func tearDown(deadline: ContinuousClock.Instant = LifecycleDeadline.makeInstant()) async {
        await prepareRemoval(deadline: deadline)
        commitRemoval()
    }

    /// Builds the concurrent-cancellation operation list shared by
    /// `prepareUpdate`/`prepareRemoval`: one operation per runner role that
    /// needs cancelling, each identified by item name and role so
    /// diagnostics and tests can tell them apart. Building this list is
    /// itself synchronous; none of the operations run until
    /// `settleConcurrently` fires them.
    private func cancellationOperations(
        includingPrimary: Bool,
        includingMenuRows: Bool
    ) -> [(identity: String, run: () async -> Void)] {
        var operations: [(identity: String, run: () async -> Void)] = []
        let name = config.name
        if includingPrimary {
            let lease = self.primarySourceLease
            operations.append((identity: "\(name):primary", run: { [weak self, sourceRegistry] in
                await sourceRegistry.releaseAndCancelIfLast(lease)
                await self?.drainRefreshInvocations()
                await self?.awaitCancellationSettlementDelayForTesting(role: "primary")
            }))
        }
        if includingMenuRows {
            for (index, menuRowRunner) in menuRowRunners {
                operations.append((identity: "\(name):menu-row[\(index)]", run: { [weak self] in
                    await menuRowRunner.cancelActive()
                    await self?.awaitCancellationSettlementDelayForTesting(role: "menu-row:\(index)")
                }))
            }
            for index in menuRowSources.keys {
                guard let lease = menuRowSourceLeases[index] else { continue }
                operations.append((identity: "\(name):source[\(index)]", run: { [weak self, sourceRegistry] in
                    await sourceRegistry.releaseAndCancelIfLast(lease)
                    await self?.awaitCancellationSettlementDelayForTesting(role: "source:\(index)")
                }))
            }
        }
        return operations
    }

    private func awaitCancellationSettlementDelayForTesting(role: String) async {
        guard let hook = cancellationSettlementDelayForTesting else { return }
        await hook(role)
    }

    private static func sourceConfiguration(for config: CommandItemConfig) -> CommandSourceConfiguration {
        let refreshPolicy: CommandSourceRefreshPolicy
        switch config.interval {
        case .manual:
            refreshPolicy = .manual
        case .scheduled(let interval):
            refreshPolicy = .scheduled(interval)
        }
        return CommandSourceConfiguration(
            command: config.run,
            timeout: config.timeout,
            refreshPolicy: refreshPolicy
        )
    }

    private static func makeMenuRowSourceLeases(
        for rows: [MenuRowConfig],
        config: CommandItemConfig,
        scheduler: CommandScheduler,
        registry: CommandSourceRegistry,
        clock: any CommandSourceClock
    ) -> [Int: CommandSourceLease] {
        var leases: [Int: CommandSourceLease] = [:]
        for (index, row) in rows.enumerated() {
            guard let command = row.run else { continue }
            let policy: CommandSourceRefreshPolicy
            if let cache = row.cache {
                policy = .scheduled(cache)
            } else {
                policy = .manual
            }
            let configuration = CommandSourceConfiguration(
                command: command,
                timeout: config.timeout,
                refreshPolicy: policy,
                staleAfter: row.cache
            )
            leases[index] = registry.acquire(
                configuration: configuration,
                scheduler: scheduler,
                clock: clock
            )
        }
        return leases
    }

    private func startMenuRowSources() {
        cancelMenuRowTimers()
        for (index, source) in menuRowSources {
            requestMenuRowRefresh(at: index, source: source)
            registerMenuRowTimer(at: index)
        }
    }

    private func registerMenuRowTimer(at index: Int, initialDelay: TimeInterval = 0) {
        guard menuRows.indices.contains(index), let interval = menuRows[index].cache else { return }
        let token = CommandScheduler.ItemToken()
        menuRowTimerTokens[index] = token
        let scheduler = self.scheduler
        Task { [weak self] in
            await scheduler.registerRecurring(token: token, interval: interval, initialDelay: initialDelay) { [weak self] in
                let item = self
                Task { @MainActor in
                    item?.requestMenuRowRefresh(at: index)
                }
            }
        }
    }

    private func cancelMenuRowTimers() {
        let tokens = Array(menuRowTimerTokens.values)
        menuRowTimerTokens.removeAll()
        let scheduler = self.scheduler
        for token in tokens {
            Task { await scheduler.cancelTimer(token) }
        }
    }

    /// Copies CommandSource's settled value into a retained row after a menu
    /// edit cancelled the row's apply-task. Does not start a refresh and
    /// does not block menu construction.
    private func seedMenuRowCache(at index: Int) {
        guard let source = menuRowSources[index], menuRowRefreshTasks[index] == nil else { return }
        let token = UUID()
        menuRowRefreshTokens[index] = token
        menuRowRefreshTasks[index] = Task { @MainActor [weak self, source] in
            let cached = await source.waitForIdleValue()
            guard let self, self.menuRowRefreshTokens[index] == token else { return }
            if !self.isRetired {
                self.applyMenuRowCachedValue(cached, from: source)
            }
            self.menuRowRefreshTokens[index] = nil
            self.menuRowRefreshTasks[index] = nil
        }
    }

    private func requestMenuRowRefresh(at index: Int, source: CommandSource? = nil) {
        guard isLive,
              menuRows.indices.contains(index),
              let source = source ?? menuRowSources[index],
              menuRowRefreshTasks[index] == nil
        else { return }
        let token = UUID()
        menuRowRefreshTokens[index] = token
        menuRowRefreshTasks[index] = Task { @MainActor [weak self, source] in
            let cached = await source.refresh()
            guard let self,
                  self.menuRowRefreshTokens[index] == token
            else { return }
            if !self.isRetired {
                self.applyMenuRowCachedValue(cached, from: source)
            }
            self.menuRowRefreshTokens[index] = nil
            self.menuRowRefreshTasks[index] = nil
        }
    }

    /// A row's cache only ever holds values from its current source (reload
    /// drops it when the source changes), so `settledRevision` orders every
    /// write: a delayed copy of an older settle, such as a finished primary
    /// flight's tail resuming after a newer flight published, is ignored.
    private func applyMenuRowCachedValue(_ cached: CachedValue, from source: CommandSource) {
        guard cached.state != .refreshing else { return }
        let value = cached.value.map { lastTrimmedLine(of: $0) }
        let stored = CachedValue(
            value: value,
            state: cached.state,
            lastAttemptedAt: cached.lastAttemptedAt,
            lastSuccessfulAt: cached.lastSuccessfulAt,
            lastExecution: cached.lastExecution,
            diagnostic: cached.diagnostic,
            settledRevision: cached.settledRevision
        )
        for (index, rowSource) in menuRowSources where rowSource === source {
            if let existing = menuRowCaches[index], existing.settledRevision > stored.settledRevision {
                continue
            }
            menuRowCaches[index] = stored
        }
    }

    private func handleLifecycleSettlementTimeout(
        _ timeouts: [LifecycleSettlementTimeout],
        phase: String
    ) {
        lifecycleSettlementTimeoutHandlerForTesting?(timeouts)
        for timeout in timeouts {
            FileHandle.standardError.write(
                Data("pinchos: \(phase) settlement timeout waiting for \(timeout.identity)\n".utf8)
            )
        }
    }

    private func drainActionInvocations() async {
        guard pendingActionInvocations > 0 else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            actionInvocationsDrained = continuation
        }
    }

    private func startTimer(runInitialRefresh: Bool = true) {
        cancelRefreshTimer()
        guard case .scheduled(let interval) = commandConfig.interval else {
            if runInitialRefresh {
                requestRefresh()
            }
            return
        }
        let token = CommandScheduler.ItemToken()
        refreshTimerToken = token
        let scheduler = self.scheduler
        Task { [weak self] in
            guard let self else { return }
            await scheduler.registerRecurring(token: token, interval: interval) { [weak self] in
                let item = self
                Task { @MainActor in
                    item?.tick()
                }
            }
        }
    }

    /// Cancels this item's registration with the shared scheduler timer, if
    /// any. Safe to call unconditionally (e.g. at the top of `startTimer`,
    /// or during removal) since it is a no-op when nothing is registered.
    private func cancelRefreshTimer() {
        guard let token = refreshTimerToken else { return }
        refreshTimerToken = nil
        let scheduler = self.scheduler
        Task {
            await scheduler.cancelTimer(token)
        }
    }

    private func tick() {
        requestRefresh()
    }

    var refreshNowToken: AnyObject? {
        isLive ? refreshSources : nil
    }

    func refreshNow(expecting token: AnyObject) {
        guard isLive, token === refreshSources else { return }
        requestRefresh()
        for index in menuRowSources.keys.sorted() {
            requestMenuRowRefresh(at: index)
        }
    }

    /// Requests a refresh, coalescing with any refresh already queued for the
    /// primary source. The source owns scheduler admission and holds its
    /// permit until the complete process session settles.
    private func requestRefresh() {
        guard isLive else { return }
        guard pendingRefreshPermitTask == nil else {
            recordCoalesced()
            Task { await primarySource.recordSkippedRefresh() }
            return
        }
        nextRefreshFlightID &+= 1
        let flightID = nextRefreshFlightID
        pendingRefreshInvocations += 1
        pendingRefreshFlightID = flightID
        let task = Task { @MainActor [self] in
            await refresh(flightID: flightID)
            await settleRefreshFlight(flightID)
            finishRefreshInvocation()
        }
        pendingRefreshPermitTask = task
        latestRefreshFlightTask = task
    }

    /// Ends the coalescing window for `flightID` if it is still the current
    /// one. Safe to call more than once.
    private func endRefreshCoalescing(_ flightID: UInt64) {
        guard pendingRefreshFlightID == flightID else { return }
        pendingRefreshFlightID = nil
        pendingRefreshPermitTask = nil
    }

    /// Records that a request coalesced into an already-queued permit wait
    /// for this item's diagnostics, without blocking on the scheduler actor.
    private func recordCoalesced() {
        let scheduler = self.scheduler
        Task {
            await scheduler.recordCoalesced()
        }
    }

    /// Runs one admitted primary flight up to, but not including, its final
    /// paint; `settleRefreshFlight` owns that paint for every exit path.
    private func refresh(flightID: UInt64) async {
        guard isLive else { return }
        let generation = configurationGeneration
        // Paint stale-while-refreshing as soon as this item admits the
        // flight, before the permit wait or the command. Waiting for
        // `primarySource.refresh()` would leave the bar on the pre-wake
        // title until success or ⚠︎.
        await updatePresentation(flightID: flightID)
        guard !isRetired, generation == configurationGeneration else { return }
        _ = await primarySource.refresh()
        // The command has settled: later requests must start a new one
        // rather than join this flight's presentation tail.
        endRefreshCoalescing(flightID)
        guard !isRetired, generation == configurationGeneration else { return }
        let cached = await primarySource.snapshot()
        if let gate = primaryRefreshTailTestGate {
            await gate()
        }
        guard !isRetired, generation == configurationGeneration else { return }
        applyMenuRowCachedValue(cached, from: primarySource)
    }

    /// The common finalization step every admitted flight runs after
    /// `refresh` returns, whatever ended it: completion, an early return
    /// because the item left `live`, a generation change from reload, or
    /// cancellation from reload or removal preparation. On a normal return
    /// `refresh` has already closed the coalescing window once the command
    /// settled; this clears the slot only if the flight still owns it. It
    /// then paints exactly once from committed state, with two exceptions: a
    /// newer admitted flight owns the next paint and settles the same way,
    /// and a retired item (removal committed, status item gone) skips the
    /// paint. See the refreshing invariant in docs/pinchos/runtime.md.
    private func settleRefreshFlight(_ flightID: UInt64) async {
        endRefreshCoalescing(flightID)
        guard !isRetired, flightID == nextRefreshFlightID else { return }
        if await updatePresentation(flightID: flightID) {
            settledFlightPaintCountForTesting += 1
        }
    }

    private func requestPresentationUpdate() {
        presentationUpdateTask = Task { @MainActor [weak self] in
            await self?.updatePresentation()
        }
    }

    /// Paints are ordered by the primary refresh lifecycle, not by when
    /// their snapshots were gathered: a paint belonging to `flightID` is
    /// dropped once a newer flight has been admitted, because that flight
    /// paints next and settles through `settleRefreshFlight`.
    /// Returns whether it painted.
    @discardableResult
    private func updatePresentation(flightID: UInt64? = nil) async -> Bool {
        let source = primarySource
        let paintDomain = primaryPaintDomainGeneration
        let runnerSnapshot = await source.runnerSnapshot()
        let cached = await source.snapshot()
        guard !isRetired else { return false }
        if let flightID, flightID != nextRefreshFlightID { return false }
        return adoptAndRenderPresentation(runnerSnapshot, cached: cached, paintDomain: paintDomain)
    }

    /// Adopts and paints a source snapshot only when it still belongs to the
    /// current primary paint domain and its settled order is not behind a
    /// cache entry this item has already painted. Non-flight callers can
    /// suspend after reading the cache; without these ordering checks a
    /// resumed snapshot could move presentation back across a source
    /// replacement or a newer flight's committed settle.
    @discardableResult
    private func adoptAndRenderPresentation(
        _ runnerSnapshot: CommandRunnerSnapshot,
        cached: CachedValue,
        paintDomain: UInt64
    ) -> Bool {
        guard paintDomain == primaryPaintDomainGeneration else { return false }
        guard cached.settledRevision >= lastPaintedPrimarySettledRevision else { return false }
        adoptCachedValue(cached)
        renderPresentation(makeRuntimeSnapshot(runnerSnapshot, cached: cached))
        lastPaintedPrimarySettledRevision = cached.settledRevision
        return true
    }

    /// Keep the visible text and the success timestamp from the same shared
    /// cache entry. A 300s consumer must not keep older text while borrowing
    /// a 60s consumer's newer `lastSuccessfulAt`. An empty replacement source
    /// does not erase this item's last good.
    private func adoptCachedValue(_ cached: CachedValue) {
        guard cached.value != nil || cached.lastSuccessfulAt != nil || lastSuccessfulOutput == nil else {
            return
        }
        lastSuccessfulOutput = cached.value
        lastAttemptedAt = cached.lastAttemptedAt
        lastUpdatedAt = cached.lastSuccessfulAt
        lastSuccessfulTitle = lastSuccessfulOutput.map {
            applyFormat(commandConfig.format, output: lastTrimmedLine(of: $0))
        }
    }

    private func renderPresentation(_ snapshot: ItemRuntimeSnapshot) {
        let baseTitle: String
        switch snapshot.freshness.state {
        case .fresh, .ageStale, .failedWithValue:
            baseTitle = lastSuccessfulTitle ?? "–"
        case .refreshing:
            baseTitle = lastSuccessfulTitle ?? renderedTitle
        case .failedWithoutValue, .unavailable:
            baseTitle = "–"
        }

        let visibleBase = baseTitle == "–"
            ? baseTitle
            : DiagnosticPreviewFormatter.boundedVisibleText(baseTitle)
        let spokenValue = lastSuccessfulTitle.map {
            DiagnosticPreviewFormatter.boundedVisibleText($0)
        }
        renderedAccessibilityLabel = snapshot.freshness.spokenDescription(valueText: spokenValue)
        setTitle(visibleBase + snapshot.freshness.marker)
        applyIcon(source: commandConfig.iconSource)
        setVisibility(true)
    }

    /// The one place the item's refreshing state is decided. It is true only
    /// while a primary flight this item admitted is queued or running
    /// (`pendingRefreshFlightID`), never because another consumer of a
    /// shared source is refreshing it: this item would get no completion
    /// paint for that flight and could stay on ⌛︎ forever.
    private func makeRuntimeSnapshot(
        _ runnerSnapshot: CommandRunnerSnapshot,
        cached: CachedValue? = nil
    ) -> ItemRuntimeSnapshot {
        let isRefreshing = pendingRefreshFlightID != nil
        return ItemRuntimeSnapshot(
            isRunning: runnerSnapshot.isRunning,
            fullOutput: cached?.value ?? lastSuccessfulOutput,
            lastAttemptedAt: cached?.lastAttemptedAt ?? lastAttemptedAt,
            lastUpdatedAt: cached?.lastSuccessfulAt ?? lastUpdatedAt,
            lastExecution: cached?.lastExecution ?? runnerSnapshot.lastExecution,
            staleAfter: freshnessInterval(commandConfig.interval),
            skippedRefreshes: runnerSnapshot.skippedRefreshes,
            now: now(),
            isRefreshing: isRefreshing
        )
    }

    func runtimeSnapshot() async -> ItemRuntimeSnapshot {
        let source = primarySource
        let paintDomain = primaryPaintDomainGeneration
        let runnerSnapshot = await source.runnerSnapshot()
        let cached = await source.snapshot()
        if let gate = runtimeSnapshotTestGate {
            await gate()
        }
        _ = adoptAndRenderPresentation(runnerSnapshot, cached: cached, paintDomain: paintDomain)
        return makeRuntimeSnapshot(runnerSnapshot, cached: cached)
    }

    func runnerSnapshot() async -> CommandRunnerSnapshot {
        await primarySource.runnerSnapshot()
    }

    func menuRowValue(at index: Int) -> String? {
        guard menuRows.indices.contains(index) else { return nil }
        requestMenuRowRefreshIfNeeded(at: index)
        return menuRows[index].value ?? menuRowCaches[index]?.value
    }

    func menuRowFreshness(at index: Int) -> ValueFreshness {
        if let snapshot = menuRowRuntimeSnapshot(at: index) {
            return snapshot.freshness
        }
        guard menuRows.indices.contains(index) else {
            return ValueFreshness.interpret(
                value: nil,
                isRefreshing: false,
                lastSuccessfulAt: nil,
                lastAttemptedAt: nil,
                lastExecutionFailed: false,
                freshnessInterval: nil,
                now: now()
            )
        }
        return ValueFreshness.interpret(
            value: menuRows[index].value,
            isRefreshing: false,
            lastSuccessfulAt: nil,
            lastAttemptedAt: nil,
            lastExecutionFailed: false,
            freshnessInterval: menuRows[index].cache,
            now: now()
        )
    }

    func menuRowRuntimeSnapshot(at index: Int) -> ItemRuntimeSnapshot? {
        guard menuRows.indices.contains(index), menuRows[index].run != nil else {
            return nil
        }
        requestMenuRowRefreshIfNeeded(at: index)
        let cached = menuRowCaches[index]
        return ItemRuntimeSnapshot(
            isRunning: menuRowRefreshTasks[index] != nil,
            fullOutput: menuRows[index].value ?? cached?.value,
            lastAttemptedAt: cached?.lastAttemptedAt,
            lastUpdatedAt: cached?.lastSuccessfulAt,
            lastExecution: cached?.lastExecution,
            staleAfter: menuRows[index].cache,
            skippedRefreshes: 0,
            now: now(),
            isRefreshing: menuRowRefreshTasks[index] != nil
        )
    }

    private func freshnessInterval(_ interval: RefreshInterval) -> TimeInterval? {
        switch interval {
        case .scheduled(let value):
            return value
        case .manual:
            return nil
        }
    }

    var menuRowRefreshTaskCountForTesting: Int { menuRowRefreshTasks.count }

    func menuRowCachedValueForTesting(at index: Int) -> CachedValue? {
        menuRowCaches[index]
    }

    /// Starts a primary-only refresh, the same path as a scheduled tick.
    /// Refresh Now still joins in-flight row work separately.
    /// Awaits the in-process task so tests do not race a 2s poll against
    /// the MainActor hop `requestRefresh` uses for UI clicks.
    func refreshPrimaryForTesting() async {
        requestRefresh()
        await awaitPrimaryRefreshForTesting()
    }

    /// Awaits the newest primary flight through its presentation tail.
    func awaitPrimaryRefreshForTesting() async {
        await latestRefreshFlightTask?.value
    }

    func awaitPresentationUpdateForTesting() async {
        await presentationUpdateTask?.value
    }

    private func requestMenuRowRefreshIfNeeded(at index: Int) {
        guard menuRows.indices.contains(index),
              menuRows[index].run != nil,
              menuRowRefreshTasks[index] == nil
        else { return }
        let snapshot = menuRowCachedSnapshot(at: index)
        guard CommandSource.isAutomaticRefreshDue(snapshot: snapshot, now: now()) else { return }
        requestMenuRowRefresh(at: index)
    }

    private func menuRowCachedSnapshot(at index: Int) -> CachedValue {
        guard var cached = menuRowCaches[index] else { return CachedValue() }
        if cached.state == .fresh || cached.state == .stale,
           let cache = menuRows[index].cache,
           let lastSuccessfulAt = cached.lastSuccessfulAt,
           now().timeIntervalSince(lastSuccessfulAt) >= cache {
            cached = CachedValue(
                value: cached.value,
                state: .stale,
                lastAttemptedAt: cached.lastAttemptedAt,
                lastSuccessfulAt: cached.lastSuccessfulAt,
                lastExecution: cached.lastExecution,
                diagnostic: cached.diagnostic,
                settledRevision: cached.settledRevision
            )
        }
        return cached
    }

    func menuRowSnapshot(at index: Int) async -> CommandRunnerSnapshot? {
        guard menuRows.indices.contains(index),
            menuRows[index].action != nil,
            let menuRowRunner = menuRowRunners[index]
        else {
            return nil
        }
        return await menuRowRunner.snapshot()
    }

    func menuRowSnapshot(at index: Int, expecting token: AnyObject) async -> CommandRunnerSnapshot? {
        guard menuRows.indices.contains(index),
            menuRows[index].action != nil,
            let menuRowRunner = menuRowRunners[index],
            menuRowRunner === token
        else {
            return nil
        }
        return await menuRowRunner.snapshot()
    }

    /// The runner is the row's identity: an update that changes any menu row
    /// replaces every row runner, so a token from an older menu never matches.
    func menuRowActionToken(at index: Int) -> AnyObject? {
        guard isLive, menuRows.indices.contains(index), menuRows[index].action != nil else { return nil }
        return menuRowRunners[index]
    }

    func invokeMenuRow(at index: Int, expecting token: AnyObject) {
        guard isLive,
            menuRows.indices.contains(index),
            menuRows[index].action != nil,
            let menuRowRunner = menuRowRunners[index],
            menuRowRunner === token
        else {
            return
        }
        guard pendingActionPermitTasks[index] == nil else {
            recordCoalesced()
            return
        }
        pendingActionInvocations += 1
        pendingActionPermitTasks[index] = Task { @MainActor [self] in
            do {
                try await scheduler.acquirePermit()
            } catch {
                pendingActionPermitTasks[index] = nil
                finishActionInvocation()
                return
            }
            pendingActionPermitTasks[index] = nil
            await invokeGuarded(
                runner: menuRowRunner,
                testGate: actionInvocationTestGate,
                currentRunner: { $0.menuRowRunners[index] }
            )
            await scheduler.releasePermit()
            finishActionInvocation()
        }
    }

    /// Test-only visibility into the accept/start bookkeeping used to gate
    /// updates, removal, and shutdown on outstanding interaction-triggered work.
    var pendingActionInvocationCountForTesting: Int { pendingActionInvocations }

    /// Shared "accept now, re-validate immediately before starting" contract for
    /// interaction-triggered declarative command actions. A runner
    /// captured at acceptance time may become stale if a config reload or removal
    /// commits while the caller was waiting for a scheduler permit:
    /// `currentRunner` re-reads the item's live runner (by reference identity) right
    /// before starting, so a call that lost that race silently no-ops instead of
    /// launching a command that belongs to a superseded configuration. Awaits the
    /// full run so the caller can hold its scheduler permit for the whole session.
    private func invokeGuarded(
        runner: CommandRunner,
        testGate: (() async -> Void)?,
        currentRunner: @escaping (ManagedItem) -> CommandRunner?,
        onStart: ((ManagedItem) -> Void)? = nil,
        onCompletion: ((ManagedItem) -> Void)? = nil
    ) async {
        if let testGate {
            await testGate()
        }
        guard isLive, currentRunner(self) === runner else {
            return
        }
        onStart?(self)
        _ = await runner.runIfIdle()
        onCompletion?(self)
    }

    /// Both left- and right-click reveal the lifecycle menu, matching how
    /// other menu bar items behave.
    @objc private func handleClick() {
        guard isLive else { return }
        guard let statusItem else { return }
        menuDelegate?.showLifecycleMenu(for: statusItem)
    }

    private func finishRefreshInvocation() {
        pendingRefreshInvocations -= 1
        guard pendingRefreshInvocations == 0, let continuation = refreshInvocationsDrained else { return }
        refreshInvocationsDrained = nil
        continuation.resume()
    }

    private func drainRefreshInvocations() async {
        guard pendingRefreshInvocations > 0 else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            refreshInvocationsDrained = continuation
        }
    }

    private func finishActionInvocation() {
        pendingActionInvocations -= 1
        guard pendingActionInvocations == 0, let continuation = actionInvocationsDrained else { return }
        actionInvocationsDrained = nil
        continuation.resume()
    }

    private static func makeMenuRowRunners(
        for rows: [MenuRowConfig],
        config: CommandItemConfig
    ) -> [Int: CommandRunner] {
        var runners: [Int: CommandRunner] = [:]
        for (index, row) in rows.enumerated() {
            guard let command = row.action else { continue }
            runners[index] = CommandRunner(
                command: command,
                timeout: config.timeout
            )
        }
        return runners
    }

    private func setTitle(_ title: String) {
        renderedTitle = title
        applyDisplayedTitle()
    }

    private func applyDisplayedTitle() {
        renderedButtonTitle = renderedTitle
        statusItem?.button?.title = renderedTitle
        // Status bar buttons treat accessibilityValue as button state, so the
        // spoken name+value+state has to live on the label. Glyphs stay in
        // the visible title only.
        statusItem?.button?.setAccessibilityLabel("\(commandConfig.name), \(renderedAccessibilityLabel)")
    }

    private func setVisibility(_ visible: Bool) {
        isVisible = visible
        statusItem?.setVisible(visible && !statusItemSuppressed, at: placement)
    }
}

/// Identity-only token; see `ManagedItem.refreshSources`.
private final class RefreshSourcesToken {}
