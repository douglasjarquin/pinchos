# Recipes

Nine copyable TOML files under [`recipes/`](../../recipes/) are small 0.1-schema examples for menu-bar signals. Each file contains one or more `[item.<id>]` tables and documents its command dependency, expected output, and network or account assumptions. Pinchos does not load recipes at runtime: copy a file to a named temporary config path, validate, then merge the `[item.*]` tables into the live file. The same catalog is on the project site as searchable cards with source and preview.

## Sub-features

| ID | Behavior | Driver |
| --- | --- | --- |
| `recipe-catalog` | Nine recipes (`clock.toml`, `battery.toml`, `disk-free.toml`, `github-open-prs.toml`, `vpn-network.toml`, `ai-quota.toml`, `http-health.toml`, `aws-profile.toml`, `load-average.toml`) are linked from [`recipes/README.md`](../../recipes/README.md). Each file parses, declares at least one `[item.<id>]` with a non-empty `run`, and sets neither `icon` nor `symbol`. `vpn-network.toml` declares two items (`network` and `vpn`). | automated — `RecipeCatalogTests.testEveryRecipeAndExampleParsesWithConfigParser` (`Tests/PinchosCoreTests/RecipeCatalogTests.swift`); `RecipeCatalogTests.testEveryRecipeItemHasANonEmptyRunCommand`; `RecipeCatalogTests.testEveryRecipeFileIsLinkedFromTheCatalogIndex` |
| `recipe-validate` | Copy a recipe to a named temporary config path and validate with that path. Every recipe prints `Valid config` and exits 0. A copied `clock.toml` through `XDG_CONFIG_HOME` is the same. | automated — `PinchosCLITests.testNamedTempRecipePathValidatesWithTheProductionCLI` (`Tests/pinchosTests/PinchosCLITests.swift`); `PinchosCLITests.testExecutableValidateUsesXDGConfigHomeForACopiedRecipe` |
| `recipe-explorer` | https://douglasjarquin.github.io/pinchos/recipes/ shows nine cards. Each card shows the filename, the full TOML source, and a preview of the item name, interval, format, and expected output. `vpn-network.toml` shows two items in the same preview. | manual — no test in `Tests/` hits the public recipes page |
| `recipe-filter` | The Filter recipes field filters the card list in place. The live result count updates. A query that matches nothing shows `No recipes match that filter. Clear the search to see the full catalog.` The URL does not change. | manual — no test in `Tests/` drives the recipes page search |

## How to get to it (user POV)

- In the checkout: [`recipes/README.md`](../../recipes/README.md) lists the nine files. Open any `recipes/*.toml`.
- On the site: from https://douglasjarquin.github.io/pinchos/ choose recipes in the header, or open https://douglasjarquin.github.io/pinchos/recipes/ directly.
- Validate before copying into the live file. Create one named temporary config path, place the recipe there, then validate with the same path: `config_root="$(mktemp -d)"; mkdir -p "$config_root/pinchos"; cp recipes/clock.toml "$config_root/pinchos/pinchos.toml"; XDG_CONFIG_HOME="$config_root" .build/release/pinchos validate`. Swap `clock.toml` for any other file in `recipes/`.
- Copy the `[item.*]` table(s) into the live `pinchos.toml`. Then `.build/release/pinchos validate`, `.build/release/pinchos doctor`, and `.build/release/pinchos run <item>` (`clock`, `battery`, `disk_free`, `github_open_prs`, `network` / `vpn`, `claude`, `http_health`, `aws_account`, `load_average`).
- First run if there is no file yet: `.build/release/pinchos init` writes the clock item. That is already `clock-init` in [menu-bar-item.md](./menu-bar-item.md). Rename `[item.clock]` before copying `clock.toml` into that file.

## Driving it with pinchos

Preconditions:

- Repository root, macOS 14+, `swift --version` succeeds.
- For automated rows, `mise run verify` or the named `swift test --filter` commands below.
- For CLI proof, `.build/release/pinchos` exists (`swift build -c release` or `mise run build`).
- For a disposable CLI run, `XDG_CONFIG_HOME` points at a scratch directory that does not already contain `pinchos/pinchos.toml`.
- No other Pinchos instance started outside this run is being driven.

- **Automated suite.** From the repository root, run `mise run verify`. Exit code `0`. That is `swift build && swift test && swift build -c release`.
- **Catalog.** Run `swift test --filter RecipeCatalogTests.testEveryRecipeAndExampleParsesWithConfigParser`. Exit code `0`. Run `swift test --filter RecipeCatalogTests.testEveryRecipeItemHasANonEmptyRunCommand` and `swift test --filter RecipeCatalogTests.testEveryRecipeFileIsLinkedFromTheCatalogIndex`. Exit code `0`; nine `.toml` files, each linked from `recipes/README.md`, each with a non-empty `run` and no `icon` or `symbol`.
- **Named-path validate.** Run `swift test --filter PinchosCLITests.testNamedTempRecipePathValidatesWithTheProductionCLI`. Exit code `0`; each of the nine recipes plus `example/pinchos.toml` prints `Valid config` and exits `0`.
- **XDG clock copy.** Run `config_root="$(mktemp -d)"; mkdir -p "$config_root/pinchos"; cp recipes/clock.toml "$config_root/pinchos/pinchos.toml"; XDG_CONFIG_HOME="$config_root" .build/release/pinchos validate`. Exit code `0`. Stdout contains `Valid config` and `$config_root`. Run `swift test --filter PinchosCLITests.testExecutableValidateUsesXDGConfigHomeForACopiedRecipe`. Exit code `0`.
- **Other recipes.** Repeat the named-path copy with `battery.toml`, `disk-free.toml`, `github-open-prs.toml`, `vpn-network.toml`, `ai-quota.toml`, `http-health.toml`, `aws-profile.toml`, or `load-average.toml` in place of `clock.toml`. Exit code `0`; stdout contains `Valid config`. The same `swift test --filter PinchosCLITests.testNamedTempRecipePathValidatesWithTheProductionCLI` covers all nine.
- **Run clock from a copied recipe.** After the named-path `clock.toml` copy, run `XDG_CONFIG_HOME="$config_root" .build/release/pinchos run clock`. Exit code `0`. Stdout is 24-hour `HH:MM` in the machine timezone, for example `14:07`. `pinchos run` of a fixture item (not a recipe) is `swift test --filter PinchosCLITests.testRunExecutesCanonicalItem` (stdout `canonical`, exit `0`).
- **Live catalog.** Open https://douglasjarquin.github.io/pinchos/recipes/. Nine cards. The overline is `recipe catalog · 9 configs`. Source is selectable. This `recipe-explorer` path is manual.
- **Filter.** On that page, type `git` in Filter recipes. The live result count updates and unmatched cards hide. Type `zzzz-no-such-recipe`. The empty copy is `No recipes match that filter. Clear the search to see the full catalog.` The URL stays `/pinchos/recipes/`. This `recipe-filter` path is manual.

## Gotchas

- There is no `pinchos recipes` command. Pinchos does not load `recipes/` at runtime. Copy tables into the resolved file.
- Copying `clock.toml` into a config made by `init` duplicates `[item.clock]` and fails to parse. Rename the table first, then use the new id with `pinchos run`.
- `validate` does not run the command. `github-open-prs.toml` needs `gh` and `gh auth login`. `ai-quota.toml` needs `quota-axi` and `jq`. `aws-profile.toml` needs the AWS CLI and a working `--profile`. `http-health.toml` uses `https://example.com` until you replace it. On a Mac with no battery, `battery.toml`'s `run` exits 1.
- Never place credentials or tokens in a recipe.
- `vpn-network.toml` is two extras (`network` and `vpn`), not one.
- The opt-in Codex/Remainder snippet in [`docs/pinchos/example-setup.md`](../pinchos/example-setup.md) is not a file in `recipes/`.
- Recipes set neither `icon` nor `symbol`. Copied extras are text-only until you add those keys yourself.
- `.build/release/pinchos` with no arguments launches the extra. It is not a recipe installer.
- `swift test` launches `.build/debug/pinchos`, never a leftover `.build/release/pinchos`.
- Point `XDG_CONFIG_HOME` at a scratch directory for disposable CLI proof. Restore it afterward.
- Do not report `recipe-explorer` or `recipe-filter` as verified through `swift test`.
