# Command-backed menu-bar item

Pinchos pins the latest value of one TOML `[item.<id>]` `run` command to a macOS menu-bar extra. Clicking the extra opens a native submenu of static values, cached values, actions, and separators in declaration order, plus Refresh Now; Option-click adds diagnostics. The checked-in example is `[item.clock]` running `date '+%H:%M'`.

## Sub-features

| ID | Behavior | Driver |
| --- | --- | --- |
| `menu-bar-value` | The extra title is the latest primary command value (last non-empty stdout line, or `format` with `{output}`). | automated — `MenuAccessibilityTests.testStatusItemButtonLabelIncludesNameAndSpokenStateWithoutGlyphs` (`Tests/pinchosTests/MenuAccessibilityTests.swift`); last-line stdout is `MenuAccessibilityTests.testMultilineCRLFOutputUsesTheLastLine` |
| `menu-rows` | Clicking the extra shows static, cached, action, and separator rows in declaration order. Informational rows are disabled. | automated — `StatusItemControllerTests.testLifecycleMenuRendersEveryGenericRowShapeInDeclarationOrder` (`Tests/pinchosTests/StatusItemControllerTests.swift`); `MenuAccessibilityTests.testInformationalRowsAreNotExecutableAndActionRowsAre` |
| `refresh-now` | Refresh Now updates every distinct value source, including manual submenu rows, and does not run action rows. | automated — `ManagedItemRefreshTests.testRefreshNowUpdatesManualSubmenuValueAndSkipsActionRows` (`Tests/pinchosTests/ManagedItemRefreshTests.swift`); `StatusItemControllerTests.testLifecycleMenuOffersRefreshNowAndDelegatesToItem` |
| `menu-open-sync` | Opening the menu does not wait on a command. Never-attempted rows start a background refresh. | automated — `ManagedItemRefreshTests.testMenuRowValueDoesNotWaitOnASlowRefresh` (`Tests/pinchosTests/ManagedItemRefreshTests.swift`) |
| `last-good` | The last successful value stays visible while a refresh is queued or running and after a failed command. | automated — `ManagedItemFreshnessTests.testFailedRefreshKeepsLastGoodAndStaysDistinctFromAge` (`Tests/pinchosTests/ManagedItemFreshnessTests.swift`); `ManagedItemFreshnessTests.testRefreshingKeepsLastGoodWithoutAFailureMarker` |
| `freshness` | Age-stale and scheduler-delayed share ⌛︎; a failed command uses ⚠︎. VoiceOver speaks the state without the glyph. | automated — `ValueFreshnessTests.testRefreshingAfterAgeKeepsStaleMarkerAndSpeaksStaleRefreshing` (`Tests/PinchosCoreTests/ValueFreshnessTests.swift`); `MenuAccessibilityTests.testStatusItemButtonLabelIncludesNameAndSpokenStateWithoutGlyphs` |
| `option-click` | A plain click is the compact menu. Option-click adds diagnostics (last attempt, last success, queued or active refresh, `Delay: scheduler`). | automated — `StatusItemControllerTests.testCompactLifecycleMenuShowsOnlyActions` (`Tests/pinchosTests/StatusItemControllerTests.swift`); `StatusItemControllerTests.testLifecycleMenuShowsRuntimeStateAndRunnerDiagnostics`; `StatusItemControllerTests.testLifecycleMenuShowsSchedulerDelayForAgeStaleValue` |
| `actions` | Action rows execute only when selected. | automated — `StatusItemControllerTests.testLifecycleMenuInvokesDeclarativeActionsInOrder` (`Tests/pinchosTests/StatusItemControllerTests.swift`) |
| `item-block` | Items sit together in declaration order at the left end of the status area. An item separated from the block is regathered once, without restarting its command. | automated — `StatusItemControllerTests.testItemsArePlacedAsOneBlockInDeclarationOrder` (`Tests/pinchosTests/StatusItemControllerTests.swift`); `StatusItemControllerTests.testSeparatedBlockIsRegatheredUnderANewGeneration`; `StatusItemControllerTests.testRegatherIsNotRepeatedUntilTheBlockHasBeenSeenTogetherAgain`; positions are `StatusItemBlockPlanTests` (`Tests/PinchosCoreTests/StatusItemBlockPlanTests.swift`). That macOS honors the positions is manual. |
| `menu-footer` | The compact menu ends with Collapse Pinchos, Open Config, Reload Config, and Quit Pinchos. | automated — `MenuAccessibilityTests.testGlobalControlsRemainEnabledWithTargets` (`Tests/pinchosTests/MenuAccessibilityTests.swift`) |
| `clock-init` | `init` writes the checked-in `[item.clock]` (`date '+%H:%M'`, `interval = "30s"`, `format = "{output}"`) only when the config file does not exist. | automated — `RecoveryTests.testGeneratedExampleMatchesCheckedInClockConfiguration` (`Tests/PinchosCoreTests/RecoveryTests.swift`); `PinchosCLITests.testInitIsIdempotentAndConfigPathDoesNotCreateFiles` (`Tests/pinchosTests/PinchosCLITests.swift`) |
| `clock-extra` | After a no-argument launch with that example, the extra shows 24-hour `HH:MM` in the machine timezone. | manual — no test launches the extra with `example/pinchos.toml` and asserts a live `HH:MM` title |

## How to get to it (user POV)

- Run `.build/release/pinchos` with no arguments after a release build. The extra appears in the menu bar.
- First run: `.build/release/pinchos config-path`, `init`, and `validate`. `init` writes [`example/pinchos.toml`](../../example/pinchos.toml) only when the resolved file does not exist.
- Click the extra for the compact menu (configured rows, Refresh Now, Collapse Pinchos, Open Config, Reload Config, Quit Pinchos).
- Option-click the extra for diagnostics.
- Choose Refresh Now to update every distinct value source for that item.
- Choose an action row to run that row's `action` only.
- From a terminal, `.build/release/pinchos run clock` executes the example item's primary command. `.build/release/pinchos doctor` inspects the same config without running commands.

## Driving it with pinchos

Preconditions:

- Repository root, macOS 14+, `swift --version` succeeds.
- For automated rows, `mise run verify` or the named `swift test --filter` commands below.
- For CLI and live extra proof, `.build/release/pinchos` exists (`swift build -c release` or `mise run build`).
- For a disposable live run, `XDG_CONFIG_HOME` points at a scratch directory that does not already contain `pinchos/pinchos.toml`.
- No other Pinchos instance started outside this run is being driven.

- **Automated suite.** From the repository root, run `mise run verify`. Exit code `0`. That is `swift build && swift test && swift build -c release`.
- **Extra title.** Activate an item whose command prints `72`. Run `swift test --filter MenuAccessibilityTests.testStatusItemButtonLabelIncludesNameAndSpokenStateWithoutGlyphs`. Exit code `0`; the extra title is `72` and VoiceOver is `clock, 72, fresh` with no ⌛︎ or ⚠︎ in the label.
- **Last stdout line.** Run `swift test --filter MenuAccessibilityTests.testMultilineCRLFOutputUsesTheLastLine`. Exit code `0`; multiline CRLF stdout shows as the last line.
- **Submenu rows.** Click the extra. Run `swift test --filter StatusItemControllerTests.testLifecycleMenuRendersEveryGenericRowShapeInDeclarationOrder`. Exit code `0`; row titles are `Static: ready`, `Dynamic: Loading…`, `Action`, `Dynamic action: Loading…`, a separator, then `Refresh Now`. Informational rows are disabled; action rows are enabled.
- **Refresh Now.** Choose Refresh Now. Run `swift test --filter ManagedItemRefreshTests.testRefreshNowUpdatesManualSubmenuValueAndSkipsActionRows`. Exit code `0`; the manual submenu value updates and the action row does not run. `swift test --filter StatusItemControllerTests.testLifecycleMenuOffersRefreshNowAndDelegatesToItem` shows Refresh Now enabled at the top of a menu with no configured rows, and `Open Config`, `Reload Config`, `Quit Pinchos` as the last three titles.
- **Menu open.** Open the menu while a submenu `run` is slow. Run `swift test --filter ManagedItemRefreshTests.testMenuRowValueDoesNotWaitOnASlowRefresh`. Exit code `0`; the open returns before the command finishes and the row fills in later.
- **Last-good value.** Fail a command after a success. Run `swift test --filter ManagedItemFreshnessTests.testFailedRefreshKeepsLastGoodAndStaysDistinctFromAge`. Exit code `0`; the title keeps `72` with ⚠︎ and VoiceOver is `72, failed, showing last good value`. `swift test --filter ManagedItemFreshnessTests.testRefreshingKeepsLastGoodWithoutAFailureMarker` keeps `72` (no failure marker) while a refresh is in flight, then shows `99`.
- **Freshness speech.** Run `swift test --filter ValueFreshnessTests.testRefreshingAfterAgeKeepsStaleMarkerAndSpeaksStaleRefreshing`. Exit code `0`; an aged value that is already refreshing keeps ⌛︎ and is spoken `72%, stale, refreshing`.
- **Option-click diagnostics.** Plain-click the extra, then Option-click it. Run `swift test --filter StatusItemControllerTests.testCompactLifecycleMenuShowsOnlyActions`. Exit code `0`; the compact menu has no `State:`, `Value:`, `Last attempt:`, or `Delay: scheduler` rows. `swift test --filter StatusItemControllerTests.testLifecycleMenuShowsRuntimeStateAndRunnerDiagnostics` shows `State:`, `Last attempt:`, `Last success:`, and related diagnostic titles. `swift test --filter StatusItemControllerTests.testLifecycleMenuShowsSchedulerDelayForAgeStaleValue` shows `Delay: scheduler` when age-stale is scheduler-delayed.
- **Action select.** Choose a configured action row. Run `swift test --filter StatusItemControllerTests.testLifecycleMenuInvokesDeclarativeActionsInOrder`. Exit code `0`; selecting `Open usage` runs that action, and Refresh Now is a separate control.
- **Footer.** Run `swift test --filter MenuAccessibilityTests.testGlobalControlsRemainEnabledWithTargets`. Exit code `0`; `Refresh Now`, `Collapse Pinchos`, `Open Config`, `Reload Config`, and `Quit Pinchos` are enabled. Reload uses key equivalent `r`; Quit uses `q`.
- **Init clock.** Run `swift test --filter RecoveryTests.testGeneratedExampleMatchesCheckedInClockConfiguration` and `swift test --filter PinchosCLITests.testInitIsIdempotentAndConfigPathDoesNotCreateFiles`. Exit code `0`; `init` writes `[item.clock]` with `date '+%H:%M'` and a second `init` prints `Config already exists` without rewriting.
- **CLI clock.** After `init`, run `.build/release/pinchos doctor` then `.build/release/pinchos run clock`. Doctor exit `0` on a fresh Mac. `run clock` exit `0` and stdout is 24-hour `HH:MM` in the machine timezone, for example `14:07`. `pinchos run` of a fixture item (not the clock) is `swift test --filter PinchosCLITests.testRunExecutesCanonicalItem` (stdout `canonical`, exit `0`).
- **Live extra.** Set `XDG_CONFIG_HOME` to a scratch directory, run `.build/release/pinchos init`, `.build/release/pinchos validate`, then `.build/release/pinchos`. The extra shows 24-hour `HH:MM`. Click it: Refresh Now and the footer are present; the example has no `[[item.clock.menu]]` rows. Option-click for diagnostics. Stop with Quit Pinchos or Ctrl-C. This `clock-extra` path is manual.

## Gotchas

- Item placement is only observable in a real menu bar. The automated `item-block` tests prove the positions Pinchos asks for and when it regathers, not that macOS honors them; see [runtime.md](../pinchos/runtime.md#menu-bar-placement).
- A no-argument `.build/release/pinchos` launch runs in the foreground and keeps the terminal busy until the app quits; it has not hung.
- `init` never overwrites an existing file. Repair in place, then `validate` again.
- Opening a menu is synchronous and never waits on a command. Assert the cached title immediately; wait separately for a background refresh.
- Refresh Now never runs action commands. Actions execute only when selected.
- Age-stale and scheduler-delayed share the ⌛︎ marker. VoiceOver says `stale, scheduler delayed`, `stale`, or `stale, refreshing`; do not treat the glyph as the state.
- `pinchos doctor` is a fresh CLI inspection and does not read the live extra cache.
- Stale or failed cached rows may retry only after 30 seconds from when the last attempt settled. Refresh Now bypasses that delay.
- `swift test` launches `.build/debug/pinchos`, never a leftover `.build/release/pinchos`.
- Clock `HH:MM` is timezone-dependent. Do not hard-code a wall-clock string.
- A menu left open across a reload that changes that item's rows or commands ignores clicks on its outdated action rows and Refresh Now; reopen the menu.
- Diagnostics (Copy Full Output/Error, runtime state) are Option-click only. A plain click is the compact menu.
- The opt-in Codex/Remainder snippet in [`docs/pinchos/example-setup.md`](../pinchos/example-setup.md) is not what `init` writes and fails on a fresh Mac without Remainder on the fixed PATH and a Codex CLI login.
