# Feature maps

The `verify` block in `VERIFY.md` names this file as the feature-map index.
Each map linked here lists the user-facing scenarios of one area and marks each `automated` (covered by `mise run verify`) or `manual`.
A row's driver column starts with `automated` or `manual`; a scenario id must be unique across maps.

Read the index before driving the app, then use the matching feature file as the recipe.

## Baseline preconditions

- Work from the repository root on macOS 14+ with a Swift toolchain that can build this package (`swift-tools-version: 5.10`).
- `swift --version` should succeed. Pinchos is a menu-bar process, not a network service, so there is no readiness endpoint to poll.
- `mise run verify` requires `git`, `mise`, `swift`, `shellcheck`, and `ruby`.
- Automated checks do not need a logged-in GUI session, Screen Recording permission, or a user's `~/.config/pinchos` file.
- For live extra and menu proof, build `.build/release/pinchos` (`swift build -c release` or `mise run build`) and launch it with no arguments.
- Point `XDG_CONFIG_HOME` at a scratch directory so the run does not touch `~/.config`, as in [`docs/manual-qa/0.1.0-evidence.md`](../manual-qa/0.1.0-evidence.md).
- Stop a no-argument launch with Quit Pinchos from its menu (Quit in the recovery menu), or Ctrl-C in the launching terminal.
- Never drive an instance that was not started by this verification run.

## Driving conventions

- Start every recipe from the baseline state unless its preconditions say otherwise.
- Treat every command as literal. Keep quoted names and flags unchanged.
- Rows marked `automated` are covered by `mise run verify` (`swift build && swift test && swift build -c release`). The automated suite today is `swift test`.
- Targeted automated proof uses `swift test --filter ClassName.testName`.
- CLI and live extra proof use `.build/release/pinchos` after a release build. Executable-level tests launch `.build/debug/pinchos` and never a leftover `.build/release/pinchos`.
- Restore scratch configuration after a mutation. Leave gitignored `.build/` output in place for review; do not commit it.

## Proof and skip reporting

- Capture the user action and the resulting state, not only the final extra title.
- CLI proof includes the command, stdout, stderr, and exit code.
- Extra and menu proof includes the visible title, menu row titles, and VoiceOver `accessibilityLabel`.
- Automated proof is `mise run verify` or a named `swift test --filter` exiting 0.
- Record the feature ID and entry point used with every artifact.
- Report an unreachable path with the attempted command and the unmet precondition.
- Do not report a skipped live extra or menu as verified through `pinchos run` or `swift test`.
- GUI and screenshot notes live in [`docs/manual-qa`](../manual-qa). `screencapture` and Accessibility APIs need a one-time Screen Recording/Accessibility grant.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph describing the user-visible behavior. It then uses exactly four H2 sections in this order.

1. `Sub-features` is a table of unique IDs. Each row's driver column starts with `automated` or `manual`. Mark `automated` only when a real existing test in `Tests/` covers it, and name that test.
2. `How to get to it (user POV)` lists every user entry point.
3. `Driving it with <harness>` starts with `Preconditions:` and uses labeled bullets that pair each user action with an exact command and observable result.
4. `Gotchas` lists traps that can waste or invalidate a verification run.

Keep implementation details out of the map. Name only user paths, stable handles, required state, commands, and observable proof.

## Features

- [Command-backed menu-bar item](./menu-bar-item.md) covers the extra's command value, native submenu rows, Refresh Now, and the checked-in clock example.
- [Command-line interface](./cli.md) covers `init`, `validate`, `doctor`, `run`, `config-path`, and `open-config`.
- [Live config reload](./live-config-reload.md) covers file-watch and Reload Config, incremental add/remove, last-good on a malformed file, the recovery extra, and stale-menu invalidation.
- [Installer](./installer.md) covers the curl|bash install script, sidecar checksum, signature, and Gatekeeper assessment fail-closed gates, preserving an existing app until the CLI smoke check passes, and the Homebrew cask.
- [Release workflow](./release-workflow.md) covers the tag-driven signed GitHub Release, fail-closed tag/secrets/bundle/collision/checksum/tag-target gates, and the immutable zip plus SHA-256 sidecar.
- [Recipes](./recipes.md) covers the nine copyable TOML examples, named-path validate before copy, and the site catalog/filter.

The automated suite today is `swift test`, which covers the parser, command runner, scheduler, and AppKit-headless lifecycle paths described in `VERIFY.md`'s Scenarios section.
