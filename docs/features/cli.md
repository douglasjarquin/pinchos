# Command-line interface

Any argument to the Pinchos executable is a CLI command (`init`, `validate`, `doctor`, `config-path`, `open-config`, `run <item>`). `--help` and `-h` print usage without running the command. `config-path` prints the resolved file and creates nothing. `init` writes the checked-in example only when that file is missing. `validate` parses without running commands. `doctor` inspects the same config without running commands. `run <item>` executes one item. `open-config` opens the same path in the default application.

## Sub-features

| ID | Behavior | Driver |
| --- | --- | --- |
| `cli-help` | Root `--help` prints usage listing the six commands and exits 0. An unknown command exits 2 and points at `pinchos --help`. | automated — `PinchosCLITests.testHelpAndUnknownCommandHaveScriptableBoundaries` (`Tests/pinchosTests/PinchosCLITests.swift`) |
| `cli-config-path` | `config-path` prints the resolved file (`$XDG_CONFIG_HOME/pinchos/pinchos.toml` when that env var is set and non-empty, otherwise `~/.config/pinchos/pinchos.toml`) and creates nothing. | automated — `PinchosCLITests.testInitIsIdempotentAndConfigPathDoesNotCreateFiles` (`Tests/pinchosTests/PinchosCLITests.swift`) |
| `cli-init` | `init` writes the example only when the file is missing (`Created example config`) and a second `init` prints `Config already exists` without rewriting. Exit 0 in both cases. | automated — `PinchosCLITests.testInitIsIdempotentAndConfigPathDoesNotCreateFiles` (`Tests/pinchosTests/PinchosCLITests.swift`); example contents are `clock-init` in [menu-bar-item.md](./menu-bar-item.md) |
| `cli-validate` | `validate` parses without running commands and without rewriting. Success prints `Valid config`. Missing, empty, malformed, and semantic errors exit 3 with the path or item/key and line. | automated — `PinchosCLITests.testValidateReportsMissingEmptyMalformedAndSemanticConfigErrors` (`Tests/pinchosTests/PinchosCLITests.swift`); a copied recipe through `XDG_CONFIG_HOME` is `PinchosCLITests.testExecutableValidateUsesXDGConfigHomeForACopiedRecipe` |
| `cli-open-config` | `open-config` opens the resolved file in the default application. If the file is missing it creates an empty file first and then opens it. It does not overwrite an existing file. | automated — `PinchosCLITests.testOpenConfigCreatesOnlyTheMissingFileAndUsesTheInjectedOpener` (`Tests/pinchosTests/PinchosCLITests.swift`) |
| `cli-doctor` | `doctor` is a fresh CLI inspection, not a live extra cache. It does not run configured commands. Header lines include `Inspection: CLI`, `Version:`, `Install:`, and `Config path:`. Problems use `[FAIL]` and exit 4; compound expressions use `[UNKNOWN]` and do not fail. | automated — `PinchosCLITests.testDoctorLabelsCliInspectionAndAvailableInstallInfo` (`Tests/pinchosTests/PinchosCLITests.swift`); no-execute is `PinchosCLITests.testDoctorDoesNotExecuteConfiguredShellOrEnvironment`; `[FAIL]` tools/icons is `PinchosCLITests.testDoctorReportsRuntimeProblemsWithoutRunningConfiguredItems`; `[UNKNOWN]` compound is `PinchosCLITests.testDoctorDoesNotClaimCompoundRunIsAvailable` |
| `cli-run` | `run <item>` executes that item's primary command and prints its stdout. An unknown item exits 3. A timed-out command exits 124. A child's non-zero exit is returned (capped at 255). | automated — `PinchosCLITests.testRunExecutesCanonicalItem` (`Tests/pinchosTests/PinchosCLITests.swift`); unknown item and child exit 7 are `PinchosCLITests.testRunPreservesChildExitCodeAndRejectsUnknownItems`; timeout is `PinchosCLITests.testRunMapsTimeoutToAStableScriptableExitCode` |

## How to get to it (user POV)

- Build the release executable first (`swift build -c release` or `mise run build`). Commands below are `.build/release/pinchos`.
- Any argument selects the CLI. No arguments launches the menu-bar extra instead.
- `.build/release/pinchos --help` or `.build/release/pinchos -h` lists the commands. `.build/release/pinchos <command> --help` prints that command's usage without running it.
- First run: `.build/release/pinchos config-path`, `init`, `validate`, and `open-config`. Point `XDG_CONFIG_HOME` at a scratch directory so the run does not touch `~/.config`.
- `.build/release/pinchos doctor` inspects the same resolved file without running commands.
- `.build/release/pinchos run clock` executes the example item after `init`. `.build/release/pinchos run <item>` executes any other configured item.
- Repair a malformed file with `validate` (prints the error), `open-config` or an editor, then `validate` again. Do not run `init` expecting a reset.

## Driving it with pinchos

Preconditions:

- Repository root, macOS 14+, `swift --version` succeeds.
- For automated rows, `mise run verify` or the named `swift test --filter` commands below.
- For CLI proof, `.build/release/pinchos` exists (`swift build -c release` or `mise run build`).
- For a disposable CLI run, `XDG_CONFIG_HOME` points at a scratch directory that does not already contain `pinchos/pinchos.toml`.
- No other Pinchos instance started outside this run is being driven.

- **Automated suite.** From the repository root, run `mise run verify`. Exit code `0`. That is `swift build && swift test && swift build -c release`.
- **Help.** Run `.build/release/pinchos --help`. Exit code `0`. Stdout contains `Usage: pinchos <command> [options]` and `run <item>`. Run `swift test --filter PinchosCLITests.testHelpAndUnknownCommandHaveScriptableBoundaries`. Exit code `0`; `--help` is the same usage, and `unknown-command` exits `2` with stderr `unknown command 'unknown-command'` and `pinchos --help`.
- **Config path.** Run `.build/release/pinchos config-path`. Exit code `0`. Stdout is the resolved path only, one line, and the file is not created. Run `swift test --filter PinchosCLITests.testInitIsIdempotentAndConfigPathDoesNotCreateFiles`. Exit code `0`; `config-path` prints the injected path and the file still does not exist.
- **Init.** With a missing file, run `.build/release/pinchos init`. Exit code `0`. Stdout contains `Created example config` and the path. A second `init` exits `0`, prints `Config already exists`, and leaves the file unchanged. The same `swift test --filter PinchosCLITests.testInitIsIdempotentAndConfigPathDoesNotCreateFiles` covers both. Example `[item.clock]` contents are `clock-init`.
- **Validate success.** After `init`, run `.build/release/pinchos validate`. Exit code `0`. Stdout contains `Valid config` and the path. Copy a recipe and point `XDG_CONFIG_HOME` at it: `config_root="$(mktemp -d)"; mkdir -p "$config_root/pinchos"; cp recipes/clock.toml "$config_root/pinchos/pinchos.toml"; XDG_CONFIG_HOME="$config_root" .build/release/pinchos validate`. Exit code `0`; stdout contains `Valid config` and `$config_root`. Run `swift test --filter PinchosCLITests.testExecutableValidateUsesXDGConfigHomeForACopiedRecipe`. Exit code `0`.
- **Validate errors.** Run `.build/release/pinchos validate` with no file. Exit code `3`. Stderr contains `config does not exist`. Run `swift test --filter PinchosCLITests.testValidateReportsMissingEmptyMalformedAndSemanticConfigErrors`. Exit code `0`; missing exits `3` (`config does not exist`), empty exits `3` (`config contains no items`), malformed `[item.bad` exits `3` (`invalid config` and `line`), `interval = "soon"` exits `3` (`item.bad`, `interval`, `line 3`), and `init` on that malformed file still prints `Config already exists` without rewriting.
- **Open config.** With a missing file, run `.build/release/pinchos open-config`. Exit code `0`. Stdout contains `Opened config` and the path. The file now exists and is empty until edited. An existing file is opened as-is. Run `swift test --filter PinchosCLITests.testOpenConfigCreatesOnlyTheMissingFileAndUsesTheInjectedOpener`. Exit code `0`; the opener receives that path and the created file is empty.
- **Doctor clean.** After `init`, run `.build/release/pinchos doctor`. Exit code `0` on a fresh Mac. Stdout starts with `Pinchos doctor`, includes `Inspection: CLI (fresh static check; not a live GUI cache)`, `Version:`, `Install:`, `Config path:`, and ends with `Doctor found no problems.` Run `swift test --filter PinchosCLITests.testDoctorLabelsCliInspectionAndAvailableInstallInfo`. Exit code `0`; those header lines are present and it is not a live GUI cache snapshot.
- **Doctor does not run commands.** Run `swift test --filter PinchosCLITests.testDoctorDoesNotExecuteConfiguredShellOrEnvironment`. Exit code `0`; a `run` that would `touch` a marker does not create the marker, and stdout contains `[PASS] item.safe.run`.
- **Doctor problems.** Run `swift test --filter PinchosCLITests.testDoctorReportsRuntimeProblemsWithoutRunningConfiguredItems`. Exit code `0`; stdout contains `[PASS] config: readable and parsed`, `[FAIL] item.bad.run`, `[FAIL] item.bad.icon`, and the process exit from doctor is `4`. Run `swift test --filter PinchosCLITests.testDoctorDoesNotClaimCompoundRunIsAvailable`. Exit code `0`; `cd /tmp; definitely_missing_pinchos_command` is `[UNKNOWN] item.compound.run` (`compound shell expression`, `not statically inspected`), not `[FAIL]`, and doctor exit is `0`.
- **Run item.** After `init`, run `.build/release/pinchos run clock`. Exit code `0`. Stdout is 24-hour `HH:MM` in the machine timezone, for example `14:07`. A fixture item (not the clock) is `swift test --filter PinchosCLITests.testRunExecutesCanonicalItem`: exit `0`, stdout `canonical`.
- **Run unknown and timeout.** Run `swift test --filter PinchosCLITests.testRunPreservesChildExitCodeAndRejectsUnknownItems`. Exit code `0`; `run failure` exits `7` with stderr `boom` and `exited with code 7`; `run missing` exits `3` with `item 'missing' is not configured`. Run `swift test --filter PinchosCLITests.testRunMapsTimeoutToAStableScriptableExitCode`. Exit code `0`; `run timeout` exits `124` and stderr contains `timed out`.

## Gotchas

- `.build/release/pinchos` with no arguments launches the extra and keeps the terminal busy. It is not CLI help. Use `--help`.
- `init` never overwrites an existing file, including a malformed one. Repair in place, then `validate` again.
- `validate` and `run` print parse errors on stderr and exit `3`. `doctor` prints the same schema problem on stdout and exits `4`.
- `doctor` does not run commands and does not read the live extra cache. `[UNKNOWN]` is not a failure. An unavailable `symbol` can pass `validate` and still `[FAIL]` on `doctor`.
- Extra arguments on a known command are a usage error (exit `2`), for example `usage: pinchos validate [--help]`.
- `run` requires exactly one item name. Clock `HH:MM` is timezone-dependent. Do not hard-code a wall-clock string.
- `open-config` creates an empty file when the path is missing. That empty file then fails `validate` (`config contains no items`) until you add items or run `init` on a different missing path. A live `.build/release/pinchos open-config` opens the default application and can steal focus.
- `swift test` launches `.build/debug/pinchos`, never a leftover `.build/release/pinchos`.
- Point `XDG_CONFIG_HOME` at a scratch directory for disposable CLI proof. Restore it afterward.
- A child's own exit code from `run` can collide with Pinchos's reserved `2`/`3`/`4`/`124`/`125`/`127`.
