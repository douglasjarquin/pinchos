# Vision

Pinchos exists so that people can put useful command output in the macOS menu bar.
It serves people who compose their own local commands into glanceable values and actions.
It owns exactly one thing: the native menu-bar presentation and execution of configured commands.

## A small native surface

Pinchos presents command-backed values and ordered native menu rows.
Static values, cached values, actions, and separators share a clear configuration model.
Menus remain usable with a keyboard and VoiceOver.
A menu opens without waiting for a command to finish.
Actions run when selected, not as a side effect of refreshing values.
Pinchos may offer a separate history view when it helps people understand command values.

## Trustworthy values

The latest successful value remains visible while a refresh is pending or has failed, unless an explicit expiry policy replaces it.
Freshness and failure state are visible and have meaningful spoken descriptions.
A value's age is based on the last successful command, not an invented provider timestamp.
A result from an obsolete configuration or source does not overwrite the current value.
Manual refresh requests current value sources without invoking actions.
Diagnostics explain current command failures and delayed refreshes without obscuring ordinary use.

## Predictable configuration and recovery

Configuration is a local, readable TOML document with a deliberately bounded schema.
Invalid or unsupported configuration produces actionable diagnostics rather than silently losing items.
A malformed live edit preserves the last known-good configuration.
A missing or invalid configuration leaves a native path to recovery.
Valid changes apply without unnecessarily disrupting unchanged items.
A fresh installation offers a working example that does not require a third-party login.

## Bounded, explicit execution

Configured commands run with the user's permissions, not inside a promised sandbox.
Execution follows the same policy from Finder and Terminal without inheriting additional environment variables per item.
Explicit per-item shell and working-directory settings may support existing scripts.
Inspection commands do not execute configured commands or expose environment secrets.
Command sessions, retained output, and lifecycle cleanup have process-wide bounds.
Slow or failed commands do not block the native interface indefinitely.
A removed or replaced action cannot start later from an obsolete menu.

## Safe distribution and honest evidence

Verified installation checks the distributed application before replacing a working installation.
A clearly labeled unsigned download may be offered separately from verified releases.
A release presented as signed or verified fails closed when its verification requirements are unmet.
Documentation describes implemented behavior and corrects claims that diverge from it.
Verification exercises the current checkout, and resource claims follow measured evidence.

## Scope

Pinchos is not a provider-specific integration or a cross-platform desktop client.
It may use the system keychain for per-item credentials supplied to commands.
It may offer opt-in diagnostic exports that include configuration and command errors.
It does not make configured shell commands safe merely by displaying their output.
It does not require a specific external provider to make its basic example work.

A change aligns when it makes configured commands more useful, understandable, accessible, or reliable within the native menu-bar surface.
A change should be resisted when it hides execution risk, misrepresents stale state, removes recovery, or expands the product beyond that surface without a clear reason.
