---
title: Develop Pinchos
applies_when:
  - Planning, implementing, or reviewing changes in the Pinchos repository
  - Changing the SwiftPM menu-bar app, command execution model, packaging or installer surfaces, or Astro site
tags: [swift, swiftpm, appkit, macos, astro, verification]
---

# Develop Pinchos

Read `AGENTS.md` first, then `VERIFY.md`.
They are the authoritative sources for architecture, runtime invariants, commands, and verification; this rule does not restate their details.

Pinchos is a pure SwiftPM macOS 14+ arm64 menu-bar AppKit app.
Keep `Sources/PinchosCore` UI-free and `Sources/pinchos` as the AppKit wiring layer.
Do not add an Xcode project, a root `package.json`, or speculative subsystems.

User commands stay under the existing `CommandExecutionPolicy` and spawn isolation rules in `AGENTS.md`.
Do not add public shell, environment, or working-directory keys.
Do not inherit `SSH_AUTH_SOCK`, let doctor execute commands, or print secret or environment dumps.

Keep tests isolated with synthetic configurations and environments.
Do not read a real user's `~/.config/pinchos` file, require a logged-in GUI session, or depend on Screen Recording or Accessibility permission in automated tests.
Executable-level tests launch this checkout's `.build/debug/pinchos` through the existing helper, never a leftover release binary.

`mise run verify` is the pre-PR gate listed in `VERIFY.md`: `swift build`, `swift test`, and `swift build -c release`.
Site install and build steps apply only when `site/` or `recipes/` changes.
Packaging, bundle smoke, performance measurement, screenshots, and manual QA are scoped evidence, not ordinary pull-request gates, unless the change under review makes them relevant.
Packaging and installer changes must preserve the distribution contract documented in `AGENTS.md`.
Only the operator merges or releases; a green local verification result is not merge or release authorization.

Use TypeScript for new code you would otherwise write in JavaScript, including scripts, tests, and tooling.
Do not add hand-written .mjs files.
Use the repository's supported TypeScript runtime and type-checking workflow.

For `site/`, `mise.toml` pins Node 24 and `site/tsconfig.json` already exists.
`site/src/scripts/recipes-filter.js` and `site/astro.config.mjs` are pre-existing JavaScript files; do not migrate them unless a future task explicitly asks for that migration.

Use an existing mise task for repository commands.
If the command needs a new entry point, add a file task under mise-tasks/.
Do not create one-off scripts.
Keep reusable implementation code and tests with the code they support.

`mise.toml` currently defines inline repository tasks, including `mise run verify`, and no `mise-tasks/` directory exists yet.
Create `mise-tasks/` when adding the first file task.
Existing scripts such as `scripts/package-app.sh` are pre-existing; migrating them is out of scope unless a future task explicitly asks.
