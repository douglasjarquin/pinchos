import AppKit
import PinchosCore

@MainActor
protocol StatusItemMenuDelegate: AnyObject {
    func showLifecycleMenu(for statusItem: NSStatusItem)
}

@MainActor
protocol StatusItemHost: AnyObject {
    func makeStatusItem(placement: StatusItemPlacement?) -> NSStatusItem?
    func removeStatusItem(_ statusItem: NSStatusItem)
    func present(menu: NSMenu, on statusItem: NSStatusItem)
}

@MainActor
private final class SystemStatusItemHost: StatusItemHost {
    func makeStatusItem(placement: StatusItemPlacement?) -> NSStatusItem? {
        SystemStatusBar.makeStatusItem(placement: placement)
    }

    func removeStatusItem(_ statusItem: NSStatusItem) {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    func present(menu: NSMenu, on statusItem: NSStatusItem) {
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }
}

@MainActor
protocol ManagedItemLifecycle: AnyObject {
    var config: ItemConfig { get }
    var menuRows: [MenuRowConfig] { get }
    var configurationRevision: UInt64 { get }
    var iconDiagnosticNote: String? { get }
    var isVisible: Bool { get }
    func owns(statusItem: NSStatusItem) -> Bool
    /// The status item's frame in the menu bar, or nil while it has none to
    /// judge. See `StatusItemController.verifyBlock`.
    var statusItemFrame: CGRect? { get }
    func relocateStatusItem(to placement: StatusItemPlacement)
    func activate()
    func setStatusItemVisible(_ visible: Bool)
    func prepareUpdate(config: ItemConfig, deadline: ContinuousClock.Instant) async
    func commitPreparedUpdate()
    func prepareRemoval(deadline: ContinuousClock.Instant) async
    func commitRemoval()
    func tearDown(deadline: ContinuousClock.Instant) async
    func runnerSnapshot() async -> CommandRunnerSnapshot
    func runtimeSnapshot() async -> ItemRuntimeSnapshot
    func menuRowValue(at index: Int) -> String?
    func menuRowFreshness(at index: Int) -> ValueFreshness
    func menuRowRuntimeSnapshot(at index: Int) -> ItemRuntimeSnapshot?
    func menuRowSnapshot(at index: Int, expecting token: AnyObject) async -> CommandRunnerSnapshot?
    /// Identity of the action row `index` offers now. A menu captures it when
    /// built and passes it back, so a menu left open across a reload cannot
    /// run whatever command now occupies that index.
    func menuRowActionToken(at index: Int) -> AnyObject?
    func invokeMenuRow(at index: Int, expecting token: AnyObject)
    /// Identity of the value sources Refresh Now would request now. A menu
    /// captures it when built, so its Refresh Now cannot run sources a
    /// reload swapped in while the menu was open.
    var refreshNowToken: AnyObject? { get }
    func refreshNow(expecting token: AnyObject)
}

extension ManagedItemLifecycle {
    var menuRows: [MenuRowConfig] { config.menu }

    var statusItemFrame: CGRect? { nil }

    func relocateStatusItem(to placement: StatusItemPlacement) {}

    func menuRowValue(at index: Int) -> String? {
        guard menuRows.indices.contains(index) else { return nil }
        return menuRows[index].value
    }

    func menuRowFreshness(at index: Int) -> ValueFreshness {
        guard menuRows.indices.contains(index) else {
            return ValueFreshness.interpret(
                value: nil,
                isRefreshing: false,
                lastSuccessfulAt: nil,
                lastAttemptedAt: nil,
                lastExecutionFailed: false,
                freshnessInterval: nil,
                now: Date()
            )
        }
        let row = menuRows[index]
        let value = menuRowValue(at: index)
        return ValueFreshness.interpret(
            value: value,
            isRefreshing: row.run != nil && value == nil,
            lastSuccessfulAt: nil,
            lastAttemptedAt: nil,
            lastExecutionFailed: false,
            freshnessInterval: row.cache,
            now: Date()
        )
    }

    func menuRowRuntimeSnapshot(at index: Int) -> ItemRuntimeSnapshot? {
        nil
    }

}

@MainActor
protocol ManagedItemFactory: AnyObject {
    /// Every configured item owns its own status-item slot, created at
    /// `placement` so the items form one block (see `StatusItemBlockPlan`).
    func make(
        config: ItemConfig,
        menuDelegate: StatusItemMenuDelegate,
        initiallyVisible: Bool,
        placement: StatusItemPlacement
    ) -> any ManagedItemLifecycle
}

@MainActor
private final class DefaultManagedItemFactory: ManagedItemFactory {
    private let scheduler: CommandScheduler
    private let sourceRegistry: CommandSourceRegistry
    init(
        scheduler: CommandScheduler,
        sourceRegistry: CommandSourceRegistry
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
        return ManagedItem(
            config: config,
            menuDelegate: menuDelegate,
            initiallyVisible: initiallyVisible,
            scheduler: scheduler,
            sourceRegistry: sourceRegistry,
            placement: placement
        )
    }
}

private enum RecoveryActionError: LocalizedError {
    case unableToCreateConfig
    case unableToOpenConfig
    case unableToOpenConfigDirectory

    var errorDescription: String? {
        switch self {
        case .unableToCreateConfig:
            return "Unable to create the Pinchos config."
        case .unableToOpenConfig:
            return "Unable to open the Pinchos config."
        case .unableToOpenConfigDirectory:
            return "Unable to open the Pinchos config directory."
        }
    }
}

@MainActor
private final class RefreshActionTarget: NSObject {
    let item: any ManagedItemLifecycle
    let token: AnyObject

    init(item: any ManagedItemLifecycle, token: AnyObject) {
        self.item = item
        self.token = token
    }
}

@MainActor
private final class MenuRowTarget: NSObject {
    let item: any ManagedItemLifecycle
    let index: Int
    let token: AnyObject

    init(item: any ManagedItemLifecycle, index: Int, token: AnyObject) {
        self.item = item
        self.index = index
        self.token = token
    }
}

private struct ItemMenuSnapshot {
    struct Row {
        let config: MenuRowConfig
        let value: String?
        let freshness: ValueFreshness
        let runtimeSnapshot: ItemRuntimeSnapshot?
        let actionToken: AnyObject?
    }

    let configurationRevision: UInt64
    let iconDiagnosticNote: String?
    let refreshNowToken: AnyObject?
    let rows: [Row]
}

private struct CollapsedItemSnapshot {
    let name: String
    let item: any ManagedItemLifecycle
    let itemID: ObjectIdentifier
    let config: ItemConfig
    let configurationRevision: UInt64
    let menuSnapshot: ItemMenuSnapshot
}

struct LifecycleMenuBuild {
    let menu: NSMenu
    let isCurrent: Bool
}

@MainActor
private final class CopyTextTarget: NSObject {
    let text: String

    init(text: String) {
        self.text = text
    }
}

@MainActor
final class StatusItemController: StatusItemMenuDelegate {
    private enum BarPresentation {
        case expanded
        case collapsed
    }

    private let itemFactory: any ManagedItemFactory
    private let statusItemHost: any StatusItemHost
    /// The one application-scoped `CommandScheduler` shared by every
    /// `ManagedItem` this controller owns (see `docs/pinchos/runtime.md`
    /// for the bounded-concurrency/fairness/diagnostics policy).
    /// Exposed at `internal` access for scheduler-integration tests in this
    /// module; a custom `itemFactory` injected for testing (e.g. a fake)
    /// may simply not route work through it, in which case it sits idle.
    let scheduler: CommandScheduler
    let sourceRegistry: CommandSourceRegistry
    private var items: [String: any ManagedItemLifecycle] = [:]
    private var order: [String] = []
    private var warningItem: NSStatusItem?
    private var collapsedStatusItem: NSStatusItem?
    private var menuGeneration = 0
    private var barPresentation: BarPresentation = .expanded
    private var recoveryState: RecoveryState = .hidden
    private let configPath: String
    private let onReload: () -> Void
    private var lifecycleTail: Task<Void, Never>?
    private var lifecycleGeneration = 0
    /// Hands every status item its place in the one contiguous Pinchos
    /// block. Its generation is persisted because macOS keeps a dragged
    /// item's position under its name across launches.
    private var blockPlan: StatusItemBlockPlan
    private let blockGenerationStore: UserDefaults
    private let isPointerDown: () -> Bool
    private let blockCheckDelay: Duration
    private var blockCheckTask: Task<Void, Never>?
    private var windowMoveObserver: NSObjectProtocol?
    /// Set once a regather has been tried and cleared when the block is next
    /// seen contiguous, so a block macOS will not keep together is regathered
    /// once rather than in a loop.
    private var blockRegatherAttempted = false
    private static let blockGenerationKey = "PinchosStatusItemBlockGeneration"

    init(
        configPath: String,
        onReload: @escaping () -> Void,
        itemFactory: (any ManagedItemFactory)? = nil,
        scheduler: CommandScheduler? = nil,
        statusItemHost: (any StatusItemHost)? = nil,
        blockGenerationStore: UserDefaults = .standard,
        isPointerDown: @escaping () -> Bool = { NSEvent.pressedMouseButtons != 0 },
        blockCheckDelay: Duration = .milliseconds(500)
    ) {
        self.blockGenerationStore = blockGenerationStore
        self.blockPlan = StatusItemBlockPlan(
            generation: blockGenerationStore.integer(forKey: Self.blockGenerationKey)
        )
        self.isPointerDown = isPointerDown
        self.blockCheckDelay = blockCheckDelay
        let resolvedScheduler = scheduler ?? CommandScheduler()
        self.scheduler = resolvedScheduler
        let resolvedSourceRegistry = CommandSourceRegistry()
        self.sourceRegistry = resolvedSourceRegistry
        self.statusItemHost = statusItemHost ?? SystemStatusItemHost()
        self.itemFactory = itemFactory ?? DefaultManagedItemFactory(
            scheduler: resolvedScheduler,
            sourceRegistry: resolvedSourceRegistry
        )
        self.configPath = configPath
        self.onReload = onReload
        // A status item's window moves when it is dragged, and when anything
        // to its right changes width or arrives, so every way the block can
        // come apart shows up here.
        windowMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleBlockCheck() }
        }
    }

    deinit {
        if let windowMoveObserver {
            NotificationCenter.default.removeObserver(windowMoveObserver)
        }
    }

    func apply(config: PinchosConfig) async {
        await enqueueLifecycleOperation { [weak self] in
            await self?.applyNow(config: config)
        }
    }

    private func applyNow(config: PinchosConfig) async {
        menuGeneration += 1
        let old = currentConfig()
        let diff = ConfigDiffEngine.diff(old: old, new: config)
        recoveryState.apply(config: config)
        if recoveryState.isVisible {
            updateRecoveryItem()
        } else {
            clearWarningItem()
        }
        if !diff.isEmpty {
            await apply(diff: diff, config: config)
        }
        synchronizeCollapsedVisibility()
        scheduleBlockCheck()
    }

    private func scheduleBlockCheck() {
        blockCheckTask?.cancel()
        blockCheckTask = Task { @MainActor [weak self, blockCheckDelay] in
            try? await Task.sleep(for: blockCheckDelay)
            guard !Task.isCancelled else { return }
            await self?.verifyBlock()
        }
    }

    /// Regathers the block when its items are no longer adjacent and in
    /// declaration order, as after a Command-drag. Queued behind any reload
    /// so it never relocates items a lifecycle operation is mid-way through
    /// replacing.
    func verifyBlock() async {
        await enqueueLifecycleOperation { [weak self] in
            self?.verifyBlockNow()
        }
    }

    private func verifyBlockNow() {
        guard barPresentation == .expanded else { return }
        if isPointerDown() {
            // Mid-drag: judge the block once the pointer is released.
            scheduleBlockCheck()
            return
        }
        var frames: [CGRect] = []
        if let warningItem, recoveryState.isVisible {
            guard let frame = warningItem.menuBarFrame else { return }
            frames.append(frame)
        }
        for name in order {
            guard let item = items[name], item.isVisible else { continue }
            guard let frame = item.statusItemFrame else { return }
            frames.append(frame)
        }
        if StatusItemBlockPlan.isContiguous(frames) {
            blockRegatherAttempted = false
            return
        }
        guard !blockRegatherAttempted else { return }
        blockRegatherAttempted = true
        regatherBlock()
    }

    private func regatherBlock() {
        blockPlan.advanceGeneration()
        blockGenerationStore.set(blockPlan.generation, forKey: Self.blockGenerationKey)
        FileHandle.standardError.write(Data(
            "pinchos: menu bar items were separated; regathering them (block generation \(blockPlan.generation))\n".utf8
        ))
        let placements = blockPlan.placeItems(order)
        for (name, placement) in zip(order, placements) {
            items[name]?.relocateStatusItem(to: placement)
        }
        if let warningItem {
            statusItemHost.removeStatusItem(warningItem)
            self.warningItem = nil
            updateRecoveryItem()
        }
        menuGeneration += 1
        scheduleBlockCheck()
    }

    func showParseError(_ description: String) async {
        await enqueueLifecycleOperation { [weak self] in
            self?.showRecoveryNow(.error(message: description, configExists: true))
        }
    }

    func showMissingConfig() async {
        await enqueueLifecycleOperation { [weak self] in
            self?.showRecoveryNow(.missingConfig)
        }
    }

    private func showRecoveryNow(_ state: RecoveryState) {
        recoveryState = state
        updateRecoveryItem()
    }

    private var recoveryTitle: String {
        if case .error = recoveryState {
            return "pinchos \u{26A0}\u{FE0E}"
        }
        return "pinchos"
    }

    /// Spoken recovery label. The ⚠︎ glyph is visual only.
    private var recoveryAccessibilityLabel: String {
        switch recoveryState {
        case .hidden:
            return "pinchos"
        case .emptyConfig:
            return "pinchos, no items configured"
        case .missingConfig:
            return "pinchos, no configuration found"
        case .error:
            return "pinchos, configuration error"
        }
    }

    private func updateRecoveryItem() {
        guard recoveryState.isVisible else { return }
        if barPresentation == .collapsed {
            warningItem?.setVisible(false, at: blockPlan.recoveryPlacement)
            return
        }
        if warningItem == nil {
            guard let statusItem = statusItemHost.makeStatusItem(placement: blockPlan.recoveryPlacement) else {
                return
            }
            statusItem.button?.target = self
            statusItem.button?.action = #selector(handleWarningClick)
            statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
            warningItem = statusItem
        }
        warningItem?.button?.title = recoveryTitle
        warningItem?.button?.setAccessibilityLabel(recoveryAccessibilityLabel)
        warningItem?.button?.setAccessibilityHelp("Open recovery actions for the Pinchos configuration.")
    }

    /// A plain left/right click shows the compact menu (cached rows, actions,
    /// Refresh Now, and global items without runtime diagnostics).
    /// Holding Option while clicking reveals the full diagnostics menu instead
    /// -- the same way Option-clicking the system WiFi item shows signal details.
    func showLifecycleMenu(for statusItem: NSStatusItem) {
        let revealsDiagnostics = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        if collapsedStatusItem === statusItem {
            _ = requestCollapsedMenu()
            return
        }
        // Compact click stays synchronous and cache-only. Option-click uses
        // the same in-process snapshots as tests; it never invents cache
        // health and does not run commands merely to inspect them.
        if revealsDiagnostics {
            _ = requestDiagnosticsMenu(for: statusItem)
            return
        }
        let menu = makeLifecycleMenuImmediately(for: statusItem)
        present(menu: menu, on: statusItem)
    }

    @discardableResult
    func requestDiagnosticsMenu(for statusItem: NSStatusItem) -> Task<LifecycleMenuBuild, Never> {
        menuGeneration += 1
        let generation = menuGeneration
        return Task { @MainActor [weak self, statusItem, generation] in
            guard let self else { return LifecycleMenuBuild(menu: NSMenu(), isCurrent: false) }
            let build = await self.makeLifecycleMenuBuild(for: statusItem, revealsDiagnostics: true)
            guard build.isCurrent,
                  self.barPresentation == .expanded,
                  self.menuGeneration == generation,
                  self.items.values.contains(where: { $0.owns(statusItem: statusItem) })
            else { return build }
            self.present(menu: build.menu, on: statusItem)
            return build
        }
    }

    private func currentConfig() -> PinchosConfig {
        PinchosConfig(items: order.compactMap { items[$0]?.config })
    }

    private func rebuild(with config: PinchosConfig) async {
        let oldItems = order.compactMap { items[$0] }
        let deadline = LifecycleDeadline.makeInstant()
        await withTaskGroup(of: Void.self) { group in
            for item in oldItems {
                group.addTask { @MainActor in await item.prepareRemoval(deadline: deadline) }
            }
        }
        // The plan's positions make the menu bar read left-to-right like the
        // TOML file. Creating in reverse declaration order gives the same
        // result wherever a position is not honored, because NSStatusBar
        // grows from the right-side anchor toward the left.
        let placements = blockPlan.placeItems(config.items.map(\.name))
        let newItems = zip(config.items, placements).reversed().map { itemConfig, placement in
            itemFactory.make(
                config: itemConfig,
                menuDelegate: self,
                initiallyVisible: false,
                placement: placement
            )
        }

        for item in oldItems {
            item.commitRemoval()
        }
        items = Dictionary(uniqueKeysWithValues: newItems.map { ($0.config.name, $0) })
        order = config.items.map(\.name)
        for item in newItems.reversed() {
            item.activate()
        }
    }

    private func apply(diff: ConfigDiff, config: PinchosConfig) async {
        if diff.requiresNativeRebuild {
            await rebuild(with: config)
            menuGeneration += 1
            return
        }

        // An incremental add is always a prefix addition (anything else
        // requires a native rebuild), so each added item takes the next place
        // left of the block. Reverse the added sequence so several prefix
        // additions keep declaration order.
        let addedItems = diff.added.reversed().map {
            itemFactory.make(
                config: $0,
                menuDelegate: self,
                initiallyVisible: false,
                placement: blockPlan.placeLeadingItem($0.name)
            )
        }

        // Quiescing and cancellation for every changed and removed item is
        // fired and awaited under one shared, monotonic deadline instead of
        // one item at a time, so total wait time is bounded by the deadline
        // plus small coordination overhead rather than by item count.
        let deadline = LifecycleDeadline.makeInstant()
        await withTaskGroup(of: Void.self) { group in
            for changedConfig in diff.changed {
                if let item = items[changedConfig.name] {
                    group.addTask { @MainActor in
                        await item.prepareUpdate(config: changedConfig, deadline: deadline)
                    }
                }
            }
            for name in diff.removed {
                if let item = items[name] {
                    group.addTask { @MainActor in await item.prepareRemoval(deadline: deadline) }
                }
            }
        }

        let removedItems = diff.removed.compactMap { items.removeValue(forKey: $0) }
        for item in removedItems {
            item.commitRemoval()
        }
        for item in diff.changed {
            items[item.name]?.commitPreparedUpdate()
        }
        for item in addedItems.reversed() {
            items[item.config.name] = item
            item.activate()
        }
        order = diff.newOrder
        menuGeneration += 1
    }

    func shutdown() async {
        await enqueueLifecycleOperation { [weak self] in
            await self?.shutdownNow()
        }
    }

    private func shutdownNow() async {
        let deadline = LifecycleDeadline.makeInstant()
        let itemsToTearDown = order.compactMap { items[$0] }
        await withTaskGroup(of: Void.self) { group in
            for item in itemsToTearDown {
                group.addTask { @MainActor in await item.tearDown(deadline: deadline) }
            }
        }
        blockCheckTask?.cancel()
        blockCheckTask = nil
        items.removeAll()
        order.removeAll()
        clearWarningItem()
        removeCollapsedStatusItem()
        barPresentation = .expanded
    }

    private func enqueueLifecycleOperation(_ operation: @escaping @MainActor () async -> Void) async {
        lifecycleGeneration += 1
        let generation = lifecycleGeneration
        let previous = lifecycleTail
        let task = Task { @MainActor in
            _ = await previous?.value
            await operation()
        }
        lifecycleTail = task
        _ = await task.value
        if lifecycleGeneration == generation {
            lifecycleTail = nil
        }
    }

    private func clearWarningItem() {
        if let warningItem {
            statusItemHost.removeStatusItem(warningItem)
        }
        warningItem = nil
        recoveryState = .hidden
    }

    private func synchronizeCollapsedVisibility() {
        guard barPresentation == .collapsed else { return }
        warningItem?.setVisible(false, at: blockPlan.recoveryPlacement)
        for item in items.values {
            item.setStatusItemVisible(false)
        }
    }

    private func restoreExpandedVisibility() {
        warningItem?.setVisible(recoveryState.isVisible, at: blockPlan.recoveryPlacement)
        for item in items.values {
            item.setStatusItemVisible(true)
        }
    }

    /// The Pinchos "tres pinchos" mark (design/Pinchos Icon.dc.html §4,
    /// monochrome rendition) as a template image, so the menu bar tints it to
    /// match the light/dark appearance. Replaces the earlier `pin.fill` SF
    /// Symbol on the collapsed tray icon.
    private static func collapsedTrayIcon() -> NSImage {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 32 32"><line x1="8.5" y1="26" x2="8.5" y2="14" stroke="#000000" stroke-width="2.6" stroke-linecap="round"></line><circle cx="8.5" cy="11.6" r="3" fill="#000000"></circle><line x1="16" y1="26" x2="16" y2="9.5" stroke="#000000" stroke-width="2.6" stroke-linecap="round"></line><circle cx="16" cy="6.9" r="3" fill="#000000"></circle><line x1="23.5" y1="26" x2="23.5" y2="16.5" stroke="#000000" stroke-width="2.6" stroke-linecap="round"></line><circle cx="23.5" cy="14.1" r="3" fill="#000000"></circle></svg>
        """
        if let image = NSImage(data: Data(svg.utf8)) {
            image.size = NSSize(width: 16, height: 16)
            return image
        }
        return NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinchos") ?? NSImage()
    }

    private func installCollapsedStatusItem() -> Bool {
        guard collapsedStatusItem == nil,
              let statusItem = statusItemHost.makeStatusItem(placement: blockPlan.collapsedTrayPlacement)
        else {
            return collapsedStatusItem != nil
        }
        let image = Self.collapsedTrayIcon()
        image.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.title = ""
        statusItem.button?.toolTip = "Pinchos"
        statusItem.button?.setAccessibilityLabel("Pinchos")
        statusItem.button?.target = self
        statusItem.button?.action = #selector(handleCollapsedClick)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        collapsedStatusItem = statusItem
        menuGeneration += 1
        return true
    }

    private func removeCollapsedStatusItem() {
        if let collapsedStatusItem {
            statusItemHost.removeStatusItem(collapsedStatusItem)
        }
        collapsedStatusItem = nil
        menuGeneration += 1
    }

    @objc private func collapseAction() {
        guard barPresentation == .expanded else { return }
        guard installCollapsedStatusItem() else { return }
        barPresentation = .collapsed
        synchronizeCollapsedVisibility()
    }

    @objc private func expandAction() {
        guard barPresentation == .collapsed else { return }
        barPresentation = .expanded
        restoreExpandedVisibility()
        removeCollapsedStatusItem()
        updateRecoveryItem()
    }

    @objc private func handleCollapsedClick() {
        _ = requestCollapsedMenu()
    }

    @discardableResult
    func requestCollapsedMenu() -> Task<LifecycleMenuBuild, Never>? {
        guard barPresentation == .collapsed, let collapsedStatusItem else { return nil }
        let revealsDiagnostics = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        let generation = menuGeneration
        return Task { @MainActor [weak self, collapsedStatusItem, generation, revealsDiagnostics] in
            guard let self else { return LifecycleMenuBuild(menu: NSMenu(), isCurrent: false) }
            let build = await self.makeCollapsedMenuBuild(revealsDiagnostics: revealsDiagnostics)
            guard build.isCurrent,
                  self.barPresentation == .collapsed,
                  self.collapsedStatusItem === collapsedStatusItem,
                  self.menuGeneration == generation else { return build }
            self.present(menu: build.menu, on: collapsedStatusItem)
            return build
        }
    }

    @objc private func handleWarningClick() {
        guard warningItem != nil else { return }
        Task { @MainActor [weak self] in
            guard let self, let warningItem = self.warningItem else { return }
            let menu = self.buildRecoveryMenu()
            self.present(menu: menu, on: warningItem)
        }
    }

    private func buildRecoveryMenu() -> NSMenu {
        let menu = NSMenu()
        if case .error(let message, _) = recoveryState {
            menu.addItem(disabledItem(title: DiagnosticPreviewFormatter.sanitizeVisibleText(message)))
            menu.addItem(NSMenuItem.separator())
        }
        for action in recoveryState.menu.actions {
            let selector: Selector
            switch action {
            case .createExampleConfig:
                selector = #selector(createExampleConfigAction)
            case .openConfig:
                selector = #selector(openConfigAction)
            case .openConfigDirectory:
                selector = #selector(openConfigDirectoryAction)
            case .reload:
                selector = #selector(reloadConfigAction)
            case .quit:
                selector = #selector(quitAction)
            }
            let item = NSMenuItem(title: action.rawValue, action: selector, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    /// The shipped plain-click menu: cached rows, Refresh Now, and the global
    /// footer, with no runtime diagnostics. Option-click uses `makeLifecycleMenu`.
    func makeLifecycleMenuImmediately(forManagedItem item: (any ManagedItemLifecycle)?) -> NSMenu {
        let menu = NSMenu()
        if let item {
            addCompactCommandContent(item: item, to: menu)
        }
        addGlobalMenuContentImmediately(to: menu)
        return menu
    }

    private func makeLifecycleMenuImmediately(for statusItem: NSStatusItem) -> NSMenu {
        let item = items.values.first(where: { $0.owns(statusItem: statusItem) })
        return makeLifecycleMenuImmediately(forManagedItem: item)
    }

    private func addGlobalMenuContentImmediately(to menu: NSMenu) {
        menu.addItem(makePresentationMenuItem())
        for (title, selector, key) in [("Open Config", #selector(openConfigAction), ""), ("Reload Config", #selector(reloadConfigAction), "r"), ("Quit Pinchos", #selector(quitAction), "q")] {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
        }
    }

    /// Rows, separator, and Refresh Now. Shared by the synchronous plain-click
    /// path and the Option-click builder, which then appends diagnostics.
    private func addCompactCommandContent(item: any ManagedItemLifecycle, to menu: NSMenu) {
        addCompactCommandContent(item: item, snapshot: captureMenuSnapshot(for: item), to: menu)
    }

    private func addCompactCommandContent(
        item: any ManagedItemLifecycle,
        snapshot: ItemMenuSnapshot,
        to menu: NSMenu
    ) {
        addMenuRows(for: item, rows: snapshot.rows, to: menu)
        addSeparatorIfNeeded(to: menu)
        guard let token = snapshot.refreshNowToken else { return }
        let refresh = NSMenuItem(title: "Refresh Now", action: #selector(refreshAction(_:)), keyEquivalent: "")
        refresh.target = self
        refresh.representedObject = RefreshActionTarget(item: item, token: token)
        menu.addItem(refresh)
    }

    private func captureMenuSnapshot(for item: any ManagedItemLifecycle) -> ItemMenuSnapshot {
        let configurationRevision = item.configurationRevision
        let rows = item.menuRows
        let rowStates = rows.indices.map { index in
            ItemMenuSnapshot.Row(
                config: rows[index],
                value: item.menuRowValue(at: index),
                freshness: item.menuRowFreshness(at: index),
                runtimeSnapshot: item.menuRowRuntimeSnapshot(at: index),
                actionToken: rows[index].action == nil ? nil : item.menuRowActionToken(at: index)
            )
        }
        return ItemMenuSnapshot(
            configurationRevision: configurationRevision,
            iconDiagnosticNote: item.iconDiagnosticNote,
            refreshNowToken: item.refreshNowToken,
            rows: rowStates
        )
    }

    func makeLifecycleMenu(for statusItem: NSStatusItem?, revealsDiagnostics: Bool = true) async -> NSMenu {
        await makeLifecycleMenuBuild(for: statusItem, revealsDiagnostics: revealsDiagnostics).menu
    }

    private func makeLifecycleMenuBuild(for statusItem: NSStatusItem?, revealsDiagnostics: Bool) async -> LifecycleMenuBuild {
        let item = statusItem.flatMap { statusItem in
            items.values.first(where: { $0.owns(statusItem: statusItem) })
        }
        return await makeLifecycleMenuBuild(forManagedItem: item, revealsDiagnostics: revealsDiagnostics)
    }

    func makeLifecycleMenu(forManagedItem item: (any ManagedItemLifecycle)?, revealsDiagnostics: Bool = true) async -> NSMenu {
        await makeLifecycleMenuBuild(forManagedItem: item, revealsDiagnostics: revealsDiagnostics).menu
    }

    func makeLifecycleMenuBuild(
        forManagedItem item: (any ManagedItemLifecycle)?,
        revealsDiagnostics: Bool = true
    ) async -> LifecycleMenuBuild {
        await makeLifecycleMenuBuild(
            forManagedItem: item,
            revealsDiagnostics: revealsDiagnostics,
            includesGlobalFooter: true
        )
    }

    /// Builds one item's menu. When `includesGlobalFooter` is `false` (the
    /// collapsed tray's per-item submenus) the menu carries only the item's
    /// own content -- no Collapse/Expand Pinchos, Open Config, Reload Config,
    /// or Quit -- since the collapsed tray shows that footer once at its
    /// top level instead of once per submenu.
    private func makeLifecycleMenuBuild(
        forManagedItem item: (any ManagedItemLifecycle)?,
        revealsDiagnostics: Bool,
        includesGlobalFooter: Bool,
        itemMenuSnapshot: ItemMenuSnapshot? = nil
    ) async -> LifecycleMenuBuild {
        let controllerMenuGeneration = menuGeneration
        let menu = NSMenu()
        var itemSnapshot: ItemMenuSnapshot?
        var contentIsCurrent = true
        if let item {
            let snapshot = itemMenuSnapshot ?? captureMenuSnapshot(for: item)
            itemSnapshot = snapshot
            contentIsCurrent = await addMenuContent(
                for: item,
                snapshot: snapshot,
                to: menu,
                revealsDiagnostics: revealsDiagnostics,
                includesGlobalFooter: includesGlobalFooter
            )
        }
        if contentIsCurrent, includesGlobalFooter {
            await addGlobalMenuContent(to: menu, includesSchedulerDiagnostics: revealsDiagnostics)
        }
        var isCurrent = contentIsCurrent && menuGeneration == controllerMenuGeneration
        if let item, let itemSnapshot {
            isCurrent = isCurrent && item.configurationRevision == itemSnapshot.configurationRevision
        }
        if !isCurrent {
            menu.removeAllItems()
        }
        return LifecycleMenuBuild(menu: menu, isCurrent: isCurrent)
    }

    func makeCollapsedMenu(revealsDiagnostics: Bool = true) async -> NSMenu {
        await makeCollapsedMenuBuild(revealsDiagnostics: revealsDiagnostics).menu
    }

    func makeCollapsedMenuBuild(revealsDiagnostics: Bool = true) async -> LifecycleMenuBuild {
        let controllerMenuGeneration = menuGeneration
        let menu = NSMenu()
        var isCurrent = true
        if recoveryState.isVisible {
            menu.addItem(makeCollapsedRecoveryItem())
        }
        let topLevelItems = collapsedItemSnapshots()
        for itemSnapshot in topLevelItems {
            guard collapsedItemIsCurrent(itemSnapshot),
                  menuGeneration == controllerMenuGeneration
            else {
                isCurrent = false
                break
            }
            let submenuBuild = await makeLifecycleMenuBuild(
                forManagedItem: itemSnapshot.item,
                revealsDiagnostics: revealsDiagnostics,
                includesGlobalFooter: false,
                itemMenuSnapshot: itemSnapshot.menuSnapshot
            )
            guard submenuBuild.isCurrent,
                  collapsedItemIsCurrent(itemSnapshot),
                  menuGeneration == controllerMenuGeneration
            else {
                isCurrent = false
                break
            }
            let runtimeSnapshot = await itemSnapshot.item.runtimeSnapshot()
            guard collapsedItemIsCurrent(itemSnapshot),
                  menuGeneration == controllerMenuGeneration
            else {
                isCurrent = false
                break
            }
            let rowInfo = collapsedRow(config: itemSnapshot.config, snapshot: runtimeSnapshot)
            let row = NSMenuItem(title: rowInfo.title, action: nil, keyEquivalent: "")
            if let image = StatusItemIconRenderer.system.render(rowInfo.iconSource).image {
                row.image = image
            }
            row.setAccessibilityLabel(rowInfo.spoken)
            row.submenu = submenuBuild.menu
            menu.addItem(row)
        }
        if isCurrent {
            if topLevelItems.isEmpty {
                menu.addItem(disabledItem(title: "No visible Pinchos"))
            }
            menu.addItem(NSMenuItem.separator())
            await addGlobalMenuContent(to: menu, includesSchedulerDiagnostics: revealsDiagnostics)
        }
        isCurrent = isCurrent
            && menuGeneration == controllerMenuGeneration
            && topLevelItems.allSatisfy(collapsedItemIsCurrent)
        if !isCurrent {
            menu.removeAllItems()
        }
        return LifecycleMenuBuild(menu: menu, isCurrent: isCurrent)
    }

    private func makeCollapsedRecoveryItem() -> NSMenuItem {
        let item = NSMenuItem(title: recoveryTitle, action: nil, keyEquivalent: "")
        item.submenu = buildRecoveryMenu()
        item.setAccessibilityLabel(recoveryAccessibilityLabel)
        item.setAccessibilityHelp("Open recovery actions for the Pinchos configuration.")
        return item
    }

    private func collapsedItemSnapshots() -> [CollapsedItemSnapshot] {
        return order.compactMap { name in
            guard let item = items[name], item.isVisible else { return nil }
            return CollapsedItemSnapshot(
                name: name,
                item: item,
                itemID: ObjectIdentifier(item),
                config: item.config,
                configurationRevision: item.configurationRevision,
                menuSnapshot: captureMenuSnapshot(for: item)
            )
        }
    }

    private func collapsedItemIsCurrent(_ snapshot: CollapsedItemSnapshot) -> Bool {
        guard let item = items[snapshot.name] else { return false }
        return ObjectIdentifier(item) == snapshot.itemID
            && item.isVisible
            && item.configurationRevision == snapshot.configurationRevision
    }

    /// The first-level label (and current icon source) of a collapsed-menu row,
    /// mirrored exactly from what that item's own menu-bar slot renders. A
    /// command item shows its value run through the item's `format` (so
    /// `{output}%` keeps its suffix) and, like the bar, falls back to
    /// `error_text` when there is no value -- never its config name. The icon
    /// source follows the bar and the config's icon.
    private func collapsedRow(
        config commandConfig: ItemConfig,
        snapshot: ItemRuntimeSnapshot
    ) -> (title: String, spoken: String, iconSource: ItemIconSource?) {
        let value = snapshot.fullOutput.map { lastTrimmedLine(of: $0) }
        let formatted = value.flatMap { $0.isEmpty ? nil : applyFormat(commandConfig.format, output: $0) }
            ?? "–"
        let visible = formatted == "–"
            ? formatted
            : DiagnosticPreviewFormatter.boundedVisibleText(formatted)
        let title = visible + snapshot.freshness.marker
        let spoken = snapshot.freshness.spokenDescription(valueText: formatted == "–" ? nil : visible)
        return (title, "\(commandConfig.name), \(spoken)", commandConfig.iconSource)
    }

    private func makePresentationMenuItem() -> NSMenuItem {
        let title: String
        let selector: Selector
        switch barPresentation {
        case .expanded:
            title = "Collapse Pinchos"
            selector = #selector(collapseAction)
        case .collapsed:
            title = "Expand Pinchos"
            selector = #selector(expandAction)
        }
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    /// Optional scheduler diagnostics, then the shared footer.
    private func addGlobalMenuContent(to menu: NSMenu, includesSchedulerDiagnostics: Bool = true) async {
        if includesSchedulerDiagnostics {
            await addSchedulerDiagnostics(to: menu)
        }
        addGlobalMenuContentImmediately(to: menu)
    }

    /// Builds the command item's content before the shared global footer.
    private func addMenuContent(
        for item: any ManagedItemLifecycle,
        snapshot: ItemMenuSnapshot,
        to menu: NSMenu,
        revealsDiagnostics: Bool,
        includesGlobalFooter: Bool
    ) async -> Bool {
        let isCurrent = await addCommandContent(
            item: item,
            snapshot: snapshot,
            to: menu,
            revealsDiagnostics: revealsDiagnostics
        )
        guard isCurrent else { return false }
        if includesGlobalFooter {
            menu.addItem(NSMenuItem.separator())
        }
        return true
    }

    private func addCommandContent(
        item: any ManagedItemLifecycle,
        snapshot: ItemMenuSnapshot,
        to menu: NSMenu,
        revealsDiagnostics: Bool
    ) async -> Bool {
        addCompactCommandContent(item: item, snapshot: snapshot, to: menu)
        guard revealsDiagnostics else { return true }
        menu.addItem(NSMenuItem.separator())
        let runtime = await item.runtimeSnapshot()
        guard item.configurationRevision == snapshot.configurationRevision else { return false }
        addRuntimeState(from: runtime, to: menu)
        if let note = snapshot.iconDiagnosticNote {
            menu.addItem(disabledItem(title: "Icon: \(DiagnosticPreviewFormatter.sanitizeVisibleText(note))"))
        }
        menu.addItem(NSMenuItem.separator())
        addDiagnostics(from: runtime.runnerSnapshot, to: menu)
        var addedSourceRows = false
        for rowState in snapshot.rows where rowState.config.run != nil {
            guard let rowRuntime = rowState.runtimeSnapshot else { continue }
            if !addedSourceRows {
                menu.addItem(NSMenuItem.separator())
                addedSourceRows = true
            }
            addRuntimeState(from: rowRuntime, to: menu, label: rowState.config.label)
        }
        var menuRowSnapshots: [(index: Int, snapshot: CommandRunnerSnapshot?)] = []
        for (index, rowState) in snapshot.rows.enumerated() where rowState.config.action != nil {
            guard item.configurationRevision == snapshot.configurationRevision else { return false }
            let rowSnapshot: CommandRunnerSnapshot?
            if let token = rowState.actionToken {
                rowSnapshot = await item.menuRowSnapshot(at: index, expecting: token)
            } else {
                rowSnapshot = nil
            }
            guard item.configurationRevision == snapshot.configurationRevision else { return false }
            menuRowSnapshots.append((index: index, snapshot: rowSnapshot))
        }
        if menuRowSnapshots.contains(where: { $0.snapshot != nil }) {
            menu.addItem(NSMenuItem.separator())
            addMenuRowDiagnostics(rows: snapshot.rows.map(\.config), snapshots: menuRowSnapshots, to: menu)
        }
        return true
    }

    private func addMenuRows(
        for item: any ManagedItemLifecycle,
        rows: [ItemMenuSnapshot.Row],
        to menu: NSMenu
    ) {
        for (index, rowState) in rows.enumerated() {
            let row = rowState.config
            if row.separator {
                addSeparatorIfNeeded(to: menu)
                continue
            }
            let title = menuRowTitle(row, value: rowState.value, freshness: rowState.freshness)
            if row.action != nil, let token = rowState.actionToken {
                let menuItem = NSMenuItem(title: title, action: #selector(menuRowAction(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = MenuRowTarget(item: item, index: index, token: token)
                menuItem.setAccessibilityLabel(menuRowSpoken(row, value: rowState.value, freshness: rowState.freshness))
                menu.addItem(menuItem)
            } else {
                let menuItem = disabledItem(title: title)
                menuItem.setAccessibilityLabel(menuRowSpoken(row, value: rowState.value, freshness: rowState.freshness))
                menu.addItem(menuItem)
            }
        }
    }

    private func addSeparatorIfNeeded(to menu: NSMenu) {
        guard !menu.items.isEmpty, menu.items.last?.isSeparatorItem != true else { return }
        menu.addItem(NSMenuItem.separator())
    }

    private func menuRowTitle(
        _ row: MenuRowConfig,
        value: String?,
        freshness: ValueFreshness
    ) -> String {
        let label = row.label ?? ""
        guard !row.separator else { return "" }
        let resolvedValue: String?
        if row.value != nil {
            resolvedValue = value
        } else if row.run != nil {
            resolvedValue = freshness.rowValueText(current: value)
        } else {
            resolvedValue = nil
        }
        guard let resolvedValue else { return label }
        let visible = resolvedValue.isEmpty
            ? "–"
            : DiagnosticPreviewFormatter.boundedVisibleText(resolvedValue)
        let marker = row.run == nil ? "" : freshness.marker
        return "\(label): \(visible)\(marker)"
    }

    private func menuRowSpoken(
        _ row: MenuRowConfig,
        value: String?,
        freshness: ValueFreshness
    ) -> String {
        let label = row.label ?? ""
        guard row.run != nil else {
            if let value, !value.isEmpty {
                let spokenValue = DiagnosticPreviewFormatter.boundedVisibleText(value)
                return label.isEmpty ? spokenValue : "\(label), \(spokenValue)"
            }
            return label
        }
        let spokenValue = freshness.rowValueText(current: value)
        let valueText: String?
        if spokenValue == "Loading…" || spokenValue == "–" {
            valueText = nil
        } else {
            valueText = DiagnosticPreviewFormatter.boundedVisibleText(spokenValue)
        }
        let description = freshness.spokenDescription(valueText: valueText)
        if label.isEmpty {
            return description
        }
        return "\(label), \(description)"
    }

    /// A light-touch, always-present line surfacing the one application-scoped
    /// `CommandScheduler`'s global saturation, independent of which (if any)
    /// item's lifecycle menu is showing. Only mentions queued/coalesced/
    /// delayed counts when they are non-zero so the common, unsaturated case
    /// stays a single short line.
    private func addSchedulerDiagnostics(to menu: NSMenu) async {
        let diagnostics = await scheduler.diagnostics()
        var title = "Scheduler: \(diagnostics.activeSessions)/\(diagnostics.maxActiveSessions) active"
        if diagnostics.queuedSessions > 0 {
            title += ", \(diagnostics.queuedSessions) queued"
        }
        if diagnostics.coalescedCount > 0 {
            title += ", \(diagnostics.coalescedCount) coalesced"
        }
        if diagnostics.delayedAcquisitions > 0 {
            title += ", \(diagnostics.delayedAcquisitions) delayed"
        }
        menu.addItem(disabledItem(title: title))
        menu.addItem(NSMenuItem.separator())
    }

    private func addMenuRowDiagnostics(
        rows: [MenuRowConfig],
        snapshots: [(index: Int, snapshot: CommandRunnerSnapshot?)],
        to menu: NSMenu
    ) {
        for entry in snapshots {
            guard let snapshot = entry.snapshot, rows.indices.contains(entry.index) else { continue }
            let title = rows[entry.index].label ?? ""
            let actionPrefix = "Action \"\(title)\": "
            menu.addItem(disabledItem(title: actionPrefix + (snapshot.isRunning ? "running" : "waiting")))
            if let execution = snapshot.lastExecution {
                switch execution.terminalReason {
                case .exited(let code):
                    menu.addItem(disabledItem(title: actionPrefix + "last exit code: \(code)"))
                case .signaled(let signal):
                    menu.addItem(disabledItem(title: actionPrefix + "last signal: \(signal)"))
                case .timedOut:
                    menu.addItem(disabledItem(title: actionPrefix + "last result: timed out"))
                case .cancelled:
                    menu.addItem(disabledItem(title: actionPrefix + "last result: cancelled"))
                case .launchFailed(let message):
                    menu.addItem(disabledItem(title: actionPrefix + "launch failed"))
                    if !message.isEmpty {
                        menu.addItem(launchFailurePreviewItem(prefix: actionPrefix + "launch: ", fullText: message))
                    }
                }
                let stderrLine = lastTrimmedLine(of: execution.stderr)
                if !stderrLine.isEmpty {
                    menu.addItem(stderrPreviewItem(prefix: actionPrefix + "stderr: ", fullText: stderrLine))
                }
                if !execution.stdout.isEmpty {
                    menu.addItem(copyItem(title: "Copy \"\(title)\" Output", text: execution.stdout))
                }
                if !execution.stderr.isEmpty {
                    menu.addItem(copyItem(title: "Copy \"\(title)\" Error", text: execution.stderr))
                }
            }
            if snapshot.skippedRefreshes > 0 {
                menu.addItem(disabledItem(title: actionPrefix + "skipped invocations: \(snapshot.skippedRefreshes)"))
            }
        }
    }

    private func copyItem(title: String, text: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(copyDiagnosticText(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = CopyTextTarget(text: text)
        item.setAccessibilityHelp("Copies the complete retained text to the clipboard, unabridged.")
        return item
    }

    @objc private func copyDiagnosticText(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? CopyTextTarget else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(target.text, forType: .string)
    }

    private func addRuntimeState(
        from snapshot: ItemRuntimeSnapshot,
        to menu: NSMenu,
        label: String? = nil
    ) {
        let prefix = sourceDiagnosticPrefix(label)
        menu.addItem(disabledItem(title: prefix + "State: \(snapshot.status.rawValue)"))
        if let fullOutput = snapshot.fullOutput {
            menu.addItem(valuePreviewItem(prefix: prefix + "Value: ", fullText: fullOutput))
        } else {
            menu.addItem(disabledItem(title: prefix + "Value: unavailable"))
        }
        menu.addItem(disabledItem(title: prefix + "Last attempt: \(snapshot.lastAttemptedAt.map(formatTimestamp) ?? "unavailable")"))
        menu.addItem(disabledItem(title: prefix + "Last success: \(snapshot.lastUpdatedAt.map(formatTimestamp) ?? "unavailable")"))
        menu.addItem(disabledItem(title: prefix + "Stale: \(snapshot.isStale ? "yes" : "no")"))
        if snapshot.freshness.isSchedulerDelayed {
            menu.addItem(disabledItem(title: prefix + "Delay: scheduler"))
        }
        if snapshot.freshness.state == .refreshing {
            menu.addItem(disabledItem(title: prefix + "Refresh: queued or active"))
        }
        if let duration = snapshot.lastRunDuration {
            menu.addItem(disabledItem(title: prefix + String(format: "Last duration: %.3fs", duration)))
        }
        if let exitStatus = snapshot.exitStatus {
            menu.addItem(disabledItem(title: prefix + "Last exit: \(exitStatus)"))
        }
        if let errorSummary = snapshot.errorSummary {
            menu.addItem(stderrPreviewItem(prefix: prefix + "Error: ", fullText: errorSummary))
        }
        if let fullOutput = snapshot.fullOutput, !fullOutput.isEmpty {
            let copyTitle = label.map { "Copy \"\($0)\" Output" } ?? "Copy Full Output"
            menu.addItem(copyItem(title: copyTitle, text: fullOutput))
        }
        if let stderr = snapshot.lastExecution?.stderr, !stderr.isEmpty {
            let copyTitle = label.map { "Copy \"\($0)\" Error" } ?? "Copy Full Error"
            menu.addItem(copyItem(title: copyTitle, text: stderr))
        }
    }

    private func sourceDiagnosticPrefix(_ label: String?) -> String {
        guard let label else { return "" }
        return "Value \"\(label)\": "
    }

    private func addDiagnostics(from snapshot: CommandRunnerSnapshot, to menu: NSMenu) {
        menu.addItem(disabledItem(title: snapshot.isRunning ? "Status: running" : "Status: waiting"))
        if let execution = snapshot.lastExecution {
            switch execution.terminalReason {
            case .exited(let code):
                menu.addItem(disabledItem(title: "Last exit code: \(code)"))
            case .signaled(let signal):
                menu.addItem(disabledItem(title: "Last signal: \(signal)"))
            case .timedOut:
                menu.addItem(disabledItem(title: "Last result: timed out"))
            case .cancelled:
                menu.addItem(disabledItem(title: "Last result: cancelled"))
            case .launchFailed(let message):
                menu.addItem(disabledItem(title: "Last result: launch failed"))
                if !message.isEmpty {
                    menu.addItem(launchFailurePreviewItem(prefix: "launch: ", fullText: message))
                }
            }
            menu.addItem(disabledItem(title: String(format: "Duration: %.3fs", execution.duration)))
            menu.addItem(
                disabledItem(
                    title: execution.stdoutTruncated
                        ? "stdout: truncated (\(execution.stdoutBytesRead) bytes)"
                        : "stdout: \(execution.stdoutBytesRead) bytes"))
            menu.addItem(
                disabledItem(
                    title: execution.stderrTruncated
                        ? "stderr: truncated (\(execution.stderrBytesRead) bytes)"
                        : "stderr: \(execution.stderrBytesRead) bytes"))
            let stderrLine = lastTrimmedLine(of: execution.stderr)
            if !stderrLine.isEmpty {
                menu.addItem(stderrPreviewItem(prefix: "stderr: ", fullText: stderrLine))
            }
        }
        menu.addItem(disabledItem(title: "Skipped ticks: \(snapshot.skippedRefreshes)"))
    }

    /// An informational row: keyboard can reach it, Return does nothing.
    /// `action` stays nil so AppKit will not treat it as an executable item.
    private func disabledItem(title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// Builds a disabled, bounded-preview diagnostics line under `limits`
    /// and, when the preview is truncated, an accessibility label/help pair
    /// that names the true byte/line totals so VoiceOver doesn't have to
    /// read a truncation marker embedded in the visible title.
    private func previewItem(prefix: String, fullText: String, limits: DiagnosticPreviewFormatter.Limits) -> NSMenuItem {
        let preview = DiagnosticPreviewFormatter.preview(fullText, limits: limits)
        let item = disabledItem(title: prefix + preview.text)
        if preview.isTruncated {
            item.setAccessibilityLabel(prefix.trimmingCharacters(in: CharacterSet(charactersIn: ": ")))
            item.setAccessibilityHelp("Truncated preview; use the corresponding Copy action for the full text.")
        }
        return item
    }

    private func valuePreviewItem(prefix: String, fullText: String) -> NSMenuItem {
        previewItem(prefix: prefix, fullText: fullText, limits: .menuValue)
    }

    private func stderrPreviewItem(prefix: String, fullText: String) -> NSMenuItem {
        previewItem(prefix: prefix, fullText: fullText, limits: .menuStderr)
    }

    private func launchFailurePreviewItem(prefix: String, fullText: String) -> NSMenuItem {
        previewItem(prefix: prefix, fullText: fullText, limits: .actionDiagnostics)
    }

    private func present(menu: NSMenu, on statusItem: NSStatusItem) {
        statusItemHost.present(menu: menu, on: statusItem)
    }

    @objc private func refreshAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? RefreshActionTarget else { return }
        target.item.refreshNow(expecting: target.token)
    }

    @objc private func menuRowAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? MenuRowTarget else { return }
        target.item.invokeMenuRow(at: target.index, expecting: target.token)
    }

    @objc private func reloadConfigAction() {
        onReload()
    }

    @objc private func createExampleConfigAction() {
        guard recoveryState.menu.canCreateExampleConfig else { return }
        do {
            try writeExampleConfig()
        } catch {
            showRecoveryError(error)
        }
    }

    func writeExampleConfig() throws {
        try ensureConfigDirectory()
        guard !FileManager.default.fileExists(atPath: configPath) else { return }
        guard let data = PinchosCore.ExampleConfig.text.data(using: .utf8) else {
            throw RecoveryActionError.unableToCreateConfig
        }
        try data.write(to: URL(fileURLWithPath: configPath), options: [.withoutOverwriting])
    }

    @objc private func openConfigAction() {
        do {
            try openConfig()
        } catch {
            showRecoveryError(error)
        }
    }

    func openConfig() throws {
        try ensureConfigDirectory()
        if !FileManager.default.fileExists(atPath: configPath) {
            try Data().write(
                to: URL(fileURLWithPath: configPath),
                options: [.withoutOverwriting]
            )
        }
        guard NSWorkspace.shared.open(URL(fileURLWithPath: configPath)) else {
            throw RecoveryActionError.unableToOpenConfig
        }
    }

    @objc private func openConfigDirectoryAction() {
        do {
            try openConfigDirectory()
        } catch {
            showRecoveryError(error)
        }
    }

    func openConfigDirectory() throws {
        try ensureConfigDirectory()
        let directory = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        guard NSWorkspace.shared.open(directory) else {
            throw RecoveryActionError.unableToOpenConfigDirectory
        }
    }

    private func ensureConfigDirectory() throws {
        let directory = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func showRecoveryError(_ error: Error) {
        showRecoveryNow(.error(
            message: String(describing: error),
            configExists: FileManager.default.fileExists(atPath: configPath)
        ))
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }
}
